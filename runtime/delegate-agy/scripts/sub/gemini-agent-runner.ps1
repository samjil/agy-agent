# gemini-agent-runner.ps1
# Gemini API Antigravity 에이전트(자체 호스팅 환경, 셸 끔) 실행기 및 라우팅 판정 헬퍼.
# dot-source 해서 씁니다: `. (Join-Path $PSScriptRoot "gemini-agent-runner.ps1")`

if (-not (Get-Command Get-GeminiApiKey -ErrorAction SilentlyContinue)) {
    $keyScript = Join-Path $PSScriptRoot "gemini-api-key.ps1"
    if (Test-Path -LiteralPath $keyScript -PathType Leaf) {
        . $keyScript
    }
}
if (-not (Get-Command Add-GeminiApiUsage -ErrorAction SilentlyContinue)) {
    $usageScript = Join-Path $PSScriptRoot "gemini-api-usage.ps1"
    if (Test-Path -LiteralPath $usageScript -PathType Leaf) {
        . $usageScript
    }
}

# Google 문서상 antigravity-preview-latest 기본 모델(기본이 바뀌면 여기만 고침)
$script:GeminiAgentDefaultModel = "gemini-4-hydrogen"

function Protect-GeminiAgentSecret([string]$Text, [string[]]$Secrets) {
    $out = [string]$Text
    if (-not $out) { return "" }
    foreach ($sec in @($Secrets)) {
        if (-not [string]::IsNullOrEmpty($sec)) {
            $out = $out.Replace($sec, "***")
        }
    }
    return $out
}

function Get-GeminiAgentErrorMessage([int]$StatusCode, [string]$Body, [string[]]$Secrets) {
    $msg = ""
    $cleanBody = if ($null -eq $Body) { "" } else { ([string]$Body).TrimStart([char]0xFEFF) }
    if ($cleanBody) {
        try {
            $errJson = ConvertFrom-Json -InputObject $cleanBody -ErrorAction Stop
            if ($errJson -and $errJson.PSObject.Properties['error'] -and $errJson.error -and $errJson.error.PSObject.Properties['message'] -and -not [string]::IsNullOrWhiteSpace([string]$errJson.error.message)) {
                $msg = ([string]$errJson.error.message).Trim()
            } elseif ($errJson -and $errJson.PSObject.Properties['message'] -and -not [string]::IsNullOrWhiteSpace([string]$errJson.message)) {
                $msg = ([string]$errJson.message).Trim()
            }
        } catch {}
        if (-not $msg) {
            $msg = $cleanBody.Trim()
        }
    }
    if (-not $msg) {
        $msg = "HTTP $StatusCode"
    }
    return (Protect-GeminiAgentSecret $msg $Secrets)
}

function Get-GeminiAgentOutputText($ResponseObj) {
    if ($null -eq $ResponseObj) { return "" }
    $parts = New-Object System.Collections.ArrayList
    if ($ResponseObj.PSObject.Properties['steps'] -and $null -ne $ResponseObj.steps) {
        foreach ($step in @($ResponseObj.steps)) {
            if ($null -eq $step) { continue }
            $stype = if ($step.PSObject.Properties['type']) { [string]$step.type } else { "" }
            if ($stype -ne "model_output") { continue }
            if (-not $step.PSObject.Properties['content'] -or $null -eq $step.content) { continue }
            foreach ($part in @($step.content)) {
                if ($null -eq $part) { continue }
                $ptype = if ($part.PSObject.Properties['type']) { [string]$part.type } else { "" }
                if ($ptype -and $ptype -ne "text") { continue }
                if ($part.PSObject.Properties['text'] -and $null -ne $part.text) {
                    [void]$parts.Add([string]$part.text)
                }
            }
        }
    }
    return ($parts -join "")
}

function Get-GeminiAgentTotalTokens($ResponseObj) {
    if ($null -eq $ResponseObj) { return $null }
    if ($ResponseObj.PSObject.Properties['usage'] -and $null -ne $ResponseObj.usage -and $ResponseObj.usage.PSObject.Properties['total_tokens'] -and $null -ne $ResponseObj.usage.total_tokens) {
        $tok = 0L
        if ([int64]::TryParse([string]$ResponseObj.usage.total_tokens, [ref]$tok)) {
            return $tok
        }
    }
    return $null
}

function Get-GeminiAgentUsageBreakdown($ResponseObj) {
    $out = [ordered]@{
        Input   = $null
        Cached  = $null
        Output  = $null
        Thought = $null
        ToolUse = $null
        Total   = $null
    }
    if ($null -eq $ResponseObj) { return $out }
    $usage = $null
    if ($ResponseObj -is [System.Collections.IDictionary]) {
        if ($ResponseObj.Contains('usage')) { $usage = $ResponseObj['usage'] }
    } elseif ($ResponseObj.PSObject.Properties['usage']) {
        $usage = $ResponseObj.usage
    }
    if ($null -eq $usage) { return $out }
    $map = [ordered]@{
        Input   = 'total_input_tokens'
        Cached  = 'total_cached_tokens'
        Output  = 'total_output_tokens'
        Thought = 'total_thought_tokens'
        ToolUse = 'total_tool_use_tokens'
        Total   = 'total_tokens'
    }
    foreach ($k in $map.Keys) {
        $field = $map[$k]
        $raw = $null
        if ($usage -is [System.Collections.IDictionary]) {
            if ($usage.Contains($field)) { $raw = $usage[$field] }
        } elseif ($usage.PSObject.Properties[$field]) {
            $raw = $usage.$field
        }
        if ($null -ne $raw) {
            $val = 0L
            if ([int64]::TryParse([string]$raw, [ref]$val)) {
                $out[$k] = $val
            }
        }
    }
    return $out
}

