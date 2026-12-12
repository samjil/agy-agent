# gemini-api-usage.ps1
# Gemini API 일일 사용량(요청 수 · 토큰 수)을 <데이터 폴더>\cache\gemini-api-usage.json 에
# 태평양 시간(America/Los_Angeles) 날짜 기준으로 기록·조회하고, gemini-api.json 설정을 읽습니다.
# dot-source 해서 씁니다: `. (Join-Path $PSScriptRoot "gemini-api-usage.ps1")`

$script:GeminiUsageScriptDir = $PSScriptRoot

if (-not (Get-Command Get-GeminiDataDir -ErrorAction SilentlyContinue)) {
    $keyScript = Join-Path $PSScriptRoot "gemini-api-key.ps1"
    if (Test-Path -LiteralPath $keyScript -PathType Leaf) {
        . $keyScript
    }
}

function Get-GeminiPacificTimeZone {
    foreach ($tzId in @("Pacific Standard Time", "America/Los_Angeles")) {
        try {
            return [System.TimeZoneInfo]::FindSystemTimeZoneById($tzId)
        } catch {}
    }
    return $null
}

function Get-GeminiPacificDay([datetime]$UtcNow = [datetime]::MinValue) {
    $utc = if ($UtcNow -eq [datetime]::MinValue) { [datetime]::UtcNow } else { $UtcNow.ToUniversalTime() }
    $tz = Get-GeminiPacificTimeZone
    $pt = if ($null -ne $tz) {
        [System.TimeZoneInfo]::ConvertTimeFromUtc([datetime]::SpecifyKind($utc, [System.DateTimeKind]::Utc), $tz)
    } else {
        $utc.AddHours(-8)
    }
    return $pt.ToString("yyyy-MM-dd", [System.Globalization.CultureInfo]::InvariantCulture)
}

function Get-GeminiApiUsagePath([string]$DataDir = "") {
    $resolved = if (Get-Command Get-GeminiDataDir -ErrorAction SilentlyContinue) {
        Get-GeminiDataDir -DataDir $DataDir
    } elseif (-not [string]::IsNullOrWhiteSpace($DataDir)) {
        $DataDir.Trim()
    } elseif (-not [string]::IsNullOrWhiteSpace($env:AGY_DELEGATE_DATA)) {
        $env:AGY_DELEGATE_DATA.Trim()
    } else {
        Join-Path $env:USERPROFILE ".samjil\delegate-agy\data"
    }
    return (Join-Path (Join-Path $resolved "cache") "gemini-api-usage.json")
}

function Invoke-WithGeminiUsageLock([string]$UsagePath, [scriptblock]$Block, [int]$TimeoutSeconds = 15) {
    $norm = ([string]$UsagePath).Trim().TrimEnd('\', '/').ToLowerInvariant()
    $sha = New-Object System.Security.Cryptography.SHA1Managed
    try {
        $hash = [BitConverter]::ToString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($norm))).Replace('-', '')
    } finally {
        $sha.Dispose()
    }
    $mutex = New-Object System.Threading.Mutex($false, "Local\samjil-gemini-usage-$hash")
    $got = $false
    try {
        try { $got = $mutex.WaitOne($TimeoutSeconds * 1000) } catch [System.Threading.AbandonedMutexException] { $got = $true }
        & $Block
    } finally {
        if ($got) { try { $mutex.ReleaseMutex() } catch {} }
        $mutex.Dispose()
    }
}

