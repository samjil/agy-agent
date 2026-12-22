# agy-account-quotas.ps1
# Claude(claude-limits.json) · 주 계정(agy-quota.json) · 부계정 슬롯(sub-quota.json / sub_quota DB) 의
# 남은 한도(remaining_pct)와 리셋 시각을 통합 스냅샷으로 수집하고, 만료된 리셋 보정 및 신호 기반 재조회를 제공한다.
# dot-source 해서 씁니다: `. (Join-Path $PSScriptRoot "agy-account-quotas.ps1")`

$script:AgyAccountQuotasSubDir = $PSScriptRoot
$script:AgyAccountOnlineCache = @{}
$script:AgyAccountModelConfigCache = @{}
$script:AgyAccountClaudeCliCache = @{}
$script:AgyAccountOnlineCacheTtlSec = 15.0
$script:AgyAccountClaudeCliCacheTtlSec = 60.0

if (-not ('SamjilAgyQuotaProcInfo' -as [type])) {
    try {
        Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;

public static class SamjilAgyQuotaProcInfo {
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr OpenProcess(uint access, bool inherit, int pid);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr h);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetExitCodeProcess(IntPtr h, out uint exitCode);

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool QueryFullProcessImageName(IntPtr h, uint flags, StringBuilder exeName, ref int size);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetProcessTimes(IntPtr h, out long creation, out long exit, out long kernel, out long user);

    public static bool TryGet(int pid, out bool alive, out string name, out long startFileTimeUtc, out int lastError) {
        alive = false;
        name = "";
        startFileTimeUtc = 0;
        lastError = 0;
        if (pid <= 0) return false;
        IntPtr h = OpenProcess(0x1000u, false, pid);
        if (h == IntPtr.Zero) {
            lastError = Marshal.GetLastWin32Error();
            return false;
        }
        try {
            uint code = 0;
            if (!GetExitCodeProcess(h, out code) || code != 259u) {
                return true;
            }
            alive = true;
            int cap = 512;
            var sb = new StringBuilder(cap);
            if (QueryFullProcessImageName(h, 0u, sb, ref cap) && cap > 0) {
                name = Path.GetFileNameWithoutExtension(sb.ToString(0, cap));
            }
            long ct, et, kt, ut;
            if (GetProcessTimes(h, out ct, out et, out kt, out ut)) {
                startFileTimeUtc = ct;
            }
            return true;
        } finally {
            CloseHandle(h);
        }
    }
}
'@ -ErrorAction SilentlyContinue
    } catch {}
}

if (-not (Get-Command Get-AgyModelConfig -ErrorAction SilentlyContinue)) {
    $p = Join-Path $script:AgyAccountQuotasSubDir "agy-models.ps1"
    if (Test-Path -LiteralPath $p -PathType Leaf) { . $p }
}
if (-not (Get-Command ConvertTo-AgyUtcDateTime -ErrorAction SilentlyContinue)) {
    $p = Join-Path $script:AgyAccountQuotasSubDir "agy-quota.ps1"
    if (Test-Path -LiteralPath $p -PathType Leaf) { . $p }
}
if (-not (Get-Command Get-AgySubSlotLayout -ErrorAction SilentlyContinue)) {
    $p = Join-Path $script:AgyAccountQuotasSubDir "agy-sub-bridge.ps1"
    if (Test-Path -LiteralPath $p -PathType Leaf) { . $p }
}
if (-not (Get-Command Get-LatestSubQuotas -ErrorAction SilentlyContinue)) {
    $p = Join-Path $script:AgyAccountQuotasSubDir "agy-db.ps1"
    if (Test-Path -LiteralPath $p -PathType Leaf) { . $p }
}

function Read-AgyAccountQuotaJson([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path) -or -not [System.IO.File]::Exists($Path)) { return $null }
    for ($try = 0; $try -lt 3; $try++) {
        try {
            $fs = New-Object System.IO.FileStream($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
            try {
                $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8, $true)
                try {
                    $raw = $sr.ReadToEnd()
                } finally {
                    $sr.Dispose()
                }
            } finally {
                $fs.Dispose()
            }
            if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
            $raw = $raw.TrimStart([char]0xFEFF)
            return ($raw | ConvertFrom-Json -ErrorAction Stop)
        } catch [System.IO.IOException] {
            if ($try -lt 2) { Start-Sleep -Milliseconds 20 }
        } catch {
            return $null
        }
    }
    return $null
}

