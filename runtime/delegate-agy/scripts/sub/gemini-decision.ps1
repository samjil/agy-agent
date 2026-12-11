# gemini-decision.ps1
# Gemini Decision 1(gemini-decision-1) 으로 위임 단계를 자동 판정하고 판정 이력을 기록합니다.
# dot-source 해서 씁니다: `. (Join-Path $PSScriptRoot "gemini-decision.ps1")`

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

$script:GeminiDecisionInstructions = "아래는 코딩 에이전트에게 맡길 작업 지시문이다. 결과 품질을 지키면서 가장 싸고 빠른 단계를 고르라. 명세가 분명한 단순 작업에 비싼 단계를 고르지 말고, 어렵거나 범위가 넓은 작업에 싼 단계를 고르지 마라."

$script:GeminiDecisionCriteriaMap = @{
    "quick"          = "읽기 전용의 짧은 일 — 조회 · 요약 · 번역 · 형식 변환 · 짧은 질문"
    "build"          = "명세가 분명한 단순 구현 — 보일러플레이트 · 단위 테스트 · 간단한 UI · 정해진 반복 수정(파일 몇 개)"
    "build-high"     = "여러 파일이지만 명세가 분명하고 추론이 조금 더 필요한 구현"
    "build-hard"     = "여러 파일 수정 · 리팩터링 · 디버깅 · 경계 상황이 많은 구현"
    "feature"        = "에이전트가 스스로 작업을 나누고 계획해야 하는 여러 파일 기능 개발"
    "feature-carbon" = "어려운 아키텍처 · 초기 설계까지 포함한 여러 파일 기능 개발"
    "think"          = "읽기 전용 설계 검토 · 어려운 버그 원인 찾기 · 상의"
    "think-carbon"   = "아키텍처 결정 · 원인을 모르는 여러 서비스 버그 · 어려운 레거시 로직 분석(가장 비쌈)"
    "deep"           = "파일은 적지만 극단적 논리 — 알고리즘 · 동시성 · 파서 · 상태 기계 · 수치 정밀도 · 성능 목표"
}

function Protect-GeminiDecisionSecret([string]$Text, [string[]]$Secrets) {
    $out = [string]$Text
    if (-not $out) { return "" }
    foreach ($sec in @($Secrets)) {
        if (-not [string]::IsNullOrEmpty($sec)) {
            $out = $out.Replace($sec, "***")
        }
    }
    return $out
}

function Get-GeminiDecisionErrorMessage([int]$StatusCode, [string]$Body, [string[]]$Secrets) {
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
    return (Protect-GeminiDecisionSecret $msg $Secrets)
}

function Invoke-GeminiDecisionHttpRequest([string]$Method, [string]$Uri, [string]$ApiKey, [string]$BodyJson = "", [int]$TimeoutSeconds = 15) {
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
        throw (Protect-GeminiDecisionSecret $_.Exception.Message @($ApiKey))
    } finally {
        if ($null -ne $resp) { try { $resp.Dispose() } catch {} }
    }
}