function Get-GeminiApiConfig([string]$ConfigDir = "") {
    $dir = $ConfigDir
    if ([string]::IsNullOrWhiteSpace($dir) -and -not [string]::IsNullOrWhiteSpace($env:AGY_MODELS_CONFIG_DIR)) {
        $dir = $env:AGY_MODELS_CONFIG_DIR.Trim()
    }
    if ([string]::IsNullOrWhiteSpace($dir)) {
        $base = [string]$script:GeminiUsageScriptDir
        if (-not $base) { $base = $PSScriptRoot }
        if ($base) {
            $c1 = Join-Path (Split-Path (Split-Path $base -Parent) -Parent) "config"
            $c2 = Join-Path (Split-Path $base -Parent) "config"
            if (Test-Path -LiteralPath (Join-Path $c1 "gemini-api.json") -PathType Leaf) { $dir = $c1 }
            elseif (Test-Path -LiteralPath (Join-Path $c2 "gemini-api.json") -PathType Leaf) { $dir = $c2 }
            else { $dir = $c1 }
        }
    }

    $translateModel = "gemini-3.5-flash-lite"
    $watchModels = @()
    $agentRouting = $true
    $agentCliPathRaw = "%USERPROFILE%\.samjil\delegate-agy\bin\gemini-api.exe"
    $maxTotalTokens = 200000
    $tierDecision = $true
    $tierDecisionMinConfidence = 0.5
    $limits = [ordered]@{
        "antigravity-preview-09-2026" = @{ rpd = 100; rpm = 60; tpm = 100000 }
        "gemini-3.5-flash-lite"       = @{ rpd = 500 }
        "gemini-decision-1"           = @{ rpd = 10000 }
    }

    if (-not [string]::IsNullOrWhiteSpace($dir)) {
        foreach ($name in @("gemini-api.json", "gemini-api.local.json")) {
            $p = Join-Path $dir $name
            if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { continue }
            try {
                $raw = [System.IO.File]::ReadAllText($p, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF)
                $parsed = ConvertFrom-Json -InputObject $raw -ErrorAction Stop
                if ($null -eq $parsed) { continue }
                if ($parsed.PSObject.Properties['translateModel'] -and -not [string]::IsNullOrWhiteSpace([string]$parsed.translateModel)) {
                    $translateModel = ([string]$parsed.translateModel).Trim()
                }
                if ($parsed.PSObject.Properties['watchModels'] -and $null -ne $parsed.watchModels) {
                    $watchModels = @($parsed.watchModels)
                }
                if ($parsed.PSObject.Properties['agentRouting'] -and $null -ne $parsed.agentRouting) {
                    $agentRouting = [bool]$parsed.agentRouting
                }
                if ($parsed.PSObject.Properties['agentCliPath'] -and -not [string]::IsNullOrWhiteSpace([string]$parsed.agentCliPath)) {
                    $agentCliPathRaw = ([string]$parsed.agentCliPath).Trim()
                }
                if ($parsed.PSObject.Properties['maxTotalTokens'] -and $null -ne $parsed.maxTotalTokens) {
                    $tokVal = 0
                    if ([int]::TryParse([string]$parsed.maxTotalTokens, [ref]$tokVal) -and $tokVal -gt 0) {
                        $maxTotalTokens = $tokVal
                    }
                }
                if ($parsed.PSObject.Properties['tierDecision'] -and $null -ne $parsed.tierDecision) {
                    $tierDecision = [bool]$parsed.tierDecision
                }
                if ($parsed.PSObject.Properties['tierDecisionMinConfidence'] -and $null -ne $parsed.tierDecisionMinConfidence) {
                    $confVal = 0.0
                    $rawConf = $parsed.tierDecisionMinConfidence
                    $parsedConfOk = $false
                    if ($rawConf -is [double] -or $rawConf -is [float] -or $rawConf -is [decimal] -or $rawConf -is [int] -or $rawConf -is [long]) {
                        $confVal = [double]$rawConf
                        $parsedConfOk = $true
                    } elseif ([double]::TryParse([string]$rawConf, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$confVal)) {
                        $parsedConfOk = $true
                    }
                    if ($parsedConfOk -and -not [double]::IsNaN($confVal) -and -not [double]::IsInfinity($confVal) -and $confVal -ge 0.0 -and $confVal -le 1.0) {
                        $tierDecisionMinConfidence = $confVal
                    }
                }
                if ($parsed.PSObject.Properties['limits'] -and $null -ne $parsed.limits) {
                    foreach ($lp in $parsed.limits.PSObject.Properties) {
                        $mid = ([string]$lp.Name).Trim()
                        if (-not $mid -or $null -eq $lp.Value) { continue }
                        $cur = if ($limits.Contains($mid)) { $limits[$mid] } else { @{} }
                        $merged = @{}
                        foreach ($ck in $cur.Keys) { $merged[$ck] = $cur[$ck] }
                        foreach ($sp in $lp.Value.PSObject.Properties) {
                            $sk = ([string]$sp.Name).Trim()
                            if (-not $sk -or $null -eq $sp.Value) { continue }
                            $num = 0L
                            if ([int64]::TryParse([string]$sp.Value, [ref]$num)) {
                                $merged[$sk] = $num
                            }
                        }
                        $limits[$mid] = $merged
                    }
                }
            } catch {}
        }
    }

    $expandedCliPath = if ($agentCliPathRaw) {
        [System.Environment]::ExpandEnvironmentVariables($agentCliPathRaw)
    } else {
        ""
    }

    return @{
        TranslateModel            = $translateModel
        WatchModels               = $watchModels
        AgentRouting              = $agentRouting
        AgentCliPath              = $expandedCliPath
        MaxTotalTokens            = $maxTotalTokens
        TierDecision              = $tierDecision
        TierDecisionMinConfidence = $tierDecisionMinConfidence
        Limits                    = $limits
    }
}

