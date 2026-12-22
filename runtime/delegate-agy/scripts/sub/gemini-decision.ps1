# gemini-decision.ps1
# Gemini Decision 2(gemini-decision-2) 원자적 다중 질문(Atomic 4-Question Batch)으로
# 위임 단계(quick..deep)를 자동 판정·보정(Workhorse 는 Helium 단일)하고 판정 이력을 기록합니다.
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

# 공식 Decisions API 권장 설계(Atomic checks, composed in code + 고정 배치 형태 유지):
# 단일 요청에서 input 토큰은 1회만 과금되며, 직교하는 4개 원자 질문을 한 번에 평가해 코드에서 단계를 조합한다.
function New-GeminiDecisionAtomicQuestions {
    return [ordered]@{
        is_read_only = [ordered]@{
            type         = "noul"
            instructions = "이 작업이 파일이나 저장소를 전혀 수정하지 않는 순수 읽기·조회·분석·요약·번역·질답 작업인가?"
            criteria     = [ordered]@{
                true_description  = "파일 생성·수정·삭제·커밋 없이 읽기, 검색, 분석, 요약, 번역, 설명, 질답만 수행함"
                false_description = "코드·문서·설정 파일을 생성·수정·삭제하거나 상태를 바꾸는 구현·패치·리팩터링 작업임"
            }
        }
        needs_deep_consultation = [ordered]@{
            type         = "noul"
            instructions = "원인 위치를 모르는 난해한 장애의 근본 원인 진단, 아키텍처 트레이드오프 설계, 또는 고위험 보안·마이그레이션 심층 자문이 핵심인가?"
            criteria     = [ordered]@{
                true_description  = "수정 위치나 해법이 미정인 복합 아키텍처 결정, 다중 모듈 원인 불명 버그 진단, 심층 설계 검토"
                false_description = "대상과 목표가 정해져 있는 일반 조회·요약·구현·단위 테스트·리팩터링·명확한 버그 수정"
            }
        }
        needs_autonomous_planning = [ordered]@{
            type         = "noul"
            instructions = "지시문에 파일별 변경 명세가 주어지지 않아 에이전트가 스스로 요구사항을 여러 파일 단위로 분해하고 하위 작업 계획을 세워 구현해야 하는 중대형 기능 개발인가?"
            criteria     = [ordered]@{
                true_description  = "여러 파일에 걸친 새 기능이나 중대형 리팩터링인데 구체적 파일별 수정 명세 없이 상위 목표만 주어져 자체 작업 분할·계획이 필요함"
                false_description = "단일/소수 파일 작업이거나, 고칠 파일과 변경 내용(AS-IS/TO-BE)이 지시문에 이미 명시되어 있음"
            }
        }
        reasoning_depth = [ordered]@{
            type         = "score"
            instructions = "이 작업을 오류 없이 완수하는 데 필요한 논리·추론 깊이를 0~3 단계로 평가하라."
            criteria     = @(
                "단순 조회 · 요약 · 번역 · 형식 변환 · 1~2줄 기계적 수정",
                "명세가 분명한 일반 함수·컴포넌트 구현 · 단위 테스트 · 단일 모듈 수정",
                "다중 파일 정합성 · 비동기/상태 경계 조건 · 까다로운 파서·정규식·리팩터링",
                "극단적 난이도 — 복잡한 알고리즘 · 동시성/락 · 인증/보안/결제 · DB 마이그레이션 · 깊은 레거시 결합"
            )
        }
    }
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

function Get-GeminiDecisionNoulField($AnswersObj, [string]$Name) {
    if ($null -eq $AnswersObj -or -not $AnswersObj.PSObject.Properties[$Name]) { return $null }
    $ans = $AnswersObj.$Name
    if ($null -eq $ans -or -not $ans.PSObject.Properties['noul']) { return $null }
    $v = 0.0
    if (-not (ConvertTo-GeminiDecisionDouble $ans.noul ([ref]$v))) { return $null }
    if ($v -lt 0.0 -or $v -gt 1.0) { return $null }
    $c = [Math]::Max($v, 1.0 - $v)
    if ($ans.PSObject.Properties['confidence'] -and $null -ne $ans.confidence) {
        $cv = 0.0
        if (ConvertTo-GeminiDecisionDouble $ans.confidence ([ref]$cv)) {
            if ($cv -ge 0.0 -and $cv -le 1.0) { $c = $cv }
        }
    }
    return @{ Value = $v; Confidence = $c }
}

function Get-GeminiDecisionScoreField($AnswersObj, [string]$Name, [double]$MaxScore = 3.0) {
    if ($null -eq $AnswersObj -or -not $AnswersObj.PSObject.Properties[$Name]) { return $null }
    $ans = $AnswersObj.$Name
    if ($null -eq $ans -or -not $ans.PSObject.Properties['score']) { return $null }
    $s = 0.0
    if (-not (ConvertTo-GeminiDecisionDouble $ans.score ([ref]$s))) { return $null }
    if ($s -lt 0.0 -or $s -gt ($MaxScore + 0.001)) { return $null }
    $probs = @()
    if ($ans.PSObject.Properties['probabilities'] -and $null -ne $ans.probabilities) {
        foreach ($pItem in @($ans.probabilities)) {
            $pv = 0.0
            if (ConvertTo-GeminiDecisionDouble $pItem ([ref]$pv)) { $probs += $pv }
        }
    }
    $c = 0.75
    if ($probs.Count -gt 0) {
        $c = [double](($probs | Measure-Object -Maximum).Maximum)
    }
    if ($ans.PSObject.Properties['confidence'] -and $null -ne $ans.confidence) {
        $cv = 0.0
        if (ConvertTo-GeminiDecisionDouble $ans.confidence ([ref]$cv)) {
            if ($cv -ge 0.0 -and $cv -le 1.0) { $c = $cv }
        }
    }
    return @{ Score = [Math]::Min($MaxScore, [Math]::Max(0.0, $s)); Confidence = $c; Probabilities = $probs }
}

# 4개 원자 질문 응답을 결정론적 규칙으로 조합해 단계(Tier)와 분기 확신도를 산출한다. Workhorse 엔진은 항상 helium.
function Resolve-GeminiAtomicTierDecision($Signals, [bool]$HasFolder, [string[]]$AllowedTiers) {
    $engine = "helium"
    $isRead = (-not $HasFolder) -or ([double]$Signals.IsReadOnly -ge 0.60)
    $deep   = [double]$Signals.NeedsDeepConsultation
    $plan   = [double]$Signals.NeedsAutonomousPlanning
    $depth  = [double]$Signals.ReasoningDepth

    $candidates = @()
    $branchConf = 0.0
    $gateConf = 0.0

    if ($isRead) {
        if ($deep -ge 0.55 -or $depth -ge 2.0) {
            if ($depth -ge 2.55 -and $deep -ge 0.70) {
                $candidates = @("think-carbon", "think", "quick")
            } else {
                $candidates = @("think", "think-carbon", "quick")
            }
        } else {
            $candidates = @("quick", "think")
        }
        if (-not $HasFolder) {
            $branchConf = (0.50 * [double]$Signals.NeedsDeepConsultationConf) + (0.50 * [double]$Signals.ReasoningDepthConf)
        } else {
            $branchConf = (0.35 * [double]$Signals.IsReadOnlyConf) + (0.30 * [double]$Signals.NeedsDeepConsultationConf) + (0.35 * [double]$Signals.ReasoningDepthConf)
        }
        $gateConf = $branchConf
    } else {
        if ($plan -ge 0.60) {
            $planConf = [double]$Signals.NeedsAutonomousPlanningConf
            if ($depth -ge 2.30 -or $deep -ge 0.65) {
                $candidates = @("feature-carbon", "feature", "build-hard", "build-high", "build")
                $carbonTriggerConf = if ($depth -ge 2.30 -and $deep -ge 0.65) {
                    [Math]::Max([double]$Signals.ReasoningDepthConf, [double]$Signals.NeedsDeepConsultationConf)
                } elseif ($depth -ge 2.30) {
                    [double]$Signals.ReasoningDepthConf
                } else {
                    [double]$Signals.NeedsDeepConsultationConf
                }
                $gateConf = [Math]::Min($planConf, $carbonTriggerConf)
            } else {
                $candidates = @("feature", "feature-carbon", "build-hard", "build-high", "build")
                $gateConf = $planConf
            }
            $branchConf = (0.35 * [double]$Signals.IsReadOnlyConf) + (0.35 * [double]$Signals.NeedsAutonomousPlanningConf) + (0.30 * [double]$Signals.ReasoningDepthConf)
        } elseif ($deep -ge 0.70 -and $depth -ge 2.55) {
            $candidates = @("deep", "think-carbon", "build-hard", "build-high", "build")
            $branchConf = (0.30 * [double]$Signals.IsReadOnlyConf) + (0.35 * [double]$Signals.NeedsDeepConsultationConf) + (0.35 * [double]$Signals.ReasoningDepthConf)
            $gateConf = [Math]::Min([double]$Signals.NeedsDeepConsultationConf, [double]$Signals.ReasoningDepthConf)
        } else {
            if ($depth -lt 1.35) {
                $candidates = @("build", "build-high", "build-hard", "quick")
            } elseif ($depth -lt 2.10) {
                $candidates = @("build-high", "build", "build-hard")
            } elseif ($depth -lt 2.65) {
                $candidates = @("build-hard", "deep", "build-high", "build")
            } else {
                $candidates = @("deep", "build-hard", "build-high", "build")
            }
            $branchConf = (0.30 * [double]$Signals.IsReadOnlyConf) + (0.20 * [double]$Signals.NeedsAutonomousPlanningConf) + (0.50 * [double]$Signals.ReasoningDepthConf)
            $gateConf = [double]$Signals.ReasoningDepthConf
        }
    }

    $branchConf = [Math]::Round([Math]::Max(0.0, [Math]::Min(1.0, $branchConf)), 4)
    $gateConf   = [Math]::Round([Math]::Max(0.0, [Math]::Min(1.0, $gateConf)), 4)
    $matchedTier = ""
    foreach ($cand in $candidates) {
        foreach ($at in @($AllowedTiers)) {
            if ($at -ieq $cand) {
                $matchedTier = $at
                break
            }
        }
        if ($matchedTier) { break }
    }

    return @{
        Tier           = $matchedTier
        IdealTier      = if ($candidates.Count -gt 0) { [string]$candidates[0] } else { "" }
        Engine         = $engine
        Confidence     = $branchConf
        GateConfidence = $gateConf
    }
}

# 방식 ②: 호출자가 @model: <단계>(예: build, quick, build-high, build-hard)를 적었을 때
# Decision 2 판정을 난이도 단계 보정에 반영한다(Workhorse 엔진은 항상 helium).
# - 상위 전문 단계(feature, feature-carbon, think, think-carbon, deep) 명시 시에는 단계를 낮추지 않는다.
# - 읽기 단계(quick) 명시 시에는 쓰기 단계로 바꾸지 않고, 심층 상담이 필요한 경우에만 think/think-carbon 으로 승격한다.
# - 일반 구현 단계(build, build-high, build-hard) 명시 시에는 쓰기 단계 트랙 안에서 Decision 2 난이도에 맞춰 보정한다.
function Resolve-GeminiRequestedTierRefinement {
    param(
        [string]$RequestedTier = "",
        [string]$RawModelDirective = "",
        $DecisionResult = $null,
        [string[]]$AllowedTiers = @()
    )
    $req = ([string]$RequestedTier).Trim().ToLowerInvariant()

    if ($null -eq $DecisionResult -or -not [bool]$DecisionResult.Ok -or [string]::IsNullOrWhiteSpace([string]$DecisionResult.Tier)) {
        return @{
            Applied       = $false
            Tier          = $req
            Engine        = "helium"
            ChangedTier   = $false
            ChangedEngine = $false
        }
    }

    $decTier = ([string]$DecisionResult.Tier).Trim().ToLowerInvariant()
    $conf = if ($DecisionResult -is [System.Collections.IDictionary]) {
        if ($DecisionResult.Contains('Confidence') -and $null -ne $DecisionResult['Confidence']) { [double]$DecisionResult['Confidence'] } else { 0.0 }
    } elseif ($DecisionResult.PSObject.Properties['Confidence'] -and $null -ne $DecisionResult.Confidence) {
        [double]$DecisionResult.Confidence
    } else { 0.0 }
    $gateConf = if ($DecisionResult -is [System.Collections.IDictionary]) {
        if ($DecisionResult.Contains('GateConfidence') -and $null -ne $DecisionResult['GateConfidence']) { [double]$DecisionResult['GateConfidence'] } else { 0.0 }
    } elseif ($DecisionResult.PSObject.Properties['GateConfidence'] -and $null -ne $DecisionResult.GateConfidence) {
        [double]$DecisionResult.GateConfidence
    } else { 0.0 }

    $finalTier = $req
    $specialistTiers = @("feature", "feature-carbon", "think", "think-carbon", "deep")
    $writeLadder = @("build", "build-high", "build-hard", "feature", "feature-carbon", "deep")
    $writeRank = @{
        "build"          = 0
        "build-high"     = 1
        "build-hard"     = 2
        "feature"        = 3
        "deep"           = 3
        "feature-carbon" = 4
    }

    if ($req -in $specialistTiers) {
        if ($req -eq "think" -and $decTier -eq "think-carbon" -and $conf -ge 0.70) {
            $finalTier = "think-carbon"
        } elseif ($req -eq "feature" -and $decTier -eq "feature-carbon" -and $conf -ge 0.70) {
            $finalTier = "feature-carbon"
        }
    } elseif ($req -eq "quick") {
        if ($decTier -in @("think", "think-carbon") -and $conf -ge 0.65) {
            $finalTier = $decTier
        }
    } elseif ($req -in @("build", "build-high", "build-hard")) {
        if ($decTier -in $writeLadder) {
            $reqRank = [int]$writeRank[$req]
            $decRank = [int]$writeRank[$decTier]
            if ($decRank -gt $reqRank) {
                if ($conf -ge 0.70 -and $gateConf -ge 0.60) {
                    if ($req -eq "build") {
                        $finalTier = "build-high"
                    } elseif ($req -eq "build-high") {
                        $finalTier = "build-hard"
                    } elseif ($req -eq "build-hard") {
                        $finalTier = if ($decTier -eq "feature-carbon") { "feature" } else { $decTier }
                    }
                } else {
                    $finalTier = $req
                }
            } elseif ($decRank -lt $reqRank) {
                if ($req -eq "build-hard" -and $decTier -in @("build", "build-high") -and $conf -lt 0.70) {
                    $finalTier = $req
                } else {
                    $finalTier = $decTier
                }
            } else {
                $finalTier = $decTier
            }
        }
    }

    if (@($AllowedTiers).Count -gt 0 -and -not (@($AllowedTiers) -icontains $finalTier)) {
        $finalTier = $req
    }

    return @{
        Applied       = $true
        Tier          = $finalTier
        Engine        = "helium"
        ChangedTier   = ($finalTier -ine $req)
        ChangedEngine = $false
    }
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
        Ok             = $false
        Model          = "gemini-decision-2"
        Tier           = ""
        Engine         = "helium"
        Confidence     = 0.0
        GateConfidence = 0.0
        Probabilities  = @{}
        Signals        = @{}
        Reason         = ""
        HttpCode       = 0
        Error          = ""
        TotalTokens    = $null
    }

    $decisionModel = "gemini-decision-2"
    $decisionUri = "https://generativelanguage.googleapis.com/v1beta/decisions"
    $effectiveTimeout = if ($TimeoutSec -gt 0) { $TimeoutSec } else { 15 }
    $secrets = @()
    $httpResponseReceived = $false
    $resolvedDataDir = ""

    try {
        $cfg = Get-GeminiApiConfig -ConfigDir $ConfigDir
        if ($cfg -and $cfg.Contains('DecisionModel') -and -not [string]::IsNullOrWhiteSpace([string]$cfg['DecisionModel'])) {
            $decisionModel = ([string]$cfg['DecisionModel']).Trim()
        }
        $result.Model = $decisionModel

        if ($cfg -and $cfg.Contains('TierDecision') -and -not [bool]$cfg['TierDecision']) {
            $result.Reason = "disabled"
            $result.Error = "Gemini Decision 단계 판정이 설정에서 꺼져 있습니다."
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
            $result.Error = "Gemini Decision ($decisionModel) 일일 한도($rpdLimit회)에 도달했습니다."
            return $result
        }

        $minConfidence = 0.55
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
            questions = (New-GeminiDecisionAtomicQuestions)
        }
        $bodyJson = ConvertTo-Json -InputObject $payload -Compress -Depth 8

        $resp = Invoke-GeminiDecisionHttp -Method "POST" -Uri $decisionUri -ApiKey $effectiveApiKey -BodyJson $bodyJson -TimeoutSeconds $effectiveTimeout -HttpSender $HttpSender
        if ($null -eq $resp -or $resp.StatusCode -le 0) {
            $result.Reason = "exception"
            $result.Error = "Decision API HTTP 응답을 받지 못했습니다."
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

        if ($null -eq $respObj -or -not ($respObj.PSObject.Properties['answers'] -and $null -ne $respObj.answers)) {
            $result.Reason = "bad_response"
            $result.Error = "Decision API 응답에 answers 가 없습니다."
            return $result
        }

        $ansObj = $respObj.answers
        $qRead   = Get-GeminiDecisionNoulField $ansObj "is_read_only"
        $qDeep   = Get-GeminiDecisionNoulField $ansObj "needs_deep_consultation"
        $qPlan   = Get-GeminiDecisionNoulField $ansObj "needs_autonomous_planning"
        $qDepth  = Get-GeminiDecisionScoreField $ansObj "reasoning_depth" 3.0

        if ($null -eq $qRead -or $null -eq $qDeep -or $null -eq $qPlan -or $null -eq $qDepth) {
            $result.Reason = "bad_response"
            $result.Error = "Decision API 응답에 필수 원자 질문(is_read_only · needs_deep_consultation · needs_autonomous_planning · reasoning_depth)이 누락되었습니다."
            return $result
        }

        $signals = [ordered]@{
            IsReadOnly                  = [Math]::Round([double]$qRead.Value, 4)
            IsReadOnlyConf              = [Math]::Round([double]$qRead.Confidence, 4)
            NeedsDeepConsultation       = [Math]::Round([double]$qDeep.Value, 4)
            NeedsDeepConsultationConf   = [Math]::Round([double]$qDeep.Confidence, 4)
            NeedsAutonomousPlanning     = [Math]::Round([double]$qPlan.Value, 4)
            NeedsAutonomousPlanningConf = [Math]::Round([double]$qPlan.Confidence, 4)
            ReasoningDepth              = [Math]::Round([double]$qDepth.Score, 4)
            ReasoningDepthConf          = [Math]::Round([double]$qDepth.Confidence, 4)
        }
        $result.Signals = $signals

        $composed = Resolve-GeminiAtomicTierDecision $signals $HasFolder @($cleanTiers.ToArray())
        $result.Engine = [string]$composed.Engine
        $result.Confidence = [double]$composed.Confidence
        $result.GateConfidence = [double]$composed.GateConfidence

        if (-not $composed.Tier) {
            $result.Reason = "invalid_tier"
            $result.Error = Protect-GeminiDecisionSecret ("Decision 2 조합 결과('$($composed.IdealTier)')가 허용된 단계 목록에 없습니다.") $secrets
            return $result
        }

        $result.Tier = [string]$composed.Tier
        if ($result.Confidence -lt $minConfidence) {
            $result.Reason = "low_confidence"
            $result.Error = "Decision 2 확신도($($result.Confidence.ToString('0.00', [System.Globalization.CultureInfo]::InvariantCulture)))가 기준($minConfidence) 미만입니다."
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
                $decisionFailed = if (-not $result.Ok -and [string]$result.Reason -ne 'low_confidence') { 1 } else { 0 }
                [void](Add-GeminiApiUsage -Model $decisionModel -Tokens $usedTokens -DataDir $resolvedDataDir -Failed $decisionFailed)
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
        [string]$RuntimeDir = "",
        [string]$AppliedTier = "",
        [string]$AppliedEngine = ""
    )
    try {
        if ([string]::IsNullOrWhiteSpace($RuntimeDir)) { return }
        $logsDir = Join-Path $RuntimeDir "logs"
        if (-not (Test-Path -LiteralPath $logsDir -PathType Container)) {
            New-Item -ItemType Directory -Force -Path $logsDir | Out-Null
        }
        $path = Join-Path $logsDir "tier-decisions.jsonl"

        $decided = ""
        $engine = ""
        $model = "gemini-decision-2"
        $conf = 0.0
        $gateConf = 0.0
        $ok = $false
        $reason = ""
        $httpCode = 0
        $errText = ""
        $tokens = 0L
        $signals = $null

        $getField = {
            param($obj, [string]$name)
            if ($null -eq $obj) { return $null }
            if ($obj -is [System.Collections.IDictionary]) {
                if ($obj.Contains($name)) { return $obj[$name] }
                return $null
            }
            if ($obj.PSObject.Properties[$name]) { return $obj.$name }
            return $null
        }

        if ($null -ne $Result) {
            $vTier = & $getField $Result 'Tier'
            if ($null -ne $vTier) { $decided = [string]$vTier }
            $vEng = & $getField $Result 'Engine'
            if ($null -ne $vEng) { $engine = [string]$vEng }
            $vMod = & $getField $Result 'Model'
            if ($null -ne $vMod -and -not [string]::IsNullOrWhiteSpace([string]$vMod)) { $model = [string]$vMod }
            $vConf = & $getField $Result 'Confidence'
            if ($null -ne $vConf) { $conf = [double]$vConf }
            $vGateConf = & $getField $Result 'GateConfidence'
            if ($null -ne $vGateConf) { $gateConf = [double]$vGateConf }
            $vOk = & $getField $Result 'Ok'
            if ($null -ne $vOk) { $ok = [bool]$vOk }
            $vReason = & $getField $Result 'Reason'
            if ($null -ne $vReason) { $reason = [string]$vReason }
            $vHttp = & $getField $Result 'HttpCode'
            if ($null -ne $vHttp) { [void][int]::TryParse([string]$vHttp, [ref]$httpCode) }
            $vErr = & $getField $Result 'Error'
            if ($null -ne $vErr) { $errText = [string]$vErr }
            $vTok = & $getField $Result 'TotalTokens'
            if ($null -ne $vTok) {
                $t = 0L
                if ([int64]::TryParse([string]$vTok, [ref]$t)) { $tokens = $t }
            }
            $signals = & $getField $Result 'Signals'
        }

        $finalDecided = if (-not [string]::IsNullOrWhiteSpace($AppliedTier)) { $AppliedTier } else { $decided }
        $finalEngine = if (-not [string]::IsNullOrWhiteSpace($AppliedEngine)) { $AppliedEngine } else { $engine }

        $entry = [ordered]@{
            ts          = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ", [System.Globalization.CultureInfo]::InvariantCulture)
            task_id     = [string]$TaskId
            model       = $model
            mode        = [string]$Mode
            requested   = [string]$Requested
            decided     = $finalDecided
            raw_decided = $decided
            engine          = $finalEngine
            confidence      = $conf
            gate_confidence = $gateConf
            ok              = $ok
            reason      = $reason
            http_code   = $httpCode
            error       = $errText
            tokens      = $tokens
            signals     = $signals
        }
        $line = ConvertTo-Json -InputObject $entry -Compress -Depth 6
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