function Invoke-GeminiDecisionHttp {
    param(
        [string]$Method,
        [string]$Uri,
        [string]$ApiKey,
        [string]$BodyJson = "",
        [int]$TimeoutSeconds = 15,
        [scriptblock]$HttpSender = $null
    )
    if ($null -ne $HttpSender) {
        $res = & $HttpSender $Method $Uri $ApiKey $BodyJson $TimeoutSeconds
    } else {
        $res = Invoke-GeminiDecisionHttpRequest $Method $Uri $ApiKey $BodyJson $TimeoutSeconds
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

function ConvertTo-GeminiDecisionDouble($Val, [ref]$OutDouble) {
    if ($null -eq $Val) { return $false }
    $parsed = 0.0
    if ($Val -is [double] -or $Val -is [float] -or $Val -is [decimal] -or $Val -is [int] -or $Val -is [long]) {
        $parsed = [double]$Val
    } elseif (-not [double]::TryParse([string]$Val, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$parsed)) {
        return $false
    }
    if ([double]::IsNaN($parsed) -or [double]::IsInfinity($parsed)) { return $false }
    $OutDouble.Value = $parsed
    return $true
}

function Invoke-GeminiTierDecision {
    param(
        [string]$Text = "",
        [bool]$HasFolder = $false,
        [string[]]$TierNames = @(),
        [int]$TimeoutSec = 15,
        [string]$ApiKey = "",
        [string]$DataDir = "",
        [string]$ConfigDir = "",
        [scriptblock]$HttpSender = $null
    )

    $result = [ordered]@{
        Ok            = $false
        Tier          = ""
        Confidence    = 0.0
        Probabilities = @{}
        Reason        = ""
        HttpCode      = 0
        Error         = ""
        TotalTokens   = $null
    }

    $decisionModel = "gemini-decision-1"
    $decisionUri = "https://generativelanguage.googleapis.com/v1beta/decisions"
    $effectiveTimeout = if ($TimeoutSec -gt 0) { $TimeoutSec } else { 15 }
    $secrets = @()
    $httpResponseReceived = $false
    $resolvedDataDir = ""

    try {
        $cfg = Get-GeminiApiConfig -ConfigDir $ConfigDir
        if ($cfg -and $cfg.Contains('TierDecision') -and -not [bool]$cfg['TierDecision']) {
            $result.Reason = "disabled"
            $result.Error = "Gemini Decision 1 단계 판정이 설정에서 꺼져 있습니다."
            return $result
        }

        $resolvedDataDir = if (-not [string]::IsNullOrWhiteSpace($DataDir)) { $DataDir.Trim() } else { Get-GeminiDataDir }
        $effectiveApiKey = if (-not [string]::IsNullOrWhiteSpace($ApiKey)) { $ApiKey.Trim() } else { Get-GeminiApiKey -DataDir $resolvedDataDir }
        if ([string]::IsNullOrWhiteSpace($effectiveApiKey)) {
            $result.Reason = "no_api_key"
            $result.Error = "Gemini API 키가 설정되어 있지 않습니다."
            return $result
        }
        $secrets = @($effectiveApiKey)

        $rpdLimit = 10000
        if ($cfg -and $cfg.Limits -and $cfg.Limits.Contains($decisionModel) -and $cfg.Limits[$decisionModel].Contains('rpd')) {
            $parsedRpd = 0
            if ([int]::TryParse([string]$cfg.Limits[$decisionModel]['rpd'], [ref]$parsedRpd) -and $parsedRpd -gt 0) {
                $rpdLimit = $parsedRpd
            }
        }
        $todayUsage = Get-GeminiApiUsageToday -Model $decisionModel -DataDir $resolvedDataDir
        $usedToday = if ($todayUsage -and $todayUsage.Contains('Requests')) { [int]$todayUsage['Requests'] } else { 0 }
        if ($usedToday -ge $rpdLimit) {
            $result.Reason = "rpd_limit_reached"
            $result.Error = "Gemini Decision 1 일일 한도($rpdLimit회)에 도달했습니다."
            return $result
        }

        $minConfidence = 0.5
        if ($cfg -and $cfg.Contains('TierDecisionMinConfidence') -and $null -ne $cfg['TierDecisionMinConfidence']) {
            $parsedMinConf = 0.0
            if (ConvertTo-GeminiDecisionDouble $cfg['TierDecisionMinConfidence'] ([ref]$parsedMinConf)) {
                $minConfidence = $parsedMinConf
            }
        }

        $cleanTiers = New-Object System.Collections.Generic.List[string]
        $seenTiers = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($tn in @($TierNames)) {
            $s = if ($null -eq $tn) { "" } else { ([string]$tn).Trim() }
            if ($s -and $seenTiers.Add($s)) {
                [void]$cleanTiers.Add($s)
            }
        }
        if ($cleanTiers.Count -eq 0) {
            $result.Reason = "invalid_tier"
            $result.Error = "사용 가능한 단계 목록이 비어 있습니다."
            return $result
        }

        $criteria = [ordered]@{}
        foreach ($tn in $cleanTiers) {
            $lower = $tn.ToLowerInvariant()
            if ($script:GeminiDecisionCriteriaMap.ContainsKey($lower)) {
                $criteria[$tn] = $script:GeminiDecisionCriteriaMap[$lower]
            } else {
                $criteria[$tn] = "$tn 단계"
            }
        }

        $folderLine = if ($HasFolder) {
            "작업 폴더 접근: 있음(파일을 고칠 수 있음)"
        } else {
            "작업 폴더 접근: 없음"
        }
        $briefBody = if ($null -eq $Text) { "" } else { [string]$Text }
        if ($briefBody.Length -gt 30000) {
            $briefBody = $briefBody.Substring(0, 30000)
        }
        $inputText = $folderLine + "`n`n" + $briefBody

        $payload = [ordered]@{
            model     = $decisionModel
            input     = $inputText
            questions = [ordered]@{
                tier = [ordered]@{
                    type         = "choice"
                    instructions = $script:GeminiDecisionInstructions
                    criteria     = $criteria
                }
            }
        }
        $bodyJson = ConvertTo-Json -InputObject $payload -Compress -Depth 8

        $resp = Invoke-GeminiDecisionHttp -Method "POST" -Uri $decisionUri -ApiKey $effectiveApiKey -BodyJson $bodyJson -TimeoutSeconds $effectiveTimeout -HttpSender $HttpSender
        if ($null -eq $resp -or $resp.StatusCode -le 0) {
            $result.Reason = "exception"
            $result.Error = "Decision 1 HTTP 응답을 받지 못했습니다."
            return $result
        }

        $httpResponseReceived = $true
        $result.HttpCode = [int]$resp.StatusCode

        $cleanBody = if ($null -eq $resp.Body) { "" } else { ([string]$resp.Body).TrimStart([char]0xFEFF) }
        $respObj = $null
        if (-not [string]::IsNullOrWhiteSpace($cleanBody)) {
            try {
                $respObj = ConvertFrom-Json -InputObject $cleanBody -ErrorAction Stop
            } catch {
                $respObj = $null
            }
        }

        if ($null -ne $respObj -and $respObj.PSObject.Properties['usage'] -and $null -ne $respObj.usage -and $respObj.usage.PSObject.Properties['total_tokens'] -and $null -ne $respObj.usage.total_tokens) {
            $tok = 0L
            if ([int64]::TryParse([string]$respObj.usage.total_tokens, [ref]$tok)) {
                $result.TotalTokens = $tok
            }
        }

        if ($resp.StatusCode -lt 200 -or $resp.StatusCode -ge 300) {
            $result.Reason = "http_error"
            $result.Error = Get-GeminiDecisionErrorMessage $resp.StatusCode $resp.Body $secrets
            return $result
        }

        if ($null -eq $respObj) {
            $result.Reason = "bad_response"
            $result.Error = "Decision 1 응답을 JSON 으로 해석하지 못했습니다."
            return $result
        }

        if (-not ($respObj.PSObject.Properties['answers'] -and $null -ne $respObj.answers -and $respObj.answers.PSObject.Properties['tier'] -and $null -ne $respObj.answers.tier)) {
            $result.Reason = "bad_response"
            $result.Error = "Decision 1 응답에 answers.tier 가 없습니다."
            return $result
        }
        $tierAns = $respObj.answers.tier
        if (-not ($tierAns.PSObject.Properties['choice'] -and -not [string]::IsNullOrWhiteSpace([string]$tierAns.choice))) {
            $result.Reason = "bad_response"
            $result.Error = "Decision 1 응답에 answers.tier.choice 가 없습니다."
            return $result
        }
        $choice = ([string]$tierAns.choice).Trim()

        $probs = [ordered]@{}
        if ($tierAns.PSObject.Properties['probabilities'] -and $null -ne $tierAns.probabilities) {
            foreach ($pp in $tierAns.probabilities.PSObject.Properties) {
                $pk = ([string]$pp.Name).Trim()
                if (-not $pk) { continue }
                $pv = 0.0
                if (ConvertTo-GeminiDecisionDouble $pp.Value ([ref]$pv)) {
                    $probs[$pk] = $pv
                }
            }
        }
        $result.Probabilities = $probs

        $conf = 0.0
        if ($tierAns.PSObject.Properties['confidence'] -and $null -ne $tierAns.confidence) {
            $cv = 0.0
            if (ConvertTo-GeminiDecisionDouble $tierAns.confidence ([ref]$cv)) {
                $conf = $cv
            }
        }

        $matchedTier = ""
        foreach ($tn in $cleanTiers) {
            if ($tn -ieq $choice) {
                $matchedTier = $tn
                break
            }
        }
        if (-not $matchedTier) {
            $result.Reason = "invalid_tier"
            $result.Confidence = $conf
            $result.Error = Protect-GeminiDecisionSecret ("Decision 1 이 허용되지 않은 단계 '$choice' 를 선택했습니다.") $secrets
            return $result
        }

        $result.Tier = $matchedTier
        $result.Confidence = $conf
        if ($conf -lt $minConfidence) {
            $result.Reason = "low_confidence"
            $result.Error = "Decision 1 확신도($($conf.ToString('0.00', [System.Globalization.CultureInfo]::InvariantCulture)))가 기준($minConfidence) 미만입니다."
            return $result
        }

        $result.Ok = $true
        $result.Reason = ""
        return $result
    } catch {
        $result.Ok = $false
        $result.Reason = "exception"
        $result.Error = Protect-GeminiDecisionSecret $_.Exception.Message $secrets
        return $result
    } finally {
        if ($httpResponseReceived) {
            try {
                $usedTokens = if ($null -ne $result.TotalTokens) { [int64]$result.TotalTokens } else { 0L }
                [void](Add-GeminiApiUsage -Model $decisionModel -Tokens $usedTokens -DataDir $resolvedDataDir)
            } catch {}
        }
    }
}

function Write-GeminiTierDecisionRecord {
    param(
        [string]$TaskId = "",
        [string]$Requested = "",
        $Result = $null,
        [string]$Mode = "auto",
        [string]$RuntimeDir = ""
    )
    try {
        if ([string]::IsNullOrWhiteSpace($RuntimeDir)) { return }
        $logsDir = Join-Path $RuntimeDir "logs"
        if (-not (Test-Path -LiteralPath $logsDir -PathType Container)) {
            New-Item -ItemType Directory -Force -Path $logsDir | Out-Null
        }
        $path = Join-Path $logsDir "tier-decisions.jsonl"

        $decided = ""
        $conf = 0.0
        $ok = $false
        $reason = ""
        $tokens = 0L

        if ($null -ne $Result) {
            if ($Result -is [System.Collections.IDictionary]) {
                if ($Result.Contains('Tier') -and $null -ne $Result['Tier']) { $decided = [string]$Result['Tier'] }
                if ($Result.Contains('Confidence') -and $null -ne $Result['Confidence']) { $conf = [double]$Result['Confidence'] }
                if ($Result.Contains('Ok') -and $null -ne $Result['Ok']) { $ok = [bool]$Result['Ok'] }
                if ($Result.Contains('Reason') -and $null -ne $Result['Reason']) { $reason = [string]$Result['Reason'] }
                if ($Result.Contains('TotalTokens') -and $null -ne $Result['TotalTokens']) {
                    $t = 0L
                    if ([int64]::TryParse([string]$Result['TotalTokens'], [ref]$t)) { $tokens = $t }
                }
            } else {
                if ($Result.PSObject.Properties['Tier'] -and $null -ne $Result.Tier) { $decided = [string]$Result.Tier }
                if ($Result.PSObject.Properties['Confidence'] -and $null -ne $Result.Confidence) { $conf = [double]$Result.Confidence }
                if ($Result.PSObject.Properties['Ok'] -and $null -ne $Result.Ok) { $ok = [bool]$Result.Ok }
                if ($Result.PSObject.Properties['Reason'] -and $null -ne $Result.Reason) { $reason = [string]$Result.Reason }
                if ($Result.PSObject.Properties['TotalTokens'] -and $null -ne $Result.TotalTokens) {
                    $t = 0L
                    if ([int64]::TryParse([string]$Result.TotalTokens, [ref]$t)) { $tokens = $t }
                }
            }
        }

        $entry = [ordered]@{
            ts         = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ", [System.Globalization.CultureInfo]::InvariantCulture)
            task_id    = [string]$TaskId
            mode       = [string]$Mode
            requested  = [string]$Requested
            decided    = $decided
            confidence = $conf
            ok         = $ok
            reason     = $reason
            tokens     = $tokens
        }
        $line = ConvertTo-Json -InputObject $entry -Compress
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        for ($try = 0; $try -lt 5; $try++) {
            try {
                [System.IO.File]::AppendAllText($path, ($line + "`n"), $utf8NoBom)
                break
            } catch {
                if ($try -lt 4) { Start-Sleep -Milliseconds (20 + 20 * $try) }
            }
        }
    } catch {}
}