function Add-GeminiApiUsage {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Model,
        [int64]$Tokens = 0,
        [string]$DataDir = "",
        [datetime]$UtcNow = [datetime]::MinValue,
        # 이 작업이 쓴 API 요청 수(추정, 0 이면 기록하지 않음)와 작업 ID. 뷰어의 "한 건 평균 M회" 계산용.
        [int]$ApiRequests = 0,
        [string]$TaskId = ""
    )
    $modelKey = ([string]$Model).Trim()
    if ([string]::IsNullOrWhiteSpace($modelKey)) {
        throw "Model 이름이 비어 있습니다."
    }
    $utc = if ($UtcNow -eq [datetime]::MinValue) { [datetime]::UtcNow } else { $UtcNow.ToUniversalTime() }
    $today = Get-GeminiPacificDay $utc
    $nowIso = $utc.ToString("yyyy-MM-ddTHH:mm:ssZ", [System.Globalization.CultureInfo]::InvariantCulture)
    $usagePath = Get-GeminiApiUsagePath -DataDir $DataDir
    $cacheDir = Split-Path -Parent $usagePath
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $addTokens = [Math]::Max(0L, $Tokens)

    $resultRef = @{ Result = $null }
    Invoke-WithGeminiUsageLock -UsagePath $usagePath -Block {
        if (-not (Test-Path -LiteralPath $cacheDir -PathType Container)) {
            New-Item -ItemType Directory -Force -Path $cacheDir | Out-Null
        }
        $models = [ordered]@{}
        $taskList = New-Object System.Collections.ArrayList
        if (Test-Path -LiteralPath $usagePath -PathType Leaf) {
            try {
                $raw = [System.IO.File]::ReadAllText($usagePath, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF)
                if (-not [string]::IsNullOrWhiteSpace($raw)) {
                    $existing = ConvertFrom-Json -InputObject $raw -ErrorAction Stop
                    if ($existing -and $existing.PSObject.Properties['day'] -and ([string]$existing.day -eq $today) -and $existing.PSObject.Properties['models'] -and $null -ne $existing.models) {
                        foreach ($prop in $existing.models.PSObject.Properties) {
                            $v = $prop.Value
                            if ($null -eq $v) { continue }
                            $req = 0
                            $tok = 0L
                            if ($v.PSObject.Properties['requests'] -and $null -ne $v.requests) {
                                [void][int]::TryParse([string]$v.requests, [ref]$req)
                            }
                            if ($v.PSObject.Properties['tokens'] -and $null -ne $v.tokens) {
                                [void][int64]::TryParse([string]$v.tokens, [ref]$tok)
                            }
                            $last = if ($v.PSObject.Properties['lastAt'] -and $v.lastAt) { [string]$v.lastAt } else { "" }
                            $apiReq = 0
                            $taskCnt = 0
                            if ($v.PSObject.Properties['apiRequests'] -and $null -ne $v.apiRequests) { [void][int]::TryParse([string]$v.apiRequests, [ref]$apiReq) }
                            if ($v.PSObject.Properties['taskCount'] -and $null -ne $v.taskCount) { [void][int]::TryParse([string]$v.taskCount, [ref]$taskCnt) }
                            $models[[string]$prop.Name] = [ordered]@{
                                requests    = [Math]::Max(0, $req)
                                tokens      = [Math]::Max(0L, $tok)
                                apiRequests = [Math]::Max(0, $apiReq)
                                taskCount   = [Math]::Max(0, $taskCnt)
                                lastAt      = $last
                            }
                        }
                        if ($existing.PSObject.Properties['tasks'] -and $null -ne $existing.tasks) {
                            foreach ($t in @($existing.tasks)) {
                                if ($null -eq $t) { continue }
                                [void]$taskList.Add([ordered]@{ task = [string]$t.task; model = [string]$t.model; apiRequests = [int]$t.apiRequests; at = [string]$t.at })
                            }
                        }
                    }
                }
            } catch {}
        }

        $prevReq = if ($models.Contains($modelKey)) { [int]$models[$modelKey].requests } else { 0 }
        $prevTok = if ($models.Contains($modelKey)) { [int64]$models[$modelKey].tokens } else { 0L }
        $newReq = $prevReq + 1
        $newTok = $prevTok + $addTokens
        $prevApi = if ($models.Contains($modelKey) -and $models[$modelKey].Contains('apiRequests')) { [int]$models[$modelKey].apiRequests } else { 0 }
        $prevTasks = if ($models.Contains($modelKey) -and $models[$modelKey].Contains('taskCount')) { [int]$models[$modelKey].taskCount } else { 0 }
        $addApi = [Math]::Max(0, $ApiRequests)
        # 하루 한도(rpd)도 같이 적어 두면 뷰어가 설정 파일을 다시 읽지 않고 "N/한도"를 만들 수 있다.
        $rpdLimit = $null
        try {
            $limCfg = Get-GeminiApiConfig
            if ($limCfg.Limits.Contains($modelKey) -and $limCfg.Limits[$modelKey].ContainsKey('rpd')) { $rpdLimit = [int64]$limCfg.Limits[$modelKey]['rpd'] }
        } catch {}
        $models[$modelKey] = [ordered]@{
            requests    = $newReq
            tokens      = $newTok
            apiRequests = ($prevApi + $addApi)
            taskCount   = ($prevTasks + $(if ($addApi -gt 0) { 1 } else { 0 }))
            rpd         = $rpdLimit
            lastAt      = $nowIso
        }
        if ($addApi -gt 0) {
            [void]$taskList.Add([ordered]@{ task = $TaskId; model = $modelKey; apiRequests = $addApi; at = $nowIso })
            while ($taskList.Count -gt 200) { $taskList.RemoveAt(0) }
        }

        $payload = [ordered]@{
            day    = $today
            models = $models
            tasks  = @($taskList)
        }
        $json = ConvertTo-Json -InputObject $payload -Depth 6
        $tmpPath = "$usagePath.$PID.$([Guid]::NewGuid().ToString('N')).tmp"
        try {
            [System.IO.File]::WriteAllText($tmpPath, $json, $utf8NoBom)
            Move-Item -LiteralPath $tmpPath -Destination $usagePath -Force
        } catch {
            if (Test-Path -LiteralPath $tmpPath -PathType Leaf) {
                Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue
            }
            throw
        }

        $resultRef.Result = @{
            Day         = $today
            Model       = $modelKey
            Requests    = $newReq
            Tokens      = $newTok
            ApiRequests = ($prevApi + $addApi)
            LastAt      = $nowIso
        }
    }

    return $resultRef.Result
}

