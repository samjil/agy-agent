# limits-estimate.ps1
# Claude · agy 의 5시간 / 주간 한도 크기(토큰)를 추정합니다.
# 뷰어와 usage-stats.ps1 이 dot-source 해서 쓰고, 한 번 계산한 결과를 최대 60초까지 캐시합니다.
# 개인정보 보호: claude-window-cache.json 에는 파일 경로 해시 · 오프셋 · 메시지 ID · 시각(epoch) · 토큰 합만 저장하고 경로·이름·프롬프트는 쓰지 않습니다.

if (-not (Get-Command Get-SessionsRatio -ErrorAction SilentlyContinue)) {
    foreach ($uhCand in @(
        (Join-Path $PSScriptRoot "usage-history.ps1"),
        (Join-Path $env:USERPROFILE ".samjil\delegate-agy\scripts\sub\usage-history.ps1")
    )) {
        if ($uhCand -and (Test-Path -LiteralPath $uhCand -PathType Leaf)) {
            try { . $uhCand; break } catch {}
        }
    }
}

function Round-LimitEstimate([double]$Value, [int]$SigDigits = 3) {
    if ([double]::IsNaN($Value) -or [double]::IsInfinity($Value) -or $Value -le 0) { return 0L }
    $mag = [math]::Floor([math]::Log10($Value))
    $scale = [math]::Pow(10.0, $mag - ($SigDigits - 1))
    if ($scale -le 0) { return [long][math]::Round($Value) }
    return [long][math]::Round([math]::Round($Value / $scale, [System.MidpointRounding]::AwayFromZero) * $scale)
}

function Get-PathHashKey([string]$FullPath) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes(([string]$FullPath).ToLowerInvariant())
        $hex = [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace("-", "").ToLowerInvariant()
        return $hex.Substring(0, 16)
    } finally {
        $sha.Dispose()
    }
}