function ConvertTo-AgyAccountUtc([string]$Value) {
    if ([string]::IsNullOrWhiteSpace($Value)) { return $null }
    $dto = [DateTimeOffset]::MinValue
    $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal
    if ([DateTimeOffset]::TryParse($Value.Trim(), [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$dto)) {
        return $dto.UtcDateTime
    }
    return $null
}

function Get-AgyAccountProp($Obj, [string]$Key, $Default = $null) {
    if ($null -eq $Obj -or -not $Key) { return $Default }
    if ($Obj -is [System.Collections.IDictionary]) {
        foreach ($k in $Obj.Keys) {
            if ([string]::Equals([string]$k, $Key, [StringComparison]::OrdinalIgnoreCase)) { return $Obj[$k] }
        }
        return $Default
    }
    if ($Obj.PSObject) {
        foreach ($p in $Obj.PSObject.Properties) {
            if ([string]::Equals($p.Name, $Key, [StringComparison]::OrdinalIgnoreCase)) { return $p.Value }
        }
    }
    return $Default
}

function Get-AgyQuotaBottleneck($FiveWindow, $WeeklyWindow) {
    $vals = New-Object System.Collections.Generic.List[double]
    foreach ($w in @($FiveWindow, $WeeklyWindow)) {
        if ($null -eq $w) { continue }
        $avail = [bool](Get-AgyAccountProp $w "available" $false)
        $rem = Get-AgyAccountProp $w "remaining_pct" $null
        if ($avail -and $null -ne $rem) {
            [void]$vals.Add([double]$rem)
        }
    }
    if ($vals.Count -eq 0) { return $null }
    $minVal = $vals[0]
    for ($i = 1; $i -lt $vals.Count; $i++) {
        if ($vals[$i] -lt $minVal) { $minVal = $vals[$i] }
    }
    return [Math]::Round($minVal, 2)
}

function Get-AgyAccountCacheValue($SharedState, [string]$SubKey, $ScriptCache, [string]$Key, [datetime]$NowUtc = [datetime]::MinValue, [double]$TtlSec = -1.0) {
    if ([string]::IsNullOrEmpty($Key)) { return @{ Hit = $false; Value = $null } }
    $entry = $null
    if ($SharedState -is [System.Collections.IDictionary]) {
        $hasSync = ($null -ne $SharedState.SyncRoot)
        if ($hasSync) { [System.Threading.Monitor]::Enter($SharedState.SyncRoot) }
        try {
            if ($SharedState.Contains($SubKey) -and ($SharedState[$SubKey] -is [System.Collections.IDictionary])) {
                $dict = $SharedState[$SubKey]
                if ($dict.Contains($Key)) { $entry = $dict[$Key] }
            }
        } finally {
            if ($hasSync) { [System.Threading.Monitor]::Exit($SharedState.SyncRoot) }
        }
    } elseif ($null -ne $ScriptCache -and ($ScriptCache -is [System.Collections.IDictionary])) {
        if ($ScriptCache.Contains($Key)) { $entry = $ScriptCache[$Key] }
    }
    if ($null -eq $entry) { return @{ Hit = $false; Value = $null } }
    if ($TtlSec -gt 0.0) {
        $cachedAt = $entry.CachedAtUtc
        if (-not ($cachedAt -is [datetime])) { return @{ Hit = $false; Value = $null } }
        $checkNow = if ($NowUtc -eq [datetime]::MinValue) { [datetime]::UtcNow } else { $NowUtc.ToUniversalTime() }
        $elapsed = ($checkNow - $cachedAt.ToUniversalTime()).TotalSeconds
        if ($elapsed -lt 0.0 -or $elapsed -ge $TtlSec) {
            return @{ Hit = $false; Value = $null }
        }
    }
    return @{ Hit = $true; Value = $entry.Value }
}

function Set-AgyAccountCacheValue($SharedState, [string]$SubKey, $ScriptCache, [string]$Key, $Value, [datetime]$NowUtc = [datetime]::MinValue, [int]$MaxEntries = 64) {
    if ([string]::IsNullOrEmpty($Key)) { return }
    $stamp = if ($NowUtc -eq [datetime]::MinValue) { [datetime]::UtcNow } else { $NowUtc.ToUniversalTime() }
    $item = @{ Value = $Value; CachedAtUtc = $stamp }
    if ($SharedState -is [System.Collections.IDictionary]) {
        $hasSync = ($null -ne $SharedState.SyncRoot)
        if ($hasSync) { [System.Threading.Monitor]::Enter($SharedState.SyncRoot) }
        try {
            if (-not $SharedState.Contains($SubKey) -or -not ($SharedState[$SubKey] -is [System.Collections.IDictionary])) {
                $SharedState[$SubKey] = @{}
            }
            $dict = $SharedState[$SubKey]
            if (-not $dict.Contains($Key) -and $dict.Count -ge $MaxEntries) {
                $dict.Clear()
            }
            $dict[$Key] = $item
        } finally {
            if ($hasSync) { [System.Threading.Monitor]::Exit($SharedState.SyncRoot) }
        }
    } elseif ($null -ne $ScriptCache -and ($ScriptCache -is [System.Collections.IDictionary])) {
        if (-not $ScriptCache.Contains($Key) -and $ScriptCache.Count -ge $MaxEntries) {
            $ScriptCache.Clear()
        }
        $ScriptCache[$Key] = $item
    }
}

function Get-AgyAccountProcessInfo([int]$ProcessId) {
    if ($ProcessId -le 0) { return $null }
    if ('SamjilAgyQuotaProcInfo' -as [type]) {
        $alive = $false
        $name = ""
        $ft = 0L
        $err = 0
        if ([SamjilAgyQuotaProcInfo]::TryGet($ProcessId, [ref]$alive, [ref]$name, [ref]$ft, [ref]$err)) {
            if (-not $alive) { return $null }
            $stUtc = $null
            if ($ft -gt 0L) {
                try { $stUtc = [datetime]::FromFileTimeUtc($ft) } catch { $stUtc = $null }
            }
            return @{ Alive = $true; Name = $name; StartTimeUtc = $stUtc }
        }
        # ERROR_ACCESS_DENIED(5) 일 때만 Get-Process 로 폴백해 다른 계정 프로세스 이름 판정을 유지한다.
        if ($err -ne 5) { return $null }
    }
    $p = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
    if (-not $p) { return $null }
    $pName = ""
    $pStartUtc = $null
    try { $pName = [string]$p.ProcessName } catch {}
    try { $pStartUtc = $p.StartTime.ToUniversalTime() } catch { $pStartUtc = $null }
    return @{ Alive = $true; Name = $pName; StartTimeUtc = $pStartUtc }
}

function Test-AgyAccountLockFileAlive([System.IO.FileInfo]$LockFile) {
    if ($null -eq $LockFile) { return $false }
    $raw = ""
    try {
        $fs = New-Object System.IO.FileStream($LockFile.FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
        try {
            $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8, $true)
            try { $raw = $sr.ReadToEnd().Trim() } finally { $sr.Dispose() }
        } finally { $fs.Dispose() }
    } catch { $raw = "" }
    $pidVal = 0
    if ([int]::TryParse($raw, [ref]$pidVal) -and $pidVal -gt 0) {
        $pInfo = Get-AgyAccountProcessInfo $pidVal
        if ($pInfo -and $pInfo.Alive -and ($pInfo.Name -in @('powershell', 'pwsh'))) {
            $same = $true
            if ($null -ne $pInfo.StartTimeUtc) {
                try { $same = ($pInfo.StartTimeUtc -le $LockFile.LastWriteTimeUtc.AddSeconds(5)) } catch { $same = $true }
            }
            if ($same) { return $true }
        }
    }
    return $false
}

function Get-AgyAccountModelConfigCached([string]$ConfigDir = "", $SharedState = $null) {
    if (-not (Get-Command Get-AgyModelConfig -ErrorAction SilentlyContinue)) { return $null }
    $resolvedDir = ([string]$ConfigDir).Trim()
    if (-not $resolvedDir -and (Get-Command Get-AgyModelsConfigDir -ErrorAction SilentlyContinue)) {
        try { $resolvedDir = ([string](Get-AgyModelsConfigDir)).Trim() } catch { $resolvedDir = "" }
    }
    $mainSig = "none"
    $localSig = "none"
    if ($resolvedDir) {
        try {
            $mainFi = New-Object System.IO.FileInfo((Join-Path $resolvedDir "models.json"))
            if ($mainFi.Exists) { $mainSig = "{0}:{1}" -f $mainFi.LastWriteTimeUtc.Ticks, $mainFi.Length }
        } catch {}
        try {
            $localFi = New-Object System.IO.FileInfo((Join-Path $resolvedDir "models.local.json"))
            if ($localFi.Exists) { $localSig = "{0}:{1}" -f $localFi.LastWriteTimeUtc.Ticks, $localFi.Length }
        } catch {}
    }
    $cacheKey = "{0}|{1}|{2}" -f $resolvedDir.ToLowerInvariant(), $mainSig, $localSig
    $hit = Get-AgyAccountCacheValue -SharedState $SharedState -SubKey "ModelConfigCache" -ScriptCache $script:AgyAccountModelConfigCache -Key $cacheKey -MaxEntries 32
    if ($hit.Hit) { return $hit.Value }

    $cfg = $null
    try { $cfg = Get-AgyModelConfig $ConfigDir } catch { return $null }
    Set-AgyAccountCacheValue -SharedState $SharedState -SubKey "ModelConfigCache" -ScriptCache $script:AgyAccountModelConfigCache -Key $cacheKey -Value $cfg -NowUtc ([datetime]::UtcNow) -MaxEntries 32
    return $cfg
}

function Get-AgyAccountClaudeCliAvailableCached([datetime]$NowUtc = [datetime]::MinValue, $SharedState = $null) {
    $cmd = Get-Command Find-ClaudeCliExecutable -ErrorAction SilentlyContinue
    if ($null -eq $cmd) { return $false }
    $fnSb = $cmd.ScriptBlock
    $now = if ($NowUtc -eq [datetime]::MinValue) { [datetime]::UtcNow } else { $NowUtc.ToUniversalTime() }
    $cacheKey = "{0}|{1}" -f ([string]$env:SAMJIL_DISABLE_CLAUDE_CLI), ([string]$env:PATH)
    $hit = Get-AgyAccountCacheValue -SharedState $SharedState -SubKey "ClaudeCliCache" -ScriptCache $script:AgyAccountClaudeCliCache -Key $cacheKey -NowUtc $now -TtlSec $script:AgyAccountClaudeCliCacheTtlSec
    if ($hit.Hit -and ($hit.Value -is [System.Collections.IDictionary]) -and [object]::ReferenceEquals($hit.Value.ScriptBlock, $fnSb)) {
        return [bool]$hit.Value.Available
    }
    $avail = $false
    try { $avail = [bool](Find-ClaudeCliExecutable) } catch { $avail = $false }
    Set-AgyAccountCacheValue -SharedState $SharedState -SubKey "ClaudeCliCache" -ScriptCache $script:AgyAccountClaudeCliCache -Key $cacheKey -Value @{ Available = $avail; ScriptBlock = $fnSb } -NowUtc $now -MaxEntries 8
    return $avail
}

function Format-AgyAccountLockFilesSig([System.IO.FileInfo[]]$Files, [string]$FallbackPath) {
    if ($null -eq $Files -or $Files.Length -eq 0) {
        return ("{0}@none" -f $FallbackPath)
    }
    if ($Files.Length -eq 1) {
        return ("{0}@{1}" -f $Files[0].FullName, $Files[0].LastWriteTimeUtc.Ticks)
    }
    [System.Array]::Sort($Files, [System.Comparison[System.IO.FileInfo]]{
        param($a, $b)
        return [string]::CompareOrdinal($a.FullName, $b.FullName)
    })
    $parts = New-Object string[] $Files.Length
    for ($i = 0; $i -lt $Files.Length; $i++) {
        $parts[$i] = "{0}@{1}" -f $Files[$i].FullName, $Files[$i].LastWriteTimeUtc.Ticks
    }
    return ($parts -join ";")
}

function Test-AgyPrimaryWatcherOnline([string]$RuntimeDir, [datetime]$NowUtc = [datetime]::MinValue, $SharedState = $null) {
    if ([string]::IsNullOrWhiteSpace($RuntimeDir) -or -not [System.IO.Directory]::Exists($RuntimeDir)) { return $false }
    $now = if ($NowUtc -eq [datetime]::MinValue) { [datetime]::UtcNow } else { $NowUtc.ToUniversalTime() }
    [System.IO.FileInfo[]]$lockFiles = @()
    try {
        $dirInfo = New-Object System.IO.DirectoryInfo($RuntimeDir)
        $lockFiles = $dirInfo.GetFiles("watcher_*.lock")
    } catch {
        $lockFiles = @()
    }
    $lockSig = Format-AgyAccountLockFilesSig $lockFiles $RuntimeDir
    $cacheKey = "primary|{0}" -f $lockSig
    $hit = Get-AgyAccountCacheValue -SharedState $SharedState -SubKey "OnlineCache" -ScriptCache $script:AgyAccountOnlineCache -Key $cacheKey -NowUtc $now -TtlSec $script:AgyAccountOnlineCacheTtlSec
    if ($hit.Hit) { return [bool]$hit.Value }

    $online = $false
    foreach ($lf in $lockFiles) {
        if (Test-AgyAccountLockFileAlive $lf) {
            $online = $true
            break
        }
    }
    Set-AgyAccountCacheValue -SharedState $SharedState -SubKey "OnlineCache" -ScriptCache $script:AgyAccountOnlineCache -Key $cacheKey -Value $online -NowUtc $now
    return $online
}

function Test-AgySubSlotOnline([hashtable]$Layout, [datetime]$NowUtc = [datetime]::MinValue, $SharedState = $null) {
    if ($null -eq $Layout) { return $false }
    $now = if ($NowUtc -eq [datetime]::MinValue) { [datetime]::UtcNow } else { $NowUtc.ToUniversalTime() }
    $slotId = ([string]$Layout["SlotId"]).Trim()
    if (-not $slotId) { $slotId = ([string]$Layout["SlotRoot"]).Trim() }

    [System.IO.FileInfo[]]$lockCands = @()
    $lockFile = [string]$Layout["LockFile"]
    $statusDir = [string]$Layout["StatusDir"]
    try {
        if ($lockFile -and [System.IO.File]::Exists($lockFile)) {
            $lockCands = @((New-Object System.IO.FileInfo($lockFile)))
        } elseif ($statusDir -and [System.IO.Directory]::Exists($statusDir)) {
            $sdi = New-Object System.IO.DirectoryInfo($statusDir)
            $lockCands = $sdi.GetFiles("sub-lock_*.pid")
        }
    } catch {
        $lockCands = @()
    }

    $fallbackPath = if ($lockFile) { $lockFile } elseif ($statusDir) { $statusDir } else { $slotId }
    $lockSig = Format-AgyAccountLockFilesSig $lockCands $fallbackPath
    $cacheKey = "{0}|{1}" -f $slotId, $lockSig
    $hit = Get-AgyAccountCacheValue -SharedState $SharedState -SubKey "OnlineCache" -ScriptCache $script:AgyAccountOnlineCache -Key $cacheKey -NowUtc $now -TtlSec $script:AgyAccountOnlineCacheTtlSec
    if ($hit.Hit) { return [bool]$hit.Value }

    $online = $false
    if (Get-Command Get-AgySubSlotHeartbeatUtc -ErrorAction SilentlyContinue) {
        $hbUtc = $null
        try { $hbUtc = Get-AgySubSlotHeartbeatUtc $Layout } catch { $hbUtc = $null }
        if ($null -ne $hbUtc) {
            $age = ($now - $hbUtc.ToUniversalTime()).TotalSeconds
            if ($age -lt 90) { $online = $true }
        }
    }
    if (-not $online) {
        foreach ($lf in $lockCands) {
            if (Test-AgyAccountLockFileAlive $lf) {
                $online = $true
                break
            }
        }
    }
    Set-AgyAccountCacheValue -SharedState $SharedState -SubKey "OnlineCache" -ScriptCache $script:AgyAccountOnlineCache -Key $cacheKey -Value $online -NowUtc $now
    return $online
}

function ConvertTo-AgyQuotaWindow {
    param(
        $UsedPct = $null,
        [string]$ResetIso = "",
        [datetime]$NowUtc = [datetime]::MinValue,
        [switch]$IdleWhenMissing
    )

    $now = if ($NowUtc -eq [datetime]::MinValue) { [datetime]::UtcNow } else { $NowUtc.ToUniversalTime() }
    $hasUsed = $false
    $uRaw = 0.0
    if ($null -ne $UsedPct -and -not ($UsedPct -is [string] -and [string]::IsNullOrWhiteSpace($UsedPct))) {
        if ($UsedPct -is [double] -or $UsedPct -is [int] -or $UsedPct -is [long] -or $UsedPct -is [decimal] -or $UsedPct -is [float]) {
            $uRaw = [double]$UsedPct
            $hasUsed = $true
        } else {
            $parsedD = 0.0
            if ([double]::TryParse(([string]$UsedPct).Trim(), [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$parsedD)) {
                $uRaw = $parsedD
                $hasUsed = $true
            }
        }
        if ($hasUsed -and ([double]::IsNaN($uRaw) -or [double]::IsInfinity($uRaw))) {
            $hasUsed = $false
        }
    }

    $resetTrim = if ($null -ne $ResetIso) { ([string]$ResetIso).Trim() } else { "" }
    $resetUtc = ConvertTo-AgyAccountUtc $resetTrim

    if ($null -ne $resetUtc) {
        if ($resetUtc -le $now) {
            return [ordered]@{
                available     = $true
                remaining_pct = 100.0
                used_pct      = 0.0
                reset_at      = $resetTrim
                reset_in_sec  = 0
                reset_passed  = $true
                idle_window   = $false
            }
        }
        if ($hasUsed) {
            $u = [Math]::Round([Math]::Max(0.0, [Math]::Min(100.0, $uRaw)), 2)
            $rem = [Math]::Round(100.0 - $u, 2)
            $inSec = [int][Math]::Max(0, [Math]::Round(($resetUtc - $now).TotalSeconds))
            return [ordered]@{
                available     = $true
                remaining_pct = $rem
                used_pct      = $u
                reset_at      = $resetTrim
                reset_in_sec  = $inSec
                reset_passed  = $false
                idle_window   = $false
            }
        }
    }

    if ($hasUsed) {
        $u = [Math]::Round([Math]::Max(0.0, [Math]::Min(100.0, $uRaw)), 2)
        $rem = [Math]::Round(100.0 - $u, 2)
        return [ordered]@{
            available     = $true
            remaining_pct = $rem
            used_pct      = $u
            reset_at      = ""
            reset_in_sec  = $null
            reset_passed  = $false
            idle_window   = $false
        }
    }

    if ($IdleWhenMissing) {
        return [ordered]@{
            available     = $true
            remaining_pct = 100.0
            used_pct      = 0.0
            reset_at      = ""
            reset_in_sec  = $null
            reset_passed  = $false
            idle_window   = $true
        }
    }

    return [ordered]@{
        available     = $false
        remaining_pct = $null
        used_pct      = $null
        reset_at      = ""
        reset_in_sec  = $null
        reset_passed  = $false
        idle_window   = $false
    }
}

function Get-AgyAccountQuotasSnapshot {
    param(
        [string]$RuntimeDir,
        [string]$DbPath = "",
        [string]$ConfigDir = "",
        [datetime]$NowUtc = [datetime]::MinValue,
        $SharedState = $null
    )

    $now = if ($NowUtc -eq [datetime]::MinValue) { [datetime]::UtcNow } else { $NowUtc.ToUniversalTime() }
    $accounts = New-Object System.Collections.ArrayList

    $priRefreshProc = $null
    $priRefreshAt = $null
    $claudeRefreshProc = $null
    $claudeRefreshAt = $null
    $lastManualAt = $null
    if ($SharedState -is [System.Collections.IDictionary]) {
        $hasSync = ($null -ne $SharedState.SyncRoot)
        if ($hasSync) { [System.Threading.Monitor]::Enter($SharedState.SyncRoot) }
        try {
            if ($SharedState.Contains("PrimaryRefreshProc")) { $priRefreshProc = $SharedState["PrimaryRefreshProc"] }
            if ($SharedState.Contains("PrimaryRefreshAt")) { $priRefreshAt = $SharedState["PrimaryRefreshAt"] }
            if ($SharedState.Contains("ClaudeRefreshProc")) { $claudeRefreshProc = $SharedState["ClaudeRefreshProc"] }
            if ($SharedState.Contains("ClaudeRefreshAt")) { $claudeRefreshAt = $SharedState["ClaudeRefreshAt"] }
            if ($SharedState.Contains("LastManualRefreshAt")) { $lastManualAt = $SharedState["LastManualRefreshAt"] }
        } finally {
            if ($hasSync) { [System.Threading.Monitor]::Exit($SharedState.SyncRoot) }
        }
    }

    # 1. Claude (claude-limits.json: used_pct -> remaining_pct = 100 - used_pct)
    $claudePath = if ($RuntimeDir) { Join-Path $RuntimeDir "claude-limits.json" } else { "" }
    $claudeObj = Read-AgyAccountQuotaJson $claudePath
    $hasClaudeFile = ($null -ne $claudeObj)
    $claudeMeasured = if ($hasClaudeFile) { [string](Get-AgyAccountProp $claudeObj "checked_at" "") } else { "" }
    $claudeMeasuredUtc = ConvertTo-AgyAccountUtc $claudeMeasured
    $c5Obj = if ($hasClaudeFile) { Get-AgyAccountProp $claudeObj "five_hour" $null } else { $null }
    $c7Obj = if ($hasClaudeFile) { Get-AgyAccountProp $claudeObj "seven_day" $null } else { $null }
    $c5Used = if ($null -ne $c5Obj) { Get-AgyAccountProp $c5Obj "used_pct" $null } else { $null }
    $c5Reset = if ($null -ne $c5Obj) { [string](Get-AgyAccountProp $c5Obj "resets_at" "") } else { "" }
    $c7Used = if ($null -ne $c7Obj) { Get-AgyAccountProp $c7Obj "used_pct" $null } else { $null }
    $c7Reset = if ($null -ne $c7Obj) { [string](Get-AgyAccountProp $c7Obj "resets_at" "") } else { "" }

    $claudeFive = ConvertTo-AgyQuotaWindow -UsedPct $c5Used -ResetIso $c5Reset -NowUtc $now -IdleWhenMissing:$hasClaudeFile
    $claudeWeek = ConvertTo-AgyQuotaWindow -UsedPct $c7Used -ResetIso $c7Reset -NowUtc $now
    $claudeCliAvailable = Get-AgyAccountClaudeCliAvailableCached -NowUtc $now -SharedState $SharedState
    $claudeCliUnsupported = $false
    if (Get-Command Test-ClaudeCliUsageUnsupported -ErrorAction SilentlyContinue) {
        try { $claudeCliUnsupported = [bool](Test-ClaudeCliUsageUnsupported $RuntimeDir $now) } catch { $claudeCliUnsupported = $false }
    }
    $claudeCliUsable = $claudeCliAvailable -and -not $claudeCliUnsupported
    $claudeProcAlive = $false
    if ($null -ne $claudeRefreshProc) {
        try { $claudeProcAlive = (-not $claudeRefreshProc.HasExited) } catch { $claudeProcAlive = $false }
    }
    $claudeRefreshing = $claudeProcAlive
    if (-not $claudeRefreshing -and $claudeRefreshAt -is [datetime]) {
        $cLaunchUtc = $claudeRefreshAt.ToUniversalTime()
        $cSinceLaunch = ($now - $cLaunchUtc).TotalSeconds
        if ($cSinceLaunch -ge 0 -and $cSinceLaunch -lt 45 -and ($null -eq $claudeMeasuredUtc -or $claudeMeasuredUtc -lt $cLaunchUtc)) {
            $claudeRefreshing = $true
        }
    }
    $claudeRawSource = if ($hasClaudeFile) { ([string](Get-AgyAccountProp $claudeObj "source" "")).Trim() } else { "" }
    $claudeSource = if ($claudeRawSource -ieq "claude-cli") {
        "cli"
    } elseif ($claudeRawSource -ieq "desktop-tool") {
        "desktop"
    } else {
        ""
    }
    $claudeNote = if ($claudeSource -eq "cli") {
        "Claude CLI 에서 조회"
    } elseif ($claudeSource -eq "desktop") {
        "Claude Desktop 에서 기록"
    } elseif ($claudeCliUsable) {
        "Claude CLI /usage 실시간 조회"
    } elseif ($claudeCliUnsupported) {
        "Claude 세션 실행 시 자동 기록 (CLI /usage 미지원)"
    } else {
        "Claude Code 실행 시 자동 기록"
    }
    [void]$accounts.Add([ordered]@{
        id                       = "claude"
        short_label              = "C"
        label                    = "Claude"
        sub_label                = ""
        provider                 = "claude"
        source                   = $claudeSource
        status                   = $(if ($hasClaudeFile -or $claudeCliAvailable) { "online" } else { "empty" })
        refreshable              = [bool]$claudeCliUsable
        refreshing               = [bool]$claudeRefreshing
        note                     = $claudeNote
        measured_at              = $claudeMeasured
        five_hour                = $claudeFive
        weekly                   = $claudeWeek
        bottleneck_remaining_pct = (Get-AgyQuotaBottleneck $claudeFive $claudeWeek)
    })

    # 2. Primary (agy-quota.json: pct is REMAINING % -> used_pct = 100 - pct)
    $priStatus = if (Test-AgyPrimaryWatcherOnline -RuntimeDir $RuntimeDir -NowUtc $now -SharedState $SharedState) { "online" } else { "idle" }
    $priPath = if ($RuntimeDir) { Join-Path $RuntimeDir "agy-quota.json" } else { "" }
    $priObj = Read-AgyAccountQuotaJson $priPath
    $priMeasured = if ($null -ne $priObj) { [string](Get-AgyAccountProp $priObj "checked_at" "") } else { "" }
    $priMeasuredUtc = ConvertTo-AgyAccountUtc $priMeasured

    $p5Obj = if ($null -ne $priObj) { Get-AgyAccountProp $priObj "gemini_5h" $null } else { $null }
    $pwObj = if ($null -ne $priObj) { Get-AgyAccountProp $priObj "gemini_weekly" $null } else { $null }
    $p5Pct = if ($null -ne $p5Obj) { Get-AgyAccountProp $p5Obj "pct" $null } else { $null }
    $p5Used = if ($null -ne $p5Pct) { 100.0 - [double]$p5Pct } else { $null }
    $p5Reset = if ($null -ne $p5Obj) { [string](Get-AgyAccountProp $p5Obj "reset" "") } else { "" }
    $pwPct = if ($null -ne $pwObj) { Get-AgyAccountProp $pwObj "pct" $null } else { $null }
    $pwUsed = if ($null -ne $pwPct) { 100.0 - [double]$pwPct } else { $null }
    $pwReset = if ($null -ne $pwObj) { [string](Get-AgyAccountProp $pwObj "reset" "") } else { "" }

    $priFive = ConvertTo-AgyQuotaWindow -UsedPct $p5Used -ResetIso $p5Reset -NowUtc $now
    $priWeek = ConvertTo-AgyQuotaWindow -UsedPct $pwUsed -ResetIso $pwReset -NowUtc $now

    $priProcAlive = $false
    if ($null -ne $priRefreshProc) {
        try { $priProcAlive = (-not $priRefreshProc.HasExited) } catch { $priProcAlive = $false }
    }
    $priRefreshing = $priProcAlive
    if (-not $priRefreshing -and $priRefreshAt -is [datetime]) {
        $launchUtc = $priRefreshAt.ToUniversalTime()
        $sinceLaunch = ($now - $launchUtc).TotalSeconds
        if ($sinceLaunch -ge 0 -and $sinceLaunch -lt 45 -and ($null -eq $priMeasuredUtc -or $priMeasuredUtc -lt $launchUtc)) {
            $priRefreshing = $true
        }
    }

    [void]$accounts.Add([ordered]@{
        id                       = "primary"
        short_label              = "A"
        label                    = "Agy"
        sub_label                = ""
        provider                 = "agy"
        status                   = $priStatus
        refreshable              = $true
        refreshing               = [bool]$priRefreshing
        note                     = ""
        measured_at              = $priMeasured
        five_hour                = $priFive
        weekly                   = $priWeek
        bottleneck_remaining_pct = (Get-AgyQuotaBottleneck $priFive $priWeek)
    })

    # 3. Sub-account slots (sub-quota.json / sub_quota DB: five_used, week_used are USED %)
    $cfg = Get-AgyAccountModelConfigCached -ConfigDir $ConfigDir -SharedState $SharedState
    if ($cfg -and $cfg.SubAccounts -and [bool](Get-AgyAccountProp $cfg.SubAccounts "Enabled" $false)) {
        $subCfg = $cfg.SubAccounts
        $bridgeRoot = Get-AgySubBridgeRoot $subCfg
        $dbSubQuotas = $null
        $dbSubLoaded = $false

        foreach ($slot in @(Get-AgyAccountProp $subCfg "Slots" @())) {
            $sid = ([string](Get-AgyAccountProp $slot "Id" "")).Trim()
            if (-not $sid) { continue }
            $lay = Get-AgySubSlotLayout $bridgeRoot $sid

            $shortLbl = if ($sid -match '^sub(\d+)$') { "A$($Matches[1])" } else { $sid }
            $dispLbl = if ($sid -match '^sub(\d+)$') { "Agy Sub$($Matches[1])" } else { ([string](Get-AgyAccountProp $slot "Label" $sid)).Trim() }
            if (-not $dispLbl) { $dispLbl = $sid }

            $sq = Read-AgyAccountQuotaJson $lay.QuotaFile
            $sStObj = Read-AgyAccountQuotaJson $lay.StateFile
            $isAuthReq = ($null -ne $sq -and [bool](Get-AgyAccountProp $sq "auth_required" $false)) -or ($null -ne $sStObj -and [bool](Get-AgyAccountProp $sStObj "auth_required" $false))

            $sStatus = "offline"
            if ($isAuthReq) {
                $sStatus = "logged_out"
            } elseif ((Get-Command Test-AgySubSlotBlocked -ErrorAction SilentlyContinue) -and (Test-AgySubSlotBlocked $lay $now)) {
                $sStatus = "cooldown"
            } elseif (Test-AgySubSlotOnline -Layout $lay -NowUtc $now -SharedState $SharedState) {
                $sStatus = "online"
            } elseif ((Get-Command Test-AgySubSlotIdleStopped -ErrorAction SilentlyContinue) -and (Test-AgySubSlotIdleStopped $lay $now)) {
                $sStatus = "standby"
            }

            if ($null -eq $sq -and -not $dbSubLoaded) {
                $dbSubLoaded = $true
                if ($DbPath -and (Test-Path -LiteralPath $DbPath -PathType Leaf) -and (Get-Command Get-LatestSubQuotas -ErrorAction SilentlyContinue)) {
                    try { $dbSubQuotas = Get-LatestSubQuotas $DbPath } catch { $dbSubQuotas = $null }
                }
            }
            if ($null -eq $sq -and $null -ne $dbSubQuotas -and $dbSubQuotas.ContainsKey($sid)) {
                $sq = $dbSubQuotas.Item($sid)
            }

            $sMeasured = if ($null -ne $sq) { [string](Get-AgyAccountProp $sq "measured_at" "") } else { "" }
            $sMeasuredUtc = ConvertTo-AgyAccountUtc $sMeasured
            $sFiveUsed = if ($null -ne $sq) { Get-AgyAccountProp $sq "five_used" $null } else { $null }
            $sFiveReset = if ($null -ne $sq) { [string](Get-AgyAccountProp $sq "five_reset" "") } else { "" }
            $sWeekUsed = if ($null -ne $sq) { Get-AgyAccountProp $sq "week_used" $null } else { $null }
            $sWeekReset = if ($null -ne $sq) { [string](Get-AgyAccountProp $sq "week_reset" "") } else { "" }

            $sFive = ConvertTo-AgyQuotaWindow -UsedPct $sFiveUsed -ResetIso $sFiveReset -NowUtc $now
            $sWeek = ConvertTo-AgyQuotaWindow -UsedPct $sWeekUsed -ResetIso $sWeekReset -NowUtc $now

            $sRefreshing = $false
            $qSigPath = [string]$lay["QuotaRefreshSignal"]
            if ($qSigPath -and [System.IO.File]::Exists($qSigPath)) {
                try {
                    $sigUtc = [System.IO.File]::GetLastWriteTimeUtc($qSigPath)
                    $sigAge = ($now - $sigUtc).TotalSeconds
                    if ($sigAge -lt 45 -and ($null -eq $sMeasuredUtc -or $sigUtc -gt $sMeasuredUtc)) {
                        $sRefreshing = $true
                    }
                } catch {}
            }

            [void]$accounts.Add([ordered]@{
                id                       = $sid
                short_label              = $shortLbl
                label                    = $dispLbl
                sub_label                = ""
                provider                 = "agy-sub"
                status                   = $sStatus
                refreshable              = $true
                refreshing               = [bool]$sRefreshing
                note                     = ""
                measured_at              = $sMeasured
                five_hour                = $sFive
                weekly                   = $sWeek
                bottleneck_remaining_pct = (Get-AgyQuotaBottleneck $sFive $sWeek)
            })
        }
    }

    $anyRefreshing = $false
    foreach ($acc in $accounts) {
        if ([bool](Get-AgyAccountProp $acc "refreshing" $false)) {
            $anyRefreshing = $true
            break
        }
    }

    $remCooldownSec = 0
    if ($lastManualAt -is [datetime]) {
        $elapsed = ($now - $lastManualAt.ToUniversalTime()).TotalSeconds
        if ($elapsed -ge 0 -and $elapsed -lt 15) {
            $remCooldownSec = [int][Math]::Ceiling(15.0 - $elapsed)
        }
    }

    return [ordered]@{
        generated_at = $now.ToString("yyyy-MM-ddTHH:mm:ssZ")
        refreshing   = $anyRefreshing
        cooldown_sec = $remCooldownSec
        accounts     = [object[]]@($accounts.ToArray())
    }
}

function Test-AgySubSlotHasFreshRefreshSignal([hashtable]$Layout, $MeasuredUtc = $null) {
    if ($null -eq $Layout) { return $false }
    $sigPath = [string]$Layout["RefreshSignal"]
    if ([string]::IsNullOrWhiteSpace($sigPath) -or -not [System.IO.File]::Exists($sigPath)) { return $false }
    try {
        $sigUtc = [System.IO.File]::GetLastWriteTimeUtc($sigPath)
    } catch {
        return $false
    }
    $sStObj = Read-AgyAccountQuotaJson ([string]$Layout["StateFile"])
    $updUtc = if ($null -ne $sStObj) { ConvertTo-AgyAccountUtc ([string](Get-AgyAccountProp $sStObj "updated_at" "")) } else { $null }
    $measUtc = if ($MeasuredUtc -is [datetime]) { $MeasuredUtc.ToUniversalTime() } else { $null }
    if ($null -eq $updUtc -and $null -eq $measUtc) { return $true }
    return (($null -ne $updUtc -and $sigUtc -ge $updUtc) -or ($null -ne $measUtc -and $sigUtc -ge $measUtc))
}

# 계정 한도 비동기 재조회를 요청한다.
# -Force: 수동 갱신(15초 쓰로틀, 전체 대상). -Force 없음: 자동 갱신(600초 쓰로틀, 누락/노후(900초)/리셋 시각 도과 대상만 실행).
# SAMJIL_DISABLE_QUOTA_REFRESH=1 이면 외부 claude/agy(powershell.exe) 프로세스 기동을 건너뛰되 -Force 신호 파일(quota-refresh.signal)은 기록한다(SAMJIL_DISABLE_QUOTA_SIGNALS=1 이면 신호 기록도 생략).
function Request-AgyAccountQuotasRefresh {
    param(
        [string]$RuntimeDir,
        [string]$ConfigDir = "",
        $SharedState = $null,
        [switch]$Force,
        [datetime]$NowUtc = [datetime]::MinValue,
        [scriptblock]$PrimaryLauncher = $null,
        [scriptblock]$ClaudeLauncher = $null
    )

    $now = if ($NowUtc -eq [datetime]::MinValue) { [datetime]::UtcNow } else { $NowUtc.ToUniversalTime() }
    $hasSync = ($SharedState -is [System.Collections.IDictionary] -and $null -ne $SharedState.SyncRoot)

    if ($SharedState -is [System.Collections.IDictionary]) {
        if ($hasSync) { [System.Threading.Monitor]::Enter($SharedState.SyncRoot) }
        try {
            if ($Force) {
                $lastManual = if ($SharedState.Contains("LastManualRefreshAt")) { $SharedState["LastManualRefreshAt"] } else { $null }
                if ($lastManual -is [datetime]) {
                    $elapsed = ($now - $lastManual.ToUniversalTime()).TotalSeconds
                    if ($elapsed -ge 0 -and $elapsed -lt 15) {
                        return @{ triggered = $false; reason = 'throttled'; cooldown_sec = [int][Math]::Ceiling(15.0 - $elapsed) }
                    }
                }
            } else {
                $lastAuto = if ($SharedState.Contains("LastAutoRefreshAt")) { $SharedState["LastAutoRefreshAt"] } else { $null }
                if ($lastAuto -is [datetime]) {
                    $elapsed = ($now - $lastAuto.ToUniversalTime()).TotalSeconds
                    if ($elapsed -ge 0 -and $elapsed -lt 300) {
                        return @{ triggered = $false; reason = 'throttled'; cooldown_sec = 0 }
                    }
                }
            }
        } finally {
            if ($hasSync) { [System.Threading.Monitor]::Exit($SharedState.SyncRoot) }
        }
    }

    $refreshClaude = [bool]$Force
    $refreshPrimary = [bool]$Force
    $staleSubIds = @{}
    if (-not $Force) {
        $snap = Get-AgyAccountQuotasSnapshot -RuntimeDir $RuntimeDir -ConfigDir $ConfigDir -NowUtc $now -SharedState $SharedState
        $subBridgeRoot = $null
        foreach ($acc in @($snap.accounts)) {
            $aid = [string](Get-AgyAccountProp $acc "id" "")
            $prov = [string](Get-AgyAccountProp $acc "provider" "")
            $st = [string](Get-AgyAccountProp $acc "status" "")
            $isRef = [bool](Get-AgyAccountProp $acc "refreshable" $false)
            if ($aid -eq "claude" -and -not $isRef) { continue }
            if ($prov -eq "agy-sub" -and $st -notin @("online", "standby", "logged_out")) { continue }

            $f5 = Get-AgyAccountProp $acc "five_hour" $null
            $fw = Get-AgyAccountProp $acc "weekly" $null
            $maxAge = 300
            $mUtc = ConvertTo-AgyAccountUtc ([string](Get-AgyAccountProp $acc "measured_at" ""))
            $isStale = $false
            if ($prov -eq "agy-sub" -and $st -eq "logged_out") {
                if ($null -eq $subBridgeRoot) {
                    $cfgAuto = Get-AgyAccountModelConfigCached -ConfigDir $ConfigDir -SharedState $SharedState
                    if ($cfgAuto -and $cfgAuto.SubAccounts -and [bool](Get-AgyAccountProp $cfgAuto.SubAccounts "Enabled" $false)) {
                        $subBridgeRoot = Get-AgySubBridgeRoot $cfgAuto.SubAccounts
                    } else {
                        $subBridgeRoot = ""
                    }
                }
                if ($subBridgeRoot) {
                    $layAuto = Get-AgySubSlotLayout $subBridgeRoot $aid
                    $isStale = Test-AgySubSlotHasFreshRefreshSignal $layAuto $mUtc
                }
            } else {
                $isStale = ($null -eq $f5 -or $null -eq $fw -or -not [bool]$f5.available -or -not [bool]$fw.available -or [bool]$f5.reset_passed -or [bool]$fw.reset_passed -or $null -eq $mUtc -or ($now - $mUtc).TotalSeconds -gt $maxAge)
            }
            if ($isStale) {
                if ($aid -eq "claude") { $refreshClaude = $true }
                elseif ($aid -eq "primary") { $refreshPrimary = $true }
                elseif ($prov -eq "agy-sub") { $staleSubIds[$aid] = $true }
            }
        }
        if (-not $refreshClaude -and -not $refreshPrimary -and $staleSubIds.Count -eq 0) {
            return @{ triggered = $false; reason = 'fresh'; cooldown_sec = 0 }
        }
    }

    if ($SharedState -is [System.Collections.IDictionary]) {
        if ($hasSync) { [System.Threading.Monitor]::Enter($SharedState.SyncRoot) }
        try {
            if ($Force) {
                $SharedState["LastManualRefreshAt"] = $now
            } else {
                $SharedState["LastAutoRefreshAt"] = $now
            }
        } finally {
            if ($hasSync) { [System.Threading.Monitor]::Exit($SharedState.SyncRoot) }
        }
    }

    $disableSubproc = ($env:SAMJIL_DISABLE_QUOTA_REFRESH -eq '1')
    $disableSignals = ($env:SAMJIL_DISABLE_QUOTA_SIGNALS -eq '1')
    $workerPath = Join-Path $script:AgyAccountQuotasSubDir "agy-task-worker.ps1"
    if ($RuntimeDir -and -not (Test-Path -LiteralPath $workerPath -PathType Leaf)) {
        $workerPath = Join-Path $RuntimeDir "..\scripts\sub\agy-task-worker.ps1"
    }

    # Claude CLI 비동기 재조회
    $claudeCliAvailable = Get-AgyAccountClaudeCliAvailableCached -NowUtc $now -SharedState $SharedState
    $claudeCliUnsupported = $false
    if (Get-Command Test-ClaudeCliUsageUnsupported -ErrorAction SilentlyContinue) {
        try { $claudeCliUnsupported = [bool](Test-ClaudeCliUsageUnsupported $RuntimeDir $now) } catch { $claudeCliUnsupported = $false }
    }
    $claudeCliUsable = $claudeCliAvailable -and -not $claudeCliUnsupported
    if ($refreshClaude -and -not $claudeCliUnsupported -and ($null -ne $ClaudeLauncher -or ($claudeCliUsable -and -not $disableSubproc))) {
        $launchedClaude = $null
        if ($null -ne $ClaudeLauncher) {
            try { $launchedClaude = & $ClaudeLauncher $RuntimeDir $now } catch { $launchedClaude = $null }
        } elseif ($RuntimeDir -and (Test-Path -LiteralPath $workerPath -PathType Leaf)) {
            try {
                $cCachePath = Join-Path $RuntimeDir "claude-limits.json"
                $cArgs = @(
                    "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $workerPath,
                    "-ClaudeQuotaCacheFile", $cCachePath
                )
                $psiC = New-Object System.Diagnostics.ProcessStartInfo
                $psiC.FileName = "powershell.exe"
                $psiC.Arguments = (@($cArgs | ForEach-Object { if ([string]$_ -match '[\s"]') { "`"$_`"" } else { [string]$_ } }) -join ' ')
                $psiC.UseShellExecute = $false
                $psiC.CreateNoWindow = $true
                $psiC.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden
                $launchedClaude = [System.Diagnostics.Process]::Start($psiC)
            } catch {
                $launchedClaude = $null
            }
        }
        if ($SharedState -is [System.Collections.IDictionary]) {
            if ($hasSync) { [System.Threading.Monitor]::Enter($SharedState.SyncRoot) }
            try {
                $SharedState["ClaudeRefreshProc"] = $launchedClaude
                $SharedState["ClaudeRefreshAt"] = $now
            } finally {
                if ($hasSync) { [System.Threading.Monitor]::Exit($SharedState.SyncRoot) }
            }
        }
    }

    # 주 계정 비동기 재조회
    if ($refreshPrimary) {
        $launchedProc = $null
        if ($null -ne $PrimaryLauncher) {
            try { $launchedProc = & $PrimaryLauncher $RuntimeDir $now } catch { $launchedProc = $null }
        } elseif (-not $disableSubproc -and $RuntimeDir -and (Test-Path -LiteralPath $workerPath -PathType Leaf)) {
            try {
                $cachePath = Join-Path $RuntimeDir "agy-quota.json"
                $pArgs = @(
                    "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $workerPath,
                    "-PrimaryQuotaCacheFile", $cachePath
                )
                $psi = New-Object System.Diagnostics.ProcessStartInfo
                $psi.FileName = "powershell.exe"
                $psi.Arguments = (@($pArgs | ForEach-Object { if ([string]$_ -match '[\s"]') { "`"$_`"" } else { [string]$_ } }) -join ' ')
                $psi.UseShellExecute = $false
                $psi.CreateNoWindow = $true
                $psi.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden
                $launchedProc = [System.Diagnostics.Process]::Start($psi)
            } catch {
                $launchedProc = $null
            }
        }

        if ($SharedState -is [System.Collections.IDictionary] -and ($null -ne $launchedProc -or $null -ne $PrimaryLauncher -or -not $disableSubproc)) {
            if ($hasSync) { [System.Threading.Monitor]::Enter($SharedState.SyncRoot) }
            try {
                $SharedState["PrimaryRefreshProc"] = $launchedProc
                $SharedState["PrimaryRefreshAt"] = $now
            } finally {
                if ($hasSync) { [System.Threading.Monitor]::Exit($SharedState.SyncRoot) }
            }
        }
    }

    # 부계정 슬롯 quota-refresh.signal 기록
    if (-not $disableSignals -and ($Force -or ($staleSubIds.Count -gt 0 -and -not $disableSubproc))) {
        $cfg = Get-AgyAccountModelConfigCached -ConfigDir $ConfigDir -SharedState $SharedState
        if ($cfg -and $cfg.SubAccounts -and [bool](Get-AgyAccountProp $cfg.SubAccounts "Enabled" $false)) {
            $bridgeRoot = Get-AgySubBridgeRoot $cfg.SubAccounts
            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            foreach ($slot in @(Get-AgyAccountProp $cfg.SubAccounts "Slots" @())) {
                $sid = ([string](Get-AgyAccountProp $slot "Id" "")).Trim()
                if (-not $sid) { continue }
                if (-not $Force -and -not $staleSubIds.ContainsKey($sid)) { continue }
                $lay = Get-AgySubSlotLayout $bridgeRoot $sid
                if (Test-Path -LiteralPath $lay.SlotRoot) {
                    try {
                        if (-not (Test-Path -LiteralPath $lay.StatusDir)) {
                            [void][System.IO.Directory]::CreateDirectory($lay.StatusDir)
                        }
                        [System.IO.File]::WriteAllText($lay.QuotaRefreshSignal, $now.ToString("o"), $utf8NoBom)
                    } catch {}
                }
            }
        }
    }

    return @{
        triggered    = $true
        reason       = $(if ($Force) { 'manual' } else { 'auto' })
        cooldown_sec = $(if ($Force) { 15 } else { 0 })
    }
}