function Get-GeminiApiUsageToday {
    param(
        [string]$Model = "",
        [string]$DataDir = "",
        [datetime]$UtcNow = [datetime]::MinValue
    )
    $utc = if ($UtcNow -eq [datetime]::MinValue) { [datetime]::UtcNow } else { $UtcNow.ToUniversalTime() }
    $today = Get-GeminiPacificDay $utc
    $usagePath = Get-GeminiApiUsagePath -DataDir $DataDir
    $modelsMap = [ordered]@{}

    if (Test-Path -LiteralPath $usagePath -PathType Leaf) {
        $parsed = $null
        for ($attempt = 0; $attempt -lt 3; $attempt++) {
            try {
                $raw = [System.IO.File]::ReadAllText($usagePath, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF)
                if (-not [string]::IsNullOrWhiteSpace($raw)) {
                    $parsed = ConvertFrom-Json -InputObject $raw -ErrorAction Stop
                }
                break
            } catch {
                if ($attempt -lt 2) { Start-Sleep -Milliseconds 30 }
            }
        }
        if ($parsed -and $parsed.PSObject.Properties['day'] -and ([string]$parsed.day -eq $today) -and $parsed.PSObject.Properties['models'] -and $null -ne $parsed.models) {
            foreach ($prop in $parsed.models.PSObject.Properties) {
                $v = $prop.Value
                if ($null -eq $v) { continue }
                $req = 0
                $tok = 0L
                if ($v.PSObject.Properties['requests'] -and $null -ne $v.requests) {
                    [void][int]::TryParse([string]$v.requests, [ref]$req)
                }
                if ($v.PSObject.Properties['tokens'] -and $null -ne $v.tokens) {
                    [void][int64]::TryParse([string]$v.tokens, [ref]$tok)
                }
                $last = if ($v.PSObject.Properties['lastAt'] -and $v.lastAt) { [string]$v.lastAt } else { "" }
                $modelsMap[[string]$prop.Name] = @{
                    Requests = [Math]::Max(0, $req)
                    Tokens   = [Math]::Max(0L, $tok)
                    LastAt   = $last
                }
            }
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($Model)) {
        $mKey = $Model.Trim()
        if ($modelsMap.Contains($mKey)) {
            $e = $modelsMap[$mKey]
            return @{
                Day      = $today
                Model    = $mKey
                Requests = [int]$e.Requests
                Tokens   = [int64]$e.Tokens
                LastAt   = [string]$e.LastAt
            }
        }
        return @{
            Day      = $today
            Model    = $mKey
            Requests = 0
            Tokens   = 0L
            LastAt   = ""
        }
    }

    return @{
        Day    = $today
        Models = $modelsMap
    }
}