function Write-AtomicViewerJsonFile([string]$TargetPath, [string]$JsonContent) {
    if (-not $TargetPath) { return }
    $lockKey = [string]::Intern("samjil-viewer-file:" + $TargetPath.ToLowerInvariant())
    [System.Threading.Monitor]::Enter($lockKey)
    $tmp = "$TargetPath.$([Guid]::NewGuid().ToString('N')).tmp"
    try {
        $dir = Split-Path -Path $TargetPath -Parent
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        [System.IO.File]::WriteAllText($tmp, $JsonContent, (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $tmp -Destination $TargetPath -Force
    } catch {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    } finally {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        [System.Threading.Monitor]::Exit($lockKey)
    }
}

function Read-ClaudeLimitsFile([string]$LimitsFile) {
    if (-not $LimitsFile -or -not (Test-Path -LiteralPath $LimitsFile -PathType Leaf)) { return $null }
    try {
        $fs = [System.IO.File]::Open($LimitsFile, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
        $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
        try {
            $raw = $sr.ReadToEnd().TrimStart([char]0xFEFF)
        } finally {
            $sr.Dispose()
        }
        if (-not $raw.Trim()) { return $null }
        $obj = ConvertFrom-Json -InputObject $raw -ErrorAction Stop
        if ($null -eq $obj) { return $null }
        $out = [ordered]@{}
        if ($obj.PSObject.Properties["checked_at"] -and $obj.checked_at) {
            $out["checked_at"] = [string]$obj.checked_at
        }
        $hasAny = $false
        foreach ($k in @("five_hour", "seven_day")) {
            if ($obj.PSObject.Properties[$k] -and $null -ne $obj.$k) {
                $e = $obj.$k
                if ($null -ne $e.used_pct) {
                    $entry = [ordered]@{ used_pct = [double]$e.used_pct }
                    if ($e.PSObject.Properties["resets_at"] -and $e.resets_at) {
                        $entry["resets_at"] = [string]$e.resets_at
                    }
                    $out[$k] = $entry
                    $hasAny = $true
                }
            }
        }
        if (-not $hasAny) { return $null }
        return $out
    } catch {
        return $null
    }
}

$script:LimitsCacheSeq = 0L
$script:LimitsReadStats = @{
    HistoryIncremental = 0
    HistoryFull        = 0
    HistoryHit         = 0
    ClaudeIncremental  = 0
    ClaudeFull         = 0
    ClaudeSkipped      = 0
    AgyIncremental     = 0
    AgyFull            = 0
    AgySkipped         = 0
}
if ($null -eq $script:UsageHistoryIncrementalCache) { $script:UsageHistoryIncrementalCache = @{} }
if ($null -eq $script:SessionsRatioIncrementalCache) { $script:SessionsRatioIncrementalCache = @{} }
if ($null -eq $script:ClaudeWindowDiskCache) { $script:ClaudeWindowDiskCache = @{} }
if ($null -eq $script:AgyWindowDiskCache) { $script:AgyWindowDiskCache = @{} }

function Set-BoundedHashtableEntry($Map, [string]$Key, $Value, [int]$MaxEntries = 32) {
    if ($null -eq $Map -or -not $Key -or $MaxEntries -le 0) { return }
    $sync = $null
    try { $sync = $Map.SyncRoot } catch { $sync = $null }
    if ($null -ne $sync) { [System.Threading.Monitor]::Enter($sync) }
    try {
        $seq = [System.Threading.Interlocked]::Increment([ref]$script:LimitsCacheSeq)
        if ($Value -is [System.Collections.IDictionary]) {
            $Value['_TouchSeq'] = $seq
        }
        $Map[$Key] = $Value
        while ($Map.Count -gt $MaxEntries) {
            $oldestKey = $null
            $oldestSeq = [long]::MaxValue
            foreach ($k in $Map.Keys) {
                if ([string]$k -eq $Key) { continue }
                $v = $Map[$k]
                $vSeq = if (($v -is [System.Collections.IDictionary]) -and $v.Contains('_TouchSeq')) { [long]$v['_TouchSeq'] } else { 0L }
                if ($vSeq -lt $oldestSeq) {
                    $oldestSeq = $vSeq
                    $oldestKey = $k
                }
            }
            if ($null -eq $oldestKey) { break }
            $Map.Remove($oldestKey)
        }
    } finally {
        if ($null -ne $sync) { [System.Threading.Monitor]::Exit($sync) }
    }
}

function Get-FileHeadFingerprint([System.IO.FileStream]$Fs, [int]$MaxBytes = 4096) {
    $empty = [pscustomobject]@{ Hash = ""; Len = 0 }
    if ($null -eq $Fs -or $Fs.Length -le 0) { return $empty }
    $take = [int][Math]::Min([long]$MaxBytes, [long]$Fs.Length)
    $buf = New-Object byte[] $take
    $origPos = $Fs.Position
    try {
        [void]$Fs.Seek(0, [System.IO.SeekOrigin]::Begin)
        $readTotal = 0
        while ($readTotal -lt $take) {
            $r = $Fs.Read($buf, $readTotal, $take - $readTotal)
            if ($r -le 0) { break }
            $readTotal += $r
        }
        if ($readTotal -le 0) { return $empty }
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try {
            $hashBytes = $sha.ComputeHash($buf, 0, $readTotal)
            $hex = [BitConverter]::ToString($hashBytes).Replace("-", "").ToLowerInvariant()
            return [pscustomobject]@{ Hash = $hex; Len = $readTotal }
        } finally {
            $sha.Dispose()
        }
    } finally {
        try { [void]$Fs.Seek($origPos, [System.IO.SeekOrigin]::Begin) } catch {}
    }
}

function Filter-UsageHistoryCleanItems($CleanItems, [string]$Src = "", [datetime]$UntilUtc = [datetime]::MinValue) {
    $arr = @($CleanItems)
    if ($arr.Count -eq 0) { return @() }
    $hasUntil = ($UntilUtc -ne [datetime]::MinValue)
    $untilNorm = if ($hasUntil) { ConvertTo-UsageHistorySafeUtc $UntilUtc } else { [datetime]::MaxValue }
    if (-not $Src -and -not $hasUntil) { return $arr }
    $filtered = New-Object System.Collections.ArrayList
    foreach ($item in $arr) {
        if ($Src -and [string]$item.src -ne $Src) { continue }
        if ($hasUntil) {
            $dt = ConvertTo-UsageHistoryUtc ([string]$item.at)
            if ($null -eq $dt -or $dt -gt $untilNorm) { continue }
        }
        [void]$filtered.Add($item)
    }
    return @($filtered.ToArray())
}

# usage-history.jsonl 을 파일별 오프셋·길이·수정시각·앞부분 해시 기준으로 증분 읽기한다.
function Read-UsageHistoryIncremental([string]$RuntimeDir, [string]$Src = "", [datetime]$UntilUtc = [datetime]::MinValue) {
    if (-not $RuntimeDir) { return @() }
    $histPath = Join-Path $RuntimeDir "usage-history.jsonl"
    if (-not (Test-Path -LiteralPath $histPath -PathType Leaf)) { return @() }
    if (-not (Get-Command ConvertTo-UsageHistoryUtc -ErrorAction SilentlyContinue)) {
        if (Get-Command Read-UsageHistory -ErrorAction SilentlyContinue) {
            return @(Read-UsageHistory -RuntimeDir $RuntimeDir -Src $Src -UntilUtc $UntilUtc)
        }
        return @()
    }

    $fi = Get-Item -LiteralPath $histPath -ErrorAction SilentlyContinue
    if ($null -eq $fi) { return @() }
    $fSize = [long]$fi.Length
    $fTicks = [long]$fi.LastWriteTimeUtc.Ticks
    $cacheKey = try { [System.IO.Path]::GetFullPath($histPath).ToLowerInvariant() } catch { $histPath.ToLowerInvariant() }

    if ($null -eq $script:UsageHistoryIncrementalCache) { $script:UsageHistoryIncrementalCache = @{} }
    $entry = $null
    $sync = $null
    try { $sync = $script:UsageHistoryIncrementalCache.SyncRoot } catch { $sync = $null }
    if ($null -ne $sync) { [System.Threading.Monitor]::Enter($sync) }
    try {
        if ($script:UsageHistoryIncrementalCache.ContainsKey($cacheKey)) {
            $entry = $script:UsageHistoryIncrementalCache[$cacheKey]
        }
    } finally {
        if ($null -ne $sync) { [System.Threading.Monitor]::Exit($sync) }
    }

    if ($entry -and $entry.Size -eq $fSize -and $entry.Ticks -eq $fTicks) {
        $script:LimitsReadStats.HistoryHit++
        return @(Filter-UsageHistoryCleanItems $entry.CleanAll $Src $UntilUtc)
    }

    if (-not ('System.Web.Script.Serialization.JavaScriptSerializer' -as [type])) {
        Add-Type -AssemblyName System.Web.Extensions
    }
    $js = New-Object System.Web.Script.Serialization.JavaScriptSerializer
    $js.MaxJsonLength = [int]::MaxValue
    $js.RecursionLimit = 64

    $fs = $null
    try {
        $fs = [System.IO.File]::Open($histPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
        $actualLen = [long]$fs.Length
        $canInc = $false
        if ($entry -and $actualLen -ge $entry.Offset -and $entry.Offset -gt 0L -and $entry.HeadLen -gt 0 -and $actualLen -ge $entry.HeadLen) {
            $fpCheck = Get-FileHeadFingerprint $fs ([int]$entry.HeadLen)
            if ($fpCheck.Len -eq $entry.HeadLen -and $fpCheck.Hash -eq $entry.HeadHash) {
                $canInc = $true
            }
        }

        $rawItems = $null
        $offset = 0L
        $nextIdx = 0
        $headHash = ""
        $headLen = 0
        if ($canInc) {
            $script:LimitsReadStats.HistoryIncremental++
            $rawItems = New-Object System.Collections.ArrayList ($entry.RawItems)
            $offset = [long]$entry.Offset
            $nextIdx = [int]$entry.NextIdx
            if ($entry.HeadLen -lt 4096 -and $actualLen -gt $entry.HeadLen) {
                $fpNew = Get-FileHeadFingerprint $fs 4096
                $headHash = $fpNew.Hash
                $headLen = $fpNew.Len
            } else {
                $headHash = [string]$entry.HeadHash
                $headLen = [int]$entry.HeadLen
            }
        } else {
            $script:LimitsReadStats.HistoryFull++
            $rawItems = New-Object System.Collections.ArrayList
            $offset = 0L
            $nextIdx = 0
            $fpInit = Get-FileHeadFingerprint $fs 4096
            $headHash = $fpInit.Hash
            $headLen = $fpInit.Len
        }

        $rem = $actualLen - $offset
        if ($rem -gt 0L) {
            [void]$fs.Seek($offset, [System.IO.SeekOrigin]::Begin)
            $buf = New-Object byte[] $rem
            $readTotal = 0
            while ($readTotal -lt $rem) {
                $r = $fs.Read($buf, $readTotal, [int]($rem - $readTotal))
                if ($r -le 0) { break }
                $readTotal += $r
            }
            if ($readTotal -gt 0) {
                $lastNl = -1
                for ($bi = $readTotal - 1; $bi -ge 0; $bi--) {
                    if ($buf[$bi] -eq 10) { $lastNl = $bi; break }
                }
                $consumeBytes = $readTotal
                $chunkText = ""
                if ($buf[$readTotal - 1] -eq 10) {
                    $chunkText = [System.Text.Encoding]::UTF8.GetString($buf, 0, $readTotal)
                    $consumeBytes = $readTotal
                } else {
                    # 파일 끝에 개행이 없을 때: 마지막 줄이 온전한 JSON 이면 함께 읽고, 잘린 줄이면 다음번에 읽는다.
                    $tailStart = if ($lastNl -ge 0) { $lastNl + 1 } else { 0 }
                    $tailStr = [System.Text.Encoding]::UTF8.GetString($buf, $tailStart, $readTotal - $tailStart).Trim()
                    $tailComplete = $true
                    if ($tailStr) {
                        try {
                            $null = $js.DeserializeObject($tailStr)
                        } catch {
                            $tailComplete = $false
                        }
                    }
                    if ($tailComplete) {
                        $chunkText = [System.Text.Encoding]::UTF8.GetString($buf, 0, $readTotal)
                        $consumeBytes = $readTotal
                    } elseif ($lastNl -ge 0) {
                        $chunkText = [System.Text.Encoding]::UTF8.GetString($buf, 0, $lastNl + 1)
                        $consumeBytes = $lastNl + 1
                    } else {
                        $chunkText = ""
                        $consumeBytes = 0
                    }
                }
                if ($offset -eq 0L -and $chunkText.Length -gt 0 -and $chunkText[0] -eq [char]0xFEFF) {
                    $chunkText = $chunkText.Substring(1)
                }
                if ($chunkText) {
                    foreach ($ln in ($chunkText -split "\r?\n")) {
                        if (-not $ln -or -not $ln.Trim()) { continue }
                        $o = $null
                        try { $o = $js.DeserializeObject($ln) } catch { continue }
                        if (-not ($o -is [System.Collections.IDictionary])) { continue }
                        $srcVal = [string]$o["src"]
                        $isValidHistSrc = ($srcVal -in @('claude', 'agy')) -or ($srcVal -match '^agy-sub:[A-Za-z0-9_-]+$')
                        if (-not $isValidHistSrc) { continue }
                        $atDt = ConvertTo-UsageHistoryUtc ([string]$o["at"])
                        $frDt = ConvertTo-UsageHistoryUtc ([string]$o["five_reset"])
                        $wrDt = ConvertTo-UsageHistoryUtc ([string]$o["week_reset"])
                        $fiveInt = ConvertTo-UsageHistoryPctInt $o["five"]
                        $weekInt = ConvertTo-UsageHistoryPctInt $o["week"]
                        if ($null -eq $atDt -or $null -eq $frDt -or $null -eq $wrDt -or $null -eq $fiveInt -or $null -eq $weekInt) { continue }
                        [void]$rawItems.Add([pscustomobject]@{
                            Idx          = $nextIdx
                            AtUtc        = $atDt
                            FiveResetUtc = $frDt
                            WeekResetUtc = $wrDt
                            Item         = [ordered]@{
                                src        = $srcVal
                                at         = $atDt.ToString("yyyy-MM-ddTHH:mm:ssZ")
                                five       = $fiveInt
                                five_reset = $frDt.ToString("yyyy-MM-ddTHH:mm:ssZ")
                                week       = $weekInt
                                week_reset = $wrDt.ToString("yyyy-MM-ddTHH:mm:ssZ")
                            }
                        })
                        $nextIdx++
                    }
                    $offset += [long]$consumeBytes
                }
            }
        }

        $sortedAll = @($rawItems.ToArray() | Sort-Object AtUtc, Idx)
        $bySrcWrap = @{}
        foreach ($w in $sortedAll) {
            $sk = [string]$w.Item.src
            if (-not $bySrcWrap.ContainsKey($sk)) { $bySrcWrap[$sk] = New-Object System.Collections.ArrayList }
            [void]$bySrcWrap[$sk].Add($w)
        }
        $cleanWrap = New-Object System.Collections.ArrayList
        foreach ($sk in $bySrcWrap.Keys) {
            foreach ($cw in @(Remove-UsageHistoryPhantomZeros $bySrcWrap[$sk])) {
                [void]$cleanWrap.Add($cw)
            }
        }
        $cleanItems = @($cleanWrap.ToArray() | Sort-Object AtUtc, Idx | ForEach-Object { $_.Item })
        $bySrcItems = @{
            claude = @($cleanItems | Where-Object { $_.src -eq 'claude' })
            agy    = @($cleanItems | Where-Object { $_.src -eq 'agy' })
        }

        $newEntry = @{
            Size       = $actualLen
            Ticks      = $fTicks
            Offset     = $offset
            NextIdx    = $nextIdx
            HeadHash   = $headHash
            HeadLen    = $headLen
            RawItems   = $rawItems
            CleanAll   = $cleanItems
            BySrc      = $bySrcItems
        }
        Set-BoundedHashtableEntry $script:UsageHistoryIncrementalCache $cacheKey $newEntry 8
        return @(Filter-UsageHistoryCleanItems $cleanItems $Src $UntilUtc)
    } catch {
        if (Get-Command Read-UsageHistory -ErrorAction SilentlyContinue) {
            return @(Read-UsageHistory -RuntimeDir $RuntimeDir -Src $Src -UntilUtc $UntilUtc)
        }
        return @()
    } finally {
        if ($fs) { $fs.Dispose() }
    }
}

function Get-CachedSessionsRatioIncremental([string]$RuntimeDir, [string]$Src, [datetime]$UntilUtc = [datetime]::MinValue, [datetime]$NowUtc = [datetime]::MinValue, [int]$MinWeekPoints = 0, [int]$MinFivePoints = 0) {
    if (-not $RuntimeDir -or $Src -notin @('claude', 'agy')) { return $null }
    if (-not (Get-Command Get-UsageHistoryStamp -ErrorAction SilentlyContinue)) { return $null }
    $stamp = Get-UsageHistoryStamp $RuntimeDir
    if (-not $stamp) { return $null }

    $effMinW = if ($MinWeekPoints -gt 0) { $MinWeekPoints } else { 5 }
    $effMinF = if ($MinFivePoints -gt 0) { $MinFivePoints } else { 20 }
    $dirKey = try { [System.IO.Path]::GetFullPath($RuntimeDir).ToLowerInvariant() } catch { $RuntimeDir.ToLowerInvariant() }

    if ($null -eq $script:SessionsRatioIncrementalCache) { $script:SessionsRatioIncrementalCache = @{} }
    $ratioEntry = $null
    $sync = $null
    try { $sync = $script:SessionsRatioIncrementalCache.SyncRoot } catch { $sync = $null }
    if ($null -ne $sync) { [System.Threading.Monitor]::Enter($sync) }
    try {
        if ($script:SessionsRatioIncrementalCache.ContainsKey($dirKey)) {
            $ratioEntry = $script:SessionsRatioIncrementalCache[$dirKey]
        }
    } finally {
        if ($null -ne $sync) { [System.Threading.Monitor]::Exit($sync) }
    }

    if (-not $ratioEntry -or $ratioEntry.Stamp -ne $stamp) {
        $ratioEntry = @{ Stamp = $stamp; Entries = [hashtable]::Synchronized(@{}) }
        Set-BoundedHashtableEntry $script:SessionsRatioIncrementalCache $dirKey $ratioEntry 4
    }

    $hasUpper = ($UntilUtc -ne [datetime]::MinValue)
    $uKey = ""
    $evalUntil = [datetime]::MinValue
    $evalNow = [datetime]::MinValue
    if ($hasUpper) {
        $u = ConvertTo-UsageHistorySafeUtc $UntilUtc
        $uKey = "{0}|{1}|{2}|{3}" -f $Src, $u.ToString("yyyy-MM-ddTHH:mm:ss"), $effMinW, $effMinF
        $evalUntil = $u
    } else {
        $evalNow = if ($NowUtc -ne [datetime]::MinValue) { ConvertTo-UsageHistorySafeUtc $NowUtc } else { [datetime]::UtcNow }
        $uKey = "{0}|live|{1}|{2}|{3}" -f $Src, $evalNow.ToString("yyyy-MM-ddTHH:mm"), $effMinW, $effMinF
    }

    if ($ratioEntry.Entries.ContainsKey($uKey)) {
        $hitEntry = $ratioEntry.Entries[$uKey]
        if ($hitEntry -is [System.Collections.IDictionary] -and $hitEntry.Contains('Val')) {
            return $hitEntry['Val']
        }
        return $hitEntry
    }

    $srcSamples = @(Read-UsageHistoryIncremental -RuntimeDir $RuntimeDir -Src $Src)
    $res = if ($hasUpper) {
        (Get-SessionsRatio -Samples $srcSamples -UntilUtc $evalUntil -MinWeekPoints $effMinW -MinFivePoints $effMinF)
    } else {
        (Get-SessionsRatio -Samples $srcSamples -NowUtc $evalNow -MinWeekPoints $effMinW -MinFivePoints $effMinF)
    }
    Set-BoundedHashtableEntry $ratioEntry.Entries $uKey @{ Val = $res } 256
    return $res
}

# ~/.claude/projects/**/*.jsonl (subagents\*.jsonl 포함) 에서 assistant 메시지별(message.id 중복 제거) 모델 · 토큰 내역을 증분 수집한다.
# 캐시 v3 도 경로·이메일·본문 없이 해시 키 · 오프셋 · 메시지 ID · epoch · 모델명 · 토큰(i/cc/c1/cr/o)만 저장한다.
function Get-ClaudeTranscriptMessages([string]$ProjectsDir, [string]$CacheFile, [datetime]$OldestUtc = [datetime]::MinValue, [datetime]$NowUtc = [datetime]::MinValue) {
    $now = if ($NowUtc -eq [datetime]::MinValue) { [datetime]::UtcNow } else { $NowUtc.ToUniversalTime() }
    if (-not $ProjectsDir -or -not (Test-Path -LiteralPath $ProjectsDir -PathType Container)) { return @() }

    if (-not ('System.Web.Script.Serialization.JavaScriptSerializer' -as [type])) {
        Add-Type -AssemblyName System.Web.Extensions
    }
    $js = New-Object System.Web.Script.Serialization.JavaScriptSerializer
    $js.MaxJsonLength = [int]::MaxValue
    $js.RecursionLimit = 256

    $oldestDt = if ($OldestUtc -ne [datetime]::MinValue) { $OldestUtc.ToUniversalTime() } else { $now.AddDays(-15) }
    $pruneDt = $now.AddDays(-62)
    if ($oldestDt.AddDays(-1) -lt $pruneDt) { $pruneDt = $oldestDt.AddDays(-1) }
    $pruneCutoffEpoch = ([DateTimeOffset]$pruneDt).ToUnixTimeSeconds()

    $cacheFiles = @{}
    $dirty = $false
    $diskKey = if ($CacheFile) { try { [System.IO.Path]::GetFullPath($CacheFile).ToLowerInvariant() } catch { $CacheFile.ToLowerInvariant() } } else { "" }
    $loadedFromMem = $false
    if ($CacheFile -and (Test-Path -LiteralPath $CacheFile -PathType Leaf)) {
        $fiC = Get-Item -LiteralPath $CacheFile -ErrorAction SilentlyContinue
        if ($null -ne $fiC -and $null -ne $script:ClaudeWindowDiskCache -and $script:ClaudeWindowDiskCache.ContainsKey($diskKey)) {
            $memC = $script:ClaudeWindowDiskCache[$diskKey]
            if ($memC -and $memC.Length -eq [long]$fiC.Length -and $memC.Ticks -eq [long]$fiC.LastWriteTimeUtc.Ticks -and ($memC.Files -is [System.Collections.IDictionary])) {
                $cacheFiles = $memC.Files
                $loadedFromMem = $true
            }
        }
        if (-not $loadedFromMem) {
            try {
                $fsC = [System.IO.File]::Open($CacheFile, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
                $srC = New-Object System.IO.StreamReader($fsC, [System.Text.Encoding]::UTF8)
                try { $cRaw = $srC.ReadToEnd().TrimStart([char]0xFEFF) } finally { $srC.Dispose() }
                if ($cRaw.Trim()) {
                    $cObj = $js.DeserializeObject($cRaw)
                    if (($cObj -is [System.Collections.IDictionary]) -and ([int]$cObj["version"] -eq 3) -and ($cObj["files"] -is [System.Collections.IDictionary])) {
                        foreach ($fk in $cObj["files"].Keys) {
                            $fe = $cObj["files"][$fk]
                            if (-not ($fe -is [System.Collections.IDictionary])) { continue }
                            $msgsMap = @{}
                            if ($fe["msgs"] -is [System.Collections.IDictionary]) {
                                foreach ($mk in $fe["msgs"].Keys) {
                                    $mv = $fe["msgs"][$mk]
                                    if ($mv -is [System.Collections.IDictionary]) {
                                        $tsE = [long]$mv["ts"]
                                        if ($tsE -ge $pruneCutoffEpoch) {
                                            $msgsMap[[string]$mk] = @{
                                                ts = $tsE
                                                m  = [string]$mv["m"]
                                                i  = [long]$mv["i"]
                                                cc = [long]$mv["cc"]
                                                c1 = [long]$mv["c1"]
                                                cr = [long]$mv["cr"]
                                                o  = [long]$mv["o"]
                                            }
                                        }
                                    }
                                }
                            }
                            $cacheFiles[[string]$fk] = @{
                                offset = [long]$fe["offset"]
                                size   = [long]$fe["size"]
                                mtime  = [long]$fe["mtime"]
                                head   = if ($fe.ContainsKey("head") -and $null -ne $fe["head"]) { [string]$fe["head"] } else { "" }
                                hlen   = if ($fe.ContainsKey("hlen") -and $null -ne $fe["hlen"]) { [int]$fe["hlen"] } else { 0 }
                                msgs   = $msgsMap
                            }
                        }
                    } else {
                        $dirty = $true
                    }
                }
            } catch {
                $cacheFiles = @{}
            }
        }
    }

    $toLong = {
        param($val)
        if ($null -eq $val -or $val -is [bool] -or $val -is [string]) { return 0L }
        try { return [long]$val } catch { return 0L }
    }
    $styles = [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal

    $seenKeys = @{}
    $jsonlFiles = @(Get-ChildItem -LiteralPath $ProjectsDir -Filter "*.jsonl" -Recurse -File -ErrorAction SilentlyContinue)
    foreach ($f in $jsonlFiles) {
        if ($f.LastWriteTimeUtc -lt $oldestDt) { continue }
        $key = Get-PathHashKey $f.FullName
        $seenKeys[$key] = $true
        $fSize = [long]$f.Length
        $fMtime = [long]$f.LastWriteTimeUtc.Ticks

        $entry = if ($cacheFiles.ContainsKey($key)) { $cacheFiles[$key] } else { $null }
        if ($entry -and $entry.size -eq $fSize -and $entry.mtime -eq $fMtime) {
            $script:LimitsReadStats.ClaudeSkipped++
            continue
        }

        if (-not $entry -or $fSize -lt $entry.offset) {
            $entry = @{ offset = 0L; size = $fSize; mtime = $fMtime; head = ""; hlen = 0; msgs = @{} }
            $cacheFiles[$key] = $entry
        }

        $fs = $null
        try {
            $fs = [System.IO.File]::Open($f.FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
            $actualLen = [long]$fs.Length
            $wasFull = $false
            if ($actualLen -lt $entry.offset -or $entry.offset -eq 0L) {
                $entry.offset = 0L
                $entry.msgs = @{}
                $fp = Get-FileHeadFingerprint $fs 4096
                $entry.head = $fp.Hash
                $entry.hlen = $fp.Len
                $wasFull = $true
            } elseif ($entry.hlen -gt 0 -and $actualLen -ge $entry.hlen) {
                $fpCheck = Get-FileHeadFingerprint $fs ([int]$entry.hlen)
                if ($fpCheck.Len -ne $entry.hlen -or $fpCheck.Hash -ne $entry.head) {
                    $entry.offset = 0L
                    $entry.msgs = @{}
                    $fpNew = Get-FileHeadFingerprint $fs 4096
                    $entry.head = $fpNew.Hash
                    $entry.hlen = $fpNew.Len
                    $wasFull = $true
                } elseif ($entry.hlen -lt 4096 -and $actualLen -gt $entry.hlen) {
                    $fpGrow = Get-FileHeadFingerprint $fs 4096
                    $entry.head = $fpGrow.Hash
                    $entry.hlen = $fpGrow.Len
                }
            } else {
                $fpInit = Get-FileHeadFingerprint $fs 4096
                $entry.head = $fpInit.Hash
                $entry.hlen = $fpInit.Len
            }
            if ($wasFull) { $script:LimitsReadStats.ClaudeFull++ } else { $script:LimitsReadStats.ClaudeIncremental++ }
            $rem = $actualLen - $entry.offset
            if ($rem -gt 0) {
                [void]$fs.Seek($entry.offset, [System.IO.SeekOrigin]::Begin)
                $buf = New-Object byte[] $rem
                $readTotal = 0
                while ($readTotal -lt $rem) {
                    $r = $fs.Read($buf, $readTotal, $rem - $readTotal)
                    if ($r -le 0) { break }
                    $readTotal += $r
                }
                if ($readTotal -gt 0) {
                    # 아직 \n 으로 닫히지 않은 마지막 줄은 다음번에 읽는다
                    $lastNl = -1
                    for ($bi = $readTotal - 1; $bi -ge 0; $bi--) {
                        if ($buf[$bi] -eq 10) { $lastNl = $bi; break }
                    }
                    if ($lastNl -ge 0) {
                        $chunkText = [System.Text.Encoding]::UTF8.GetString($buf, 0, $lastNl + 1)
                        $newOffset = $entry.offset + [long]($lastNl + 1)
                        foreach ($ln in ($chunkText -split "\r?\n")) {
                            if (-not $ln -or $ln.IndexOf('"assistant"', [System.StringComparison]::Ordinal) -lt 0 -or $ln.IndexOf('"usage"', [System.StringComparison]::Ordinal) -lt 0) { continue }
                            $obj = $null
                            try { $obj = $js.DeserializeObject($ln) } catch { continue }
                            if (-not ($obj -is [System.Collections.IDictionary]) -or $obj["type"] -ne "assistant" -or $obj["isApiErrorMessage"] -eq $true) { continue }
                            $msg = $obj["message"]
                            if (-not ($msg -is [System.Collections.IDictionary])) { continue }
                            $model = [string]$msg["model"]
                            if (-not $model -or $model -eq "<synthetic>") { continue }
                            $usage = $msg["usage"]
                            if (-not ($usage -is [System.Collections.IDictionary])) { continue }
                            $tsStr = [string]$obj["timestamp"]
                            if (-not $tsStr) { continue }
                            $tsDt = [datetime]::MinValue
                            if (-not [datetime]::TryParse($tsStr, [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$tsDt)) { continue }
                            $tsEpoch = ([DateTimeOffset]$tsDt.ToUniversalTime()).ToUnixTimeSeconds()
                            if ($tsEpoch -lt $pruneCutoffEpoch) { continue }

                            $inT = & $toLong $usage["input_tokens"]
                            $ccT = & $toLong $usage["cache_creation_input_tokens"]
                            $c1T = 0L
                            if ($usage["cache_creation"] -is [System.Collections.IDictionary]) {
                                $ccd = $usage["cache_creation"]
                                $c1T = & $toLong $ccd["ephemeral_1h_input_tokens"]
                                if ($ccT -eq 0) {
                                    $ccT = (& $toLong $ccd["ephemeral_5m_input_tokens"]) + $c1T
                                }
                            }
                            $crT = & $toLong $usage["cache_read_input_tokens"]
                            $outT = & $toLong $usage["output_tokens"]
                            $mid = if ($msg["id"]) { [string]$msg["id"] } elseif ($obj["uuid"]) { [string]$obj["uuid"] } else { "" }
                            if (-not $mid) { continue }

                            if ($entry.msgs.ContainsKey($mid)) {
                                $prev = $entry.msgs[$mid]
                                if ($inT -gt $prev.i) { $prev.i = $inT }
                                if ($ccT -gt $prev.cc) { $prev.cc = $ccT }
                                if ($c1T -gt $prev.c1) { $prev.c1 = $c1T }
                                if ($crT -gt $prev.cr) { $prev.cr = $crT }
                                if ($outT -gt $prev.o) { $prev.o = $outT }
                                if ($tsEpoch -gt $prev.ts) { $prev.ts = $tsEpoch }
                                if ($model -and -not $prev.m) { $prev.m = $model }
                            } else {
                                $entry.msgs[$mid] = @{ ts = $tsEpoch; m = $model; i = $inT; cc = $ccT; c1 = $c1T; cr = $crT; o = $outT }
                            }
                        }
                        $entry.offset = $newOffset
                    }
                }
            }
            $entry.size = $actualLen
            $entry.mtime = $fMtime
            $dirty = $true
        } catch {
        } finally {
            if ($fs) { $fs.Dispose() }
        }
    }

    # 오래된 항목 정리
    $deadKeys = New-Object System.Collections.Generic.List[string]
    foreach ($fk in $cacheFiles.Keys) {
        $msgs = $cacheFiles[$fk].msgs
        $oldMids = New-Object System.Collections.Generic.List[string]
        foreach ($mk in $msgs.Keys) {
            if ($msgs[$mk].ts -lt $pruneCutoffEpoch) { $oldMids.Add([string]$mk) }
        }
        foreach ($om in $oldMids) { $msgs.Remove($om); $dirty = $true }
        if ($msgs.Count -eq 0 -and (-not $seenKeys.ContainsKey($fk))) { $deadKeys.Add([string]$fk) }
    }
    foreach ($dk in $deadKeys) { $cacheFiles.Remove($dk); $dirty = $true }

    if ($dirty -and $CacheFile) {
        $payload = @{ version = 3; files = $cacheFiles }
        $json = $js.Serialize($payload)
        Write-AtomicViewerJsonFile $CacheFile $json
    }
    if ($CacheFile -and (Test-Path -LiteralPath $CacheFile -PathType Leaf)) {
        $fiAfter = Get-Item -LiteralPath $CacheFile -ErrorAction SilentlyContinue
        if ($null -ne $fiAfter) {
            if ($null -eq $script:ClaudeWindowDiskCache) { $script:ClaudeWindowDiskCache = @{} }
            Set-BoundedHashtableEntry $script:ClaudeWindowDiskCache $diskKey @{
                Length = [long]$fiAfter.Length
                Ticks  = [long]$fiAfter.LastWriteTimeUtc.Ticks
                Files  = $cacheFiles
            } 4
        }
    }

    # 모든 파일에서 message.id 별로 중복을 없앤 뒤 시간순 목록을 돌려준다
    $globalMsgs = @{}
    foreach ($fk in $cacheFiles.Keys) {
        $msgs = $cacheFiles[$fk].msgs
        foreach ($mk in $msgs.Keys) {
            $mv = $msgs[$mk]
            if ($globalMsgs.ContainsKey($mk)) {
                $gm = $globalMsgs[$mk]
                if ($mv.i -gt $gm.i) { $gm.i = $mv.i }
                if ($mv.cc -gt $gm.cc) { $gm.cc = $mv.cc }
                if ($mv.c1 -gt $gm.c1) { $gm.c1 = $mv.c1 }
                if ($mv.cr -gt $gm.cr) { $gm.cr = $mv.cr }
                if ($mv.o -gt $gm.o) { $gm.o = $mv.o }
                if ($mv.ts -gt $gm.ts) { $gm.ts = $mv.ts }
                if ($mv.m -and -not $gm.m) { $gm.m = $mv.m }
            } else {
                $globalMsgs[$mk] = @{ ts = $mv.ts; m = $mv.m; i = $mv.i; cc = $mv.cc; c1 = $mv.c1; cr = $mv.cr; o = $mv.o }
            }
        }
    }

    $cntCl = $globalMsgs.Count
    if ($cntCl -eq 0) { return @() }
    $tsKeys = New-Object long[] $cntCl
    $msgArr = New-Object object[] $cntCl
    $wi = 0
    foreach ($gm in $globalMsgs.Values) {
        $tsKeys[$wi] = [long]$gm.ts
        $msgArr[$wi] = [pscustomobject]@{
            ts = [long]$gm.ts
            m  = [string]$gm.m
            i  = [long]$gm.i
            cc = [long]$gm.cc
            c1 = [long]$gm.c1
            cr = [long]$gm.cr
            o  = [long]$gm.o
        }
        $wi++
    }
    [System.Array]::Sort([System.Array]$tsKeys, [System.Array]$msgArr)
    return $msgArr
}

# task_quota · tasks · task_models · usage-history 에서 위임별 agy 비용 가중 한도 추정치를 결정적으로 계산한다.
# 같은 DB 파일의 task_quota(행 수·최신 measured_at), tasks(행 수·최신 timestamp), task_models(행 수)와
# usage-history.jsonl 및 models.json 이 바뀌지 않으면 메모리 캐시를 재사용한다.
$script:AgyTaskEstimatesCache = @{}
$script:AgyQuotaCostConfigCache = @{ Stamp = ""; Value = $null }

function Get-AgyQuotaCostConfig {
    $defWeights = @{
        "helium"            = 0.5
        "hydrogen"          = 0.5
        "neon"              = 1.0
        "carbon"            = (4.0 / 3.0)
        "argon"             = (4.0 / 3.0)
        "flash"             = 0.25
        "orchestrator-neon" = 0.75
        "orchestrator"      = 0.85
        "default"           = 1.0
    }
    $defCache = 0.05
    $defOutput = 5.0

    $cfgDir = ""
    if ($env:AGY_MODELS_CONFIG_DIR) {
        $cfgDir = [string]$env:AGY_MODELS_CONFIG_DIR
    } else {
        $c1 = Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) "config"
        $c2 = Join-Path $env:USERPROFILE ".samjil\delegate-agy\config"
        if (Test-Path -LiteralPath (Join-Path $c1 "models.json") -PathType Leaf) { $cfgDir = $c1 }
        elseif (Test-Path -LiteralPath (Join-Path $c2 "models.json") -PathType Leaf) { $cfgDir = $c2 }
        else { $cfgDir = $c1 }
    }

    $mainPath = if ($cfgDir) { Join-Path $cfgDir "models.json" } else { "" }
    $localPath = if ($cfgDir) { Join-Path $cfgDir "models.local.json" } else { "" }
    $parts = New-Object System.Collections.ArrayList
    foreach ($p in @($mainPath, $localPath)) {
        if ($p -and (Test-Path -LiteralPath $p -PathType Leaf)) {
            $fi = Get-Item -LiteralPath $p -ErrorAction SilentlyContinue
            if ($null -ne $fi) { [void]$parts.Add(("{0}:{1}:{2}" -f $p.ToLowerInvariant(), [long]$fi.Length, [long]$fi.LastWriteTimeUtc.Ticks)) }
        }
    }
    $stamp = ($parts.ToArray() -join "|")
    if ($script:AgyQuotaCostConfigCache.Stamp -eq $stamp -and $null -ne $script:AgyQuotaCostConfigCache.Value) {
        return $script:AgyQuotaCostConfigCache.Value
    }

    $weights = @{}
    foreach ($k in $defWeights.Keys) { $weights[$k] = [double]$defWeights[$k] }
    $cacheW = $defCache
    $outputW = $defOutput

    $toPosDouble = {
        param($val)
        if ($null -eq $val -or ($val -is [bool])) { return $null }
        $d = 0.0
        if ($val -is [double] -or $val -is [float] -or $val -is [decimal] -or $val -is [int] -or $val -is [long] -or $val -is [short] -or $val -is [byte]) {
            $d = [double]$val
        } elseif (-not [double]::TryParse(([string]$val).Trim(), [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$d)) {
            return $null
        }
        if ([double]::IsNaN($d) -or [double]::IsInfinity($d) -or $d -le 0.0) { return $null }
        return $d
    }

    foreach ($p in @($mainPath, $localPath)) {
        if (-not $p -or -not (Test-Path -LiteralPath $p -PathType Leaf)) { continue }
        try {
            $raw = [System.IO.File]::ReadAllText($p, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF)
            if (-not $raw.Trim()) { continue }
            $obj = ConvertFrom-Json -InputObject $raw -ErrorAction Stop
            if ($null -eq $obj -or -not $obj.PSObject.Properties["quota_cost"] -or $null -eq $obj.quota_cost) { continue }
            $qc = $obj.quota_cost
            if ($qc.PSObject.Properties["cache"]) {
                $cv = & $toPosDouble $qc.cache
                if ($null -ne $cv) { $cacheW = [double]$cv }
            }
            if ($qc.PSObject.Properties["output"]) {
                $ov = & $toPosDouble $qc.output
                if ($null -ne $ov) { $outputW = [double]$ov }
            }
            if ($qc.PSObject.Properties["weights"] -and $null -ne $qc.weights) {
                foreach ($wp in $qc.weights.PSObject.Properties) {
                    $wv = & $toPosDouble $wp.Value
                    if ($null -ne $wv) {
                        $weights[([string]$wp.Name).Trim().ToLowerInvariant()] = [double]$wv
                    }
                }
            }
        } catch {}
    }

    $cfg = @{
        Weights = $weights
        Cache   = $cacheW
        Output  = $outputW
        Stamp   = $stamp
    }
    $script:AgyQuotaCostConfigCache = @{ Stamp = $stamp; Value = $cfg }
    return $cfg
}

function Get-AgyModelCostWeight([string]$ModelName, $CostCfg) {
    $wMap = $CostCfg.Weights
    $m = ([string]$ModelName).Trim().ToLowerInvariant()
    if ($m -match 'orchestrator') {
        if ($m -match 'neon') {
            if ($wMap.ContainsKey('orchestrator-neon')) { return [double]$wMap['orchestrator-neon'] }
            return 0.75
        }
        if ($wMap.ContainsKey('orchestrator')) { return [double]$wMap['orchestrator'] }
        return 0.85
    }
    if ($m -match 'helium') {
        if ($wMap.ContainsKey('helium')) { return [double]$wMap['helium'] }
        return 0.5
    }
    if ($m -match 'hydrogen') {
        if ($wMap.ContainsKey('hydrogen')) { return [double]$wMap['hydrogen'] }
        return 0.5
    }
    if ($m -match 'neon') {
        if ($wMap.ContainsKey('neon')) { return [double]$wMap['neon'] }
        return 1.0
    }
    if ($m -match 'carbon') {
        if ($wMap.ContainsKey('carbon')) { return [double]$wMap['carbon'] }
        return (4.0 / 3.0)
    }
    if ($m -match 'argon') {
        if ($wMap.ContainsKey('argon')) { return [double]$wMap['argon'] }
        return (4.0 / 3.0)
    }
    if ($m -match 'flash') {
        if ($wMap.ContainsKey('flash')) { return [double]$wMap['flash'] }
        return 0.25
    }
    if ($wMap.ContainsKey('default')) { return [double]$wMap['default'] }
    return 1.0
}

function Get-AgyTaskCostUnits($TaskInfo, $TaskModels, $CostCfg) {
    $modelCost = 0.0
    $sumIn = 0.0
    $sumOut = 0.0
    $cacheW = [double]$CostCfg.Cache
    $outW = [double]$CostCfg.Output
    foreach ($tm in @($TaskModels)) {
        if ($null -eq $tm) { continue }
        $w = Get-AgyModelCostWeight ([string]$tm.model) $CostCfg
        $inT = [double]$tm.input
        $caT = [double]$tm.cache
        $ouT = [double]$tm.output
        $modelCost += $w * ($inT + ($cacheW * $caT) + ($outW * $ouT))
        $sumIn += $inT
        $sumOut += $ouT
    }

    $wFb = Get-AgyModelCostWeight ([string]$TaskInfo.Model) $CostCfg
    $inRem = 0.0
    $outRem = 0.0
    if ($TaskInfo.HasInOut) {
        $inRem = [math]::Max(0.0, [double]$TaskInfo.InputTokens - $sumIn)
        $outRem = [math]::Max(0.0, [double]$TaskInfo.OutputTokens - $sumOut)
    } else {
        $remTot = [math]::Max(0.0, [double]$TaskInfo.TotalTokens - ($sumIn + $sumOut))
        if ($remTot -gt 0.0) {
            if (($sumIn + $sumOut) -gt 0.0) {
                $outRatio = $sumOut / ($sumIn + $sumOut)
                $outRem = $remTot * $outRatio
                $inRem = $remTot * (1.0 - $outRatio)
            } else {
                $inRem = $remTot
                $outRem = 0.0
            }
        }
    }

    return ($modelCost + ($wFb * ($inRem + ($outW * $outRem))))
}

# Claude 비용 가중 설정(공식 API 단가 비율, Opus 입력 등가 단위 — models.json / models.local.json 의 quota_cost.claude 로 조정 가능)
$script:ClaudeQuotaCostConfigCache = @{ Stamp = ""; Value = $null }
$script:ClaudeLimitsEstimatesCache = @{}

function Get-ClaudeQuotaCostConfig {
    $defWeights = @{
        "opus"    = 1.0
        "sonnet"  = 0.5
        "haiku"   = 0.025
        "default" = 1.0
    }
    $defCacheWrite = 1.25
    $defCacheWrite1h = 2.0
    $defCacheRead = 0.05
    $defCacheReadBy = @{
        "haiku" = 0.1
    }
    $defOutput = 5.0

    $cfgDir = ""
    if ($env:AGY_MODELS_CONFIG_DIR) {
        $cfgDir = [string]$env:AGY_MODELS_CONFIG_DIR
    } else {
        $c1 = Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) "config"
        $c2 = Join-Path $env:USERPROFILE ".samjil\delegate-agy\config"
        if (Test-Path -LiteralPath (Join-Path $c1 "models.json") -PathType Leaf) { $cfgDir = $c1 }
        elseif (Test-Path -LiteralPath (Join-Path $c2 "models.json") -PathType Leaf) { $cfgDir = $c2 }
        else { $cfgDir = $c1 }
    }

    $mainPath = if ($cfgDir) { Join-Path $cfgDir "models.json" } else { "" }
    $localPath = if ($cfgDir) { Join-Path $cfgDir "models.local.json" } else { "" }
    $parts = New-Object System.Collections.ArrayList
    foreach ($p in @($mainPath, $localPath)) {
        if ($p -and (Test-Path -LiteralPath $p -PathType Leaf)) {
            $fi = Get-Item -LiteralPath $p -ErrorAction SilentlyContinue
            if ($null -ne $fi) { [void]$parts.Add(("{0}:{1}:{2}" -f $p.ToLowerInvariant(), [long]$fi.Length, [long]$fi.LastWriteTimeUtc.Ticks)) }
        }
    }
    $stamp = ($parts.ToArray() -join "|")
    if ($script:ClaudeQuotaCostConfigCache.Stamp -eq $stamp -and $null -ne $script:ClaudeQuotaCostConfigCache.Value) {
        return $script:ClaudeQuotaCostConfigCache.Value
    }

    $weights = @{}
    foreach ($k in $defWeights.Keys) { $weights[$k] = [double]$defWeights[$k] }
    $cw = $defCacheWrite
    $cw1h = $defCacheWrite1h
    $cr = $defCacheRead
    $crBy = @{}
    foreach ($k in $defCacheReadBy.Keys) { $crBy[$k] = [double]$defCacheReadBy[$k] }
    $outW = $defOutput

    $toPosDouble = {
        param($val)
        if ($null -eq $val -or ($val -is [bool])) { return $null }
        $d = 0.0
        if ($val -is [double] -or $val -is [float] -or $val -is [decimal] -or $val -is [int] -or $val -is [long] -or $val -is [short] -or $val -is [byte]) {
            $d = [double]$val
        } elseif (-not [double]::TryParse(([string]$val).Trim(), [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$d)) {
            return $null
        }
        if ([double]::IsNaN($d) -or [double]::IsInfinity($d) -or $d -le 0.0) { return $null }
        return $d
    }

    foreach ($p in @($mainPath, $localPath)) {
        if (-not $p -or -not (Test-Path -LiteralPath $p -PathType Leaf)) { continue }
        try {
            $raw = [System.IO.File]::ReadAllText($p, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF)
            if (-not $raw.Trim()) { continue }
            $obj = ConvertFrom-Json -InputObject $raw -ErrorAction Stop
            if ($null -eq $obj -or -not $obj.PSObject.Properties["quota_cost"] -or $null -eq $obj.quota_cost) { continue }
            $qc = $obj.quota_cost
            if (-not ($qc.PSObject.Properties["claude"] -and $null -ne $qc.claude)) { continue }
            $cc = $qc.claude
            foreach ($prop in $cc.PSObject.Properties) {
                $pname = ([string]$prop.Name).Trim().ToLowerInvariant()
                $pv = & $toPosDouble $prop.Value
                if ($null -eq $pv) { continue }
                if ($pname -eq "cache_write") { $cw = [double]$pv }
                elseif ($pname -eq "cache_write_1h") { $cw1h = [double]$pv }
                elseif ($pname -eq "cache_read") { $cr = [double]$pv }
                elseif ($pname -in @("cache_read_opus", "cache_read_sonnet", "cache_read_haiku", "cache_read_default")) {
                    $fam = $pname.Substring("cache_read_".Length)
                    $crBy[$fam] = [double]$pv
                }
                elseif ($pname -eq "output") { $outW = [double]$pv }
                elseif ($pname -in @("opus", "sonnet", "haiku", "default")) { $weights[$pname] = [double]$pv }
            }
        } catch {}
    }

    $cfg = @{
        Weights      = $weights
        CacheWrite   = $cw
        CacheWrite1h = $cw1h
        CacheRead    = $cr
        CacheReadBy  = $crBy
        Output       = $outW
        Stamp        = $stamp
    }
    $script:ClaudeQuotaCostConfigCache = @{ Stamp = $stamp; Value = $cfg }
    return $cfg
}

function Get-ClaudeModelCostWeight([string]$ModelName, $CostCfg) {
    $wMap = $CostCfg.Weights
    $m = ([string]$ModelName).Trim().ToLowerInvariant()
    if ($m -match 'opus') {
        if ($wMap.ContainsKey('opus')) { return [double]$wMap['opus'] }
        return 1.0
    }
    if ($m -match 'sonnet') {
        if ($wMap.ContainsKey('sonnet')) { return [double]$wMap['sonnet'] }
        return 0.5
    }
    if ($m -match 'haiku') {
        if ($wMap.ContainsKey('haiku')) { return [double]$wMap['haiku'] }
        return 0.025
    }
    if ($wMap.ContainsKey('default')) { return [double]$wMap['default'] }
    return 1.0
}

function Get-ClaudeMessageCostUnits([string]$ModelName, [double]$InTok, [double]$CcTok, [double]$CrTok, [double]$OutTok, $CostCfg, [double]$Cc1hTok = 0.0) {
    $w = Get-ClaudeModelCostWeight $ModelName $CostCfg
    $c1 = [math]::Min([math]::Max($Cc1hTok, 0.0), $CcTok)
    $c5 = $CcTok - $c1
    $cw5 = [double]$CostCfg.CacheWrite
    $cw1 = if ($CostCfg -is [System.Collections.IDictionary] -and $CostCfg.Contains("CacheWrite1h") -and $null -ne $CostCfg["CacheWrite1h"]) {
        [double]$CostCfg["CacheWrite1h"]
    } elseif ($CostCfg.PSObject.Properties["CacheWrite1h"] -and $null -ne $CostCfg.CacheWrite1h) {
        [double]$CostCfg.CacheWrite1h
    } else {
        $cw5
    }
    $m = ([string]$ModelName).Trim().ToLowerInvariant()
    $fam = if ($m -match 'opus') { 'opus' } elseif ($m -match 'sonnet') { 'sonnet' } elseif ($m -match 'haiku') { 'haiku' } else { 'default' }
    $crW = [double]$CostCfg.CacheRead
    $crBy = if ($CostCfg -is [System.Collections.IDictionary] -and $CostCfg.Contains("CacheReadBy")) {
        $CostCfg["CacheReadBy"]
    } elseif ($CostCfg.PSObject.Properties["CacheReadBy"]) {
        $CostCfg.CacheReadBy
    } else {
        $null
    }
    if ($crBy -is [System.Collections.IDictionary] -and $crBy.Contains($fam) -and $null -ne $crBy[$fam]) {
        $crW = [double]$crBy[$fam]
    }
    return ($w * ($InTok + ($cw5 * $c5) + ($cw1 * $c1) + ($crW * $CrTok) + ([double]$CostCfg.Output * $OutTok)))
}

function Get-AgyTaskQuotaStamp([string]$DbPath) {
    if (-not $DbPath -or -not (Test-Path -LiteralPath $DbPath -PathType Leaf)) { return "" }
    if (-not (Get-Command Open-AgyDb -ErrorAction SilentlyContinue)) { return "" }
    $db = $null
    try {
        $db = Open-AgyDb $DbPath
        $rows = @($db.Query(
            "SELECT (SELECT COUNT(*) FROM task_quota) AS qn, (SELECT MAX(measured_at) FROM task_quota) AS qm, (SELECT COUNT(*) FROM tasks) AS tn, (SELECT MAX(timestamp) FROM tasks) AS tm, (SELECT COUNT(*) FROM task_models) AS mn",
            $null
        ))
        if ($rows.Count -eq 0) { return "" }
        $qCnt = [int64]$rows[0]["qn"]
        $qMaxAt = if ($null -ne $rows[0]["qm"]) { [string]$rows[0]["qm"] } else { "" }
        $tCnt = [int64]$rows[0]["tn"]
        $tMaxTs = if ($null -ne $rows[0]["tm"]) { [string]$rows[0]["tm"] } else { "" }
        $mCnt = [int64]$rows[0]["mn"]
        return ("{0}|{1}|{2}|{3}|{4}" -f $qCnt, $qMaxAt, $tCnt, $tMaxTs, $mCnt)
    } catch {
        return ""
    } finally {
        if ($db) { $db.Dispose() }
    }
}

function Read-AgyQuotaCacheFile([string]$QuotaFile) {
    if (-not $QuotaFile -or -not (Test-Path -LiteralPath $QuotaFile -PathType Leaf)) { return $null }
    try {
        $fs = [System.IO.File]::Open($QuotaFile, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
        $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
        try { $raw = $sr.ReadToEnd().TrimStart([char]0xFEFF) } finally { $sr.Dispose() }
        if (-not $raw.Trim()) { return $null }
        $obj = ConvertFrom-Json -InputObject $raw -ErrorAction Stop
        if ($null -eq $obj -or -not $obj.PSObject.Properties["checked_at"] -or -not $obj.checked_at) { return $null }
        $out = [ordered]@{ checked_at = [string]$obj.checked_at }
        $hasAny = $false
        if ($obj.PSObject.Properties["gemini_5h"] -and $null -ne $obj.gemini_5h -and $null -ne $obj.gemini_5h.pct) {
            $rem5 = [double]$obj.gemini_5h.pct
            $out["five_used"] = [math]::Round([math]::Max(0.0, [math]::Min(100.0, 100.0 - $rem5)), 2)
            $out["five_reset"] = if ($obj.gemini_5h.PSObject.Properties["reset"] -and $obj.gemini_5h.reset) { [string]$obj.gemini_5h.reset } else { "" }
            $hasAny = $true
        }
        if ($obj.PSObject.Properties["gemini_weekly"] -and $null -ne $obj.gemini_weekly -and $null -ne $obj.gemini_weekly.pct) {
            $remW = [double]$obj.gemini_weekly.pct
            $out["week_used"] = [math]::Round([math]::Max(0.0, [math]::Min(100.0, 100.0 - $remW)), 2)
            $out["week_reset"] = if ($obj.gemini_weekly.PSObject.Properties["reset"] -and $obj.gemini_weekly.reset) { [string]$obj.gemini_weekly.reset } else { "" }
            $hasAny = $true
        }
        if (-not $hasAny) { return $null }
        return $out
    } catch {
        return $null
    }
}

# 주 계정 Antigravity brain 폴더 목록(Desktop + CLI)을 결정한다.
# 단위 테스트 격리: $RuntimeDir 이 임시 폴더 아래이면 명시 인자/환경변수가 없는 한 실제 ~/.gemini 를 읽지 않는다.
function Resolve-AgyBrainDirs([string]$RuntimeDir = "", $ExplicitDirs = $null) {
    $out = New-Object System.Collections.Generic.List[string]
    $seen = @{}
    $addDir = {
        param([string]$p)
        if (-not $p) { return }
        if (-not (Test-Path -LiteralPath $p -PathType Container)) { return }
        $full = try { [System.IO.Path]::GetFullPath($p).TrimEnd('\') } catch { $p.TrimEnd('\') }
        $key = $full.ToLowerInvariant()
        if (-not $seen.ContainsKey($key)) {
            $seen[$key] = $true
            [void]$out.Add($full)
        }
    }

    if ($null -ne $ExplicitDirs) {
        foreach ($d in @($ExplicitDirs)) { & $addDir ([string]$d) }
        return @($out.ToArray())
    }

    $envDirs = [Environment]::GetEnvironmentVariable("AGY_LIMITS_BRAIN_DIRS")
    if ($envDirs) {
        if ($envDirs.Trim().ToLowerInvariant() -eq "none") { return @() }
        foreach ($d in ($envDirs -split ';')) { & $addDir $d.Trim() }
        return @($out.ToArray())
    }

    $envUsageBrain = [Environment]::GetEnvironmentVariable("AGY_USAGE_BRAIN_DIR")
    if ($envUsageBrain) {
        & $addDir $envUsageBrain.Trim()
        $defDesk = Join-Path $env:USERPROFILE ".gemini\antigravity\brain"
        try {
            if ([string]::Equals([System.IO.Path]::GetFullPath($envUsageBrain.Trim()).TrimEnd('\'), [System.IO.Path]::GetFullPath($defDesk).TrimEnd('\'), [System.StringComparison]::OrdinalIgnoreCase)) {
                & $addDir (Join-Path $env:USERPROFILE ".gemini\antigravity-cli\brain")
            }
        } catch {}
        return @($out.ToArray())
    }

    if (-not $RuntimeDir) { return @() }
    try {
        $rtFull = [System.IO.Path]::GetFullPath($RuntimeDir).TrimEnd('\').ToLowerInvariant()
        $tmpRoot = [System.IO.Path]::GetFullPath([System.IO.Path]::GetTempPath()).TrimEnd('\').ToLowerInvariant()
        if ($rtFull.StartsWith($tmpRoot)) { return @() }
    } catch { return @() }

    & $addDir (Join-Path $env:USERPROFILE ".gemini\antigravity\brain")
    & $addDir (Join-Path $env:USERPROFILE ".gemini\antigravity-cli\brain")
    return @($out.ToArray())
}

# 주 계정 Antigravity Desktop / CLI brain 트랜스크립트(서브에이전트 포함)에서 PLANNER_RESPONSE 토큰을 증분 수집한다.
# 캐시(agy-window-cache.json)에는 경로 해시 · 오프셋 · step_index · epoch · 모델 · 토큰(i/cr/o)만 저장한다(프롬프트·경로 미저장).
function Get-AgyBrainMessages([string[]]$BrainDirs, [string]$CacheFile = "", [datetime]$OldestUtc = [datetime]::MinValue, [datetime]$NowUtc = [datetime]::MinValue) {
    $now = if ($NowUtc -eq [datetime]::MinValue) { [datetime]::UtcNow } else { $NowUtc.ToUniversalTime() }
    $dirs = @($BrainDirs | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Container) })
    if ($dirs.Count -eq 0) { return @() }

    if (-not ('System.Web.Script.Serialization.JavaScriptSerializer' -as [type])) {
        Add-Type -AssemblyName System.Web.Extensions
    }
    $js = New-Object System.Web.Script.Serialization.JavaScriptSerializer
    $js.MaxJsonLength = [int]::MaxValue
    $js.RecursionLimit = 256

    $oldestDt = if ($OldestUtc -ne [datetime]::MinValue) { $OldestUtc.ToUniversalTime() } else { $now.AddDays(-15) }
    $pruneDt = $now.AddDays(-62)
    if ($oldestDt.AddDays(-1) -lt $pruneDt) { $pruneDt = $oldestDt.AddDays(-1) }
    $pruneCutoffEpoch = ([DateTimeOffset]$pruneDt).ToUnixTimeSeconds()

    $cacheFiles = @{}
    $dirty = $false
    $diskKey = if ($CacheFile) { try { [System.IO.Path]::GetFullPath($CacheFile).ToLowerInvariant() } catch { $CacheFile.ToLowerInvariant() } } else { "" }
    $loadedFromMem = $false
    if ($CacheFile -and (Test-Path -LiteralPath $CacheFile -PathType Leaf)) {
        $fiC = Get-Item -LiteralPath $CacheFile -ErrorAction SilentlyContinue
        if ($null -ne $fiC -and $null -ne $script:AgyWindowDiskCache -and $script:AgyWindowDiskCache.ContainsKey($diskKey)) {
            $memC = $script:AgyWindowDiskCache[$diskKey]
            if ($memC -and $memC.Length -eq [long]$fiC.Length -and $memC.Ticks -eq [long]$fiC.LastWriteTimeUtc.Ticks -and ($memC.Files -is [System.Collections.IDictionary])) {
                $cacheFiles = $memC.Files
                $loadedFromMem = $true
            }
        }
        if (-not $loadedFromMem) {
            try {
                $fsC = [System.IO.File]::Open($CacheFile, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
                $srC = New-Object System.IO.StreamReader($fsC, [System.Text.Encoding]::UTF8)
                try { $cRaw = $srC.ReadToEnd().TrimStart([char]0xFEFF) } finally { $srC.Dispose() }
                if ($cRaw.Trim()) {
                    $cObj = $js.DeserializeObject($cRaw)
                    if (($cObj -is [System.Collections.IDictionary]) -and ([int]$cObj["version"] -eq 1) -and ($cObj["files"] -is [System.Collections.IDictionary])) {
                        foreach ($fk in $cObj["files"].Keys) {
                            $fe = $cObj["files"][$fk]
                            if (-not ($fe -is [System.Collections.IDictionary])) { continue }
                            $msgsMap = @{}
                            if ($fe["msgs"] -is [System.Collections.IDictionary]) {
                                foreach ($mk in $fe["msgs"].Keys) {
                                    $mv = $fe["msgs"][$mk]
                                    if ($mv -is [System.Collections.IDictionary]) {
                                        $tsE = [long]$mv["ts"]
                                        if ($tsE -ge $pruneCutoffEpoch) {
                                            $msgsMap[[string]$mk] = @{
                                                ts = $tsE
                                                m  = [string]$mv["m"]
                                                i  = [long]$mv["i"]
                                                cr = [long]$mv["cr"]
                                                o  = [long]$mv["o"]
                                            }
                                        }
                                    }
                                }
                            }
                            $cacheFiles[[string]$fk] = @{
                                offset = [long]$fe["offset"]
                                size   = [long]$fe["size"]
                                mtime  = [long]$fe["mtime"]
                                head   = if ($fe.ContainsKey("head") -and $null -ne $fe["head"]) { [string]$fe["head"] } else { "" }
                                hlen   = if ($fe.ContainsKey("hlen") -and $null -ne $fe["hlen"]) { [int]$fe["hlen"] } else { 0 }
                                msgs   = $msgsMap
                            }
                        }
                    } else {
                        $dirty = $true
                    }
                }
            } catch {
                $cacheFiles = @{}
            }
        }
    }

    $toLong = {
        param($val)
        if ($null -eq $val -or $val -is [bool] -or $val -is [string]) { return 0L }
        try { return [long]$val } catch { return 0L }
    }
    $styles = [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal

    $seenKeys = @{}
    foreach ($bDir in $dirs) {
        foreach ($convDir in @(Get-ChildItem -LiteralPath $bDir -Directory -ErrorAction SilentlyContinue)) {
            $tp = Join-Path $convDir.FullName ".system_generated\logs\transcript.jsonl"
            if (-not (Test-Path -LiteralPath $tp -PathType Leaf)) { continue }
            $f = Get-Item -LiteralPath $tp -ErrorAction SilentlyContinue
            if ($null -eq $f -or $f.LastWriteTimeUtc -lt $oldestDt) { continue }
            $key = Get-PathHashKey $f.FullName
            $seenKeys[$key] = $true
            $fSize = [long]$f.Length
            $fMtime = [long]$f.LastWriteTimeUtc.Ticks

            $entry = if ($cacheFiles.ContainsKey($key)) { $cacheFiles[$key] } else { $null }
            if ($entry -and $entry.size -eq $fSize -and $entry.mtime -eq $fMtime) {
                $script:LimitsReadStats.AgySkipped++
                continue
            }

            if (-not $entry -or $fSize -lt $entry.offset) {
                $entry = @{ offset = 0L; size = $fSize; mtime = $fMtime; head = ""; hlen = 0; msgs = @{} }
                $cacheFiles[$key] = $entry
            }

            $fs = $null
            try {
                $fs = [System.IO.File]::Open($f.FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
                $actualLen = [long]$fs.Length
                $wasFull = $false
                if ($actualLen -lt $entry.offset -or $entry.offset -eq 0L) {
                    $entry.offset = 0L
                    $entry.msgs = @{}
                    $fp = Get-FileHeadFingerprint $fs 4096
                    $entry.head = $fp.Hash
                    $entry.hlen = $fp.Len
                    $wasFull = $true
                } elseif ($entry.hlen -gt 0 -and $actualLen -ge $entry.hlen) {
                    $fpCheck = Get-FileHeadFingerprint $fs ([int]$entry.hlen)
                    if ($fpCheck.Len -ne $entry.hlen -or $fpCheck.Hash -ne $entry.head) {
                        $entry.offset = 0L
                        $entry.msgs = @{}
                        $fpNew = Get-FileHeadFingerprint $fs 4096
                        $entry.head = $fpNew.Hash
                        $entry.hlen = $fpNew.Len
                        $wasFull = $true
                    } elseif ($entry.hlen -lt 4096 -and $actualLen -gt $entry.hlen) {
                        $fpGrow = Get-FileHeadFingerprint $fs 4096
                        $entry.head = $fpGrow.Hash
                        $entry.hlen = $fpGrow.Len
                    }
                } else {
                    $fpInit = Get-FileHeadFingerprint $fs 4096
                    $entry.head = $fpInit.Hash
                    $entry.hlen = $fpInit.Len
                }
                if ($wasFull) { $script:LimitsReadStats.AgyFull++ } else { $script:LimitsReadStats.AgyIncremental++ }
                $rem = $actualLen - $entry.offset
                if ($rem -gt 0) {
                    [void]$fs.Seek($entry.offset, [System.IO.SeekOrigin]::Begin)
                    $buf = New-Object byte[] $rem
                    $readTotal = 0
                    while ($readTotal -lt $rem) {
                        $r = $fs.Read($buf, $readTotal, [int]($rem - $readTotal))
                        if ($r -le 0) { break }
                        $readTotal += $r
                    }
                    if ($readTotal -gt 0) {
                        $lastNl = -1
                        for ($bi = $readTotal - 1; $bi -ge 0; $bi--) {
                            if ($buf[$bi] -eq 10) { $lastNl = $bi; break }
                        }
                        if ($lastNl -ge 0) {
                            $chunkText = [System.Text.Encoding]::UTF8.GetString($buf, 0, $lastNl + 1)
                            $newOffset = $entry.offset + [long]($lastNl + 1)
                            $lineSeq = 0
                            foreach ($ln in ($chunkText -split "\r?\n")) {
                                $lineSeq++
                                if (-not $ln -or $ln.IndexOf('PLANNER_RESPONSE', [System.StringComparison]::Ordinal) -lt 0) { continue }
                                $obj = $null
                                try { $obj = $js.DeserializeObject($ln) } catch { continue }
                                if (-not ($obj -is [System.Collections.IDictionary]) -or $obj["type"] -ne "PLANNER_RESPONSE") { continue }
                                $model = [string]$obj["model"]
                                if ($model -match '(?i)claude') { continue }
                                $inT = & $toLong $obj["input_tokens"]
                                $crT = & $toLong $obj["cache_read_tokens"]
                                $outT = & $toLong $obj["output_tokens"]
                                if (($inT + $crT + $outT) -le 0L) { continue }
                                $tsStr = if ($obj["created_at"]) { [string]$obj["created_at"] } elseif ($obj["timestamp"]) { [string]$obj["timestamp"] } else { "" }
                                if (-not $tsStr) { continue }
                                $tsDt = [datetime]::MinValue
                                if (-not [datetime]::TryParse($tsStr, [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$tsDt)) { continue }
                                $tsEpoch = ([DateTimeOffset]$tsDt.ToUniversalTime()).ToUnixTimeSeconds()
                                if ($tsEpoch -lt $pruneCutoffEpoch) { continue }
                                $stepKey = if ($null -ne $obj["step_index"]) { [string]$obj["step_index"] } else { ("{0}_{1}" -f $tsEpoch, $lineSeq) }
                                $entry.msgs[$stepKey] = @{ ts = $tsEpoch; m = $model; i = $inT; cr = $crT; o = $outT }
                            }
                            $entry.offset = $newOffset
                        }
                    }
                }
                $entry.size = $actualLen
                $entry.mtime = $fMtime
                $dirty = $true
            } catch {
            } finally {
                if ($fs) { $fs.Dispose() }
            }
        }
    }

    $deadKeys = New-Object System.Collections.Generic.List[string]
    foreach ($fk in $cacheFiles.Keys) {
        $msgs = $cacheFiles[$fk].msgs
        $oldKeys = New-Object System.Collections.Generic.List[string]
        foreach ($mk in $msgs.Keys) {
            if ($msgs[$mk].ts -lt $pruneCutoffEpoch) { $oldKeys.Add([string]$mk) }
        }
        foreach ($ok in $oldKeys) { $msgs.Remove($ok); $dirty = $true }
        if ($msgs.Count -eq 0 -and (-not $seenKeys.ContainsKey($fk))) { $deadKeys.Add([string]$fk) }
    }
    foreach ($dk in $deadKeys) { $cacheFiles.Remove($dk); $dirty = $true }

    if ($dirty -and $CacheFile) {
        $payload = @{ version = 1; files = $cacheFiles }
        $json = $js.Serialize($payload)
        Write-AtomicViewerJsonFile $CacheFile $json
    }
    if ($CacheFile -and (Test-Path -LiteralPath $CacheFile -PathType Leaf)) {
        $fiAfter = Get-Item -LiteralPath $CacheFile -ErrorAction SilentlyContinue
        if ($null -ne $fiAfter) {
            if ($null -eq $script:AgyWindowDiskCache) { $script:AgyWindowDiskCache = @{} }
            Set-BoundedHashtableEntry $script:AgyWindowDiskCache $diskKey @{
                Length = [long]$fiAfter.Length
                Ticks  = [long]$fiAfter.LastWriteTimeUtc.Ticks
                Files  = $cacheFiles
            } 4
        }
    }

    $cntAll = 0
    foreach ($fk in $cacheFiles.Keys) { $cntAll += $cacheFiles[$fk].msgs.Count }
    if ($cntAll -eq 0) { return @() }
    $tsKeys = New-Object long[] $cntAll
    $msgArr = New-Object object[] $cntAll
    $wi = 0
    foreach ($fk in $cacheFiles.Keys) {
        foreach ($mv in $cacheFiles[$fk].msgs.Values) {
            $tsKeys[$wi] = [long]$mv.ts
            $msgArr[$wi] = $mv
            $wi++
        }
    }
    [System.Array]::Sort([System.Array]$tsKeys, [System.Array]$msgArr)
    return $msgArr
}

function Get-AgyTaskEstimatesInternal([string]$DbPath, [string]$RuntimeDir = "", [datetime]$NowUtc = [datetime]::MinValue, $AgyBrainDirs = $null) {
    $emptyRes = @{ Estimates = @{}; Latest = [ordered]@{}; Stamp = "" }
    if (-not $DbPath -or -not (Test-Path -LiteralPath $DbPath -PathType Leaf)) { return $emptyRes }
    if (-not (Get-Command Open-AgyDb -ErrorAction SilentlyContinue)) { return $emptyRes }

    if ($RuntimeDir) {
        Ensure-UsageHistoryLoadedAndSeeded $RuntimeDir $DbPath
    } elseif (-not (Get-Command Get-SessionsRatio -ErrorAction SilentlyContinue)) {
        $cands = @(
            (Join-Path $PSScriptRoot "usage-history.ps1"),
            (Join-Path $env:USERPROFILE ".samjil\delegate-agy\scripts\sub\usage-history.ps1")
        )
        foreach ($c in $cands) {
            if ($c -and (Test-Path -LiteralPath $c -PathType Leaf)) {
                try { . $c; break } catch {}
            }
        }
    }

    $parseUtcIso = {
        param([string]$s)
        if (-not $s) { return $null }
        $dt = [datetime]::MinValue
        $st = [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal
        if ([datetime]::TryParse($s, [System.Globalization.CultureInfo]::InvariantCulture, $st, [ref]$dt)) {
            return $dt.ToUniversalTime()
        }
        return $null
    }

    $parseTaskFinishUtc = {
        param([string]$s, $fallbackUtc = $null)
        if ($s) {
            $dt = [datetime]::MinValue
            if ($s -match '(Z|[+-]\d{2}:?\d{2})$') {
                $st = [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal
                if ([datetime]::TryParse($s, [System.Globalization.CultureInfo]::InvariantCulture, $st, [ref]$dt)) {
                    return $dt.ToUniversalTime()
                }
            } else {
                if ([datetime]::TryParse($s, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeLocal, [ref]$dt)) {
                    return $dt.ToUniversalTime()
                }
            }
        }
        return $fallbackUtc
    }

    $nowUtcVal = $null
    if ($NowUtc -ne [datetime]::MinValue) {
        $nowUtcVal = if ($NowUtc.Kind -eq [System.DateTimeKind]::Unspecified) {
            [datetime]::SpecifyKind($NowUtc, [System.DateTimeKind]::Utc)
        } else {
            $NowUtc.ToUniversalTime()
        }
    }
    $costCfg = (Get-AgyQuotaCostConfig)
    $histStamp = if ($RuntimeDir -and (Get-Command Get-UsageHistoryStamp -ErrorAction SilentlyContinue)) { Get-UsageHistoryStamp $RuntimeDir } else { "" }
    $agyQuotaFile = if ($RuntimeDir) { Join-Path $RuntimeDir "agy-quota.json" } else { "" }
    $agyQuotaStamp = ""
    if ($agyQuotaFile -and (Test-Path -LiteralPath $agyQuotaFile -PathType Leaf)) {
        $qfi = Get-Item -LiteralPath $agyQuotaFile -ErrorAction SilentlyContinue
        if ($null -ne $qfi) { $agyQuotaStamp = "{0}|{1}" -f [long]$qfi.Length, [long]$qfi.LastWriteTimeUtc.Ticks }
    }
    $resolvedBrainDirs = @(Resolve-AgyBrainDirs $RuntimeDir $AgyBrainDirs)
    $brainDirKey = ($resolvedBrainDirs | ForEach-Object { $_.ToLowerInvariant() }) -join ";"
    $brainStamp = ""
    if ($resolvedBrainDirs.Count -gt 0) {
        $latestBrTick = 0L
        $brCnt = 0
        $brBaseNow = if ($null -ne $nowUtcVal) { $nowUtcVal } else { [datetime]::UtcNow }
        $brCutUtc = $brBaseNow.AddDays(-16)
        foreach ($bd in $resolvedBrainDirs) {
            foreach ($cd in @(Get-ChildItem -LiteralPath $bd -Directory -ErrorAction SilentlyContinue)) {
                $tp = Join-Path $cd.FullName ".system_generated\logs\transcript.jsonl"
                if (-not (Test-Path -LiteralPath $tp -PathType Leaf)) { continue }
                $bfi = Get-Item -LiteralPath $tp -ErrorAction SilentlyContinue
                if ($null -eq $bfi -or $bfi.LastWriteTimeUtc -lt $brCutUtc) { continue }
                $brCnt++
                $tk = [long]$bfi.LastWriteTimeUtc.Ticks
                if ($tk -gt $latestBrTick) { $latestBrTick = $tk }
            }
        }
        $brainStamp = "{0}|{1}" -f $brCnt, $latestBrTick
    }
    $dirKey = if ($RuntimeDir) { try { [System.IO.Path]::GetFullPath($RuntimeDir).ToLowerInvariant() } catch { $RuntimeDir.ToLowerInvariant() } } else { "" }
    $cacheKey = "{0}|{1}|{2}" -f ([System.IO.Path]::GetFullPath($DbPath).ToLowerInvariant()), $dirKey, $brainDirKey

    $db = $null
    $qRows = @()
    $taskRows = @()
    $modelsByTid = @{}
    try {
        $db = Open-AgyDb $DbPath
        $sRows = @($db.Query(
            "SELECT (SELECT COUNT(*) FROM task_quota) AS qn, (SELECT MAX(measured_at) FROM task_quota) AS qm, (SELECT COUNT(*) FROM tasks) AS tn, (SELECT MAX(timestamp) FROM tasks) AS tm, (SELECT COUNT(*) FROM task_models) AS mn",
            $null
        ))
        $cnt = if ($sRows.Count -gt 0) { [int64]$sRows[0]["qn"] } else { 0L }
        $maxAt = if ($sRows.Count -gt 0 -and $null -ne $sRows[0]["qm"]) { [string]$sRows[0]["qm"] } else { "" }
        $tCnt = if ($sRows.Count -gt 0) { [int64]$sRows[0]["tn"] } else { 0L }
        $tMaxTs = if ($sRows.Count -gt 0 -and $null -ne $sRows[0]["tm"]) { [string]$sRows[0]["tm"] } else { "" }
        $mCnt = if ($sRows.Count -gt 0) { [int64]$sRows[0]["mn"] } else { 0L }
        $nowKey = if ($null -ne $nowUtcVal) { $nowUtcVal.ToString("yyyy-MM-ddTHH:mm") } else { "" }
        $stamp = "{0}|{1}|{2}|{3}|{4}|{5}|{6}|{7}|{8}|{9}" -f $cnt, $maxAt, $tCnt, $tMaxTs, $mCnt, $histStamp, $agyQuotaStamp, $brainStamp, $costCfg.Stamp, $nowKey

        if ($script:AgyTaskEstimatesCache.ContainsKey($cacheKey)) {
            $cached = $script:AgyTaskEstimatesCache.Item($cacheKey)
            if ($cached -and $cached.Stamp -eq $stamp) {
                return $cached
            }
        }

        if ($cnt -eq 0 -and $resolvedBrainDirs.Count -eq 0) {
            $res0 = @{ Estimates = @{}; Latest = [ordered]@{}; Timeline = @(); WeekGroups = @(); Basis = @{ five_points = 0; week_points = 0; sessions_five_points = 0 }; Stamp = $stamp }
            Set-BoundedHashtableEntry $script:AgyTaskEstimatesCache $cacheKey $res0 4
            return $res0
        }

        if ($cnt -gt 0) {
            $qRows = @($db.Query(
                "SELECT task_id, measured_at, five_used, five_reset, week_used, week_reset, concurrent FROM task_quota ORDER BY measured_at ASC, rowid ASC",
                $null
            ))
        }

        $earliestUtc = $null
        foreach ($r in $qRows) {
            $mDt = & $parseUtcIso ([string]$r["measured_at"])
            if ($null -ne $mDt) {
                $d15 = $mDt.AddDays(-15)
                if ($null -eq $earliestUtc -or $d15 -lt $earliestUtc) { $earliestUtc = $d15 }
            }
            foreach ($pair in @(@{ col = "five_reset"; hours = 5 }, @{ col = "week_reset"; hours = 168 })) {
                $rawR = if ($null -ne $r[$pair.col]) { [string]$r[$pair.col] } else { "" }
                if (-not $rawR) { continue }
                $rUtc = & $parseUtcIso $rawR
                if ($null -eq $rUtc) { continue }
                $wStart = $rUtc.AddHours(-$pair.hours).AddDays(-1)
                if ($null -eq $earliestUtc -or $wStart -lt $earliestUtc) { $earliestUtc = $wStart }
            }
        }

        if ($null -ne $earliestUtc) {
            $lowerBoundLocal = $earliestUtc.ToLocalTime().ToString("yyyy-MM-dd HH:mm:ss")
            $taskRows = @($db.Query(
                "SELECT task_id, timestamp, model, input_tokens, output_tokens, total_tokens, elapsed_sec, status, usage_basis, account FROM tasks WHERE timestamp IS NOT NULL AND timestamp <> '' AND timestamp >= ?",
                [object[]]@($lowerBoundLocal)
            ))
        } else {
            $taskRows = @($db.Query(
                "SELECT task_id, timestamp, model, input_tokens, output_tokens, total_tokens, elapsed_sec, status, usage_basis, account FROM tasks WHERE timestamp IS NOT NULL AND timestamp <> ''",
                $null
            ))
        }

        if (Get-Command Get-TaskModelsMap -ErrorAction SilentlyContinue) {
            $modelsByTid = (Get-TaskModelsMap $db)
        }
    } catch {
        return $emptyRes
    } finally {
        if ($db) { $db.Dispose() }
    }

    $quotaTaskIds = @{}
    foreach ($qr in $qRows) {
        $qTid = [string]$qr["task_id"]
        if ($qTid) { $quotaTaskIds[$qTid] = $true }
    }

    # 모든 agy 작업(실패·취소 포함)을 파싱한다. 겹침 판정과 비정상 종료 오염 구간 차단에 모두 필요하다.
    $agyTasks = New-Object System.Collections.ArrayList
    $taskById = @{}
    $tryDbl = {
        param($val)
        if ($null -eq $val -or ($val -is [bool])) { return @{ Ok = $false; Val = 0.0 } }
        $s = ([string]$val).Trim()
        if (-not $s) { return @{ Ok = $false; Val = 0.0 } }
        $d = 0.0
        if ([double]::TryParse($s, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$d)) {
            if (-not [double]::IsNaN($d) -and -not [double]::IsInfinity($d)) {
                return @{ Ok = $true; Val = $d }
            }
        }
        return @{ Ok = $false; Val = 0.0 }
    }

    foreach ($tr in $taskRows) {
        $tid = [string]$tr["task_id"]
        if (-not $tid) { continue }
        $trAcct = if ($null -ne $tr["account"] -and [string]$tr["account"] -ne "") { ([string]$tr["account"]).Trim().ToLowerInvariant() } else { "primary" }
        if ($trAcct -ne "primary") { continue }
        $mdl = if ($null -ne $tr["model"]) { [string]$tr["model"] } else { "" }
        $status = if ($null -ne $tr["status"]) { ([string]$tr["status"]).Trim() } else { "" }
        if ($mdl -match '(?i)claude') { continue }
        if ($mdl) {
            if ($mdl -notmatch '(?i)gemini|orchestrator') { continue }
        } else {
            if ($status -ieq 'OK' -and -not $quotaTaskIds.ContainsKey($tid)) { continue }
        }

        $tsStr = if ($null -ne $tr["timestamp"]) { [string]$tr["timestamp"] } else { "" }
        $finUtc = & $parseTaskFinishUtc $tsStr $null
        if ($null -eq $finUtc) { continue }
        $elRes = & $tryDbl $tr["elapsed_sec"]
        $elapsedSec = if ($elRes.Ok -and $elRes.Val -gt 0.0) { $elRes.Val } else { 0.0 }
        $startUtc = if ($elapsedSec -gt 0.0) { $finUtc.AddSeconds(-$elapsedSec) } else { $finUtc }

        $inRes = & $tryDbl $tr["input_tokens"]
        $outRes = & $tryDbl $tr["output_tokens"]
        $totRes = & $tryDbl $tr["total_tokens"]
        $inTok = if ($inRes.Ok -and $inRes.Val -gt 0.0) { $inRes.Val } else { 0.0 }
        $outTok = if ($outRes.Ok -and $outRes.Val -gt 0.0) { $outRes.Val } else { 0.0 }
        $hasInOut = (($inRes.Ok -or $outRes.Ok) -and ($inTok + $outTok -gt 0.0))
        $totTok = if ($totRes.Ok -and $totRes.Val -gt 0.0) { $totRes.Val } elseif ($hasInOut) { $inTok + $outTok } else { 0.0 }

        $basis = if ($null -ne $tr["usage_basis"]) { ([string]$tr["usage_basis"]).Trim().ToLowerInvariant() } else { "" }
        $tModels = if ($modelsByTid.ContainsKey($tid)) { @($modelsByTid[$tid]) } else { @() }
        $cacheSum = 0.0
        foreach ($tm in $tModels) {
            if ($null -eq $tm) { continue }
            $caRes = & $tryDbl $tm.cache
            if ($caRes.Ok -and $caRes.Val -gt 0.0) { $cacheSum += $caRes.Val }
        }
        $rawTok = $totTok + $cacheSum

        $tInfo = @{
            TaskId       = $tid
            Model        = $mdl
            Status       = $status
            Basis        = $basis
            FinUtc       = $finUtc
            StartUtc     = $startUtc
            ElapsedSec   = $elapsedSec
            InputTokens  = $inTok
            OutputTokens = $outTok
            HasInOut     = $hasInOut
            TotalTokens  = $totTok
            RawTokens    = $rawTok
        }
        $costUnits = if ($totTok -gt 0.0) { Get-AgyTaskCostUnits $tInfo $tModels $costCfg } else { 0.0 }
        $isCleanTask = ($status -ieq 'OK') -and ($totTok -gt 0.0) -and ($costUnits -gt 0.0) -and ($basis -notin @('cumulative', 'delta*'))

        $tObj = [pscustomobject]@{
            TaskId      = $tid
            Model       = $mdl
            Status      = $status
            Basis       = $basis
            FinUtc      = $finUtc
            StartUtc    = $startUtc
            TotalTokens = $totTok
            RawTokens   = $rawTok
            CostUnits   = $costUnits
            IsCleanTask = $isCleanTask
        }
        $taskById[$tid] = $tObj
        [void]$agyTasks.Add($tObj)
    }

    # task_quota 목록 정리
    $quotaList = New-Object System.Collections.ArrayList
    foreach ($r in $qRows) {
        $tid = [string]$r["task_id"]
        if (-not $tid) { continue }
        $mAtStr = if ($null -ne $r["measured_at"]) { [string]$r["measured_at"] } else { "" }
        $mAtUtc = & $parseUtcIso $mAtStr
        if ($null -eq $mAtUtc) { continue }

        $fUsed = $null
        if ($null -ne $r["five_used"]) { try { $fUsed = [double]$r["five_used"] } catch {} }
        $fResetUtc = if ($null -ne $r["five_reset"]) { & $parseUtcIso ([string]$r["five_reset"]) } else { $null }
        $wUsed = $null
        if ($null -ne $r["week_used"]) { try { $wUsed = [double]$r["week_used"] } catch {} }
        $wResetUtc = if ($null -ne $r["week_reset"]) { & $parseUtcIso ([string]$r["week_reset"]) } else { $null }
        $conc = if ($null -ne $r["concurrent"] -and [int]$r["concurrent"] -ne 0) { 1 } else { 0 }

        $tRec = if ($taskById.ContainsKey($tid)) { $taskById[$tid] } else { $null }
        $finUtc = if ($null -ne $tRec) { $tRec.FinUtc } else { $mAtUtc }

        [void]$quotaList.Add([pscustomobject]@{
            Idx          = $quotaList.Count
            TaskId       = $tid
            MatIso       = $mAtUtc.ToString("yyyy-MM-ddTHH:mm:ssZ")
            MatUtc       = $mAtUtc
            FinUtc       = $finUtc
            FiveUsed     = $fUsed
            FiveResetUtc = $fResetUtc
            WeekUsed     = $wUsed
            WeekResetUtc = $wResetUtc
            Concurrent   = $conc
            TaskCost     = if ($null -ne $tRec) { [double]$tRec.CostUnits } else { 0.0 }
            TaskTokens   = if ($null -ne $tRec) { [double]$tRec.TotalTokens } else { 0.0 }
        })
    }

    # task_quota · usage-history.jsonl · agy-quota.json 에서 Agy 사용률 체크포인트를 통합 수집하고 유령 0% 스파이크를 걸러낸다.
    $rawReadList = New-Object System.Collections.ArrayList
    foreach ($q in $quotaList) {
        if ($null -eq $q.FiveUsed -and $null -eq $q.WeekUsed) { continue }
        [void]$rawReadList.Add([pscustomobject]@{
            AtUtc        = $q.MatUtc
            AtIso        = $q.MatIso
            FiveUsed     = $q.FiveUsed
            FiveResetUtc = $q.FiveResetUtc
            WeekUsed     = $q.WeekUsed
            WeekResetUtc = $q.WeekResetUtc
            Priority     = 1
        })
    }
    if ($RuntimeDir -and (Get-Command Read-UsageHistoryIncremental -ErrorAction SilentlyContinue)) {
        foreach ($h in @(Read-UsageHistoryIncremental -RuntimeDir $RuntimeDir -Src "agy")) {
            $hAt = & $parseUtcIso ([string]$h.at)
            $hFr = & $parseUtcIso ([string]$h.five_reset)
            $hWr = & $parseUtcIso ([string]$h.week_reset)
            if ($null -eq $hAt -or $null -eq $hFr -or $null -eq $hWr) { continue }
            [void]$rawReadList.Add([pscustomobject]@{
                AtUtc        = $hAt
                AtIso        = $hAt.ToString("yyyy-MM-ddTHH:mm:ssZ")
                FiveUsed     = [double]$h.five
                FiveResetUtc = $hFr
                WeekUsed     = [double]$h.week
                WeekResetUtc = $hWr
                Priority     = 0
            })
        }
    }
    $aqSnap = Read-AgyQuotaCacheFile $agyQuotaFile
    if ($null -ne $aqSnap -and $aqSnap.Contains("checked_at")) {
        $aqAt = & $parseUtcIso ([string]$aqSnap.checked_at)
        if ($null -ne $aqAt) {
            $aqF = if ($aqSnap.Contains("five_used")) { [double]$aqSnap.five_used } else { $null }
            $aqFr = if ($aqSnap.Contains("five_reset") -and $aqSnap.five_reset) { & $parseUtcIso ([string]$aqSnap.five_reset) } else { $null }
            $aqW = if ($aqSnap.Contains("week_used")) { [double]$aqSnap.week_used } else { $null }
            $aqWr = if ($aqSnap.Contains("week_reset") -and $aqSnap.week_reset) { & $parseUtcIso ([string]$aqSnap.week_reset) } else { $null }
            if ($null -ne $aqF -or $null -ne $aqW) {
                [void]$rawReadList.Add([pscustomobject]@{
                    AtUtc        = $aqAt
                    AtIso        = $aqAt.ToString("yyyy-MM-ddTHH:mm:ssZ")
                    FiveUsed     = $aqF
                    FiveResetUtc = $aqFr
                    WeekUsed     = $aqW
                    WeekResetUtc = $aqWr
                    Priority     = 2
                })
            }
        }
    }

    if ($quotaList.Count -eq 0 -and $rawReadList.Count -lt 2) {
        $res0 = @{ Estimates = @{}; Latest = [ordered]@{}; Timeline = @(); WeekGroups = @(); Basis = @{ five_points = 0; week_points = 0; sessions_five_points = 0 }; Stamp = $stamp }
        Set-BoundedHashtableEntry $script:AgyTaskEstimatesCache $cacheKey $res0 4
        return $res0
    }

    # 시간순 정렬 · 근접 중복(2초 이내 동일 값) 제거 · 활성 창 중간 유령 0% 필터링
    $sortedRawReads = @($rawReadList.ToArray() | Sort-Object AtUtc, Priority)
    $dedupReads = New-Object System.Collections.ArrayList
    foreach ($rd in $sortedRawReads) {
        $mergedDup = $false
        if ($dedupReads.Count -gt 0) {
            $prevRd = $dedupReads[$dedupReads.Count - 1]
            if ([math]::Abs(($rd.AtUtc - $prevRd.AtUtc).TotalSeconds) -le 2.0) {
                $fSame = ($null -eq $rd.FiveUsed -and $null -eq $prevRd.FiveUsed) -or ($null -ne $rd.FiveUsed -and $null -ne $prevRd.FiveUsed -and [math]::Round($rd.FiveUsed, [System.MidpointRounding]::AwayFromZero) -eq [math]::Round($prevRd.FiveUsed, [System.MidpointRounding]::AwayFromZero))
                $wSame = ($null -eq $rd.WeekUsed -and $null -eq $prevRd.WeekUsed) -or ($null -ne $rd.WeekUsed -and $null -ne $prevRd.WeekUsed -and [math]::Round($rd.WeekUsed, [System.MidpointRounding]::AwayFromZero) -eq [math]::Round($prevRd.WeekUsed, [System.MidpointRounding]::AwayFromZero))
                if ($fSame -and $wSame) {
                    if ($rd.Priority -gt $prevRd.Priority) { $dedupReads[$dedupReads.Count - 1] = $rd }
                    $mergedDup = $true
                }
            }
        }
        if (-not $mergedDup) { [void]$dedupReads.Add($rd) }
    }

    $allReadings = @($dedupReads.ToArray())
    if ($allReadings.Count -ge 2 -and (Get-Command Remove-UsageHistoryPhantomZeros -ErrorAction SilentlyContinue)) {
        $wrapForFilter = New-Object System.Collections.ArrayList
        foreach ($rd in $allReadings) {
            if ($null -eq $rd.FiveUsed -or $null -eq $rd.FiveResetUtc -or $null -eq $rd.WeekUsed -or $null -eq $rd.WeekResetUtc) {
                [void]$wrapForFilter.Add([pscustomobject]@{
                    AtUtc = $rd.AtUtc; FiveResetUtc = [datetime]::MinValue; WeekResetUtc = [datetime]::MinValue
                    Item = @{ five = -1; week = -1; raw = $rd }
                })
            } else {
                [void]$wrapForFilter.Add([pscustomobject]@{
                    AtUtc = $rd.AtUtc; FiveResetUtc = $rd.FiveResetUtc; WeekResetUtc = $rd.WeekResetUtc
                    Item = @{
                        five = [int][math]::Round($rd.FiveUsed, [System.MidpointRounding]::AwayFromZero)
                        week = [int][math]::Round($rd.WeekUsed, [System.MidpointRounding]::AwayFromZero)
                        raw  = $rd
                    }
                })
            }
        }
        $allReadings = @(Remove-UsageHistoryPhantomZeros $wrapForFilter | ForEach-Object { $_.Item.raw })
    }

    # Get-SessionsRatio 용 이력 표본 생성 (중복 서명 제거, 사전 파싱·정렬 상태 유지)
    $mergedHistList = New-Object System.Collections.ArrayList
    $prevSig = ""
    $mhIdx = 0
    foreach ($rd in $allReadings) {
        if ($null -eq $rd.FiveUsed -or $null -eq $rd.FiveResetUtc -or $null -eq $rd.WeekUsed -or $null -eq $rd.WeekResetUtc) { continue }
        $fInt = [int][math]::Round($rd.FiveUsed, [System.MidpointRounding]::AwayFromZero)
        $wInt = [int][math]::Round($rd.WeekUsed, [System.MidpointRounding]::AwayFromZero)
        $sig = "{0}|{1}|{2}|{3}" -f $fInt, $rd.FiveResetUtc.Ticks, $wInt, $rd.WeekResetUtc.Ticks
        if ($sig -eq $prevSig) { continue }
        $prevSig = $sig
        [void]$mergedHistList.Add([pscustomobject]@{
            Idx          = $mhIdx
            AtUtc        = $rd.AtUtc
            Five         = $fInt
            FiveResetUtc = $rd.FiveResetUtc
            Week         = $wInt
            WeekResetUtc = $rd.WeekResetUtc
        })
        $mhIdx++
    }
    $histSamples = @($mergedHistList.ToArray())

    # 1.2.1 정지 체크포인트 선별: concurrent==0 이고 다른 agy 작업(실패·취소 포함)의 [start-5s, fin+5s]가 [fin, mat] 와 겹치지 않아야 함
    $quiescent = New-Object System.Collections.ArrayList
    foreach ($q in $quotaList) {
        if ($q.Concurrent -ne 0) { continue }
        $measStart = if ($q.FinUtc -lt $q.MatUtc) { $q.FinUtc } else { $q.MatUtc }
        $measEnd = if ($q.FinUtc -gt $q.MatUtc) { $q.FinUtc } else { $q.MatUtc }
        $overlaps = $false
        foreach ($t in $agyTasks) {
            if ($t.TaskId -eq $q.TaskId) { continue }
            if ($t.StartUtc.AddSeconds(-5) -le $measEnd -and $t.FinUtc.AddSeconds(5) -ge $measStart) {
                $overlaps = $true
                break
            }
        }
        if (-not $overlaps) {
            [void]$quiescent.Add($q)
        }
    }

    # 1.2.2 ~ 1.2.4 인접 정지 체크포인트 쌍 (a, b) 로 후보 클린 세그먼트를 구성한다
    $candidateSegs = New-Object System.Collections.ArrayList
    $segByEndIdx = @{}
    $hasSessCmd = [bool](Get-Command Get-SessionsRatio -ErrorAction SilentlyContinue)

    for ($qi = 1; $qi -lt $quiescent.Count; $qi++) {
        $a = $quiescent[$qi - 1]
        $b = $quiescent[$qi]

        $segTasks = New-Object System.Collections.ArrayList
        foreach ($t in $agyTasks) {
            if ($t.TaskId -eq $a.TaskId) { continue }
            if ($t.TaskId -eq $b.TaskId -or ($t.FinUtc -gt $a.FinUtc -and $t.FinUtc -le $b.FinUtc)) {
                [void]$segTasks.Add($t)
            }
        }
        if ($segTasks.Count -eq 0) { continue }

        $allClean = $true
        $segN = 0.0
        $segNNc = 0.0
        $segC = 0.0
        $minStartUtc = $null
        $aStartBound = $a.FinUtc.AddSeconds(-5)
        foreach ($st in $segTasks) {
            if (-not $st.IsCleanTask -or $st.StartUtc -lt $aStartBound) {
                $allClean = $false
                break
            }
            $segN += $st.RawTokens
            $segNNc += $st.TotalTokens
            $segC += $st.CostUnits
            if ($null -eq $minStartUtc -or $st.StartUtc -lt $minStartUtc) {
                $minStartUtc = $st.StartUtc
            }
        }
        if (-not $allClean -or $segN -le 0.0 -or $segC -le 0.0 -or $null -eq $minStartUtc) { continue }

        $idleMin = ($minStartUtc - $a.MatUtc).TotalMinutes
        $isSingle = ($segTasks.Count -eq 1)

        # 주간 적격 판정 (5시간 창과 독립)
        $hasWeek = $false
        $deltaW = 0.0
        $weekFrom = $null
        $weekTo = $null
        if ($null -ne $a.WeekUsed -and $null -ne $a.WeekResetUtc -and $null -ne $b.WeekUsed -and $null -ne $b.WeekResetUtc) {
            if ($a.WeekUsed -lt 100.0 -and $b.WeekUsed -lt 100.0 -and [math]::Abs(($b.WeekResetUtc - $a.WeekResetUtc).TotalSeconds) -le 120.0) {
                $dw = $b.WeekUsed - $a.WeekUsed
                if ($dw -ge 0.0) {
                    $hasWeek = $true
                    $deltaW = $dw
                    $weekFrom = $a.WeekUsed
                    $weekTo = $b.WeekUsed
                }
            }
        }

        # 5시간 적격 판정 (동일 창 또는 새 창 시작 합성 0% 앵커)
        $hasFive = $false
        $delta5 = 0.0
        $fiveFrom = $null
        $fiveTo = $null
        $isSyn5 = $false
        if ($null -ne $a.FiveUsed -and $null -ne $a.FiveResetUtc -and $null -ne $b.FiveUsed -and $null -ne $b.FiveResetUtc -and $b.FiveUsed -lt 100.0) {
            $frDiff = ($b.FiveResetUtc - $a.FiveResetUtc).TotalSeconds
            if ([math]::Abs($frDiff) -le 120.0) {
                if ($a.FiveUsed -lt 100.0) {
                    $d5 = $b.FiveUsed - $a.FiveUsed
                    if ($d5 -ge 0.0) {
                        $hasFive = $true
                        $delta5 = $d5
                        $fiveFrom = $a.FiveUsed
                        $fiveTo = $b.FiveUsed
                    }
                }
            } elseif ($frDiff -ge 17880.0 -and $frDiff -le 18120.0 -and $b.FiveUsed -ge 0.0) {
                $t0 = $b.FiveResetUtc.AddHours(-5)
                $afterT0 = ($minStartUtc -ge $t0)
                if ($afterT0) {
                    $preWindowTask = $false
                    foreach ($ot in $agyTasks) {
                        if ($ot.TaskId -eq $a.TaskId) { continue }
                        if ($ot.FinUtc -gt $a.FinUtc -and $ot.StartUtc -le $t0) {
                            $preWindowTask = $true
                            break
                        }
                    }
                    if (-not $preWindowTask) {
                        $nearReset = ((($t0 - $a.MatUtc).TotalMinutes -le 15.0) -and (($a.MatUtc - $t0).TotalSeconds -le 120.0))
                        $weekAligned = $false
                        if (-not $nearReset -and $hasWeek) {
                            $r0 = 4.0
                            if ($hasSessCmd) {
                                $rPre = (Get-SessionsRatio -Samples $histSamples -UntilUtc $b.MatUtc -MinWeekPoints 3 -MinFivePoints 1)
                                if ($null -ne $rPre -and $rPre.ratio -gt 0) { $r0 = [double]$rPre.ratio }
                            }
                            if ([math]::Abs(($deltaW * $r0) - $b.FiveUsed) -le 1.5) {
                                $weekAligned = $true
                            }
                        }
                        if ($nearReset -or $weekAligned) {
                            $hasFive = $true
                            $delta5 = $b.FiveUsed
                            $fiveFrom = 0.0
                            $fiveTo = $b.FiveUsed
                            $isSyn5 = $true
                        }
                    }
                }
            }
        }

        if (-not $hasFive -and -not $hasWeek) { continue }

        $segObj = [pscustomobject]@{
            EndQuotaIdx  = $b.Idx
            EndTaskId    = $b.TaskId
            EndMatUtc    = $b.MatUtc
            SegN         = $segN
            SegNNc       = $segNNc
            SegC         = $segC
            IdleMin      = $idleMin
            IsSingleTask = $isSingle
            HasFive      = $hasFive
            Delta5       = $delta5
            FiveFrom     = $fiveFrom
            FiveTo       = $fiveTo
            IsSyn5       = $isSyn5
            HasWeek      = $hasWeek
            DeltaW       = $deltaW
            WeekFrom     = $weekFrom
            WeekTo       = $weekTo
        }
        [void]$candidateSegs.Add($segObj)
        $segByEndIdx[$b.Idx] = $segObj
    }

    # 1.2.6 주 계정 Antigravity brain(Desktop + 서브에이전트 + CLI) 전수 토큰 스트림과 usage-history 체크포인트를 결합해
    # 위임(task_quota)이 없는 직접 세션에서도 5시간/주간 한도 분모가 실시간 보정되게 한다.
    $brainMsgArr = New-Object System.Collections.ArrayList
    $brainSegs = New-Object System.Collections.ArrayList
    if ($resolvedBrainDirs.Count -gt 0 -and $allReadings.Count -ge 2) {
        $effNowBr = if ($null -ne $nowUtcVal) { $nowUtcVal } else { [datetime]::UtcNow }
        $oldestBrStart = $allReadings[0].AtUtc
        foreach ($rd in $allReadings) {
            if ($null -ne $rd.FiveResetUtc) {
                $wsBr = $rd.FiveResetUtc.AddHours(-5)
                if ($wsBr -lt $oldestBrStart) { $oldestBrStart = $wsBr }
            }
        }
        $minBoundBr = $effNowBr.AddDays(-16)
        if ($oldestBrStart -lt $minBoundBr) { $oldestBrStart = $minBoundBr }
        $agyCacheFile = if ($RuntimeDir) { Join-Path $RuntimeDir "agy-window-cache.json" } else { "" }
        $rawBrMsgs = @(Get-AgyBrainMessages $resolvedBrainDirs $agyCacheFile $oldestBrStart $effNowBr)
        $brCacheW = [double]$costCfg.Cache
        $brOutW = [double]$costCfg.Output
        foreach ($gm in $rawBrMsgs) {
            $iV = [double][long]$gm.i
            $crV = [double][long]$gm.cr
            $oV = [double][long]$gm.o
            $nVal = $iV + $crV + $oV
            if ($nVal -le 0.0) { continue }
            $wM = Get-AgyModelCostWeight ([string]$gm.m) $costCfg
            $cVal = $wM * ($iV + ($brCacheW * $crV) + ($brOutW * $oV))
            if ($cVal -le 0.0) { continue }
            [void]$brainMsgArr.Add([pscustomobject]@{
                ts  = [long]$gm.ts
                n   = $nVal
                nNc = ($iV + $oV)
                c   = $cVal
            })
        }
    }

    if ($brainMsgArr.Count -gt 0 -and $allReadings.Count -ge 2) {
        $bmCount = $brainMsgArr.Count
        $bmStartHint = 0
        for ($ri = 1; $ri -lt $allReadings.Count; $ri++) {
            $a = $allReadings[$ri - 1]
            $b = $allReadings[$ri]
            if ($b.AtUtc -le $a.AtUtc) { continue }

            $aEpoch = ([DateTimeOffset]$a.AtUtc).ToUnixTimeSeconds()
            $bEpoch = ([DateTimeOffset]$b.AtUtc).ToUnixTimeSeconds()
            while ($bmStartHint -lt $bmCount -and $brainMsgArr[$bmStartHint].ts -le $aEpoch) { $bmStartHint++ }

            $hasWeek = $false
            $deltaW = 0.0
            if ($null -ne $a.WeekUsed -and $null -ne $a.WeekResetUtc -and $null -ne $b.WeekUsed -and $null -ne $b.WeekResetUtc) {
                if ($a.WeekUsed -lt 100.0 -and $b.WeekUsed -lt 100.0 -and [math]::Abs(($b.WeekResetUtc - $a.WeekResetUtc).TotalSeconds) -le 120.0) {
                    $dw = $b.WeekUsed - $a.WeekUsed
                    if ($dw -ge 0.0) {
                        $hasWeek = $true
                        $deltaW = $dw
                    }
                }
            }

            $hasFive = $false
            $delta5 = 0.0
            $segWinStartEpoch = $aEpoch
            if ($null -ne $a.FiveUsed -and $null -ne $a.FiveResetUtc -and $null -ne $b.FiveUsed -and $null -ne $b.FiveResetUtc -and $b.FiveUsed -lt 100.0) {
                $frDiff = ($b.FiveResetUtc - $a.FiveResetUtc).TotalSeconds
                if ([math]::Abs($frDiff) -le 120.0) {
                    if ($a.FiveUsed -lt 100.0) {
                        $d5 = $b.FiveUsed - $a.FiveUsed
                        if ($d5 -ge 0.0) {
                            $hasFive = $true
                            $delta5 = $d5
                        }
                    }
                } elseif ($frDiff -ge 17880.0 -and $b.FiveUsed -ge 0.0) {
                    $t0 = $b.FiveResetUtc.AddHours(-5)
                    if ($t0 -ge $a.AtUtc.AddSeconds(-120)) {
                        $t0Epoch = ([DateTimeOffset]$t0).ToUnixTimeSeconds()
                        $hasPreMsg = $false
                        for ($mi = $bmStartHint; $mi -lt $bmCount; $mi++) {
                            $mts = $brainMsgArr[$mi].ts
                            if ($mts -gt $bEpoch -or $mts -gt $t0Epoch) { break }
                            if ($mts -gt $aEpoch -and $mts -le $t0Epoch) { $hasPreMsg = $true; break }
                        }
                        if (-not $hasPreMsg) {
                            $nearReset = ((($t0 - $a.AtUtc).TotalMinutes -le 15.0) -and (($a.AtUtc - $t0).TotalSeconds -le 120.0))
                            $weekAligned = $false
                            if (-not $nearReset -and $hasWeek) {
                                $r0 = 4.0
                                if ($hasSessCmd) {
                                    $rPre = (Get-SessionsRatio -Samples $histSamples -UntilUtc $b.AtUtc -MinWeekPoints 3 -MinFivePoints 1)
                                    if ($null -ne $rPre -and $rPre.ratio -gt 0) { $r0 = [double]$rPre.ratio }
                                }
                                if ([math]::Abs(($deltaW * $r0) - $b.FiveUsed) -le 1.5) { $weekAligned = $true }
                            }
                            if ($nearReset -or $weekAligned) {
                                $hasFive = $true
                                $delta5 = $b.FiveUsed
                                if ($t0Epoch -gt $segWinStartEpoch) { $segWinStartEpoch = $t0Epoch }
                            }
                        }
                    }
                }
            }

            if (-not $hasFive -and -not $hasWeek) { continue }

            $segN = 0.0; $segNNc = 0.0; $segC = 0.0; $minMsgEpoch = 0L
            for ($mi = $bmStartHint; $mi -lt $bmCount; $mi++) {
                $mItem = $brainMsgArr[$mi]
                if ($mItem.ts -gt $bEpoch) { break }
                if ($mItem.ts -le $segWinStartEpoch) { continue }
                $segN += $mItem.n
                $segNNc += $mItem.nNc
                $segC += $mItem.c
                if ($minMsgEpoch -eq 0L -or $mItem.ts -lt $minMsgEpoch) { $minMsgEpoch = $mItem.ts }
            }
            if ($segN -le 0.0 -or $segC -le 0.0 -or $minMsgEpoch -le 0L) { continue }

            $minMsgUtc = [DateTimeOffset]::FromUnixTimeSeconds($minMsgEpoch).UtcDateTime
            $idleMin = ($minMsgUtc - $a.AtUtc).TotalMinutes
            [void]$brainSegs.Add([pscustomobject]@{
                EndQuotaIdx  = -1
                EndTaskId    = ""
                EndMatUtc    = $b.AtUtc
                SegN         = $segN
                SegNNc       = $segNNc
                SegC         = $segC
                IdleMin      = $idleMin
                IsSingleTask = $false
                HasFive      = $hasFive
                Delta5       = $delta5
                FiveFrom     = $a.FiveUsed
                FiveTo       = $b.FiveUsed
                IsSyn5       = $false
                HasWeek      = $hasWeek
                DeltaW       = $deltaW
                WeekFrom     = $a.WeekUsed
                WeekTo       = $b.WeekUsed
            })
        }
    }

    if ($brainSegs.Count -gt 0) {
        $earliestBrainUtc = [DateTimeOffset]::FromUnixTimeSeconds($brainMsgArr[0].ts).UtcDateTime
        $combinedSegs = New-Object System.Collections.ArrayList
        foreach ($tsg in $candidateSegs) {
            if ($tsg.EndMatUtc -lt $earliestBrainUtc) { [void]$combinedSegs.Add($tsg) }
        }
        foreach ($bsg in $brainSegs) { [void]$combinedSegs.Add($bsg) }
        $candidateSegs = New-Object System.Collections.ArrayList
        foreach ($cs in @($combinedSegs.ToArray() | Sort-Object EndMatUtc)) { [void]$candidateSegs.Add($cs) }
    }

    # 1.3 ~ 1.4, 4.1 ~ 4.3 각 작업 시점(measured_at)까지의 데이터만 사용해 결정적 추정치를 계산한다
    $evalAgyAtCutoff = {
        param([int]$MaxIdx, [datetime]$CutoffUtc)
        $winStart14 = $CutoffUtc.AddDays(-14)

        $cand5 = New-Object System.Collections.ArrayList
        $l0Samples = New-Object System.Collections.ArrayList
        foreach ($s in $candidateSegs) {
            if ($s.EndMatUtc -gt $CutoffUtc) { break }
            if ($MaxIdx -ge 0 -and $s.EndQuotaIdx -ge 0 -and $s.EndQuotaIdx -gt $MaxIdx) { continue }
            if ($s.EndMatUtc -lt $winStart14 -or -not $s.HasFive) { continue }
            [void]$cand5.Add($s)
            if ($s.Delta5 -ge 2.0) {
                [void]$l0Samples.Add((100.0 * $s.SegC / $s.Delta5))
            }
        }

        # 1.2.5 예비 단가 L0 및 외부 미기록 사용 이상치 게이트 (표본 3개 미만일 때는 소형 플랜도 받아들이되 명백한 외부 급등만 거름)
        $l0 = 2000000.0
        if ($l0Samples.Count -ge 3) {
            $sortedL0 = @($l0Samples.ToArray() | Sort-Object)
            $mid = [int][math]::Floor($sortedL0.Count / 2)
            if (($sortedL0.Count % 2) -eq 1) {
                $l0 = [double]$sortedL0[$mid]
            } else {
                $l0 = ([double]$sortedL0[$mid - 1] + [double]$sortedL0[$mid]) / 2.0
            }
            if ($l0 -le 0.0) { $l0 = 2000000.0 }
        } elseif ($l0Samples.Count -gt 0) {
            $plausibleL0 = @($l0Samples.ToArray() | Where-Object { [double]$_ -ge 500000.0 } | Sort-Object)
            if ($plausibleL0.Count -gt 0) {
                $mid = [int][math]::Floor($plausibleL0.Count / 2)
                if (($plausibleL0.Count % 2) -eq 1) {
                    $l0 = [double]$plausibleL0[$mid]
                } else {
                    $l0 = ([double]$plausibleL0[$mid - 1] + [double]$plausibleL0[$mid]) / 2.0
                }
            }
        }

        $clean5 = New-Object System.Collections.ArrayList
        $rejectedEndIdx = @{}
        $sumDelta5 = 0.0
        foreach ($s in $cand5) {
            $expD5 = 100.0 * $s.SegC / $l0
            $isOutlier = ((($s.Delta5 - 1.0) -gt [math]::Max((2.0 * $expD5), ($expD5 + 2.0))) -or ($s.IdleMin -gt 30.0 -and ($s.Delta5 - $expD5) -gt 1.5))
            if ($isOutlier) {
                if ($s.EndQuotaIdx -ge 0) { $rejectedEndIdx[$s.EndQuotaIdx] = $true }
                continue
            }
            [void]$clean5.Add($s)
            $sumDelta5 += $s.Delta5
        }

        $l5c = 0.0
        $l5raw = 0.0
        $l5rawNc = 0.0
        $fiveInitial = $false
        $fivePtsInt = [int][math]::Round($sumDelta5, [System.MidpointRounding]::AwayFromZero)
        if ($sumDelta5 -ge 10.0) {
            $sumWC = 0.0
            $sumWN = 0.0
            $sumWNNc = 0.0
            $sumWD5 = 0.0
            foreach ($s in $clean5) {
                $ageDays = [math]::Max(0.0, ($CutoffUtc - $s.EndMatUtc).TotalDays)
                $g = [math]::Pow(2.0, -($ageDays / 7.0))
                $sumWC += ($g * $s.SegC)
                $sumWN += ($g * $s.SegN)
                $sumWNNc += ($g * $(if ($null -ne $s.SegNNc) { [double]$s.SegNNc } else { 0.0 }))
                $sumWD5 += ($g * $s.Delta5)
            }
            if ($sumWD5 -gt 0.0 -and $sumWC -gt 0.0 -and $sumWN -gt 0.0) {
                $l5c = 100.0 * $sumWC / $sumWD5
                $l5raw = 100.0 * $sumWN / $sumWD5
                $l5rawNc = if ($sumWNNc -gt 0.0) { 100.0 * $sumWNNc / $sumWD5 } else { 0.0 }
                $fiveInitial = ($sumDelta5 -lt 20.0)
            }
        }

        $sess = $null
        if ($hasSessCmd) {
            $sess = (Get-SessionsRatio -Samples $histSamples -UntilUtc $CutoffUtc -MinWeekPoints 5 -MinFivePoints 20)
        }

        $lwc = 0.0
        $lwraw = 0.0
        $lwrawNc = 0.0
        if ($l5c -gt 0.0 -and $null -ne $sess -and $sess.week_points -gt 0) {
            $rExact = [double]$sess.five_points / [double]$sess.week_points
            if ($rExact -gt 0.0) {
                $lwc = $rExact * $l5c
                $lwraw = $rExact * $l5raw
                $lwrawNc = $rExact * $l5rawNc
            }
        }

        return @{
            L5C            = $l5c
            L5Raw          = $l5raw
            L5RawNc        = $l5rawNc
            FivePoints     = $fivePtsInt
            FiveInitial    = $fiveInitial
            LWC            = $lwc
            LWRaw          = $lwraw
            LWRawNc        = $lwrawNc
            Sessions       = $sess
            RejectedEndIdx = $rejectedEndIdx
        }
    }

    $rowResults = New-Object System.Collections.ArrayList
    foreach ($q in $quotaList) {
        $k = $q.Idx
        $ev = & $evalAgyAtCutoff $k $q.MatUtc
        $rejectedEndIdx = $ev.RejectedEndIdx
        $l5c = $ev.L5C
        $l5raw = $ev.L5Raw
        $l5rawNc = if ($null -ne $ev.L5RawNc) { [double]$ev.L5RawNc } else { 0.0 }
        $fivePtsInt = $ev.FivePoints
        $fiveInitial = $ev.FiveInitial
        $lwc = $ev.LWC
        $lwraw = $ev.LWRaw
        $lwrawNc = if ($null -ne $ev.LWRawNc) { [double]$ev.LWRawNc } else { 0.0 }
        $sess = $ev.Sessions

        $measured = $null
        if ($segByEndIdx.ContainsKey($k)) {
            $endSeg = $segByEndIdx[$k]
            if ($endSeg.IsSingleTask -and -not $rejectedEndIdx.ContainsKey($k)) {
                $mMap = [ordered]@{}
                if ($endSeg.HasFive) {
                    $mMap["five_delta"] = [int][math]::Round($endSeg.Delta5, [System.MidpointRounding]::AwayFromZero)
                    $mMap["five_from"] = [int][math]::Round($endSeg.FiveFrom, [System.MidpointRounding]::AwayFromZero)
                    $mMap["five_to"] = [int][math]::Round($endSeg.FiveTo, [System.MidpointRounding]::AwayFromZero)
                }
                if ($endSeg.HasWeek) {
                    $mMap["week_delta"] = [int][math]::Round($endSeg.DeltaW, [System.MidpointRounding]::AwayFromZero)
                    $mMap["week_from"] = [int][math]::Round($endSeg.WeekFrom, [System.MidpointRounding]::AwayFromZero)
                    $mMap["week_to"] = [int][math]::Round($endSeg.WeekTo, [System.MidpointRounding]::AwayFromZero)
                }
                if ($mMap.Count -gt 0) { $measured = $mMap }
            }
        }

        [void]$rowResults.Add([pscustomobject]@{
            Quota       = $q
            AtUtc       = $q.MatUtc
            AtIso       = $q.MatIso
            WeekResetUtc = $q.WeekResetUtc
            L5C         = $l5c
            L5Raw       = $l5raw
            L5RawNc     = $l5rawNc
            FivePoints  = $fivePtsInt
            FiveInitial = $fiveInitial
            LWC         = $lwc
            LWRaw       = $lwraw
            LWRawNc     = $lwrawNc
            Sessions    = $sess
            Measured    = $measured
        })
    }

    # 마지막 task_quota 이후의 클린 세그먼트 끝점(및 최신 체크포인트)만 타임라인에 추가해 직접 세션 턴이 최신 분모를 쓰도록 한다.
    if ($brainSegs.Count -gt 0 -and $allReadings.Count -gt 0) {
        $lastQMat = if ($quotaList.Count -gt 0) { $quotaList[$quotaList.Count - 1].MatUtc } else { [datetime]::MinValue }
        $segEndSet = @{}
        foreach ($bs in $brainSegs) {
            if ($bs.HasFive -or $bs.HasWeek) { $segEndSet[$bs.EndMatUtc.Ticks] = $true }
        }
        $lastRdAt = $allReadings[$allReadings.Count - 1].AtUtc
        foreach ($rd in $allReadings) {
            if ($rd.AtUtc -le $lastQMat) { continue }
            if ($null -ne $nowUtcVal -and $rd.AtUtc -gt $nowUtcVal) { break }
            if (-not $segEndSet.ContainsKey($rd.AtUtc.Ticks) -and $rd.AtUtc -ne $lastRdAt) { continue }
            $evRd = & $evalAgyAtCutoff -1 $rd.AtUtc
            [void]$rowResults.Add([pscustomobject]@{
                Quota        = $null
                AtUtc        = $rd.AtUtc
                AtIso        = $rd.AtIso
                WeekResetUtc = $rd.WeekResetUtc
                L5C          = $evRd.L5C
                L5Raw        = $evRd.L5Raw
                L5RawNc      = $(if ($null -ne $evRd.L5RawNc) { [double]$evRd.L5RawNc } else { 0.0 })
                FivePoints   = $evRd.FivePoints
                FiveInitial  = $evRd.FiveInitial
                LWC          = $evRd.LWC
                LWRaw        = $evRd.LWRaw
                LWRawNc      = $(if ($null -ne $evRd.LWRawNc) { [double]$evRd.LWRawNc } else { 0.0 })
                Sessions     = $evRd.Sessions
                Measured     = $null
            })
        }
    }

    # 3.7 같은 주간 창 안에서 임계치 미달 초기 카드를 해당 주간 창의 첫 수렴 추정치로 백필한다
    $weekGroups = New-Object System.Collections.ArrayList
    $curWg = $null
    $curWgReset = [datetime]::MinValue
    foreach ($rr in $rowResults) {
        $wr = $rr.WeekResetUtc
        if ($null -eq $wr) {
            [void]$weekGroups.Add(@($rr))
            $curWg = $null
            $curWgReset = [datetime]::MinValue
            continue
        }
        if ($null -eq $curWg -or [math]::Abs(($wr - $curWgReset).TotalSeconds) -gt 120.0) {
            $curWg = New-Object System.Collections.ArrayList
            [void]$weekGroups.Add($curWg)
            $curWgReset = $wr
        }
        [void]$curWg.Add($rr)
    }

    $estMap = @{}
    foreach ($wg in $weekGroups) {
        $first5 = $null
        $firstW = $null
        $firstS = $null
        foreach ($rr in $wg) {
            if ($null -eq $first5 -and $rr.L5C -gt 0.0) { $first5 = $rr }
            if ($null -eq $firstW -and $rr.LWC -gt 0.0) { $firstW = $rr }
            if ($null -eq $firstS -and $null -ne $rr.Sessions) { $firstS = $rr }
        }

        foreach ($rr in $wg) {
            $q = $rr.Quota
            if ($null -eq $q) { continue }
            $tid = $q.TaskId
            $cardEnt = [ordered]@{
                measured_at = $q.MatIso
                cost_units  = [math]::Round($q.TaskCost, 2)
            }

            if ($rr.L5C -gt 0.0) {
                $fh = [ordered]@{
                    est         = (Round-LimitEstimate $rr.L5Raw 3)
                    est_nocache = (Round-LimitEstimate ([double]$rr.L5RawNc) 3)
                    est_cost    = [long][math]::Round($rr.L5C, [System.MidpointRounding]::AwayFromZero)
                    five_points = [int]$rr.FivePoints
                }
                if ($null -ne $q.FiveUsed) { $fh["used_pct"] = [math]::Round($q.FiveUsed, 1) }
                if ($q.TaskCost -gt 0.0) { $fh["share_pct"] = [math]::Round((100.0 * $q.TaskCost / $rr.L5C), 2) }
                if ($rr.FiveInitial) { $fh["initial"] = $true }
                $cardEnt["five_hour"] = $fh
            } elseif ($null -ne $first5) {
                $fh = [ordered]@{
                    est          = (Round-LimitEstimate $first5.L5Raw 3)
                    est_nocache  = (Round-LimitEstimate ([double]$first5.L5RawNc) 3)
                    est_cost     = [long][math]::Round($first5.L5C, [System.MidpointRounding]::AwayFromZero)
                    five_points  = [int]$first5.FivePoints
                    stale        = $true
                    backfill     = $true
                    estimated_at = $first5.AtIso
                }
                if ($null -ne $q.FiveUsed) { $fh["used_pct"] = [math]::Round($q.FiveUsed, 1) }
                if ($q.TaskCost -gt 0.0) { $fh["share_pct"] = [math]::Round((100.0 * $q.TaskCost / $first5.L5C), 2) }
                if ($first5.FiveInitial) { $fh["initial"] = $true }
                $cardEnt["five_hour"] = $fh
            }

            $effSess = $null
            if ($rr.LWC -gt 0.0) {
                $wk = [ordered]@{
                    est         = (Round-LimitEstimate $rr.LWRaw 3)
                    est_nocache = (Round-LimitEstimate ([double]$rr.LWRawNc) 3)
                    est_cost    = [long][math]::Round($rr.LWC, [System.MidpointRounding]::AwayFromZero)
                }
                if ($null -ne $q.WeekUsed) { $wk["used_pct"] = [math]::Round($q.WeekUsed, 1) }
                if ($q.TaskCost -gt 0.0) { $wk["share_pct"] = [math]::Round((100.0 * $q.TaskCost / $rr.LWC), 2) }
                if ($rr.FiveInitial) { $wk["initial"] = $true }
                $cardEnt["weekly"] = $wk
                $effSess = $rr.Sessions
            } elseif ($null -ne $firstW) {
                $wk = [ordered]@{
                    est          = (Round-LimitEstimate $firstW.LWRaw 3)
                    est_nocache  = (Round-LimitEstimate ([double]$firstW.LWRawNc) 3)
                    est_cost     = [long][math]::Round($firstW.LWC, [System.MidpointRounding]::AwayFromZero)
                    stale        = $true
                    backfill     = $true
                    estimated_at = $firstW.AtIso
                }
                if ($null -ne $q.WeekUsed) { $wk["used_pct"] = [math]::Round($q.WeekUsed, 1) }
                if ($q.TaskCost -gt 0.0) { $wk["share_pct"] = [math]::Round((100.0 * $q.TaskCost / $firstW.LWC), 2) }
                if ($firstW.FiveInitial) { $wk["initial"] = $true }
                $cardEnt["weekly"] = $wk
                $effSess = $firstW.Sessions
            }

            if ($null -eq $effSess) {
                if ($null -ne $rr.Sessions) { $effSess = $rr.Sessions }
                elseif ($null -ne $firstS) { $effSess = $firstS.Sessions }
            }
            if ($null -ne $effSess) { $cardEnt["sessions"] = $effSess }
            if ($null -ne $rr.Measured) { $cardEnt["measured"] = $rr.Measured }

            $estMap[$tid] = $cardEnt
        }
    }

    # 실시간 최신 한도 추정치는 마지막 행의 비-백필(현재 시점 임계치 충족) 값만 사용한다 ($NowUtc 전달 시 14일 만료·리셋 시각을 함께 적용)
    $latest = [ordered]@{}
    $latestBasis = @{ five_points = 0; week_points = 0; sessions_five_points = 0 }
    $latestRd = $null
    if ($allReadings.Count -gt 0) {
        for ($ri = $allReadings.Count - 1; $ri -ge 0; $ri--) {
            if ($null -eq $nowUtcVal -or $allReadings[$ri].AtUtc -le $nowUtcVal) {
                $latestRd = $allReadings[$ri]
                break
            }
        }
    }
    if ($null -eq $latestRd -and $rowResults.Count -gt 0 -and $null -ne $rowResults[$rowResults.Count - 1].Quota) {
        $lq0 = $rowResults[$rowResults.Count - 1].Quota
        $latestRd = [pscustomobject]@{ AtUtc = $lq0.MatUtc; AtIso = $lq0.MatIso; FiveUsed = $lq0.FiveUsed; FiveResetUtc = $lq0.FiveResetUtc; WeekUsed = $lq0.WeekUsed; WeekResetUtc = $lq0.WeekResetUtc }
    }
    if ($null -ne $latestRd) {
        $lastRr = if ($rowResults.Count -gt 0) { $rowResults[$rowResults.Count - 1] } else { $null }
        $liveCutoff = if ($null -ne $nowUtcVal -and $nowUtcVal -ge $latestRd.AtUtc) { $nowUtcVal } else { $latestRd.AtUtc }
        $liveView = if ($null -ne $nowUtcVal -or $null -eq $lastRr -or $liveCutoff -gt $lastRr.AtUtc) { & $evalAgyAtCutoff -1 $liveCutoff } else { $lastRr }
        $latestBasis.five_points = [int]$liveView.FivePoints
        if ($liveView.Sessions) {
            $latestBasis.week_points = [int]$liveView.Sessions.week_points
            $latestBasis.sessions_five_points = [int]$liveView.Sessions.five_points
        } elseif ($hasSessCmd) {
            $unSess = (Get-SessionsRatio -Samples $histSamples -UntilUtc $liveCutoff -MinWeekPoints 1 -MinFivePoints 1)
            if ($null -ne $unSess) {
                $latestBasis.week_points = [int]$unSess.week_points
                $latestBasis.sessions_five_points = [int]$unSess.five_points
            }
        }
        $fiveNotExpired = ($null -eq $nowUtcVal) -or ($null -ne $latestRd.FiveResetUtc -and $latestRd.FiveResetUtc -gt $nowUtcVal)
        $weekNotExpired = ($null -eq $nowUtcVal) -or ($null -ne $latestRd.WeekResetUtc -and $latestRd.WeekResetUtc -gt $nowUtcVal)
        if ($liveView.L5C -gt 0.0) {
            $lfh = [ordered]@{
                est         = (Round-LimitEstimate $liveView.L5Raw 3)
                est_nocache = (Round-LimitEstimate ([double]$liveView.L5RawNc) 3)
                est_cost    = [long][math]::Round($liveView.L5C, [System.MidpointRounding]::AwayFromZero)
                five_points = [int]$liveView.FivePoints
            }
            if ($null -ne $latestRd.FiveUsed -and $fiveNotExpired) {
                $lfh["used_pct"] = [math]::Round($latestRd.FiveUsed, 1)
                if ($null -ne $latestRd.FiveResetUtc) { $lfh["resets_at"] = $latestRd.FiveResetUtc.ToString("yyyy-MM-ddTHH:mm:ssZ") }
            }
            if ($brainMsgArr.Count -gt 0 -and $fiveNotExpired -and $null -ne $latestRd.FiveResetUtc) {
                $winStartEp = ([DateTimeOffset]$latestRd.FiveResetUtc.AddHours(-5)).ToUnixTimeSeconds()
                $winEndEp = ([DateTimeOffset]$liveCutoff).ToUnixTimeSeconds()
                $readEndEp = [Math]::Min($winEndEp, ([DateTimeOffset]$latestRd.AtUtc).ToUnixTimeSeconds())
                $winCost = 0.0
                $winCostAtRead = 0.0
                foreach ($bm in $brainMsgArr) {
                    if ($bm.ts -gt $winEndEp) { break }
                    if ($bm.ts -ge $winStartEp) {
                        $winCost += $bm.c
                        if ($bm.ts -le $readEndEp) { $winCostAtRead += $bm.c }
                    }
                }
                if ($winCost -gt 0.0) {
                    $trPct = [math]::Round((100.0 * $winCost / $liveView.L5C), 1)
                    $lfh["window_tracked_pct"] = $trPct
                    if ($null -ne $latestRd.FiveUsed -and $latestRd.FiveUsed -ge 1.0) {
                        if ($winCostAtRead -gt 0.0) {
                            $trAtReadPct = [math]::Round((100.0 * $winCostAtRead / $liveView.L5C), 1)
                            $lfh["window_coverage_pct"] = [math]::Round((100.0 * $trAtReadPct / $latestRd.FiveUsed), 1)
                        } else {
                            $lfh["window_coverage_pct"] = 0.0
                        }
                    }
                }
            }
            if ($liveView.FiveInitial) { $lfh["initial"] = $true }
            $latest["five_hour"] = $lfh
        }
        if ($liveView.LWC -gt 0.0) {
            $lwk = [ordered]@{
                est         = (Round-LimitEstimate $liveView.LWRaw 3)
                est_nocache = (Round-LimitEstimate ([double]$liveView.LWRawNc) 3)
                est_cost    = [long][math]::Round($liveView.LWC, [System.MidpointRounding]::AwayFromZero)
            }
            if ($null -ne $latestRd.WeekUsed -and $weekNotExpired) {
                $lwk["used_pct"] = [math]::Round($latestRd.WeekUsed, 1)
                if ($null -ne $latestRd.WeekResetUtc) { $lwk["resets_at"] = $latestRd.WeekResetUtc.ToString("yyyy-MM-ddTHH:mm:ssZ") }
            }
            if ($liveView.FiveInitial) { $lwk["initial"] = $true }
            $latest["weekly"] = $lwk
        }
        if ($null -ne $liveView.Sessions) { $latest["sessions"] = $liveView.Sessions }

        # 마지막 타임라인 노드 이후 usage-history.jsonl 에 새 측정이 쌓여 같은 주간 창 안에서 주간·세션 추정치가 생겼으면 타임라인에도 반영한다
        $lastNodeAt = if ($null -ne $lastRr) { $lastRr.AtUtc } else { [datetime]::MinValue }
        if ($liveCutoff -gt $lastNodeAt -and $weekNotExpired -and ($liveView.LWC -gt 0.0 -or $null -ne $liveView.Sessions)) {
            $liveNode = [pscustomobject]@{
                Quota        = $(if ($null -ne $lastRr) { $lastRr.Quota } else { $null })
                AtUtc        = $liveCutoff
                AtIso        = $liveCutoff.ToString("yyyy-MM-ddTHH:mm:ssZ")
                WeekResetUtc = $latestRd.WeekResetUtc
                L5C          = $liveView.L5C
                L5Raw        = $liveView.L5Raw
                L5RawNc      = $(if ($null -ne $liveView.L5RawNc) { [double]$liveView.L5RawNc } else { 0.0 })
                FivePoints   = $liveView.FivePoints
                FiveInitial  = $liveView.FiveInitial
                LWC          = $liveView.LWC
                LWRaw        = $liveView.LWRaw
                LWRawNc      = $(if ($null -ne $liveView.LWRawNc) { [double]$liveView.LWRawNc } else { 0.0 })
                Sessions     = $liveView.Sessions
                Measured     = $null
            }
            [void]$rowResults.Add($liveNode)
            if ($weekGroups.Count -gt 0 -and $weekGroups[$weekGroups.Count - 1] -is [System.Collections.ArrayList]) {
                [void]$weekGroups[$weekGroups.Count - 1].Add($liveNode)
            }
        }
    }

    $res = @{
        Estimates  = $estMap
        Latest     = $latest
        Timeline   = @($rowResults.ToArray())
        WeekGroups = @($weekGroups.ToArray())
        Basis      = $latestBasis
        Stamp      = $stamp
    }
    Set-BoundedHashtableEntry $script:AgyTaskEstimatesCache $cacheKey $res 4
    return $res
}

# 특정 시점($RefUtc)에 유효한 한도 추정치를 타임라인 · 주간 그룹에서 조회한다(Claude · agy 공용).
# 해당 시점까지 임계치를 못 넘겼으면 같은 주간 창 안에서 임계치를 처음 넘긴 시점의 추정치(backfill=$true)를 돌려준다.
function Get-LimitsEstimateAtTime($Timeline, $WeekGroups, [datetime]$RefUtc) {
    $res = @{ five_hour = $null; weekly = $null; sessions = $null }
    if ($null -eq $Timeline -or @($Timeline).Count -eq 0) { return $res }
    $ref = $RefUtc.ToUniversalTime()
    $win14 = $ref.AddDays(-14)

    $rr = $null
    foreach ($item in @($Timeline)) {
        if ($item.AtUtc -gt $ref) { break }
        if ($item.AtUtc -ge $win14) { $rr = $item }
    }

    $matchWg = $null
    if ($null -ne $WeekGroups) {
        if ($null -ne $rr -and $null -ne $rr.WeekResetUtc) {
            foreach ($wg in @($WeekGroups)) {
                $wgArr = @($wg)
                if ($wgArr.Count -eq 0) { continue }
                $wr = $wgArr[0].WeekResetUtc
                if ($null -ne $wr -and [math]::Abs(($wr - $rr.WeekResetUtc).TotalSeconds) -le 120.0) {
                    $matchWg = $wgArr
                    break
                }
            }
        }
        if ($null -eq $matchWg) {
            foreach ($wg in @($WeekGroups)) {
                $wgArr = @($wg)
                if ($wgArr.Count -eq 0) { continue }
                $wr = $wgArr[0].WeekResetUtc
                if ($null -ne $wr -and $ref -ge $wr.AddDays(-7).AddSeconds(-120) -and $ref -le $wr.AddSeconds(120)) {
                    $matchWg = $wgArr
                    break
                }
            }
        }
    }

    $first5 = $null
    $firstW = $null
    $firstS = $null
    if ($null -ne $matchWg) {
        foreach ($x in $matchWg) {
            if ($null -eq $first5 -and $x.L5C -gt 0.0) { $first5 = $x }
            if ($null -eq $firstW -and $x.LWC -gt 0.0) { $firstW = $x }
            if ($null -eq $firstS -and $null -ne $x.Sessions) { $firstS = $x }
        }
    }

    if ($null -ne $rr -and $rr.L5C -gt 0.0) {
        $fh = [ordered]@{
            est         = (Round-LimitEstimate $rr.L5Raw 3)
            est_nocache = (Round-LimitEstimate ([double]$rr.L5RawNc) 3)
            est_cost    = [long][math]::Round($rr.L5C, [System.MidpointRounding]::AwayFromZero)
            five_points = [int]$rr.FivePoints
        }
        if ($rr.FiveInitial) { $fh["initial"] = $true }
        $res.five_hour = $fh
    } elseif ($null -ne $first5) {
        $fh = [ordered]@{
            est          = (Round-LimitEstimate $first5.L5Raw 3)
            est_nocache  = (Round-LimitEstimate ([double]$first5.L5RawNc) 3)
            est_cost     = [long][math]::Round($first5.L5C, [System.MidpointRounding]::AwayFromZero)
            five_points  = [int]$first5.FivePoints
            backfill     = $true
            estimated_at = $first5.AtIso
        }
        if ($first5.FiveInitial) { $fh["initial"] = $true }
        $res.five_hour = $fh
    }

    if ($null -ne $rr -and $rr.LWC -gt 0.0) {
        $wk = [ordered]@{
            est         = (Round-LimitEstimate $rr.LWRaw 3)
            est_nocache = (Round-LimitEstimate ([double]$rr.LWRawNc) 3)
            est_cost    = [long][math]::Round($rr.LWC, [System.MidpointRounding]::AwayFromZero)
        }
        if ($rr.FiveInitial) { $wk["initial"] = $true }
        $res.weekly = $wk
        $res.sessions = $rr.Sessions
    } elseif ($null -ne $firstW) {
        $wk = [ordered]@{
            est          = (Round-LimitEstimate $firstW.LWRaw 3)
            est_nocache  = (Round-LimitEstimate ([double]$firstW.LWRawNc) 3)
            est_cost     = [long][math]::Round($firstW.LWC, [System.MidpointRounding]::AwayFromZero)
            backfill     = $true
            estimated_at = $firstW.AtIso
        }
        if ($firstW.FiveInitial) { $wk["initial"] = $true }
        $res.weekly = $wk
        if ($null -ne $firstW.Sessions) {
            $sCopy = [ordered]@{}
            foreach ($sk in $firstW.Sessions.Keys) { $sCopy[$sk] = $firstW.Sessions[$sk] }
            $sCopy["backfill"] = $true
            $sCopy["estimated_at"] = $firstW.AtIso
            $res.sessions = $sCopy
        }
    }

    if ($null -eq $res.sessions) {
        if ($null -ne $rr -and $null -ne $rr.Sessions) {
            $res.sessions = $rr.Sessions
        } elseif ($null -ne $firstS -and $null -ne $firstS.Sessions) {
            $sCopy = [ordered]@{}
            foreach ($sk in $firstS.Sessions.Keys) { $sCopy[$sk] = $firstS.Sessions[$sk] }
            $sCopy["backfill"] = $true
            $sCopy["estimated_at"] = $firstS.AtIso
            $res.sessions = $sCopy
        }
    }

    return $res
}

# Claude 사용률 측정 이력(usage-history.jsonl + claude-limits.json)과 대화 기록(~/.claude/projects)으로
# agy 와 동일한 비용 가중 클린 세그먼트 기반 한도 추정치를 계산한다.
function Get-ClaudeLimitsEstimatesInternal([string]$RuntimeDir, [string]$ProjectsDir, [datetime]$NowUtc = [datetime]::MinValue) {
    $now = if ($NowUtc -eq [datetime]::MinValue) { [datetime]::UtcNow } else { $NowUtc.ToUniversalTime() }
    $emptyRes = @{
        Timeline   = @()
        WeekGroups = @()
        Latest     = [ordered]@{}
        Basis      = @{ five_points = 0; week_points = 0; sessions_five_points = 0 }
        Stamp      = ""
    }
    if (-not $RuntimeDir -and -not $ProjectsDir) { return $emptyRes }

    if ($RuntimeDir) {
        Ensure-UsageHistoryLoadedAndSeeded $RuntimeDir ""
    } elseif (-not (Get-Command Get-SessionsRatio -ErrorAction SilentlyContinue)) {
        $cands = @(
            (Join-Path $PSScriptRoot "usage-history.ps1"),
            (Join-Path $env:USERPROFILE ".samjil\delegate-agy\scripts\sub\usage-history.ps1")
        )
        foreach ($c in $cands) {
            if ($c -and (Test-Path -LiteralPath $c -PathType Leaf)) {
                try { . $c; break } catch {}
            }
        }
    }

    $costCfg = (Get-ClaudeQuotaCostConfig)
    $histStamp = if ($RuntimeDir -and (Get-Command Get-UsageHistoryStamp -ErrorAction SilentlyContinue)) { Get-UsageHistoryStamp $RuntimeDir } else { "" }
    $cLimitsFile = if ($RuntimeDir) { Join-Path $RuntimeDir "claude-limits.json" } else { "" }
    $limStamp = ""
    if ($cLimitsFile -and (Test-Path -LiteralPath $cLimitsFile -PathType Leaf)) {
        $fiLim = Get-Item -LiteralPath $cLimitsFile -ErrorAction SilentlyContinue
        if ($null -ne $fiLim) { $limStamp = ("{0}:{1}" -f [long]$fiLim.Length, [long]$fiLim.LastWriteTimeUtc.Ticks) }
    }
    $maxJsonlTicks = 0L
    if ($ProjectsDir -and (Test-Path -LiteralPath $ProjectsDir -PathType Container)) {
        foreach ($jf in @(Get-ChildItem -LiteralPath $ProjectsDir -Filter "*.jsonl" -Recurse -File -ErrorAction SilentlyContinue)) {
            if ([long]$jf.LastWriteTimeUtc.Ticks -gt $maxJsonlTicks) { $maxJsonlTicks = [long]$jf.LastWriteTimeUtc.Ticks }
        }
    }

    $dirKey = if ($RuntimeDir) { try { [System.IO.Path]::GetFullPath($RuntimeDir).ToLowerInvariant() } catch { $RuntimeDir.ToLowerInvariant() } } else { "" }
    $projKey = if ($ProjectsDir) { try { [System.IO.Path]::GetFullPath($ProjectsDir).ToLowerInvariant() } catch { $ProjectsDir.ToLowerInvariant() } } else { "" }
    $cacheKey = "{0}|{1}" -f $dirKey, $projKey
    $stamp = "{0}|{1}|{2}|{3}|{4}" -f $histStamp, $limStamp, $maxJsonlTicks, $costCfg.Stamp, $now.ToString("yyyy-MM-ddTHH:mm")
    if ($script:ClaudeLimitsEstimatesCache.ContainsKey($cacheKey)) {
        $cached = $script:ClaudeLimitsEstimatesCache.Item($cacheKey)
        if ($cached -and $cached.Stamp -eq $stamp) { return $cached }
    }

    $parseUtc = {
        param([string]$s)
        if (-not $s) { return $null }
        $dt = [datetime]::MinValue
        $st = [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal
        if ([datetime]::TryParse($s, [System.Globalization.CultureInfo]::InvariantCulture, $st, [ref]$dt)) {
            return $dt.ToUniversalTime()
        }
        return $null
    }

    $rawReadings = New-Object System.Collections.ArrayList
    if ($RuntimeDir -and (Get-Command Read-UsageHistoryIncremental -ErrorAction SilentlyContinue)) {
        foreach ($h in @(Read-UsageHistoryIncremental -RuntimeDir $RuntimeDir -Src "claude")) {
            $atDt = & $parseUtc ([string]$h.at)
            if ($null -eq $atDt) { continue }
            $frDt = & $parseUtc ([string]$h.five_reset)
            $wrDt = & $parseUtc ([string]$h.week_reset)
            [void]$rawReadings.Add([pscustomobject]@{
                AtUtc        = $atDt
                AtIso        = $atDt.ToString("yyyy-MM-ddTHH:mm:ssZ")
                FiveUsed     = [double]$h.five
                FiveResetUtc = $frDt
                WeekUsed     = [double]$h.week
                WeekResetUtc = $wrDt
            })
        }
    }

    $cSnap = Read-ClaudeLimitsFile $cLimitsFile
    if ($cSnap -and $cSnap.checked_at) {
        $cDt = & $parseUtc ([string]$cSnap.checked_at)
        if ($null -ne $cDt) {
            $fU = if ($cSnap.Contains("five_hour")) { [double]$cSnap.five_hour.used_pct } else { $null }
            $fR = if ($cSnap.Contains("five_hour") -and $cSnap.five_hour.Contains("resets_at")) { & $parseUtc ([string]$cSnap.five_hour.resets_at) } else { $null }
            $wU = if ($cSnap.Contains("seven_day")) { [double]$cSnap.seven_day.used_pct } else { $null }
            $wR = if ($cSnap.Contains("seven_day") -and $cSnap.seven_day.Contains("resets_at")) { & $parseUtc ([string]$cSnap.seven_day.resets_at) } else { $null }
            $dup = $false
            foreach ($ex in $rawReadings) {
                if ([math]::Abs(($ex.AtUtc - $cDt).TotalSeconds) -le 2.0) {
                    $fMatch = ($null -eq $fU) -or ([math]::Round($fU, [System.MidpointRounding]::AwayFromZero) -eq [math]::Round($ex.FiveUsed, [System.MidpointRounding]::AwayFromZero))
                    $wMatch = ($null -eq $wU) -or ([math]::Round($wU, [System.MidpointRounding]::AwayFromZero) -eq [math]::Round($ex.WeekUsed, [System.MidpointRounding]::AwayFromZero))
                    if ($fMatch -and $wMatch) { $dup = $true; break }
                }
            }
            if (-not $dup -and ($null -ne $fU -or $null -ne $wU)) {
                [void]$rawReadings.Add([pscustomobject]@{
                    AtUtc        = $cDt
                    AtIso        = $cDt.ToString("yyyy-MM-ddTHH:mm:ssZ")
                    FiveUsed     = $fU
                    FiveResetUtc = $fR
                    WeekUsed     = $wU
                    WeekResetUtc = $wR
                })
            }
        }
    }

    if ($rawReadings.Count -lt 2) {
        $res0 = @{
            Timeline   = @()
            WeekGroups = @()
            Latest     = [ordered]@{}
            Basis      = @{ five_points = 0; week_points = 0; sessions_five_points = 0 }
            Stamp      = $stamp
        }
        Set-BoundedHashtableEntry $script:ClaudeLimitsEstimatesCache $cacheKey $res0 4
        return $res0
    }

    $readingList = @($rawReadings.ToArray() | Sort-Object AtUtc)
    if ($readingList.Count -ge 2 -and (Get-Command Remove-UsageHistoryPhantomZeros -ErrorAction SilentlyContinue)) {
        $wrapForFilter = New-Object System.Collections.ArrayList
        foreach ($rd in $readingList) {
            if ($null -eq $rd.FiveUsed -or $null -eq $rd.FiveResetUtc -or $null -eq $rd.WeekUsed -or $null -eq $rd.WeekResetUtc) {
                [void]$wrapForFilter.Add([pscustomobject]@{
                    AtUtc = $rd.AtUtc; FiveResetUtc = [datetime]::MinValue; WeekResetUtc = [datetime]::MinValue
                    Item = @{ five = -1; week = -1; raw = $rd }
                })
            } else {
                [void]$wrapForFilter.Add([pscustomobject]@{
                    AtUtc = $rd.AtUtc; FiveResetUtc = $rd.FiveResetUtc; WeekResetUtc = $rd.WeekResetUtc
                    Item = @{
                        five = [int][math]::Round($rd.FiveUsed, [System.MidpointRounding]::AwayFromZero)
                        week = [int][math]::Round($rd.WeekUsed, [System.MidpointRounding]::AwayFromZero)
                        raw  = $rd
                    }
                })
            }
        }
        $readingList = @(Remove-UsageHistoryPhantomZeros $wrapForFilter | ForEach-Object { $_.Item.raw })
    }
    if ($readingList.Count -lt 2) {
        $res0 = @{
            Timeline   = @()
            WeekGroups = @()
            Latest     = [ordered]@{}
            Basis      = @{ five_points = 0; week_points = 0; sessions_five_points = 0 }
            Stamp      = $stamp
        }
        Set-BoundedHashtableEntry $script:ClaudeLimitsEstimatesCache $cacheKey $res0 4
        return $res0
    }
    $histList = New-Object System.Collections.ArrayList
    $prevSig = ""
    foreach ($rd in $readingList) {
        if ($null -eq $rd.FiveUsed -or $null -eq $rd.FiveResetUtc -or $null -eq $rd.WeekUsed -or $null -eq $rd.WeekResetUtc) { continue }
        $frIso = $rd.FiveResetUtc.ToString("yyyy-MM-ddTHH:mm:ssZ")
        $wrIso = $rd.WeekResetUtc.ToString("yyyy-MM-ddTHH:mm:ssZ")
        $fInt = [int][math]::Round($rd.FiveUsed, [System.MidpointRounding]::AwayFromZero)
        $wInt = [int][math]::Round($rd.WeekUsed, [System.MidpointRounding]::AwayFromZero)
        $sig = "{0}|{1}|{2}|{3}" -f $fInt, $frIso, $wInt, $wrIso
        if ($sig -eq $prevSig) { continue }
        $prevSig = $sig
        [void]$histList.Add([ordered]@{
            src        = "claude"
            at         = $rd.AtIso
            five       = $fInt
            five_reset = $frIso
            week       = $wInt
            week_reset = $wrIso
        })
    }
    $histSamples = @($histList.ToArray())

    $oldestStart = $readingList[0].AtUtc
    foreach ($rd in $readingList) {
        if ($null -ne $rd.FiveResetUtc) {
            $ws = $rd.FiveResetUtc.AddHours(-5)
            if ($ws -lt $oldestStart) { $oldestStart = $ws }
        }
    }
    $cCacheFile = if ($RuntimeDir) { Join-Path $RuntimeDir "claude-window-cache.json" } else { "" }
    $rawMsgs = @(Get-ClaudeTranscriptMessages $ProjectsDir $cCacheFile $oldestStart $now)
    $msgArr = New-Object System.Collections.ArrayList
    foreach ($gm in $rawMsgs) {
        $nVal = [double]([long]$gm.i + [long]$gm.cc + [long]$gm.cr + [long]$gm.o)
        if ($nVal -le 0.0) { continue }
        $nNcVal = [double]([long]$gm.i + [long]$gm.cc + [long]$gm.o)
        $cVal = Get-ClaudeMessageCostUnits $gm.m ([double]$gm.i) ([double]$gm.cc) ([double]$gm.cr) ([double]$gm.o) $costCfg ([double]$gm.c1)
        if ($cVal -le 0.0) { continue }
        [void]$msgArr.Add([pscustomobject]@{
            ts  = [long]$gm.ts
            n   = $nVal
            nNc = $nNcVal
            c   = $cVal
        })
    }

    $hasSessCmd = [bool](Get-Command Get-SessionsRatio -ErrorAction SilentlyContinue)
    $candidateSegs = New-Object System.Collections.ArrayList
    $mStartHint = 0
    $mCount = $msgArr.Count

    for ($ri = 1; $ri -lt $readingList.Count; $ri++) {
        $a = $readingList[$ri - 1]
        $b = $readingList[$ri]
        if ($b.AtUtc -le $a.AtUtc) { continue }

        $aEpoch = ([DateTimeOffset]$a.AtUtc).ToUnixTimeSeconds()
        $bEpoch = ([DateTimeOffset]$b.AtUtc).ToUnixTimeSeconds()
        while ($mStartHint -lt $mCount -and $msgArr[$mStartHint].ts -le $aEpoch) { $mStartHint++ }

        # 주간 적격 판정 (5시간 창과 독립)
        $hasWeek = $false
        $deltaW = 0.0
        if ($null -ne $a.WeekUsed -and $null -ne $a.WeekResetUtc -and $null -ne $b.WeekUsed -and $null -ne $b.WeekResetUtc) {
            if ($a.WeekUsed -lt 100.0 -and $b.WeekUsed -lt 100.0 -and [math]::Abs(($b.WeekResetUtc - $a.WeekResetUtc).TotalSeconds) -le 120.0) {
                $dw = $b.WeekUsed - $a.WeekUsed
                if ($dw -ge 0.0) {
                    $hasWeek = $true
                    $deltaW = $dw
                }
            }
        }

        # 5시간 적격 판정 (동일 창 또는 새 창 시작 합성 0% 앵커)
        $hasFive = $false
        $delta5 = 0.0
        $segWinStartEpoch = $aEpoch
        if ($null -ne $a.FiveUsed -and $null -ne $a.FiveResetUtc -and $null -ne $b.FiveUsed -and $null -ne $b.FiveResetUtc -and $b.FiveUsed -lt 100.0) {
            $frDiff = ($b.FiveResetUtc - $a.FiveResetUtc).TotalSeconds
            if ([math]::Abs($frDiff) -le 120.0) {
                if ($a.FiveUsed -lt 100.0) {
                    $d5 = $b.FiveUsed - $a.FiveUsed
                    if ($d5 -ge 0.0) {
                        $hasFive = $true
                        $delta5 = $d5
                    }
                }
            } elseif ($frDiff -ge 17880.0 -and $b.FiveUsed -ge 0.0) {
                $t0 = $b.FiveResetUtc.AddHours(-5)
                if ($t0 -ge $a.AtUtc.AddSeconds(-120)) {
                    $t0Epoch = ([DateTimeOffset]$t0).ToUnixTimeSeconds()
                    $hasPreWindowMsg = $false
                    for ($mi = $mStartHint; $mi -lt $mCount; $mi++) {
                        $mts = $msgArr[$mi].ts
                        if ($mts -gt $bEpoch -or $mts -gt $t0Epoch) { break }
                        if ($mts -gt $aEpoch -and $mts -le $t0Epoch) {
                            $hasPreWindowMsg = $true
                            break
                        }
                    }
                    if (-not $hasPreWindowMsg) {
                        $nearReset = ((($t0 - $a.AtUtc).TotalMinutes -le 15.0) -and (($a.AtUtc - $t0).TotalSeconds -le 120.0))
                        $weekAligned = $false
                        if (-not $nearReset -and $hasWeek) {
                            $r0 = 7.0
                            if ($hasSessCmd) {
                                $rPre = (Get-SessionsRatio -Samples $histSamples -UntilUtc $b.AtUtc -MinWeekPoints 3 -MinFivePoints 1)
                                if ($null -ne $rPre -and $rPre.ratio -gt 0) { $r0 = [double]$rPre.ratio }
                            }
                            if ([math]::Abs(($deltaW * $r0) - $b.FiveUsed) -le 1.5) {
                                $weekAligned = $true
                            }
                        }
                        if ($nearReset -or $weekAligned) {
                            $hasFive = $true
                            $delta5 = $b.FiveUsed
                            if ($t0Epoch -gt $segWinStartEpoch) { $segWinStartEpoch = $t0Epoch }
                        }
                    }
                }
            }
        }

        if (-not $hasFive -and -not $hasWeek) { continue }

        $segN = 0.0
        $segNNc = 0.0
        $segC = 0.0
        $minMsgEpoch = 0L
        for ($mi = $mStartHint; $mi -lt $mCount; $mi++) {
            $mItem = $msgArr[$mi]
            if ($mItem.ts -gt $bEpoch) { break }
            if ($mItem.ts -le $segWinStartEpoch) { continue }
            $segN += $mItem.n
            $segNNc += $mItem.nNc
            $segC += $mItem.c
            if ($minMsgEpoch -eq 0L -or $mItem.ts -lt $minMsgEpoch) { $minMsgEpoch = $mItem.ts }
        }
        if ($segN -le 0.0 -or $segC -le 0.0 -or $minMsgEpoch -le 0L) { continue }

        $minMsgUtc = [DateTimeOffset]::FromUnixTimeSeconds($minMsgEpoch).UtcDateTime
        $idleMin = ($minMsgUtc - $a.AtUtc).TotalMinutes

        $nextSameFiveWin = $false
        if (($ri + 1) -lt $readingList.Count) {
            $nxt = $readingList[$ri + 1]
            if ($null -ne $b.FiveResetUtc -and $null -ne $nxt.FiveResetUtc -and [math]::Abs(($nxt.FiveResetUtc - $b.FiveResetUtc).TotalSeconds) -le 120.0) {
                $nextSameFiveWin = $true
            }
        }

        [void]$candidateSegs.Add([pscustomobject]@{
            EndIdx          = $ri
            EndAtUtc        = $b.AtUtc
            SegN            = $segN
            SegNNc          = $segNNc
            SegC            = $segC
            IdleMin         = $idleMin
            HasFive         = $hasFive
            Delta5          = $delta5
            HasWeek         = $hasWeek
            DeltaW          = $deltaW
            NextSameFiveWin = $nextSameFiveWin
        })
    }

    $evalAtCutoff = {
        param([int]$MaxEndIdx, [datetime]$CutoffUtc, $WeekResetVal = $null, [string]$AtIsoVal = "")
        $winStart14 = $CutoffUtc.AddDays(-14)
        $cand5 = New-Object System.Collections.ArrayList
        $l0Samples = New-Object System.Collections.ArrayList
        foreach ($s in $candidateSegs) {
            if ($MaxEndIdx -ge 0 -and $s.EndIdx -gt $MaxEndIdx) { break }
            if ($s.EndAtUtc -gt $CutoffUtc) { break }
            if ($s.EndAtUtc -lt $winStart14 -or -not $s.HasFive) { continue }
            [void]$cand5.Add($s)
            if ($s.Delta5 -ge 2.0) {
                [void]$l0Samples.Add((100.0 * $s.SegC / $s.Delta5))
            }
        }

        $l0 = 2000000.0
        if ($l0Samples.Count -ge 3) {
            $sortedL0 = @($l0Samples.ToArray() | Sort-Object)
            $mid = [int][math]::Floor($sortedL0.Count / 2)
            if (($sortedL0.Count % 2) -eq 1) {
                $l0 = [double]$sortedL0[$mid]
            } else {
                $l0 = ([double]$sortedL0[$mid - 1] + [double]$sortedL0[$mid]) / 2.0
            }
            if ($l0 -le 0.0) { $l0 = 2000000.0 }
        } elseif ($l0Samples.Count -gt 0) {
            $plausibleL0 = @($l0Samples.ToArray() | Where-Object { [double]$_ -ge 500000.0 } | Sort-Object)
            if ($plausibleL0.Count -gt 0) {
                $mid = [int][math]::Floor($plausibleL0.Count / 2)
                if (($plausibleL0.Count % 2) -eq 1) {
                    $l0 = [double]$plausibleL0[$mid]
                } else {
                    $l0 = ([double]$plausibleL0[$mid - 1] + [double]$plausibleL0[$mid]) / 2.0
                }
            }
        }

        $clean5 = New-Object System.Collections.ArrayList
        $sumDelta5 = 0.0
        foreach ($s in $cand5) {
            $expD5 = 100.0 * $s.SegC / $l0
            $isOutlier = ((($s.Delta5 - 1.0) -gt [math]::Max((2.0 * $expD5), ($expD5 + 2.0))) -or
                ($s.IdleMin -gt 30.0 -and ($s.Delta5 - $expD5) -gt 1.5) -or
                ($s.Delta5 -eq 0.0 -and (-not $s.NextSameFiveWin -or $expD5 -gt 1.5)))
            if ($isOutlier) { continue }
            [void]$clean5.Add($s)
            $sumDelta5 += $s.Delta5
        }

        $l5c = 0.0
        $l5raw = 0.0
        $l5rawNc = 0.0
        $fiveInitial = $false
        $fivePtsInt = [int][math]::Round($sumDelta5, [System.MidpointRounding]::AwayFromZero)
        if ($sumDelta5 -ge 10.0) {
            $sumWC = 0.0
            $sumWN = 0.0
            $sumWNNc = 0.0
            $sumWD5 = 0.0
            foreach ($s in $clean5) {
                $ageDays = [math]::Max(0.0, ($CutoffUtc - $s.EndAtUtc).TotalDays)
                $g = [math]::Pow(2.0, -($ageDays / 7.0))
                $sumWC += ($g * $s.SegC)
                $sumWN += ($g * $s.SegN)
                $sumWNNc += ($g * $(if ($null -ne $s.SegNNc) { [double]$s.SegNNc } else { 0.0 }))
                $sumWD5 += ($g * $s.Delta5)
            }
            if ($sumWD5 -gt 0.0 -and $sumWC -gt 0.0 -and $sumWN -gt 0.0) {
                $l5c = 100.0 * $sumWC / $sumWD5
                $l5raw = 100.0 * $sumWN / $sumWD5
                $l5rawNc = if ($sumWNNc -gt 0.0) { 100.0 * $sumWNNc / $sumWD5 } else { 0.0 }
                $fiveInitial = ($sumDelta5 -lt 20.0)
            }
        }

        $sess = $null
        $unSess = $null
        if ($hasSessCmd) {
            $sess = (Get-SessionsRatio -Samples $histSamples -UntilUtc $CutoffUtc -MinWeekPoints 5 -MinFivePoints 20)
            if ($null -eq $sess) {
                $unSess = (Get-SessionsRatio -Samples $histSamples -UntilUtc $CutoffUtc -MinWeekPoints 1 -MinFivePoints 1)
            }
        }

        $lwc = 0.0
        $lwraw = 0.0
        $lwrawNc = 0.0
        if ($l5c -gt 0.0 -and $null -ne $sess -and $sess.week_points -gt 0) {
            $rExact = [double]$sess.five_points / [double]$sess.week_points
            if ($rExact -gt 0.0) {
                $lwc = $rExact * $l5c
                $lwraw = $rExact * $l5raw
                $lwrawNc = $rExact * $l5rawNc
            }
        }

        return [pscustomobject]@{
            AtUtc        = $CutoffUtc
            AtIso        = $(if ($AtIsoVal) { $AtIsoVal } else { $CutoffUtc.ToString("yyyy-MM-ddTHH:mm:ssZ") })
            WeekResetUtc = $WeekResetVal
            L5C          = $l5c
            L5Raw        = $l5raw
            L5RawNc      = $l5rawNc
            FivePoints   = $fivePtsInt
            FiveInitial  = $fiveInitial
            LWC          = $lwc
            LWRaw        = $lwraw
            LWRawNc      = $lwrawNc
            Sessions     = $sess
            UnSess       = $unSess
        }
    }

    $rowResults = New-Object System.Collections.ArrayList
    for ($ri = 0; $ri -lt $readingList.Count; $ri++) {
        $rd = $readingList[$ri]
        [void]$rowResults.Add((& $evalAtCutoff $ri $rd.AtUtc $rd.WeekResetUtc $rd.AtIso))
    }

    $weekGroups = New-Object System.Collections.ArrayList
    $curWg = $null
    $curWgReset = [datetime]::MinValue
    foreach ($rr in $rowResults) {
        $wr = $rr.WeekResetUtc
        if ($null -eq $wr) {
            [void]$weekGroups.Add(@($rr))
            $curWg = $null
            $curWgReset = [datetime]::MinValue
            continue
        }
        if ($null -eq $curWg -or [math]::Abs(($wr - $curWgReset).TotalSeconds) -gt 120.0) {
            $curWg = New-Object System.Collections.ArrayList
            [void]$weekGroups.Add($curWg)
            $curWgReset = $wr
        }
        [void]$curWg.Add($rr)
    }

    $lastReading = $null
    for ($ri = $readingList.Count - 1; $ri -ge 0; $ri--) {
        if ($readingList[$ri].AtUtc -le $now) {
            $lastReading = $readingList[$ri]
            break
        }
    }

    $latest = [ordered]@{}
    $latestBasis = @{
        five_points          = 0
        week_points          = 0
        sessions_five_points = 0
    }

    if ($null -ne $lastReading) {
        $liveCutoff = if ($now -ge $lastReading.AtUtc) { $now } else { $lastReading.AtUtc }
        $liveRr = & $evalAtCutoff -1 $liveCutoff $lastReading.WeekResetUtc ($liveCutoff.ToString("yyyy-MM-ddTHH:mm:ssZ"))

        $latestBasis.five_points = [int]$liveRr.FivePoints
        if ($null -ne $liveRr.Sessions) {
            $latestBasis.week_points = [int]$liveRr.Sessions.week_points
            $latestBasis.sessions_five_points = [int]$liveRr.Sessions.five_points
        } elseif ($null -ne $liveRr.UnSess) {
            $latestBasis.week_points = [int]$liveRr.UnSess.week_points
            $latestBasis.sessions_five_points = [int]$liveRr.UnSess.five_points
        }

        if ($liveRr.L5C -gt 0.0) {
            $lfh = [ordered]@{
                est         = (Round-LimitEstimate $liveRr.L5Raw 3)
                est_nocache = (Round-LimitEstimate ([double]$liveRr.L5RawNc) 3)
                est_cost    = [long][math]::Round($liveRr.L5C, [System.MidpointRounding]::AwayFromZero)
                five_points = [int]$liveRr.FivePoints
            }
            if ($liveRr.FiveInitial) { $lfh["initial"] = $true }
            if ($null -ne $lastReading.FiveUsed -and $null -ne $lastReading.FiveResetUtc -and $lastReading.FiveResetUtc -gt $now) {
                $lfh["used_pct"] = [math]::Round($lastReading.FiveUsed, 1)
                $lfh["resets_at"] = $lastReading.FiveResetUtc.ToString("yyyy-MM-ddTHH:mm:ssZ")
            }
            if ($msgArr.Count -gt 0 -and $null -ne $lastReading.FiveResetUtc -and $lastReading.FiveResetUtc -gt $now) {
                $winStartEp = ([DateTimeOffset]$lastReading.FiveResetUtc.AddHours(-5)).ToUnixTimeSeconds()
                $winEndEp = ([DateTimeOffset]$liveCutoff).ToUnixTimeSeconds()
                $readEndEp = [Math]::Min($winEndEp, ([DateTimeOffset]$lastReading.AtUtc).ToUnixTimeSeconds())
                $winCost = 0.0
                $winCostAtRead = 0.0
                foreach ($cm in $msgArr) {
                    if ($cm.ts -gt $winEndEp) { break }
                    if ($cm.ts -ge $winStartEp) {
                        $winCost += $cm.c
                        if ($cm.ts -le $readEndEp) { $winCostAtRead += $cm.c }
                    }
                }
                if ($winCost -gt 0.0) {
                    $trPct = [math]::Round((100.0 * $winCost / $liveRr.L5C), 1)
                    $lfh["window_tracked_pct"] = $trPct
                    if ($null -ne $lastReading.FiveUsed -and $lastReading.FiveUsed -ge 1.0) {
                        if ($winCostAtRead -gt 0.0) {
                            $trAtReadPct = [math]::Round((100.0 * $winCostAtRead / $liveRr.L5C), 1)
                            $lfh["window_coverage_pct"] = [math]::Round((100.0 * $trAtReadPct / $lastReading.FiveUsed), 1)
                        } else {
                            $lfh["window_coverage_pct"] = 0.0
                        }
                    }
                }
            }
            $latest["five_hour"] = $lfh
        }
        if ($liveRr.LWC -gt 0.0) {
            $lwk = [ordered]@{
                est         = (Round-LimitEstimate $liveRr.LWRaw 3)
                est_nocache = (Round-LimitEstimate ([double]$liveRr.LWRawNc) 3)
                est_cost    = [long][math]::Round($liveRr.LWC, [System.MidpointRounding]::AwayFromZero)
            }
            if ($liveRr.FiveInitial) { $lwk["initial"] = $true }
            if ($null -ne $lastReading.WeekUsed -and $null -ne $lastReading.WeekResetUtc -and $lastReading.WeekResetUtc -gt $now) {
                $lwk["used_pct"] = [math]::Round($lastReading.WeekUsed, 1)
                $lwk["resets_at"] = $lastReading.WeekResetUtc.ToString("yyyy-MM-ddTHH:mm:ssZ")
            }
            $latest["seven_day"] = $lwk
        }
        if ($null -ne $liveRr.Sessions) { $latest["sessions"] = $liveRr.Sessions }
    }

    $res = @{
        Timeline   = @($rowResults.ToArray())
        WeekGroups = @($weekGroups.ToArray())
        Latest     = $latest
        Basis      = $latestBasis
        Stamp      = $stamp
    }
    Set-BoundedHashtableEntry $script:ClaudeLimitsEstimatesCache $cacheKey $res 4
    return $res
}

function Get-LatestClaudeLimitsEstimate([string]$RuntimeDir, [string]$ProjectsDir, [datetime]$NowUtc = [datetime]::MinValue) {
    $res = (Get-ClaudeLimitsEstimatesInternal $RuntimeDir $ProjectsDir $NowUtc)
    return $res.Latest
}

function Get-AgyTaskEstimates([string]$DbPath, [string]$RuntimeDir = "", [datetime]$NowUtc = [datetime]::MinValue, $AgyBrainDirs = $null) {
    $res = (Get-AgyTaskEstimatesInternal $DbPath $RuntimeDir $NowUtc $AgyBrainDirs)
    return $res.Estimates
}

function Get-LatestAgyLimitsEstimate([string]$DbPath, [string]$RuntimeDir = "", [datetime]$NowUtc = [datetime]::MinValue, $AgyBrainDirs = $null) {
    $res = (Get-AgyTaskEstimatesInternal $DbPath $RuntimeDir $NowUtc $AgyBrainDirs)
    return $res.Latest
}

# Claude · agy 의 5시간 / 주간 추정 한도 스냅샷을 계산한다.
# 반환: @{ claude = @{ five_hour = @{ est; used_pct; resets_at }; seven_day = @{...} }; gemini = @{ five_hour = ...; weekly = ... } }
if ($null -eq $script:UsageHistorySeedAttempted) { $script:UsageHistorySeedAttempted = @{} }

function Ensure-UsageHistoryLoadedAndSeeded([string]$RuntimeDir, [string]$DbPath) {
    if (-not (Get-Command Get-CachedSessionsRatio -ErrorAction SilentlyContinue)) {
        $cands = @(
            (Join-Path $PSScriptRoot "usage-history.ps1"),
            (Join-Path $env:USERPROFILE ".samjil\delegate-agy\scripts\sub\usage-history.ps1")
        )
        foreach ($c in $cands) {
            if ($c -and (Test-Path -LiteralPath $c -PathType Leaf)) {
                try { . $c; break } catch {}
            }
        }
    }
    if ($RuntimeDir -and (Get-Command Initialize-UsageHistorySeed -ErrorAction SilentlyContinue)) {
        $histPath = Join-Path $RuntimeDir "usage-history.jsonl"
        if (-not (Test-Path -LiteralPath $histPath -PathType Leaf)) {
            $seedKey = "{0}|{1}" -f $RuntimeDir.ToLowerInvariant(), ([string]$DbPath).ToLowerInvariant()
            if (-not $script:UsageHistorySeedAttempted.ContainsKey($seedKey)) {
                Set-BoundedHashtableEntry $script:UsageHistorySeedAttempted $seedKey @{ Attempted = $true } 16
                Initialize-UsageHistorySeed -RuntimeDir $RuntimeDir -DbPath $DbPath
            }
        }
    }
}

function Get-LimitsEstimateSnapshot([string]$RuntimeDir, [string]$DbPath, [string]$ProjectsDir, [datetime]$NowUtc = [datetime]::MinValue, $AgyQuotaSnapshot = $null) {
    $now = if ($NowUtc -eq [datetime]::MinValue) { [datetime]::UtcNow } else { $NowUtc.ToUniversalTime() }

    # 1. 사용률 이력 시드 준비 (Claude · agy)
    if ($RuntimeDir) {
        Ensure-UsageHistoryLoadedAndSeeded $RuntimeDir $DbPath
    }

    $out = [ordered]@{}

    # 2. Claude (usage-history.jsonl + claude-limits.json + ~/.claude/projects 비용 가중 클린 세그먼트 기반 추정치)
    $claudeLatest = (Get-LatestClaudeLimitsEstimate $RuntimeDir $ProjectsDir $now)
    if ($claudeLatest -and @($claudeLatest.Keys).Count -gt 0) {
        $out["claude"] = $claudeLatest
    }

    # 3. agy (task_quota + tasks + task_models 비용 가중 클린 세그먼트 기반 추정치)
    $agyLatest = (Get-LatestAgyLimitsEstimate $DbPath $RuntimeDir $now)
    if ($agyLatest -and @($agyLatest.Keys).Count -gt 0) {
        $out["gemini"] = $agyLatest
    }

    return $out
}
