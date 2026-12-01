# agy-task-worker.ps1
# 워처(watch-agy.ps1)가 지시파일 하나를 처리하려고 따로 띄우는 "작업자" 프로세스의 진입점입니다.
#
# 하는 일은 watch-agy.ps1 을 -WorkerTask 모드로 부르는 것이 전부입니다. 굳이 이 껍데기를 두는 이유:
# start-agy.ps1 / ensure-agy-running.ps1 은 프로세스 명령줄에 "watch-agy.ps1" 이 있는지로 워처를 찾습니다.
# 작업자를 watch-agy.ps1 로 직접 띄우면 작업자가 워처로 오인되어(예: 재시작 때 종료되어) 작업이 사라질 수 있습니다.
# 이 껍데기로 띄우면 작업자의 명령줄에는 이 파일 이름만 나타납니다.
param(
    [string]$RepoRoot = "",
    [string]$RuntimeDir = "",
    [string]$WorkerTask = "",
    [switch]$SkipPermissions,
    [string]$SubSlot = "",
    [string]$SubBridgeDir = "",
    [string]$SubUsageTaskId = "",
    [string]$SubUsageQuotaFile = "",
    [string]$SubUsageSlotFile = "",
    [int]$SubUsageTimeoutSec = 40,
    [string]$PrimaryQuotaCacheFile = "",
    [string]$ClaudeQuotaCacheFile = ""
)