function Invoke-GeminiAgentHttpRequest([string]$Method, [string]$Uri, [string]$ApiKey, [string]$BodyJson = "", [int]$TimeoutSeconds = 60) {
    try {
        [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12
    } catch {}
    $req = [System.Net.HttpWebRequest]([System.Net.WebRequest]::Create($Uri))
    $req.Method = $Method.ToUpperInvariant()
    $req.Accept = "application/json"
    $req.Headers.Add("x-goog-api-key", $ApiKey)
    $msTimeout = [Math]::Max(1000, $TimeoutSeconds * 1000)
    $req.Timeout = $msTimeout
    $req.ReadWriteTimeout = $msTimeout

    if ($req.Method -eq "POST" -or $req.Method -eq "PUT" -or $req.Method -eq "PATCH") {
        $payload = if ([string]::IsNullOrEmpty($BodyJson)) { "{}" } else { $BodyJson }
        $req.ContentType = "application/json; charset=utf-8"
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($payload)
        $req.ContentLength = $bytes.Length
        $reqStream = $req.GetRequestStream()
        try {
            $reqStream.Write($bytes, 0, $bytes.Length)
        } finally {
            $reqStream.Dispose()
        }
    }

    $resp = $null
    try {
        $resp = [System.Net.HttpWebResponse]$req.GetResponse()
        $code = [int]$resp.StatusCode
        $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
        try { $body = $sr.ReadToEnd() } finally { $sr.Dispose() }
        return @{ StatusCode = $code; Body = $body }
    } catch [System.Net.WebException] {
        $errResp = $_.Exception.Response
        if ($null -ne $errResp) {
            try {
                $httpErr = [System.Net.HttpWebResponse]$errResp
                $code = [int]$httpErr.StatusCode
                $sr = New-Object System.IO.StreamReader($httpErr.GetResponseStream(), [System.Text.Encoding]::UTF8)
                try { $body = $sr.ReadToEnd() } finally { $sr.Dispose() }
                return @{ StatusCode = $code; Body = $body }
            } finally {
                try { $errResp.Dispose() } catch {}
            }
        }
        throw (Protect-GeminiAgentSecret $_.Exception.Message @($ApiKey))
    } finally {
        if ($null -ne $resp) { try { $resp.Dispose() } catch {} }
    }
}

function Invoke-GeminiAgentHttp {
    param(
        [string]$Method,
        [string]$Uri,
        [string]$ApiKey,
        [string]$BodyJson = "",
        [int]$TimeoutSeconds = 60,
        [scriptblock]$HttpSender = $null
    )
    $script:GeminiAgentHttpCalls = [int]$script:GeminiAgentHttpCalls + 1
    if ($null -ne $HttpSender) {
        $res = & $HttpSender $Method $Uri $ApiKey $BodyJson $TimeoutSeconds
    } else {
        $res = Invoke-GeminiAgentHttpRequest $Method $Uri $ApiKey $BodyJson $TimeoutSeconds
    }
    $code = if ($null -ne $res -and $res -is [System.Collections.IDictionary] -and $res.Contains('StatusCode')) {
        [int]$res['StatusCode']
    } elseif ($null -ne $res -and $res.PSObject.Properties['StatusCode']) {
        [int]$res.StatusCode
    } else { 0 }
    $body = if ($null -ne $res -and $res -is [System.Collections.IDictionary] -and $res.Contains('Body')) {
        [string]$res['Body']
    } elseif ($null -ne $res -and $res.PSObject.Properties['Body']) {
        [string]$res.Body
    } else { "" }
    return @{ StatusCode = $code; Body = $body }
}

function Start-GeminiAgentWorkerProcess([string]$CliPath, [string]$WorkCwd, [string]$EnvKey, [string]$StdoutLog, [string]$StderrLog) {
    $cleanCwd = ([string]$WorkCwd).Trim()
    if ($cleanCwd.Length -gt 3) {
        $cleanCwd = $cleanCwd.TrimEnd('\', '/')
    } elseif ($cleanCwd -match '^[A-Za-z]:\\$') {
        $cleanCwd = $cleanCwd + "."
    }
    $argStr = 'environments connect --root-dir "{0}" --workdir "{0}" --disable-bash' -f $cleanCwd
    $hadPrev = Test-Path Env:\GEMINI_ENVIRONMENT_KEY
    $prevVal = if ($hadPrev) { $env:GEMINI_ENVIRONMENT_KEY } else { $null }
    try {
        $env:GEMINI_ENVIRONMENT_KEY = $EnvKey
        return (Start-Process -FilePath $CliPath -ArgumentList $argStr -WindowStyle Hidden -RedirectStandardOutput $StdoutLog -RedirectStandardError $StderrLog -PassThru -ErrorAction Stop)
    } finally {
        if ($hadPrev) {
            $env:GEMINI_ENVIRONMENT_KEY = $prevVal
        } else {
            Remove-Item Env:\GEMINI_ENVIRONMENT_KEY -ErrorAction SilentlyContinue
        }
    }
}

function Stop-GeminiAgentWorkerProcess($WorkerProc) {
    if ($null -eq $WorkerProc) { return }
    try {
        $exited = $true
        if ($WorkerProc.PSObject.Properties['HasExited']) {
            $exited = [bool]$WorkerProc.HasExited
        }
        if (-not $exited -and $WorkerProc.PSObject.Properties['Id'] -and $null -ne $WorkerProc.Id) {
            $wpid = 0
            if ([int]::TryParse([string]$WorkerProc.Id, [ref]$wpid) -and $wpid -gt 0) {
                Stop-Process -Id $wpid -Force -ErrorAction SilentlyContinue
            }
        }
    } catch {}
    try {
        if ($WorkerProc.PSObject.Methods['Dispose']) {
            $WorkerProc.Dispose()
        }
    } catch {}
}

function Resolve-GeminiApiRouteMode {
    param(
        [string]$Prompt = "",
        [string]$Cwd = "",
        [string]$ModelTier = ""
    )
    $body = if ($null -eq $Prompt) { "" } else { [string]$Prompt }
    while ($body.Length -gt 0) {
        $parts = $body -split "`r?`n", 2
        $line = $parts[0]
        if ($line -match '^\s*$' -or $line -match '^\ufeff?\s*@[A-Za-z0-9_-]+\s*:') {
            $body = if ($parts.Length -gt 1) { $parts[1] } else { "" }
        } else {
            break
        }
    }
    $bodyTrim = $body.Trim()
    if ([string]::IsNullOrWhiteSpace($bodyTrim)) {
        return @{ Route = "agent"; Reason = "empty_prompt" }
    }

    # 파일 확장자 또는 저장소/로컬 경로 참조가 있으면 안전하게 에이전트 경로로 보낸다.
    if ($bodyTrim -match '(?i)(?:^|[\s"''`(\[\\/])[^\s"''`<>|]+\.(?:ps1|ts|tsx|js|mjs|json|md|cs|py|java|sql|html|css|yml|yaml|xml|toml|sh|bat)(?=$|[\s"''`)\].,:;!?])') {
        return @{ Route = "agent"; Reason = "file_extension_ref" }
    }
    if ($bodyTrim -match '(?i)(?:^|[\s"''`(\[])(?:(?:runtime|viewer-src|tests|docs|src)[\\/]|[A-Za-z]:\\|\.\\|\./)') {
        return @{ Route = "agent"; Reason = "path_ref" }
    }

    # 파일·저장소·코드·명령 실행 키워드가 있으면 에이전트 경로로 보낸다.
    if ($bodyTrim -match '(?:파일|폴더|디렉터리|디렉토리|저장소|리포|코드베이스|수정|고쳐|고치|변경|편집|구현|리팩터|빌드|테스트|시험|실행|커밋|푸시|브랜치|디프|검증|읽어|읽고|조사|검색|찾아)') {
        return @{ Route = "agent"; Reason = "agent_keyword_ko" }
    }
    if ($bodyTrim -match '(?i)\b(?:as-is|to-be|edit|modify|refactor|implement|fix|patch|git|commit|build|test|vitest|pytest|npm|dotnet|powershell|bash|grep|read\s+file|write\s+file)\b') {
        return @{ Route = "agent"; Reason = "agent_keyword_en" }
    }

    return @{ Route = "text"; Reason = "pure_text" }
}

function Test-GeminiApiAgentRoutingEligible {
    param(
        [string]$FirstModel,
        [string]$RequestedAccount = "",
        [string]$Cmd = "",
        [string]$EffectiveSlashCmd = "",
        [string]$Mode = "",
        [string]$EffectiveMode = "",
        [string]$ConversationId = "",
        [bool]$IsSubWatcher = $false,
        [string]$DataDir = "",
        [string]$ConfigDir = "",
        [int]$BriefChars = 0,
        [int]$MaxBriefChars = 6000,
        [string]$Prompt = "",
        [string]$Cwd = "",
        [string]$ModelTier = ""
    )
    if ($IsSubWatcher) {
        return @{ Eligible = $false; Reason = "sub_watcher" }
    }
    $firstTrim = if ([string]::IsNullOrWhiteSpace($FirstModel)) { "" } else { $FirstModel.Trim() }
    if (-not $firstTrim -or ($firstTrim -notmatch '^(?i)gemini-helium-')) {
        return @{ Eligible = $false; Reason = "non_helium_model" }
    }
    # 큰 작업은 API 로 보내지 않는다. API 에이전트는 도구를 부를 때마다 대화 전체를 다시 보내므로,
    # 파일을 많이 읽는 작업은 무료 등급 분당 토큰 한도(TPM)에 걸려 멈추다 실패한다. 그런 작업은 부계정 · Claude 경로로 간다.
    # 큰 작업 판정: high · xhigh 단계(build-high · deep 등 여러 파일 · 깊은 추론용) 또는 지시문이 길 때.
    if ($firstTrim -match '^(?i)gemini-helium-x?high$') {
        return @{ Eligible = $false; Reason = "large_task_tier" }
    }
    if ($BriefChars -gt $MaxBriefChars) {
        return @{ Eligible = $false; Reason = "large_task_brief" }
    }
    if (-not [string]::IsNullOrWhiteSpace($RequestedAccount)) {
        return @{ Eligible = $false; Reason = "explicit_account" }
    }
    if (-not [string]::IsNullOrWhiteSpace($Cmd) -or -not [string]::IsNullOrWhiteSpace($EffectiveSlashCmd) -or -not [string]::IsNullOrWhiteSpace($Mode) -or -not [string]::IsNullOrWhiteSpace($EffectiveMode)) {
        return @{ Eligible = $false; Reason = "cmd_or_mode" }
    }
    if (-not [string]::IsNullOrWhiteSpace($ConversationId)) {
        return @{ Eligible = $false; Reason = "session_continue" }
    }

    $cfg = Get-GeminiApiConfig -ConfigDir $ConfigDir
    if (-not [bool]$cfg.AgentRouting) {
        return @{ Eligible = $false; Reason = "agent_routing_disabled" }
    }

    $resolvedDataDir = if (-not [string]::IsNullOrWhiteSpace($DataDir)) { $DataDir.Trim() } else { Get-GeminiDataDir }
    if (-not (Test-GeminiApiKeySet -DataDir $resolvedDataDir)) {
        return @{ Eligible = $false; Reason = "no_api_key" }
    }

    $agentId = "antigravity-preview-latest"
    $agentModelCfg = if ($cfg.Contains('AgentModel') -and -not [string]::IsNullOrWhiteSpace([string]$cfg.AgentModel)) { ([string]$cfg.AgentModel).Trim() } else { "" }
    $agentDisplay = if ($agentModelCfg) { "$agentModelCfg (API)" } else { "$script:GeminiAgentDefaultModel (API)" }
    $wantEffort = if ($firstTrim -match '(?i)-medium$') { "medium" } else { "low" }
    $hasAgentCli = (-not [string]::IsNullOrWhiteSpace([string]$cfg.AgentCliPath) -and (Test-Path -LiteralPath ([string]$cfg.AgentCliPath) -PathType Leaf))

    $agentRpdLimit = 100
    if ($cfg.Limits -and $cfg.Limits.Contains($agentId) -and $cfg.Limits[$agentId].Contains('rpd')) {
        $parsedRpd = 0
        if ([int]::TryParse([string]$cfg.Limits[$agentId]['rpd'], [ref]$parsedRpd) -and $parsedRpd -gt 0) {
            $agentRpdLimit = $parsedRpd
        }
    }

    $textCandidates = New-Object System.Collections.Generic.List[string]
    if ($cfg.Contains('TextModels') -and $null -ne $cfg.TextModels) {
        foreach ($tm in @($cfg.TextModels)) {
            $tmTrim = ([string]$tm).Trim()
            if ($tmTrim -and -not ($textCandidates -icontains $tmTrim)) {
                [void]$textCandidates.Add($tmTrim)
            }
        }
    }
    if ($textCandidates.Count -eq 0) {
        [void]$textCandidates.Add("gemini-helium")
    }

    $routeInfo = if ([string]::IsNullOrWhiteSpace($Prompt)) {
        @{ Route = "agent"; Reason = "no_prompt" }
    } else {
        Resolve-GeminiApiRouteMode -Prompt $Prompt -Cwd $Cwd -ModelTier $ModelTier
    }

    if ([string]$routeInfo.Route -eq "text") {
        $lastTextUsed = 0
        $lastTextLimit = 20
        foreach ($candTextModel in $textCandidates) {
            $candRpdLimit = 20
            if ($cfg.Limits -and $cfg.Limits.Contains($candTextModel) -and $cfg.Limits[$candTextModel].Contains('rpd')) {
                $parsedTextRpd = 0
                if ([int]::TryParse([string]$cfg.Limits[$candTextModel]['rpd'], [ref]$parsedTextRpd) -and $parsedTextRpd -gt 0) {
                    $candRpdLimit = $parsedTextRpd
                }
            }
            $textUsage = Get-GeminiApiUsageToday -Model $candTextModel -DataDir $resolvedDataDir
            $textUsedToday = [int]$textUsage.Requests
            $lastTextUsed = $textUsedToday
            $lastTextLimit = $candRpdLimit
            if ($textUsedToday -lt $candRpdLimit) {
                $candDisplay = if ($candTextModel -ieq "gemini-helium") { "gemini-helium (Text) (API)" } else { "$candTextModel (Text) (API)" }
                # Helium 텍스트 경로에서 quick/low 는 minimal 사고 수준으로 지연·사고 토큰을 최소화하고, Hydrogen 은 minimal 미지원(HTTP 400)이라 low 를 쓴다.
                $candThinking = if ($candTextModel -ieq "gemini-helium" -and $wantEffort -eq "low") {
                    "minimal"
                } else {
                    $wantEffort
                }
                return @{
                    Eligible       = $true
                    Reason         = ""
                    Route          = "text"
                    RouteReason    = [string]$routeInfo.Reason
                    TargetModel    = $candTextModel
                    DisplayModel   = $candDisplay
                    ThinkingLevel  = $candThinking
                    CliPath        = [string]$cfg.AgentCliPath
                    MaxTotalTokens = [int]$cfg.MaxTotalTokens
                    RpdLimit       = $candRpdLimit
                    UsedToday      = $textUsedToday
                }
            }
        }
        if ($hasAgentCli) {
            $agentUsage = Get-GeminiApiUsageToday -Model $agentId -DataDir $resolvedDataDir
            $agentUsedToday = [int]$agentUsage.Requests
            if ($agentUsedToday -lt $agentRpdLimit) {
                return @{
                    Eligible       = $true
                    Reason         = ""
                    Route          = "agent"
                    RouteReason    = "text_rpd_fallback"
                    TargetModel    = $agentId
                    DisplayModel   = $agentDisplay
                    AgentModel     = $agentModelCfg
                    ThinkingLevel  = ""
                    CliPath        = [string]$cfg.AgentCliPath
                    MaxTotalTokens = [int]$cfg.MaxTotalTokens
                    RpdLimit       = $agentRpdLimit
                    UsedToday      = $agentUsedToday
                }
            }
        }
        return @{ Eligible = $false; Reason = "rpd_limit_reached"; Route = "text"; UsedToday = $lastTextUsed; RpdLimit = $lastTextLimit }
    }

    if (-not $hasAgentCli) {
        return @{ Eligible = $false; Reason = "no_agent_cli"; Route = "agent" }
    }

    $todayUsage = Get-GeminiApiUsageToday -Model $agentId -DataDir $resolvedDataDir
    $usedToday = [int]$todayUsage.Requests
    if ($usedToday -ge $agentRpdLimit) {
        return @{ Eligible = $false; Reason = "rpd_limit_reached"; Route = "agent"; UsedToday = $usedToday; RpdLimit = $agentRpdLimit }
    }

    return @{
        Eligible       = $true
        Reason         = ""
        Route          = "agent"
        RouteReason    = [string]$routeInfo.Reason
        TargetModel    = $agentId
        DisplayModel   = $agentDisplay
        AgentModel     = $agentModelCfg
        CliPath        = [string]$cfg.AgentCliPath
        MaxTotalTokens = [int]$cfg.MaxTotalTokens
        RpdLimit       = $agentRpdLimit
        UsedToday      = $usedToday
    }
}

function Format-GeminiApiFallbackReason($ApiResult) {
    if ($null -eq $ApiResult) { return "error" }
    $httpCode = 0
    if ($ApiResult -is [System.Collections.IDictionary] -and $ApiResult.Contains('HttpCode') -and $null -ne $ApiResult['HttpCode']) {
        [void][int]::TryParse([string]$ApiResult['HttpCode'], [ref]$httpCode)
    }
    if ($httpCode -gt 0) {
        return "HTTP $httpCode"
    }
    $errText = if ($ApiResult -is [System.Collections.IDictionary] -and $ApiResult.Contains('Error')) { [string]$ApiResult['Error'] } else { "" }
    if ($errText -match '작업자 프로세스') {
        return "worker_failed"
    }
    $clean = ($errText -replace '[\r\n]+', ' ').Trim()
    if (-not $clean) { return "error" }
    if ($clean.Length -gt 80) { return $clean.Substring(0, 80) }
    return $clean
}

# ---- 진행 정보(뷰어 실행 중 카드용) ----
# 실행 중 상태 조회 응답에는 단계(steps)가 오지 않는다. 그래서 작업자(environments connect)의 stderr 로그에 찍히는
# "Executing function <이름>" 줄을 도구 호출로 읽고, 응답에 steps 가 있으면 그것도 쓴다. 결과는 <작업 ID>.progress 에 남긴다.
# 형식은 Claude 진단 진행 파일과 같다: { task_id, updated_at, total, steps:[{at, kind('tool'|'text'), title, detail?}] }.
function Get-GeminiAgentWorkerLogSteps([string]$LogPath, [string[]]$Secrets) {
    $out = New-Object System.Collections.ArrayList
    if ([string]::IsNullOrWhiteSpace($LogPath) -or -not (Test-Path -LiteralPath $LogPath -PathType Leaf)) { return @() }
    $text = ""
    try {
        # 작업자가 쓰는 중인 파일이라 공유 모드로 연다.
        $fs = [System.IO.File]::Open($LogPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
        try {
            $sr = New-Object System.IO.StreamReader($fs, (New-Object System.Text.UTF8Encoding($false)))
            $text = $sr.ReadToEnd()
        } finally { $fs.Dispose() }
    } catch { return @() }
    foreach ($ln in @($text -split "\r?\n")) {
        $m = [regex]::Match($ln, '^\d{4}/\d{2}/\d{2} (\d{2}:\d{2}:\d{2}) .*?Executing function (\S+)')
        if (-not $m.Success) { continue }
        [void]$out.Add([ordered]@{ at = $m.Groups[1].Value; kind = "tool"; title = (Protect-GeminiAgentSecret $m.Groups[2].Value $Secrets); detail = "" })
    }
    return @($out)
}
function Get-GeminiAgentArgSummary($Args_) {
    if ($null -eq $Args_) { return "" }
    $obj = $Args_
    if ($obj -is [string]) {
        $s = $obj.Trim()
        if ($s.StartsWith("{")) { try { $obj = ConvertFrom-Json -InputObject $s -ErrorAction Stop } catch { return $s } } else { return $s }
    }
    foreach ($k in @("file_path", "path", "command", "pattern", "query", "url", "file", "TargetFile", "AbsolutePath", "DirectoryPath", "CommandLine")) {
        if ($obj.PSObject.Properties[$k] -and -not [string]::IsNullOrWhiteSpace([string]$obj.$k)) { return ([string]$obj.$k).Trim() }
    }
    try { return (ConvertTo-Json -InputObject $obj -Compress -Depth 3) } catch { return "" }
}

function Get-GeminiAgentResponseToolCalls($ResponseObj, [string[]]$Secrets) {
    $out = New-Object System.Collections.ArrayList
    if ($null -eq $ResponseObj -or -not $ResponseObj.PSObject.Properties['steps'] -or $null -eq $ResponseObj.steps) { return @() }
    foreach ($step in @($ResponseObj.steps)) {
        if ($null -eq $step) { continue }
        $stype = if ($step.PSObject.Properties['type'] -and $null -ne $step.type) { ([string]$step.type).Trim() } else { "" }
        # 도구 결과(function_result)도 name 을 가지므로 호출로 세지 않는다.
        if ($stype -ieq "model_output" -or $stype -ieq "thought" -or $stype -match 'result') { continue }

        $callName = ""
        $subObj = $null
        if ($step.PSObject.Properties['name'] -and -not [string]::IsNullOrWhiteSpace([string]$step.name)) {
            $callName = ([string]$step.name).Trim()
        }
        foreach ($ck in @("function_call", "functionCall", "call")) {
            if ($step.PSObject.Properties[$ck] -and $null -ne $step.$ck) {
                $cand = $step.$ck
                if ($cand.PSObject.Properties['name'] -and -not [string]::IsNullOrWhiteSpace([string]$cand.name)) {
                    $subObj = $cand
                    if (-not $callName) { $callName = ([string]$cand.name).Trim() }
                    break
                }
            }
        }
        if (-not $callName) { continue }

        $argVal = $null
        foreach ($src in @($subObj, $step)) {
            if ($null -eq $src) { continue }
            foreach ($ak in @("arguments", "args", "input", "parameters")) {
                if ($src.PSObject.Properties[$ak] -and $null -ne $src.$ak) {
                    $argVal = $src.$ak
                    break
                }
            }
            if ($null -ne $argVal) { break }
        }
        $det = ((Get-GeminiAgentArgSummary $argVal) -replace '\s+', ' ').Trim()
        if ($det.Length -gt 120) { $det = $det.Substring(0, 120) }
        # view_file 의 StartLine · EndLine 은 Agy 경로 기록과 같이 "경로 (시작~끝행)" 으로 붙인다.
        if ($det -and $null -ne $argVal -and $argVal -isnot [string]) {
            $sl = $null; $el = $null
            if ($argVal.PSObject.Properties['StartLine']) { $sl = [string]$argVal.StartLine }
            if ($argVal.PSObject.Properties['EndLine']) { $el = [string]$argVal.EndLine }
            if ($sl -match '^\d+$' -and $el -match '^\d+$') { $det = "$det (${sl}~${el}행)" }
        }
        [void]$out.Add([ordered]@{
            name   = (Protect-GeminiAgentSecret $callName $Secrets)
            detail = (Protect-GeminiAgentSecret $det $Secrets)
        })
    }
    return @($out)
}

function Merge-GeminiAgentToolDetails($LogSteps, $Calls) {
    if ($null -eq $LogSteps) { return @() }
    $callList = @($Calls)
    if ($callList.Count -eq 0) { return @($LogSteps) }
    $used = New-Object 'bool[]' $callList.Count
    foreach ($st in $LogSteps) {
        if ($null -eq $st) { continue }
        $isDict = $st -is [System.Collections.IDictionary]
        $kind = ""
        $title = ""
        $detail = ""
        if ($isDict) {
            if ($st.Contains('kind') -and $null -ne $st['kind']) { $kind = [string]$st['kind'] }
            if ($st.Contains('title') -and $null -ne $st['title']) { $title = ([string]$st['title']).Trim() }
            if ($st.Contains('detail') -and $null -ne $st['detail']) { $detail = ([string]$st['detail']).Trim() }
        } else {
            if ($st.PSObject.Properties['kind'] -and $null -ne $st.kind) { $kind = [string]$st.kind }
            if ($st.PSObject.Properties['title'] -and $null -ne $st.title) { $title = ([string]$st.title).Trim() }
            if ($st.PSObject.Properties['detail'] -and $null -ne $st.detail) { $detail = ([string]$st.detail).Trim() }
        }
        if ($kind -ne "tool" -or [string]::IsNullOrWhiteSpace($title) -or -not [string]::IsNullOrWhiteSpace($detail)) { continue }

        for ($j = 0; $j -lt $callList.Count; $j++) {
            if ($used[$j]) { continue }
            $c = $callList[$j]
            if ($null -eq $c) { continue }
            $cName = if ($c -is [System.Collections.IDictionary]) {
                if ($c.Contains('name') -and $null -ne $c['name']) { ([string]$c['name']).Trim() } else { "" }
            } elseif ($c.PSObject.Properties['name'] -and $null -ne $c.name) {
                ([string]$c.name).Trim()
            } else { "" }
            if ($cName -ne $title) { continue }

            $cDetail = if ($c -is [System.Collections.IDictionary]) {
                if ($c.Contains('detail') -and $null -ne $c['detail']) { [string]$c['detail'] } else { "" }
            } elseif ($c.PSObject.Properties['detail'] -and $null -ne $c.detail) {
                [string]$c.detail
            } else { "" }
            $used[$j] = $true
            if ($isDict) {
                $st['detail'] = $cDetail
            } elseif ($st.PSObject.Properties['detail']) {
                $st.detail = $cDetail
            }
            break
        }
    }
    return @($LogSteps)
}

function Write-GeminiAgentStepsShape([string]$Path, $ResponseObj) {
    if ([string]::IsNullOrWhiteSpace($Path) -or $null -eq $ResponseObj) { return }
    try {
        $dir = Split-Path -Parent $Path
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        $shapes = New-Object System.Collections.ArrayList
        if ($ResponseObj.PSObject.Properties['steps'] -and $null -ne $ResponseObj.steps) {
            foreach ($step in @($ResponseObj.steps)) {
                if ($null -eq $step) { continue }
                $stype = if ($step.PSObject.Properties['type'] -and $null -ne $step.type) { [string]$step.type } else { "" }
                $keys = New-Object System.Collections.ArrayList
                foreach ($prop in $step.PSObject.Properties) {
                    $k = $prop.Name
                    [void]$keys.Add($k)
                    $v = $prop.Value
                    if ($null -ne $v) {
                        if ($v -is [System.Collections.IDictionary]) {
                            foreach ($sk in $v.Keys) { [void]$keys.Add("$k.$sk") }
                        } elseif ($v -is [System.Management.Automation.PSCustomObject]) {
                            foreach ($sp in $v.PSObject.Properties) { [void]$keys.Add("$k.$($sp.Name)") }
                        }
                    }
                }
                [void]$shapes.Add([ordered]@{ type = $stype; keys = @($keys) })
            }
        }
        $json = if ($shapes.Count -eq 0) { "[]" } else { ConvertTo-Json -InputObject @($shapes) -Compress -Depth 4 }
        [System.IO.File]::WriteAllText($Path, $json, (New-Object System.Text.UTF8Encoding($false)))
    } catch {
        # 진단 기록 실패는 작업을 막지 않는다.
    }
}

function Get-GeminiAgentProgressSteps($ResponseObj, [string[]]$Secrets) {
    $out = New-Object System.Collections.ArrayList
    if ($null -eq $ResponseObj -or -not $ResponseObj.PSObject.Properties['steps'] -or $null -eq $ResponseObj.steps) { return @() }
    foreach ($step in @($ResponseObj.steps)) {
        if ($null -eq $step) { continue }
        $stype = if ($step.PSObject.Properties['type']) { ([string]$step.type).Trim() } else { "" }
        if ($stype -eq "model_output") {
            $txt = ""
            if ($step.PSObject.Properties['content'] -and $null -ne $step.content) {
                $txt = (@($step.content) | ForEach-Object { if ($_ -and $_.PSObject.Properties['text']) { [string]$_.text } }) -join ""
            }
            $txt = ($txt -replace '\s+', ' ').Trim()
            if ($txt) {
                if ($txt.Length -gt 200) { $txt = $txt.Substring(0, 200) }
                [void]$out.Add([ordered]@{ kind = "text"; title = (Protect-GeminiAgentSecret $txt $Secrets); detail = "" })
            }
        } elseif ($stype -match 'call' -and $step.PSObject.Properties['name'] -and -not [string]::IsNullOrWhiteSpace([string]$step.name)) {
            $argVal = $null
            foreach ($ak in @("arguments", "args", "input")) {
                if ($step.PSObject.Properties[$ak] -and $null -ne $step.$ak) { $argVal = $step.$ak; break }
            }
            $det = (Get-GeminiAgentArgSummary $argVal) -replace '\s+', ' '
            if ($det.Length -gt 120) { $det = $det.Substring(0, 120) }
            [void]$out.Add([ordered]@{ kind = "tool"; title = (Protect-GeminiAgentSecret ([string]$step.name).Trim() $Secrets); detail = (Protect-GeminiAgentSecret $det.Trim() $Secrets) })
        }
    }
    return @($out)
}

function Write-GeminiAgentProgressFile([string]$Path, [string]$TaskId, $Steps, [int]$Total) {
    if ([string]::IsNullOrWhiteSpace($Path)) { return }
    $tmp = ""
    try {
        $dir = Split-Path -Parent $Path
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        $list = @($Steps)
        if ($list.Count -gt 40) { $list = @($list[($list.Count - 40)..($list.Count - 1)]) }
        $data = [ordered]@{
            task_id    = $TaskId
            updated_at = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
            total      = $Total
            steps      = $list
        }
        $tmp = "$Path.$PID.tmp"
        [System.IO.File]::WriteAllText($tmp, (ConvertTo-Json -InputObject $data -Compress -Depth 5), (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $tmp -Destination $Path -Force
    } catch {
        # 진행 기록 실패는 작업을 막지 않는다.
        if ($tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
}

# 진행 단계({at, kind, title, detail}) 목록을 완료 기록(tasks.process / Read-AgyProcessSteps) 형식으로 바꾼다.
function ConvertFrom-GeminiProgressSteps($Steps) {
    $out = New-Object System.Collections.ArrayList
    if ($null -eq $Steps) { return @() }
    $idx = 0
    foreach ($st in @($Steps)) {
        if ($null -eq $st) { continue }
        $idx++
        $at = ""
        $title = ""
        $detail = ""
        if ($st -is [System.Collections.IDictionary]) {
            if ($st.Contains('at') -and $null -ne $st['at']) { $at = [string]$st['at'] }
            if ($st.Contains('title') -and $null -ne $st['title']) { $title = [string]$st['title'] }
            if ($st.Contains('detail') -and $null -ne $st['detail']) { $detail = [string]$st['detail'] }
        } else {
            if ($st.PSObject.Properties['at'] -and $null -ne $st.at) { $at = [string]$st.at }
            if ($st.PSObject.Properties['title'] -and $null -ne $st.title) { $title = [string]$st.title }
            if ($st.PSObject.Properties['detail'] -and $null -ne $st.detail) { $detail = [string]$st.detail }
        }
        [void]$out.Add([ordered]@{
            n      = $idx
            at     = $at
            ts     = ""
            tool   = $title
            detail = $detail
            label  = ""
            think  = ""
        })
    }
    return @($out)
}

function Read-GeminiProgressFileAsProcess([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @() }
    try {
        $raw = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
        if ([string]::IsNullOrWhiteSpace($raw)) { return @() }
        $obj = ConvertFrom-Json -InputObject $raw.TrimStart([char]0xFEFF) -ErrorAction Stop
        if ($null -eq $obj -or -not $obj.PSObject.Properties['steps'] -or $null -eq $obj.steps) { return @() }
        return @(ConvertFrom-GeminiProgressSteps $obj.steps)
    } catch {
        return @()
    }
}

function Invoke-GeminiAgentTask {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Brief,
        [string]$Cwd = "",
        [string]$Model = "gemini-helium-medium",
        [string]$AgentModel = "",
        [int]$WaitSec = 480,
        [string]$CancelFile = "",
        [string]$ProgressFile = "",
        [string]$DataDir = "",
        [string]$ConfigDir = "",
        [string]$ApiKey = "",
        [string]$CliPath = "",
        [int]$MaxTotalTokens = 0,
        [int]$WorkerStartupWaitMs = 4000,
        [int]$PollIntervalMs = 5000,
        # 진행 없음(작업자 로그 · steps · updated 변화 없음)이 이만큼 이어지면 멈춘 것으로 보고 취소한다. 0 이면 끈다.
        [int]$StallSec = 240,
        [int]$HttpTimeoutSec = 60,
        [scriptblock]$HttpSender = $null,
        [string]$TaskId = ""
    )

    # ApiRequests = 이 작업이 쓴 API 요청 수(추정) = interaction 생성 1 + 작업자 로그의 도구 호출(Executing function) 수.
    #   에이전트는 도구를 부를 때마다 모델을 다시 부르므로 도구 호출 한 번이 모델 요청 한 번과 같다고 본다. 서버가 정확한 수를 주지 않아 추정이다.
    # HttpCalls = 이 실행기가 보낸 HTTP 호출 수(환경 생성 · interaction 생성 · 상태 조회 · 취소 · 환경 삭제), ToolCalls = 도구 호출 수.
    $script:GeminiAgentHttpCalls = 0
    $result = [ordered]@{
        Ok            = $false
        Status        = "error"
        Text          = ""
        TotalTokens   = $null
        InputTokens   = $null
        CachedTokens  = $null
        OutputTokens  = $null
        ThoughtTokens = $null
        ToolUseTokens = $null
        HttpCode      = 0
        Error         = ""
        InteractionId = ""
        CancelReason  = ""
        ApiRequests   = 0
        ToolCalls     = 0
        HttpCalls     = 0
        ProcessSteps  = @()
    }

    $resolvedDataDir = if (-not [string]::IsNullOrWhiteSpace($DataDir)) { $DataDir.Trim() } else { Get-GeminiDataDir }
    $cfg = Get-GeminiApiConfig -ConfigDir $ConfigDir
    $effectiveApiKey = if (-not [string]::IsNullOrWhiteSpace($ApiKey)) { $ApiKey.Trim() } else { Get-GeminiApiKey -DataDir $resolvedDataDir }
    $effectiveCliPath = if (-not [string]::IsNullOrWhiteSpace($CliPath)) { [System.Environment]::ExpandEnvironmentVariables($CliPath.Trim()) } else { [string]$cfg.AgentCliPath }
    $effectiveMaxTokens = if ($MaxTotalTokens -gt 0) { $MaxTotalTokens } elseif ($cfg.MaxTotalTokens -gt 0) { [int]$cfg.MaxTotalTokens } else { 200000 }
    $effectiveAgentModel = if (-not [string]::IsNullOrWhiteSpace($AgentModel)) {
        $AgentModel.Trim()
    } elseif ($cfg.Contains('AgentModel') -and -not [string]::IsNullOrWhiteSpace([string]$cfg.AgentModel)) {
        ([string]$cfg.AgentModel).Trim()
    } else {
        ""
    }

    if ([string]::IsNullOrWhiteSpace($effectiveApiKey)) {
        $result.Error = "Gemini API 키가 설정되어 있지 않습니다."
        return $result
    }
    if ([string]::IsNullOrWhiteSpace($effectiveCliPath) -or -not (Test-Path -LiteralPath $effectiveCliPath -PathType Leaf)) {
        $result.Error = "에이전트 CLI 파일을 찾을 수 없습니다."
        return $result
    }

    $baseUrl = "https://generativelanguage.googleapis.com/v1beta"
    $agentId = "antigravity-preview-latest"
    $envId = ""
    $envKey = ""
    $workerProc = $null
    $workCwd = ""
    $createdTempCwd = $false
    $interactionHttpReceived = $false
    $secrets = @($effectiveApiKey)

    # 진행 파일: 지정이 없으면 취소 표시 파일(<작업 ID>.cancel)과 같은 폴더에 <작업 ID>.progress 를 쓴다.
    $progressPath = $ProgressFile
    if ([string]::IsNullOrWhiteSpace($progressPath) -and $CancelFile -match '\.cancel$') {
        $progressPath = ($CancelFile -replace '\.cancel$', '.progress')
    }
    $progressTaskId = if ($progressPath) { [System.IO.Path]::GetFileNameWithoutExtension($progressPath) } else { "" }
    $progressSeen = 0
    $progressSteps = New-Object System.Collections.ArrayList

    try {
        # 1. 자체 호스팅 환경 생성
        $envBody = ConvertTo-Json -InputObject ([ordered]@{ mode = "self_hosted" }) -Compress
        try {
            $envResp = Invoke-GeminiAgentHttp -Method "POST" -Uri "$baseUrl/environments" -ApiKey $effectiveApiKey -BodyJson $envBody -TimeoutSeconds $HttpTimeoutSec -HttpSender $HttpSender
        } catch {
            $result.Error = Protect-GeminiAgentSecret $_.Exception.Message $secrets
            return $result
        }

        if ($envResp.StatusCode -lt 200 -or $envResp.StatusCode -ge 300) {
            $result.HttpCode = [int]$envResp.StatusCode
            $result.Error = Get-GeminiAgentErrorMessage $envResp.StatusCode $envResp.Body $secrets
            return $result
        }

        $envObj = $null
        try {
            $envObj = ConvertFrom-Json -InputObject ([string]$envResp.Body).TrimStart([char]0xFEFF) -ErrorAction Stop
        } catch {
            $result.HttpCode = [int]$envResp.StatusCode
            $result.Error = "환경 생성 응답을 JSON 으로 해석하지 못했습니다."
            return $result
        }

        $rawEnvId = if ($envObj.PSObject.Properties['id'] -and $envObj.id) {
            [string]$envObj.id
        } elseif ($envObj.PSObject.Properties['name'] -and $envObj.name) {
            [string]$envObj.name
        } else { "" }
        $envId = ($rawEnvId.Trim() -replace '^environments/', '')
        $envKey = if ($envObj.PSObject.Properties['environment_key'] -and $envObj.environment_key) { [string]$envObj.environment_key } else { "" }
        if ($envKey) { $secrets += $envKey }

        if ([string]::IsNullOrWhiteSpace($envId) -or [string]::IsNullOrWhiteSpace($envKey)) {
            $result.HttpCode = [int]$envResp.StatusCode
            $result.Error = "환경 생성 응답에 id 또는 environment_key 가 없습니다."
            return $result
        }

        # 2. 작업자 실행 (--disable-bash, GEMINI_ENVIRONMENT_KEY 환경 변수, Hidden, 로그 파일)
        if (-not [string]::IsNullOrWhiteSpace($Cwd)) {
            $workCwd = $Cwd.Trim()
        } else {
            $tmpBase = Join-Path $resolvedDataDir "tmp"
            $workCwd = Join-Path $tmpBase ("agent-cwd-" + [Guid]::NewGuid().ToString("N"))
            New-Item -ItemType Directory -Force -Path $workCwd | Out-Null
            $createdTempCwd = $true
        }

        $logsDir = Join-Path $resolvedDataDir "logs"
        if (-not (Test-Path -LiteralPath $logsDir -PathType Container)) {
            New-Item -ItemType Directory -Force -Path $logsDir | Out-Null
        }
        $logTag = "gemini-agent-" + [DateTime]::UtcNow.ToString("yyyyMMdd-HHmmss") + "-" + ([Guid]::NewGuid().ToString("N").Substring(0, 8))
        $stdoutLog = Join-Path $logsDir ($logTag + ".stdout.log")
        $stderrLog = Join-Path $logsDir ($logTag + ".stderr.log")

        try {
            $workerProc = Start-GeminiAgentWorkerProcess -CliPath $effectiveCliPath -WorkCwd $workCwd -EnvKey $envKey -StdoutLog $stdoutLog -StderrLog $stderrLog
        } catch {
            $result.Error = Protect-GeminiAgentSecret ("작업자 프로세스를 시작하지 못했습니다: " + $_.Exception.Message) $secrets
            return $result
        }

        if ($WorkerStartupWaitMs -gt 0) {
            $waitedMs = 0
            while ($waitedMs -lt $WorkerStartupWaitMs) {
                if ($CancelFile -and (Test-Path -LiteralPath $CancelFile)) {
                    $result.Status = "cancelled"
                    $result.CancelReason = "user"
                    $result.Error = "사용자 요청으로 취소되었습니다."
                    return $result
                }
                if ($workerProc -and $workerProc.HasExited) {
                    break
                }
                $stepMs = [Math]::Min(250, $WorkerStartupWaitMs - $waitedMs)
                Start-Sleep -Milliseconds $stepMs
                $waitedMs += $stepMs
            }
        }
        if ($workerProc -and $workerProc.HasExited) {
            $exitCodeStr = ""
            try { $exitCodeStr = " (exit $($workerProc.ExitCode))" } catch {}
            $result.Error = "작업자 프로세스가 시작 직후 종료되었습니다$exitCodeStr."
            return $result
        }

        # 3. Interaction 생성 (background=true)
        $agentConfigObj = [ordered]@{
            type             = "antigravity"
            max_total_tokens = $effectiveMaxTokens
        }
        if ($effectiveAgentModel) {
            $agentConfigObj['model'] = $effectiveAgentModel
        }
        $interPayload = [ordered]@{
            agent        = $agentId
            input        = $Brief
            environment  = $envId
            agent_config = $agentConfigObj
            background   = $true
        }
        $interBody = ConvertTo-Json -InputObject $interPayload -Compress -Depth 6
        try {
            $interResp = Invoke-GeminiAgentHttp -Method "POST" -Uri "$baseUrl/interactions" -ApiKey $effectiveApiKey -BodyJson $interBody -TimeoutSeconds $HttpTimeoutSec -HttpSender $HttpSender
        } catch {
            $result.Error = Protect-GeminiAgentSecret $_.Exception.Message $secrets
            return $result
        }

        if ($interResp.StatusCode -gt 0) {
            $interactionHttpReceived = $true
        }
        if ($interResp.StatusCode -lt 200 -or $interResp.StatusCode -ge 300) {
            $result.HttpCode = [int]$interResp.StatusCode
            $result.Error = Get-GeminiAgentErrorMessage $interResp.StatusCode $interResp.Body $secrets
            return $result
        }

        $interObj = $null
        try {
            $interObj = ConvertFrom-Json -InputObject ([string]$interResp.Body).TrimStart([char]0xFEFF) -ErrorAction Stop
        } catch {
            $result.HttpCode = [int]$interResp.StatusCode
            $result.Error = "Interaction 응답을 JSON 으로 해석하지 못했습니다."
            return $result
        }

        $rawInterId = if ($interObj.PSObject.Properties['id'] -and $interObj.id) {
            [string]$interObj.id
        } elseif ($interObj.PSObject.Properties['name'] -and $interObj.name) {
            [string]$interObj.name
        } else { "" }
        $interactionId = ($rawInterId.Trim() -replace '^interactions/', '')
        if ([string]::IsNullOrWhiteSpace($interactionId)) {
            $result.HttpCode = [int]$interResp.StatusCode
            $result.Error = "Interaction 응답에 id 가 없습니다."
            return $result
        }
        $result.InteractionId = $interactionId

        $initialStatus = if ($interObj.PSObject.Properties['status'] -and $interObj.status) { ([string]$interObj.status).Trim() } else { "in_progress" }
        if ($initialStatus -and $initialStatus -ine "in_progress") {
            Write-GeminiAgentStepsShape (Join-Path $logsDir ($logTag + ".steps-shape.json")) $interObj
            $result.HttpCode = [int]$interResp.StatusCode
            $result.Status = $initialStatus
            $result.Text = Get-GeminiAgentOutputText $interObj
            $usageBr = Get-GeminiAgentUsageBreakdown $interObj
            $result.TotalTokens   = $usageBr.Total
            $result.InputTokens   = $usageBr.Input
            $result.CachedTokens  = $usageBr.Cached
            $result.OutputTokens  = $usageBr.Output
            $result.ThoughtTokens = $usageBr.Thought
            $result.ToolUseTokens = $usageBr.ToolUse
            if ($initialStatus -ieq "completed") {
                $result.Ok = $true
            } else {
                $result.Error = Get-GeminiAgentErrorMessage $interResp.StatusCode $interResp.Body $secrets
            }
            return $result
        }

        # 4. 폴링 (5초마다 GET /v1beta/interactions/{id})
        $effectiveWaitSec = [Math]::Max(1, $WaitSec)
        $deadline = [DateTime]::UtcNow.AddSeconds($effectiveWaitSec)
        $pollFailures = 0
        $maxPollFailures = 3
        $lastActivitySig = $null
        $lastActivityAt = [DateTime]::UtcNow
        while ($true) {
            $cancelKind = ""
            if ($CancelFile -and (Test-Path -LiteralPath $CancelFile)) {
                $cancelKind = "user"
            } elseif ([DateTime]::UtcNow -ge $deadline) {
                $cancelKind = "timeout"
            } else {
                $sleepLeft = [Math]::Max(0, $PollIntervalMs)
                while ($sleepLeft -gt 0) {
                    if ($CancelFile -and (Test-Path -LiteralPath $CancelFile)) {
                        $cancelKind = "user"
                        break
                    }
                    if ([DateTime]::UtcNow -ge $deadline) {
                        $cancelKind = "timeout"
                        break
                    }
                    $slice = [Math]::Min(250, $sleepLeft)
                    Start-Sleep -Milliseconds $slice
                    $sleepLeft -= $slice
                }
                if (-not $cancelKind) {
                    if ($CancelFile -and (Test-Path -LiteralPath $CancelFile)) {
                        $cancelKind = "user"
                    } elseif ([DateTime]::UtcNow -ge $deadline) {
                        $cancelKind = "timeout"
                    }
                }
            }

            if ($cancelKind) {
                try {
                    [void](Invoke-GeminiAgentHttp -Method "POST" -Uri "$baseUrl/interactions/$interactionId/cancel" -ApiKey $effectiveApiKey -BodyJson "{}" -TimeoutSeconds $HttpTimeoutSec -HttpSender $HttpSender)
                } catch {}
                $result.Ok = $false
                $result.Status = "cancelled"
                $result.CancelReason = $cancelKind
                $result.Error = if ($cancelKind -eq "user") {
                    "사용자 요청으로 취소되었습니다."
                } else {
                    "대기 한도(${effectiveWaitSec}초)를 넘어 취소되었습니다."
                }
                return $result
            }

            # 상태 조회 한 번이 시간 초과 · 연결 오류 · 5xx · 429 로 실패해도 작업은 서버에서 계속 돌고 있으므로
            # 바로 실패로 끝내지 않고 연속 $maxPollFailures 번까지 다시 조회한다(대기 한도 안에서).
            $pollError = ""
            $pollResp = $null
            try {
                $pollResp = Invoke-GeminiAgentHttp -Method "GET" -Uri "$baseUrl/interactions/$interactionId" -ApiKey $effectiveApiKey -TimeoutSeconds $HttpTimeoutSec -HttpSender $HttpSender
                if ($pollResp.StatusCode -ge 500 -or $pollResp.StatusCode -eq 429) {
                    $pollError = Get-GeminiAgentErrorMessage $pollResp.StatusCode $pollResp.Body $secrets
                }
            } catch {
                $pollError = Protect-GeminiAgentSecret $_.Exception.Message $secrets
            }
            if ($pollError) {
                $pollFailures++
                if ($pollFailures -lt $maxPollFailures) { continue }
                if ($pollResp) { $result.HttpCode = [int]$pollResp.StatusCode }
                $result.Status = "error"
                $result.Error = "상태 조회가 연속 $pollFailures 번 실패했습니다: $pollError"
                return $result
            }
            $pollFailures = 0

            if ($pollResp.StatusCode -lt 200 -or $pollResp.StatusCode -ge 300) {
                $result.HttpCode = [int]$pollResp.StatusCode
                $result.Status = "error"
                $result.Error = Get-GeminiAgentErrorMessage $pollResp.StatusCode $pollResp.Body $secrets
                return $result
            }

            $pollObj = $null
            try {
                $pollObj = ConvertFrom-Json -InputObject ([string]$pollResp.Body).TrimStart([char]0xFEFF) -ErrorAction Stop
            } catch {
                $result.HttpCode = [int]$pollResp.StatusCode
                $result.Status = "error"
                $result.Error = "Interaction 상태 응답을 JSON 으로 해석하지 못했습니다."
                return $result
            }

            $curStatus = if ($pollObj.PSObject.Properties['status'] -and $pollObj.status) { ([string]$pollObj.status).Trim() } else { "" }
            $isTerminal = ($curStatus -ine "in_progress")

            if ($isTerminal) {
                Write-GeminiAgentStepsShape (Join-Path $logsDir ($logTag + ".steps-shape.json")) $pollObj
            }

            try {
                $allSteps = @(Get-GeminiAgentProgressSteps $pollObj $secrets)
                # 실행 중에는 응답에 steps 가 없으므로 작업자 로그의 도구 호출을 쓴다(시각은 로그 값 그대로).
                $logSteps = @(Get-GeminiAgentWorkerLogSteps $stderrLog $secrets)
                if ($isTerminal) {
                    if ($logSteps.Count -gt $progressSeen) {
                        for ($pi = $progressSeen; $pi -lt $logSteps.Count; $pi++) { [void]$progressSteps.Add($logSteps[$pi]) }
                        $progressSeen = $logSteps.Count
                    } elseif ($logSteps.Count -eq 0 -and $allSteps.Count -gt $progressSeen) {
                        $nowAt = (Get-Date).ToString("HH:mm:ss")
                        for ($pi = $progressSeen; $pi -lt $allSteps.Count; $pi++) {
                            $allSteps[$pi]['at'] = $nowAt
                            [void]$progressSteps.Add($allSteps[$pi])
                        }
                        $progressSeen = $allSteps.Count
                    }
                    $calls = @(Get-GeminiAgentResponseToolCalls $pollObj $secrets)
                    if ($calls.Count -gt 0 -and $progressSteps.Count -gt 0) {
                        [void](Merge-GeminiAgentToolDetails $progressSteps $calls)
                    }
                    if ($progressPath -and $progressSteps.Count -gt 0) {
                        Write-GeminiAgentProgressFile $progressPath $progressTaskId $progressSteps $progressSeen
                    }
                } elseif ($progressPath) {
                    if ($logSteps.Count -gt $progressSeen -and $logSteps.Count -ge $allSteps.Count) {
                        for ($pi = $progressSeen; $pi -lt $logSteps.Count; $pi++) { [void]$progressSteps.Add($logSteps[$pi]) }
                        $progressSeen = $logSteps.Count
                        Write-GeminiAgentProgressFile $progressPath $progressTaskId $progressSteps $progressSeen
                    } elseif ($allSteps.Count -gt $progressSeen) {
                        $nowAt = (Get-Date).ToString("HH:mm:ss")
                        for ($pi = $progressSeen; $pi -lt $allSteps.Count; $pi++) {
                            $allSteps[$pi]['at'] = $nowAt
                            [void]$progressSteps.Add($allSteps[$pi])
                        }
                        $progressSeen = $allSteps.Count
                        Write-GeminiAgentProgressFile $progressPath $progressTaskId $progressSteps $progressSeen
                    }
                }
            } catch {}

            if ($curStatus -ieq "in_progress") {
                if ($workerProc -and $workerProc.HasExited) {
                    try {
                        [void](Invoke-GeminiAgentHttp -Method "POST" -Uri "$baseUrl/interactions/$interactionId/cancel" -ApiKey $effectiveApiKey -BodyJson "{}" -TimeoutSeconds $HttpTimeoutSec -HttpSender $HttpSender)
                    } catch {}
                    $result.Status = "error"
                    $result.Error = "작업자 프로세스가 실행 중 종료되었습니다."
                    return $result
                }
                # 멈춤 감지: 서버가 in_progress 만 돌려주는데 작업자 로그(도구 호출 등)와 응답 steps 가
                # $StallSec 초 동안 그대로면 서버 쪽 에이전트가 멈춘 것으로 보고 취소한다(대기 한도까지 기다리지 않음).
                if ($StallSec -gt 0) {
                    $activitySig = ""
                    try {
                        $logLen = 0L
                        foreach ($lp in @($stderrLog, $stdoutLog)) {
                            if ($lp -and (Test-Path -LiteralPath $lp -PathType Leaf)) { $logLen += (Get-Item -LiteralPath $lp).Length }
                        }
                        $stepCount = if ($pollObj.PSObject.Properties['steps'] -and $null -ne $pollObj.steps) { @($pollObj.steps).Count } else { 0 }
                        $updatedAt = if ($pollObj.PSObject.Properties['updated'] -and $pollObj.updated) { [string]$pollObj.updated } else { "" }
                        $activitySig = "$logLen|$stepCount|$updatedAt"
                    } catch {}
                    if ($activitySig -ne $lastActivitySig) {
                        $lastActivitySig = $activitySig
                        $lastActivityAt = [DateTime]::UtcNow
                    } elseif (([DateTime]::UtcNow - $lastActivityAt).TotalSeconds -ge $StallSec) {
                        try {
                            [void](Invoke-GeminiAgentHttp -Method "POST" -Uri "$baseUrl/interactions/$interactionId/cancel" -ApiKey $effectiveApiKey -BodyJson "{}" -TimeoutSeconds $HttpTimeoutSec -HttpSender $HttpSender)
                        } catch {}
                        $result.Ok = $false
                        $result.Status = "cancelled"
                        $result.CancelReason = "stalled"
                        $result.Error = "에이전트가 ${StallSec}초 동안 진행이 없어 취소되었습니다."
                        return $result
                    }
                }
                continue
            }

            $result.HttpCode = [int]$pollResp.StatusCode
            $result.Status = if ($curStatus) { $curStatus } else { "error" }
            $result.Text = Get-GeminiAgentOutputText $pollObj
            $usageBr = Get-GeminiAgentUsageBreakdown $pollObj
            $result.TotalTokens   = $usageBr.Total
            $result.InputTokens   = $usageBr.Input
            $result.CachedTokens  = $usageBr.Cached
            $result.OutputTokens  = $usageBr.Output
            $result.ThoughtTokens = $usageBr.Thought
            $result.ToolUseTokens = $usageBr.ToolUse
            if ($curStatus -ieq "completed") {
                $result.Ok = $true
            } else {
                $result.Ok = $false
                $errMsg = ""
                if ($pollObj.PSObject.Properties['error'] -and $pollObj.error -and $pollObj.error.PSObject.Properties['message'] -and $pollObj.error.message) {
                    $errMsg = ([string]$pollObj.error.message).Trim()
                } elseif ($pollObj.PSObject.Properties['status'] -and $pollObj.status) {
                    $errMsg = "Interaction 종료 상태: $($pollObj.status)"
                } else {
                    $errMsg = "Interaction 실행 실패"
                }
                $result.Error = Protect-GeminiAgentSecret $errMsg $secrets
            }
            return $result
        }
    } finally {
        if ($progressPath -and (Test-Path -LiteralPath $progressPath)) {
            try {
                $readProc = @(Read-GeminiProgressFileAsProcess $progressPath)
                if ($readProc.Count -gt 0) { $result.ProcessSteps = $readProc }
            } catch {}
            Remove-Item -LiteralPath $progressPath -Force -ErrorAction SilentlyContinue
        }
        if (@($progressSteps).Count -gt @($result.ProcessSteps).Count) {
            try { $result.ProcessSteps = @(ConvertFrom-GeminiProgressSteps $progressSteps) } catch {}
        }
        if ($interactionHttpReceived) {
            try {
                $usedTokens = if ($null -ne $result.TotalTokens) { [int64]$result.TotalTokens } else { 0L }
                $toolCalls = 0
                try { $toolCalls = @(Get-GeminiAgentWorkerLogSteps $stderrLog $secrets).Count } catch {}
                $result.ToolCalls = $toolCalls
                $result.ApiRequests = 1 + $toolCalls
                $result.HttpCalls = [int]$script:GeminiAgentHttpCalls
                [void](Add-GeminiApiUsage -Model $agentId -Tokens $usedTokens -DataDir $resolvedDataDir -ApiRequests $result.ApiRequests -TaskId $TaskId -Failed $(if (-not $result.Ok) { 1 } else { 0 }))
            } catch {}
        }
        Stop-GeminiAgentWorkerProcess $workerProc
        if ($envId) {
            try {
                [void](Invoke-GeminiAgentHttp -Method "DELETE" -Uri "$baseUrl/environments/$envId" -ApiKey $effectiveApiKey -TimeoutSeconds $HttpTimeoutSec -HttpSender $HttpSender)
            } catch {}
        }
        if ($createdTempCwd -and $workCwd -and (Test-Path -LiteralPath $workCwd)) {
            Remove-Item -LiteralPath $workCwd -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

function Get-GeminiTextOutputText($ResponseObj) {
    if ($null -eq $ResponseObj) { return "" }
    if ($ResponseObj.PSObject.Properties['output_text'] -and -not [string]::IsNullOrWhiteSpace([string]$ResponseObj.output_text)) {
        return [string]$ResponseObj.output_text
    }
    $fromSteps = Get-GeminiAgentOutputText $ResponseObj
    if (-not [string]::IsNullOrWhiteSpace($fromSteps)) {
        return $fromSteps
    }
    if ($ResponseObj.PSObject.Properties['outputs'] -and $null -ne $ResponseObj.outputs) {
        $parts = New-Object System.Collections.ArrayList
        foreach ($o in @($ResponseObj.outputs)) {
            if ($null -eq $o) { continue }
            $otype = if ($o.PSObject.Properties['type']) { [string]$o.type } else { "" }
            if ($otype -and $otype -ne "text") { continue }
            if ($o.PSObject.Properties['text'] -and $null -ne $o.text) {
                [void]$parts.Add([string]$o.text)
            }
        }
        if ($parts.Count -gt 0) { return ($parts -join "") }
    }
    return ""
}

function Invoke-GeminiTextTask {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Brief,
        [string]$Model = "gemini-helium",
        [string]$ThinkingLevel = "",
        [int]$WaitSec = 180,
        [string]$CancelFile = "",
        [string]$DataDir = "",
        [string]$ConfigDir = "",
        [string]$ApiKey = "",
        [int]$HttpTimeoutSec = 0,
        [scriptblock]$HttpSender = $null,
        [string]$TaskId = "",
        [int]$Max503Retries = 0,
        [int]$RetryDelayMs = 2000
    )

    $sw = [Diagnostics.Stopwatch]::StartNew()
    $script:GeminiAgentHttpCalls = 0
    $result = [ordered]@{
        Ok            = $false
        Status        = "error"
        Text          = ""
        Output        = ""
        TotalTokens   = $null
        InputTokens   = $null
        CachedTokens  = $null
        OutputTokens  = $null
        ThoughtTokens = $null
        ToolUseTokens = $null
        HttpCode      = 0
        Error         = ""
        ElapsedSec    = 0.0
        InteractionId = ""
        CancelReason  = ""
        ApiRequests   = 0
        ToolCalls     = 0
        HttpCalls     = 0
        ProcessSteps  = @()
    }

    $resolvedDataDir = if (-not [string]::IsNullOrWhiteSpace($DataDir)) { $DataDir.Trim() } else { Get-GeminiDataDir }
    $effectiveApiKey = if (-not [string]::IsNullOrWhiteSpace($ApiKey)) { $ApiKey.Trim() } else { Get-GeminiApiKey -DataDir $resolvedDataDir }
    $targetModel = if (-not [string]::IsNullOrWhiteSpace($Model)) { $Model.Trim() } else { "gemini-helium" }
    $effectiveTimeoutSec = if ($HttpTimeoutSec -gt 0) { $HttpTimeoutSec } else { [Math]::Max(1, [Math]::Min([Math]::Max(1, $WaitSec), 300)) }
    $secrets = @($effectiveApiKey)
    $httpReceived = $false

    try {
        if ([string]::IsNullOrWhiteSpace($effectiveApiKey)) {
            $result.Error = "Gemini API 키가 설정되어 있지 않습니다."
            return $result
        }
        if ($CancelFile -and (Test-Path -LiteralPath $CancelFile)) {
            $result.Status = "cancelled"
            $result.CancelReason = "user"
            $result.Error = "사용자 요청으로 취소되었습니다."
            return $result
        }

        $uri = "https://generativelanguage.googleapis.com/v1beta/interactions"
        $payload = [ordered]@{
            model = $targetModel
            input = $Brief
            store = $false
        }
        $normThink = if ([string]::IsNullOrWhiteSpace($ThinkingLevel)) { "" } else { $ThinkingLevel.Trim().ToLowerInvariant() }
        if ($normThink -in @("minimal", "low", "medium", "high", "xhigh")) {
            # 공식 문서(whats-new-gemini-helium.md): minimal 은 gemini-helium 과 gemini-3.5-flash-lite 만 지원하며,
            # gemini-4-hydrogen/neon/carbon 에 minimal 을 보내면 HTTP 400 이 발생하므로 low 로 안전하게 클램핑한다.
            if ($normThink -eq "minimal" -and ($targetModel -notmatch '^(?i)gemini-(?:helium|3\.5-flash-lite)$')) {
                $normThink = "low"
            }
            $payload["generation_config"] = [ordered]@{
                thinking_level = $normThink
            }
        }
        $bodyJson = ConvertTo-Json -InputObject $payload -Compress -Depth 6
        $resp = $null
        $maxAttempts = 1 + [Math]::Max(0, $Max503Retries)
        for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
            if ($CancelFile -and (Test-Path -LiteralPath $CancelFile)) {
                $result.Status = "cancelled"
                $result.CancelReason = "user"
                $result.Error = "사용자 요청으로 취소되었습니다."
                return $result
            }
            try {
                $resp = Invoke-GeminiAgentHttp -Method "POST" -Uri $uri -ApiKey $effectiveApiKey -BodyJson $bodyJson -TimeoutSeconds $effectiveTimeoutSec -HttpSender $HttpSender
            } catch {
                $result.Error = Protect-GeminiAgentSecret $_.Exception.Message $secrets
                return $result
            }
            if ($resp.StatusCode -eq 503 -and $attempt -lt $maxAttempts) {
                if ($RetryDelayMs -gt 0) {
                    Start-Sleep -Milliseconds $RetryDelayMs
                }
                continue
            }
            break
        }

        if ($resp.StatusCode -gt 0) {
            $httpReceived = $true
            $result.HttpCode = [int]$resp.StatusCode
        }
        if ($resp.StatusCode -lt 200 -or $resp.StatusCode -ge 300) {
            $result.Error = Get-GeminiAgentErrorMessage $resp.StatusCode $resp.Body $secrets
            return $result
        }

        $respObj = $null
        try {
            $respObj = ConvertFrom-Json -InputObject ([string]$resp.Body).TrimStart([char]0xFEFF) -ErrorAction Stop
        } catch {
            $result.Error = "텍스트 모델 응답을 JSON 으로 해석하지 못했습니다."
            return $result
        }

        if ($respObj.PSObject.Properties['id'] -and $respObj.id) {
            $result.InteractionId = (([string]$respObj.id).Trim() -replace '^interactions/', '')
        }
        $usageBr = Get-GeminiAgentUsageBreakdown $respObj
        $result.TotalTokens   = $usageBr.Total
        $result.InputTokens   = $usageBr.Input
        $result.CachedTokens  = $usageBr.Cached
        $result.OutputTokens  = $usageBr.Output
        $result.ThoughtTokens = $usageBr.Thought
        $result.ToolUseTokens = $usageBr.ToolUse

        $respStatus = if ($respObj.PSObject.Properties['status'] -and $respObj.status) { ([string]$respObj.status).Trim() } else { "completed" }
        $outText = Get-GeminiTextOutputText $respObj
        $result.Text = $outText
        $result.Output = $outText

        if ($respStatus -ieq "completed" -or [string]::IsNullOrWhiteSpace($respStatus)) {
            $result.Status = "completed"
            $result.Ok = $true
        } else {
            $result.Status = $respStatus
            $result.Ok = $false
            $result.Error = Get-GeminiAgentErrorMessage $resp.StatusCode $resp.Body $secrets
        }
        return $result
    } finally {
        $sw.Stop()
        $result.ElapsedSec = [math]::Round($sw.Elapsed.TotalSeconds, 1)
        $result.HttpCalls = [int]$script:GeminiAgentHttpCalls
        if ($httpReceived) {
            try {
                $usedTokens = if ($null -ne $result.TotalTokens) { [int64]$result.TotalTokens } else { 0L }
                $result.ApiRequests = 1
                [void](Add-GeminiApiUsage -Model $targetModel -Tokens $usedTokens -DataDir $resolvedDataDir -ApiRequests 1 -TaskId $TaskId -Failed $(if (-not $result.Ok) { 1 } else { 0 }))
            } catch {}
        }
    }
}


# ---- API 결과 자동 검증 ----
# API 경로는 셸이 꺼져 있어 테스트 · 빌드를 못 돌린다. 작업이 끝난 뒤 지시문의 "[4. Verify and report]" · "[4. 검증" 절에서
# 백틱으로 감싼 검증 명령을 보수적으로 뽑아(허용 목록 · 금지 문자) 작업 폴더에서 직접 돌리고, "[미검증 ...]" 표시를 결과로 바꾼다.
$script:GeminiApiUnverifiedNote = "> [미검증: Gemini API 경로는 셸이 꺼져 있어 테스트 · 빌드를 실행하지 않았습니다. 검토할 때 테스트를 한 번 직접 실행하세요.]"
$script:GeminiApiVerifyAllow = @(
    '^npm\s+test(\s|$)', '^npm\s+run\s+(test|build)(\s|$)', '^npx\s+vitest\s+run(\s|$)', '^npx\s+tsc(\s|$)',
    '^pytest(\s|$)', '^python\s+-m\s+pytest(\s|$)', '^dotnet\s+(test|build)(\s|$)', '^mvn\s+test(\s|$)',
    '^gradle\s+test(\s|$)', '^\./gradlew\s+test(\s|$)', '^cargo\s+test(\s|$)', '^go\s+test(\s|$)',
    '^powershell(\.exe)?\s+(-\w+\s+\S+\s+|-\w+\s+)*-File\s+\S+\.tests\.ps1(\s|$)'
)

function Test-GeminiApiVerifyCommandSafe([string]$Command) {
    $c = ([string]$Command).Trim()
    if (-not $c -or $c.Length -gt 300) { return $false }
    # 명령 이어붙이기 · 리다이렉트 · 치환 · 환경변수 · 경로 벗어나기는 모두 거부한다.
    if ($c -match '[;&|<>`$%^\r\n]' -or $c.Replace('./...', '').Contains('..')) { return $false }
    foreach ($re in $script:GeminiApiVerifyAllow) { if ($c -match $re) { return $true } }
    return $false
}

# 지시문에서 검증 명령을 최대 $Max 개 뽑는다. 절이 없거나 안전한 명령이 없으면 빈 배열.
function Get-GeminiApiVerifyCommands([string]$Brief, [int]$Max = 2) {
    if ([string]::IsNullOrWhiteSpace($Brief)) { return @() }
    $lines = @($Brief -split "\r?\n")
    $start = -1
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^\s*[\[#*\s]*4\s*[\.\)]\s*(?i:verify|검증)') { $start = $i; break }
    }
    if ($start -lt 0) { return @() }
    $sb = New-Object System.Text.StringBuilder
    for ($j = $start; $j -lt $lines.Count; $j++) {
        if ($j -gt $start -and ($lines[$j] -match '^\s*\[\s*\d+\s*\.' -or $lines[$j] -match '^#{1,6}\s')) { break }
        [void]$sb.AppendLine($lines[$j])
    }
    $out = New-Object System.Collections.ArrayList
    foreach ($m in [regex]::Matches($sb.ToString(), '`([^`\r\n]+)`')) {
        $cmd = $m.Groups[1].Value.Trim()
        if (-not (Test-GeminiApiVerifyCommandSafe $cmd)) { continue }
        if (@($out) -contains $cmd) { continue }
        [void]$out.Add($cmd)
        if ($out.Count -ge $Max) { break }
    }
    return @($out)
}

function Remove-GeminiApiAnsi([string]$Text) {
    if (-not $Text) { return "" }
    return ([regex]::Replace($Text, '\x1b\[[0-9;?]*[ -/]*[@-~]', ''))
}

# 실제 실행기: cmd.exe 로 한 줄을 돌리고 시간이 넘으면 프로세스 트리를 죽인다. 반환: @{ ExitCode; Output; TimedOut }
function Invoke-GeminiApiVerifyProcess([string]$Command, [string]$Cwd, [int]$TimeoutSec = 300) {
    $tmpOut = Join-Path ([System.IO.Path]::GetTempPath()) ("gemini-verify-" + [Guid]::NewGuid().ToString("N") + ".log")
    $tmpErr = $tmpOut + ".err"
    $proc = $null
    try {
        $proc = Start-Process -FilePath "cmd.exe" -ArgumentList @("/d", "/s", "/c", ('"' + $Command + '"')) -WorkingDirectory $Cwd -WindowStyle Hidden -RedirectStandardOutput $tmpOut -RedirectStandardError $tmpErr -PassThru -ErrorAction Stop
        $done = $proc.WaitForExit([Math]::Max(1, $TimeoutSec) * 1000)
        if (-not $done) {
            try { & taskkill.exe /PID $proc.Id /T /F 2>&1 | Out-Null } catch {}
            try { $proc.WaitForExit(5000) | Out-Null } catch {}
        }
        $text = ""
        foreach ($f in @($tmpOut, $tmpErr)) {
            if (Test-Path -LiteralPath $f -PathType Leaf) {
                try { $text += [System.IO.File]::ReadAllText($f, [System.Text.Encoding]::Default) + "`n" } catch {}
            }
        }
        $code = if ($done) { [int]$proc.ExitCode } else { -1 }
        return @{ ExitCode = $code; Output = $text; TimedOut = (-not $done) }
    } catch {
        return @{ ExitCode = -1; Output = [string]$_.Exception.Message; TimedOut = $false }
    } finally {
        if ($null -ne $proc) { try { $proc.Dispose() } catch {} }
        foreach ($f in @($tmpOut, $tmpErr)) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
    }
}

# 마지막 $Lines 줄(ANSI 제거).
function Get-GeminiApiVerifyTail([string]$Text, [int]$Lines = 40) {
    $clean = Remove-GeminiApiAnsi $Text
    $arr = @(($clean -split "\r?\n") | ForEach-Object { $_.TrimEnd() })
    while ($arr.Count -gt 0 -and -not $arr[-1]) { $arr = @($arr | Select-Object -First ($arr.Count - 1)) }
    if ($arr.Count -gt $Lines) { $arr = @($arr | Select-Object -Last $Lines) }
    return ($arr -join "`r`n")
}

# 검증 명령을 돌려 "[자동 검증]" 글을 만든다. 돌릴 명령이 없으면 Note 가 빈 글. $Runner 는 시험용(& $Runner $cmd $cwd $timeoutSec).
function Invoke-GeminiApiAutoVerify([string]$Brief, [string]$Cwd, [scriptblock]$Runner = $null, [int]$TimeoutSec = 300) {
    $res = [ordered]@{ Commands = @(); Results = @(); Note = ""; AllPassed = $false }
    if ([string]::IsNullOrWhiteSpace($Cwd) -or -not (Test-Path -LiteralPath $Cwd -PathType Container)) { return $res }
    $cmds = @(Get-GeminiApiVerifyCommands $Brief 2)
    if ($cmds.Count -eq 0) { return $res }
    $res.Commands = $cmds
    $blocks = New-Object System.Collections.ArrayList
    $allOk = $true
    foreach ($cmd in $cmds) {
        $r = $null
        try {
            $r = if ($null -ne $Runner) { & $Runner $cmd $Cwd $TimeoutSec } else { Invoke-GeminiApiVerifyProcess $cmd $Cwd $TimeoutSec }
        } catch { $r = @{ ExitCode = -1; Output = [string]$_.Exception.Message; TimedOut = $false } }
        $code = if ($null -ne $r -and $null -ne $r.ExitCode) { [int]$r.ExitCode } else { -1 }
        $timedOut = ($null -ne $r -and $r.TimedOut -eq $true)
        $ok = (-not $timedOut) -and ($code -eq 0)
        if (-not $ok) { $allOk = $false }
        $res.Results += @([ordered]@{ Command = $cmd; ExitCode = $code; TimedOut = $timedOut; Passed = $ok })
        $line = if ($ok) { ('> [자동 검증] `{0}` → 통과' -f $cmd) }
                elseif ($timedOut) { ('> [자동 검증] `{0}` → 실패(시간 초과 {1}초)' -f $cmd, $TimeoutSec) }
                else { ('> [자동 검증] `{0}` → 실패(exit {1})' -f $cmd, $code) }
        if (-not $ok) {
            $tail = Get-GeminiApiVerifyTail ([string]$(if ($null -ne $r) { $r.Output } else { "" })) 40
            if ($tail) { $line += "`r`n`r`n" + '```' + "`r`n" + $tail + "`r`n" + '```' }
        }
        [void]$blocks.Add($line)
    }
    $res.AllPassed = $allOk
    $res.Note = ($blocks -join "`r`n`r`n")
    return $res
}

# 응답 앞에 붙일 검증 글. 자동 검증으로 명령을 돌렸으면 그 결과를, 아니면 원래 "[미검증 ...]" 글을 쓴다.
function Add-GeminiApiVerificationHeader([string]$ResponseText, [string]$Brief, [string]$Cwd, [scriptblock]$Runner = $null, [int]$TimeoutSec = 300) {
    $v = Invoke-GeminiApiAutoVerify $Brief $Cwd $Runner $TimeoutSec
    $note = if ($v.Note) { [string]$v.Note } else { $script:GeminiApiUnverifiedNote }
    return @{ Text = ($note + "`r`n`r`n" + $ResponseText); Verified = [bool]$v.Note; Verify = $v }
}

# ---- Gemini API 모델별 순서 슬롯 ----
# 같은 API 모델의 작업은 한 번에 하나만 보내고, 다른 모델끼리는 동시에 보낸다.
# 슬롯은 <런타임>\api-slots\<안전한 모델 ID>.lock 파일이며, FileMode.CreateNew 로 만들어 한 작업자만 잡게 한다.
$script:GeminiApiSlotStaleSec = 10800

function Get-GeminiApiSlotPath([string]$RuntimeDir, [string]$Model) {
    $safe = ([string]$Model) -replace '[^A-Za-z0-9._-]', '_'
    if (-not $safe) { $safe = "unknown" }
    return (Join-Path (Join-Path $RuntimeDir "api-slots") ("{0}.lock" -f $safe))
}

function Read-GeminiApiSlotHolder([string]$Path) {
    $raw = ""
    try { $raw = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8) } catch { return $null }
    $obj = $null
    try { if ($raw.Trim()) { $obj = $raw | ConvertFrom-Json } } catch {}
    return [pscustomobject]@{ Raw = $raw; Info = $obj }
}

# 잠금 파일이 낡았으면(주인 프로세스가 없거나 오래됨) $true. 막 만들어져 아직 내용이 비어 있는 파일은 잠깐 살아 있는 것으로 본다.
function Test-GeminiApiSlotStale([string]$Path, $Holder) {
    $ageSec = 0
    try { $ageSec = ((Get-Date) - (Get-Item -LiteralPath $Path -ErrorAction Stop).LastWriteTime).TotalSeconds } catch { return $false }
    if ($ageSec -gt $script:GeminiApiSlotStaleSec) { return $true }
    if ($null -eq $Holder -or $null -eq $Holder.Info -or -not $Holder.Info.pid) {
        return ($ageSec -gt 10)
    }
    $holderPid = 0
    if (-not [int]::TryParse([string]$Holder.Info.pid, [ref]$holderPid) -or $holderPid -le 0) { return ($ageSec -gt 10) }
    return ($null -eq (Get-Process -Id $holderPid -ErrorAction SilentlyContinue))
}

# 슬롯을 한 번 시도한다. 잡으면 Acquired=$true, 못 잡으면 현재 주인 정보(HolderTask / HolderPid)를 돌려준다.
function Enter-GeminiApiSlot([string]$RuntimeDir, [string]$Model, [string]$TaskId) {
    $path = Get-GeminiApiSlotPath $RuntimeDir $Model
    $dir = Split-Path -Parent $path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    for ($try = 0; $try -lt 3; $try++) {
        $fs = $null
        try {
            $fs = New-Object System.IO.FileStream($path, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::Read)
            $json = ConvertTo-Json -Compress -InputObject ([ordered]@{ pid = $PID; task_id = $TaskId; started_at = (Get-Date -Format "yyyy-MM-dd HH:mm:ss") })
            $bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($json)
            $fs.Write($bytes, 0, $bytes.Length)
            $fs.Flush()
            return [pscustomobject]@{ Acquired = $true; HolderTask = $TaskId; HolderPid = $PID; Path = $path }
        } catch [System.IO.IOException] {
            # 이미 있거나 다른 작업자가 쓰는 중. 아래에서 낡았는지 본다.
        } finally {
            if ($fs) { try { $fs.Dispose() } catch {} }
        }
        $holder = Read-GeminiApiSlotHolder $path
        if ($null -eq $holder) { continue }   # 그 사이 풀렸으면 다시 시도
        if (Test-GeminiApiSlotStale $path $holder) {
            $again = Read-GeminiApiSlotHolder $path
            if ($null -ne $again -and $again.Raw -eq $holder.Raw) {
                try { Remove-Item -LiteralPath $path -Force -ErrorAction Stop } catch {}
            }
            continue
        }
        $hTask = ""; $hPid = 0
        if ($holder.Info) { $hTask = [string]$holder.Info.task_id; try { $hPid = [int]$holder.Info.pid } catch {} }
        return [pscustomobject]@{ Acquired = $false; HolderTask = $hTask; HolderPid = $hPid; Path = $path }
    }
    return [pscustomobject]@{ Acquired = $false; HolderTask = ""; HolderPid = 0; Path = $path }
}

# 내 pid · 작업 ID 가 적힌 잠금만 지운다(남의 것을 지우지 않는다).
function Exit-GeminiApiSlot([string]$RuntimeDir, [string]$Model, [string]$TaskId) {
    $path = Get-GeminiApiSlotPath $RuntimeDir $Model
    if (-not (Test-Path -LiteralPath $path)) { return $false }
    $holder = Read-GeminiApiSlotHolder $path
    if ($null -eq $holder -or $null -eq $holder.Info) { return $false }
    if ([string]$holder.Info.pid -ne [string]$PID -or [string]$holder.Info.task_id -ne [string]$TaskId) { return $false }
    try { Remove-Item -LiteralPath $path -Force -ErrorAction Stop; return $true } catch { return $false }
}

# 슬롯이 빌 때까지 2초 간격으로 기다린다. 취소 표시가 생기면 Cancelled, 한도를 다 쓰면 TimedOut.
# -OnWait 는 주인이 바뀌어 기다리기 시작할 때 한 번 불린다(인자: 주인 작업 ID, 주인 pid).
function Wait-GeminiApiSlot {
    param(
        [string]$RuntimeDir, [string]$Model, [string]$TaskId,
        [int]$MaxWaitSec = 480, [string]$CancelFile = "", [int]$PollMs = 2000, [scriptblock]$OnWait = $null
    )
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $notified = $false
    while ($true) {
        if ($CancelFile -and (Test-Path -LiteralPath $CancelFile)) {
            return [pscustomobject]@{ Acquired = $false; Cancelled = $true; TimedOut = $false; WaitedSec = [math]::Round($sw.Elapsed.TotalSeconds, 1) }
        }
        $r = Enter-GeminiApiSlot $RuntimeDir $Model $TaskId
        if ($r.Acquired) {
            return [pscustomobject]@{ Acquired = $true; Cancelled = $false; TimedOut = $false; WaitedSec = [math]::Round($sw.Elapsed.TotalSeconds, 1) }
        }
        if (-not $notified -and $OnWait) {
            $notified = $true
            try { & $OnWait ([string]$r.HolderTask) ([int]$r.HolderPid) } catch {}
        }
        if ($sw.Elapsed.TotalSeconds -ge $MaxWaitSec) {
            return [pscustomobject]@{ Acquired = $false; Cancelled = $false; TimedOut = $true; WaitedSec = [math]::Round($sw.Elapsed.TotalSeconds, 1) }
        }
        Start-Sleep -Milliseconds $PollMs
    }
}