if (-not [string]::IsNullOrWhiteSpace($SubUsageTaskId)) {
    try {
        if (-not [string]::IsNullOrWhiteSpace($SubSlot)) { $env:AGY_SUB_SLOT = $SubSlot }
        $bridgeLib = Join-Path $PSScriptRoot "agy-sub-bridge.ps1"
        $quotaLib  = Join-Path $PSScriptRoot "agy-quota.ps1"
        if (Test-Path -LiteralPath $bridgeLib) { . $bridgeLib }
        if (Test-Path -LiteralPath $quotaLib) { . $quotaLib }
        if ((Get-Command Invoke-AgyUsageCommand -ErrorAction SilentlyContinue) -and (Get-Command ConvertFrom-AgyUsageText -ErrorAction SilentlyContinue)) {
            $targetSlotQuota = if (-not [string]::IsNullOrWhiteSpace($SubUsageSlotFile)) { $SubUsageSlotFile } else { $SubUsageQuotaFile }
            $slotStatusDir = if ($targetSlotQuota) { Split-Path $targetSlotQuota -Parent } else { "" }
            $stPath = if ($slotStatusDir) { Join-Path $slotStatusDir "sub-state.json" } else { "" }

            $updateSlotState = {
                param([bool]$AuthRequired, $Models = $null)
                if (-not $stPath) { return }
                $stHt = ConvertTo-BridgeHashtable (Read-BridgeJson $stPath)
                $stHt["slot_id"] = $SubSlot
                $stHt["auth_required"] = $AuthRequired
                if ($null -ne $Models) { $stHt["models"] = @($Models) }
                $stHt["updated_at"] = ([datetime]::UtcNow.ToString("o"))
                [void](Write-BridgeJsonAtomic $stPath $stHt)
            }
            $writeLoggedOutState = {
                $loQuota = [ordered]@{
                    task_id           = $SubUsageTaskId
                    slot_id           = $SubSlot
                    measured_at       = ([datetime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ"))
                    five_used         = $null
                    five_reset        = ""
                    week_used         = $null
                    week_reset        = ""
                    gemini_group_desc = ""
                    auth_required     = $true
                }
                if ($SubUsageQuotaFile) { [void](Write-BridgeJsonAtomic $SubUsageQuotaFile $loQuota) }
                if ($SubUsageSlotFile)  { [void](Write-BridgeJsonAtomic $SubUsageSlotFile $loQuota) }
                & $updateSlotState $true @()
            }

            # 1) 먼저 agy models 를 빠르게 확인(1~2초): 로그아웃 시 /usage 가 40초 타임아웃 걸리기 전에 즉시 감지한다.
            $agyCmdPre = Get-Command agy -ErrorAction SilentlyContinue
            $preCheckedOk = $false
            if ($null -ne $agyCmdPre -and $targetSlotQuota) {
                $preModelsList = @()
                try {
                    $mOutPre = (& $agyCmdPre.Source models 2>&1 | Out-String)
                    $mExit = $LASTEXITCODE
                    $mMatches = [regex]::Matches($mOutPre, '\b(?:gemini-[a-z0-9.-]+|claude-[a-z0-9.-]+)\b')
                    $preModelsList = @($mMatches | ForEach-Object { $_.Value.ToLowerInvariant() } | Select-Object -Unique)
                    $preCheckedOk = ($mExit -eq 0 -and $preModelsList.Count -gt 0)
                } catch { $preCheckedOk = $false }

                if (-not $preCheckedOk) {
                    & $writeLoggedOutState
                    exit 0
                }
                # 로그인 정상: 최신 모델 목록도 sub-state.json 에 바로 동기화
                & $updateSlotState $false $preModelsList
            }

            $rawUsage = Invoke-AgyUsageCommand "agy" $SubUsageTimeoutSec
            $gotQuota = $false
            if ($rawUsage) {
                $parsed = ConvertFrom-AgyUsageText ([string]$rawUsage)
                if ($parsed -and ($parsed.Contains('gemini_5h') -or $parsed.Contains('gemini_weekly'))) {
                    $gotQuota = $true
                    $fiveUsed = $null; $fiveReset = ""
                    $weekUsed = $null; $weekReset = ""
                    $groupDesc = ""
                    if ($parsed.Contains('gemini_5h')) {
                        $e5 = $parsed.Item('gemini_5h')
                        $fiveUsed = [Math]::Round([Math]::Max(0.0, [Math]::Min(100.0, 100.0 - [double]$e5.pct)), 2)
                        $fiveReset = [string]$e5.reset
                    }
                    if ($parsed.Contains('gemini_weekly')) {
                        $ew = $parsed.Item('gemini_weekly')
                        $weekUsed = [Math]::Round([Math]::Max(0.0, [Math]::Min(100.0, 100.0 - [double]$ew.pct)), 2)
                        $weekReset = [string]$ew.reset
                    }
                    if ($parsed.Contains('gemini_group_desc')) {
                        $groupDesc = [string]$parsed.Item('gemini_group_desc')
                    }
                    $prevQuota = if ($targetSlotQuota) { Read-BridgeJson $targetSlotQuota } else { $null }
                    $qObj = [ordered]@{
                        task_id           = $SubUsageTaskId
                        slot_id           = $SubSlot
                        measured_at       = ([datetime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ"))
                        five_used         = $fiveUsed
                        five_reset        = $fiveReset
                        week_used         = $weekUsed
                        week_reset        = $weekReset
                        gemini_group_desc = $groupDesc
                        auth_required     = $false
                    }
                    if ($SubUsageQuotaFile) { [void](Write-BridgeJsonAtomic $SubUsageQuotaFile $qObj) }
                    if ($SubUsageSlotFile)  { [void](Write-BridgeJsonAtomic $SubUsageSlotFile $qObj) }
                    $wasLoggedOut = $false
                    if ($stPath) {
                        $curSt = Read-BridgeJson $stPath
                        if ($null -ne $curSt -and [bool](Get-AgySubObjProp $curSt "auth_required" $false)) {
                            $wasLoggedOut = $true
                            & $updateSlotState $false $null
                        }
                    }
                    if ($slotStatusDir -and ($wasLoggedOut -or ((Get-Command Test-AgySubAccountChanged -ErrorAction SilentlyContinue) -and (Test-AgySubAccountChanged $prevQuota $groupDesc $weekReset)))) {
                        try {
                            $refSig = Join-Path $slotStatusDir "refresh.signal"
                            [System.IO.File]::WriteAllText($refSig, ([datetime]::UtcNow.ToString("o") + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
                        } catch {}
                    }
                }
            }
            if (-not $gotQuota -and $targetSlotQuota) {
                $authPattern = '(?i)(not\s+logged\s+in|please\s+log\s*in|sign\s*in|unauthenticated|authentication\s+required|unauthorized|no\s+active\s+account|login\s+required|run\s+.*login)'
                $rawTxt = if ($rawUsage) { [string]$rawUsage } else { "" }
                $isLoggedOut = ($rawTxt -match $authPattern)
                if (-not $isLoggedOut -and -not $preCheckedOk -and $null -ne $agyCmdPre) {
                    try {
                        $mOut = (& $agyCmdPre.Source models 2>&1 | Out-String)
                        if ($mOut -match $authPattern) { $isLoggedOut = $true }
                    } catch {}
                }
                if ($isLoggedOut) {
                    & $writeLoggedOutState
                }
            }
        }
    } catch {}
    exit 0
}

if (-not [string]::IsNullOrWhiteSpace($PrimaryQuotaCacheFile)) {
    try {
        $quotaLib = Join-Path $PSScriptRoot "agy-quota.ps1"
        if (Test-Path -LiteralPath $quotaLib) { . $quotaLib }
        if (Get-Command Get-AgyQuotaSnapshot -ErrorAction SilentlyContinue) {
            [void](Get-AgyQuotaSnapshot -CacheFile $PrimaryQuotaCacheFile -MaxAgeSec 0 -TimeoutSec $SubUsageTimeoutSec)
        }
    } catch {}
    exit 0
}

if (-not [string]::IsNullOrWhiteSpace($ClaudeQuotaCacheFile)) {
    try {
        $quotaLib = Join-Path $PSScriptRoot "agy-quota.ps1"
        if (Test-Path -LiteralPath $quotaLib) { . $quotaLib }
        if (Get-Command Update-ClaudeLimitsCache -ErrorAction SilentlyContinue) {
            [void](Update-ClaudeLimitsCache -CacheFile $ClaudeQuotaCacheFile -MaxAgeSec 0 -TimeoutSec $SubUsageTimeoutSec)
        }
    } catch {}
    exit 0
}

$env:AGY_DELEGATED = "1"
$watcher = Join-Path $PSScriptRoot "watch-agy.ps1"
$callArgs = @{
    RepoRoot   = $RepoRoot
    RuntimeDir = $RuntimeDir
    WorkerTask = $WorkerTask
}
if ($SkipPermissions.IsPresent) { $callArgs['SkipPermissions'] = $true }
if (-not [string]::IsNullOrWhiteSpace($SubSlot)) { $callArgs['SubSlot'] = $SubSlot }
if (-not [string]::IsNullOrWhiteSpace($SubBridgeDir)) { $callArgs['SubBridgeDir'] = $SubBridgeDir }
& $watcher @callArgs
exit $LASTEXITCODE
