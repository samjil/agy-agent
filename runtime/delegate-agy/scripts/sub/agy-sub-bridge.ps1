# agy-sub-bridge.ps1 — 멀티 Windows 부계정 풀 브리지 레이아웃 · 라우팅 · 슬롯 분산 · 쿨다운 공용 모듈.
# 주 워처(watch-agy.ps1), 부계정 워처(-SubSlot), 셋업/로그인 교체 도구가 함께 dot-source 하여 사용한다.

function Get-AgySubObjProp($Obj, [string]$Key, $Default = $null) {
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

function Get-AgySubBridgeRoot($SubCfg = $null) {
    $envRoot = [string]$env:AGY_SUB_BRIDGE_DIR
    if (-not [string]::IsNullOrWhiteSpace($envRoot)) { return $envRoot.Trim() }
    if ($null -ne $SubCfg) {
        $cfgRoot = [string](Get-AgySubObjProp $SubCfg "BridgeDir" "")
        if ([string]::IsNullOrWhiteSpace($cfgRoot)) {
            $cfgRoot = [string](Get-AgySubObjProp $SubCfg "bridge_dir" "")
        }
        if (-not [string]::IsNullOrWhiteSpace($cfgRoot)) { return $cfgRoot.Trim() }
    }
    return "C:\ProgramData\samjil\sub-bridge"
}

function Test-AgyBridgeSafeId([string]$Id) {
    if ([string]::IsNullOrWhiteSpace($Id)) { return $false }
    if ($Id.Contains("..")) { return $false }
    return ($Id -match '^[A-Za-z0-9_.-]{1,100}$')
}

function Test-AgySubPathUnderRoot([string]$CandidatePath, [string]$AllowedRootDir) {
    if ([string]::IsNullOrWhiteSpace($CandidatePath) -or [string]::IsNullOrWhiteSpace($AllowedRootDir)) { return $false }
    try {
        $candFull = [System.IO.Path]::GetFullPath($CandidatePath)
        $rootFull = [System.IO.Path]::GetFullPath($AllowedRootDir).TrimEnd('\') + '\'
        return $candFull.StartsWith($rootFull, [System.StringComparison]::OrdinalIgnoreCase)
    } catch {
        return $false
    }
}

function Get-AgySubSlotLayout([string]$BridgeRoot, [string]$SlotId, [string]$ComputerName = $env:COMPUTERNAME) {
    $safeRoot = if ([string]::IsNullOrWhiteSpace($BridgeRoot)) { "C:\ProgramData\samjil\sub-bridge" } else { $BridgeRoot.Trim().TrimEnd('\') }
    $rawSlot = ([string]$SlotId).Trim()
    if (-not $rawSlot -or $rawSlot -notmatch '^[A-Za-z0-9_-]{1,32}$') { throw "유효하지 않은 부계정 슬롯 ID 입니다: '$SlotId'" }
    $safeSlot = $rawSlot
    $pc = if ([string]::IsNullOrWhiteSpace($ComputerName)) { "LOCAL" } else { ($ComputerName.Trim() -replace '[^A-Za-z0-9_.-]', '_') }

    $slotRoot     = Join-Path (Join-Path $safeRoot "slots") $safeSlot
    $statusDir    = Join-Path $slotRoot "status"
    $heartbeatDir = Join-Path $slotRoot "heartbeat"
    return @{
        SlotId         = $safeSlot
        BridgeRoot     = $safeRoot
        SlotRoot       = $slotRoot
        InboxDir       = Join-Path $slotRoot "inbox"
        PromptsDir     = Join-Path $slotRoot "prompts"
        RunningDir     = Join-Path $slotRoot "running"
        OutboxDir      = Join-Path $slotRoot "outbox"
        TranscriptsDir = Join-Path $slotRoot "transcripts"
        HeartbeatDir   = $heartbeatDir
        StatusDir      = $statusDir
        StateFile          = Join-Path $statusDir "sub-state.json"
        QuotaFile          = Join-Path $statusDir "sub-quota.json"
        RefreshSignal      = Join-Path $statusDir "refresh.signal"
        QuotaRefreshSignal = Join-Path $statusDir "quota-refresh.signal"
        RestartSignal      = Join-Path $statusDir "restart.signal"
        PauseFlag      = Join-Path $statusDir "pause.flag"
        LockFile       = Join-Path $statusDir ("sub-lock_{0}.pid" -f $pc)
        HeartbeatFile  = Join-Path $heartbeatDir ("sub_{0}.txt" -f $pc)
        SupervisorHeartbeatFile = Join-Path $statusDir ("supervisor_{0}.txt" -f $pc)
    }
}

function Initialize-AgySubSlotDirectories([hashtable]$Layout) {
    if ($null -eq $Layout) { return $false }
    foreach ($k in @("SlotRoot", "InboxDir", "PromptsDir", "RunningDir", "OutboxDir", "TranscriptsDir", "HeartbeatDir", "StatusDir")) {
        $dir = [string]$Layout[$k]
        if ($dir -and -not (Test-Path -LiteralPath $dir)) {
            [void][System.IO.Directory]::CreateDirectory($dir)
        }
    }
    return $true
}

function Write-BridgeJsonAtomic([string]$Path, $Data) {
    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    $parent = Split-Path -Path $Path -Parent
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        [void][System.IO.Directory]::CreateDirectory($parent)
    }
    $tmp = "{0}.{1}.{2}.tmp" -f $Path, $PID, ([Guid]::NewGuid().ToString("N"))
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    try {
        $json = $Data | ConvertTo-Json -Depth 12
        [System.IO.File]::WriteAllText($tmp, $json, $utf8NoBom)
        for ($try = 0; $try -lt 4; $try++) {
            try {
                if (Test-Path -LiteralPath $Path -PathType Leaf) {
                    [System.IO.File]::Replace($tmp, $Path, [NullString]::Value, $true)
                } else {
                    [System.IO.File]::Move($tmp, $Path)
                }
                return $true
            } catch [System.IO.IOException] {
                if ($try -ge 3) { throw }
                Start-Sleep -Milliseconds 30
            }
        }
        return $false
    } catch {
        return $false
    } finally {
        try { if ([System.IO.File]::Exists($tmp)) { [System.IO.File]::Delete($tmp) } } catch {}
    }
}

function Read-BridgeJson([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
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
            return ($raw | ConvertFrom-Json)
        } catch [System.IO.IOException] {
            if ($try -lt 2) { Start-Sleep -Milliseconds 25 }
        } catch {
            return $null
        }
    }
    return $null
}

function ConvertTo-NormalizedSubPath([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) { return "" }
    $clean = $Path.Trim().Replace('/', '\')
    try {
        $clean = [System.IO.Path]::GetFullPath($clean)
    } catch {}
    return $clean.TrimEnd('\')
}

function Test-AgySubPathAccessible([string[]]$Cwds, [string]$PrimaryUserProfile = $env:USERPROFILE, [string[]]$AllowedSubtrees = @()) {
    if ($null -eq $Cwds -or @($Cwds).Count -eq 0) { return $true }
    $profNorm = ConvertTo-NormalizedSubPath $PrimaryUserProfile
    if (-not $profNorm) { return $true }

    $allowedNorms = New-Object System.Collections.ArrayList
    foreach ($a in @($AllowedSubtrees)) {
        $an = ConvertTo-NormalizedSubPath ([string]$a)
        if ($an) { [void]$allowedNorms.Add($an) }
    }

    foreach ($c in @($Cwds)) {
        $cn = ConvertTo-NormalizedSubPath ([string]$c)
        if (-not $cn) { continue }
        $underProfile = [string]::Equals($cn, $profNorm, [StringComparison]::OrdinalIgnoreCase) -or
            $cn.StartsWith($profNorm + "\", [StringComparison]::OrdinalIgnoreCase)
        if (-not $underProfile) { continue }

        $explicitlyAllowed = $false
        foreach ($an in $allowedNorms) {
            if ([string]::Equals($cn, $an, [StringComparison]::OrdinalIgnoreCase) -or
                $cn.StartsWith($an + "\", [StringComparison]::OrdinalIgnoreCase)) {
                $explicitlyAllowed = $true
                break
            }
        }
        if (-not $explicitlyAllowed) { return $false }
    }
    return $true
}

function Test-AgySubAccountCandidate($SubCfg, [string]$FirstModel, [string]$SlashCmd = "", [string[]]$Cwds = @(), $ExistingSession = $null, [bool]$Upgrade = $false, [bool]$SkipModelPattern = $false) {
    if ($null -eq $SubCfg) { return @{ Eligible = $false; Reason = "disabled" } }
    $enabled = [bool](Get-AgySubObjProp $SubCfg "Enabled" $false)
    $slots = @(Get-AgySubObjProp $SubCfg "Slots" @())
    if (-not $enabled -or $slots.Count -eq 0) {
        return @{ Eligible = $false; Reason = "disabled" }
    }

    if (-not $SkipModelPattern) {
        $pattern = [string](Get-AgySubObjProp $SubCfg "ModelPattern" "^gemini-4-hydrogen-")
        if ([string]::IsNullOrWhiteSpace($pattern)) { $pattern = "^gemini-4-hydrogen-" }
        $m = ([string]$FirstModel).Trim()
        if ([string]::IsNullOrWhiteSpace($m) -or ($m -notmatch $pattern)) {
            return @{ Eligible = $false; Reason = "model_mismatch" }
        }
    }

    $cmdNorm = ([string]$SlashCmd).Trim().TrimStart('/').ToLowerInvariant()
    if ($cmdNorm) {
        $blocked = @(Get-AgySubObjProp $SubCfg "PrimaryOnlyCmds" @("browser"))
        foreach ($b in $blocked) {
            $bn = ([string]$b).Trim().TrimStart('/').ToLowerInvariant()
            if ($bn -and $cmdNorm -eq $bn) {
                return @{ Eligible = $false; Reason = "primary_only_cmd" }
            }
        }
    }

    $allowedSubtrees = @(Get-AgySubObjProp $SubCfg "AllowedSubtrees" @())
    if (-not (Test-AgySubPathAccessible $Cwds $env:USERPROFILE $allowedSubtrees)) {
        return @{ Eligible = $false; Reason = "inaccessible_cwd" }
    }

    if ($null -ne $ExistingSession) {
        $cid = ([string](Get-AgySubObjProp $ExistingSession "conversation_id" "")).Trim()
        if ($cid) {
            $acct = ([string](Get-AgySubObjProp $ExistingSession "account" "primary")).Trim().ToLowerInvariant()
            if (-not $acct) { $acct = "primary" }
            if ($acct -eq "primary" -and -not $Upgrade) {
                return @{ Eligible = $false; Reason = "primary_session" }
            }
        }
    }

    return @{ Eligible = $true; Reason = "ok" }
}

function Get-AgyHydrogenPrefixChain([string[]]$ModelChain, [string]$Pattern = "^gemini-4-hydrogen-") {
    $pat = if ([string]::IsNullOrWhiteSpace($Pattern)) { "^gemini-4-hydrogen-" } else { $Pattern }
    $list = New-Object System.Collections.Generic.List[string]
    foreach ($m in @($ModelChain)) {
        $ms = ([string]$m).Trim()
        if (-not $ms) { continue }
        if ($ms -match $pat) { [void]$list.Add($ms) }
        else { break }
    }
    return @($list.ToArray())
}

function Get-AgyModelFamilyList([string]$Model) {
    $m = ([string]$Model).Trim()
    if (-not $m) { return @() }
    if ($m -match '^(?i)gemini-4-(hydrogen|neon|carbon|argon)(?:-tiered)?-(\w+)$') {
        return @($Matches[1].ToLowerInvariant())
    }
    if ($m -ieq 'gemini-pro-orchestrator-neon') {
        return @('orchestrator-neon', 'neon')
    }
    if ($m -ieq 'gemini-pro-orchestrator') {
        return @('orchestrator-carbon', 'carbon')
    }
    if ($m -match '^(?i)gemini-pro-orchestrator') {
        return @('orchestrator')
    }
    return @()
}

function Get-AgyModelEffortRank([string]$Model) {
    $m = ([string]$Model).Trim()
    if (-not $m -or $m -match '^(?i)gemini-pro-orchestrator') { return 0 }
    if ($m -match '(?i)-xhigh$') { return 4 }
    if ($m -match '(?i)-high$') { return 3 }
    if ($m -match '(?i)-medium$') { return 2 }
    if ($m -match '(?i)-low$') { return 1 }
    return 0
}

function Select-AgySubFamilyModel([string]$WantModel, [string[]]$SlotModels) {
    $want = ([string]$WantModel).Trim()
    if (-not $want -or $null -eq $SlotModels -or @($SlotModels).Count -eq 0) { return "" }
    $wantFamilies = @(Get-AgyModelFamilyList $want)
    if ($wantFamilies.Count -eq 0) { return "" }
    $wantRank = Get-AgyModelEffortRank $want

    $cleanSlots = New-Object System.Collections.Generic.List[string]
    foreach ($sm in @($SlotModels)) {
        $smTrim = ([string]$sm).Trim()
        if ($smTrim) { [void]$cleanSlots.Add($smTrim) }
    }
    if ($cleanSlots.Count -eq 0) { return "" }

    foreach ($fam in $wantFamilies) {
        $famMatches = New-Object System.Collections.Generic.List[string]
        foreach ($smTrim in $cleanSlots) {
            $smFams = @(Get-AgyModelFamilyList $smTrim)
            if ($smFams.Count -gt 0 -and ($smFams[0] -ieq $fam)) {
                [void]$famMatches.Add($smTrim)
            }
        }
        if ($famMatches.Count -eq 0) { continue }

        foreach ($cand in $famMatches) {
            if ($cand -ieq $want) { return $cand }
        }

        $best = $null
        $bestDiff = [int]::MaxValue
        $bestRank = [int]::MaxValue
        foreach ($cand in $famMatches) {
            $r = Get-AgyModelEffortRank $cand
            $diff = [Math]::Abs($r - $wantRank)
            if ($diff -lt $bestDiff -or ($diff -eq $bestDiff -and $r -lt $bestRank)) {
                $best = $cand
                $bestDiff = $diff
                $bestRank = $r
            }
        }
        if ($null -ne $best) { return [string]$best }
    }
    return ""
}

function Get-AgySubSlotAvailableModels([hashtable]$Layout) {
    if ($null -eq $Layout -or [string]::IsNullOrWhiteSpace([string]$Layout["StatusDir"])) {
        return @()
    }
    $path = Join-Path ([string]$Layout["StatusDir"]) "agy-models-available.json"
    $obj = Read-BridgeJson $path
    if ($null -eq $obj) { return @() }
    $modelsRaw = Get-AgySubObjProp $obj "models" $null
    if ($null -eq $modelsRaw) { return @() }
    $list = New-Object System.Collections.Generic.List[string]
    foreach ($m in @($modelsRaw)) {
        $ms = ([string]$m).Trim()
        if ($ms) { [void]$list.Add($ms) }
    }
    return @($list.ToArray())
}

function Get-AgyAccountFailureKind([string]$ErrorText) {
    if ([string]::IsNullOrWhiteSpace($ErrorText)) { return "" }
    $isQuota = if (Get-Command Test-AgyQuotaExhaustedError -ErrorAction SilentlyContinue) {
        Test-AgyQuotaExhaustedError $ErrorText
    } else {
        [bool]($ErrorText -match '(?i)Individual quota reached|RESOURCE_EXHAUSTED|quota (?:exceeded|reached|exhausted)')
    }
    if ($isQuota) { return "quota_exhausted" }

    $isAuth = if (Get-Command Test-AgyAuthExpiredError -ErrorAction SilentlyContinue) {
        Test-AgyAuthExpiredError $ErrorText
    } else {
        [bool]($ErrorText -match '(?i)(?:unauthenticated|unauthorized|invalid.?credential|credential.*missing|login required|not logged in|oauth.*(?:fail|expired|missing)|token.?expired|\b401\b|\b403\b|permission_denied|authentication failed or timed out)')
    }
    if ($isAuth) { return "auth_expired" }

    $isUnavail = if (Get-Command Test-AgyUnavailableError -ErrorAction SilentlyContinue) {
        Test-AgyUnavailableError $ErrorText
    } else {
        [bool]($ErrorText -match '(?i)(?:overloaded|unavailable|no capacity|high traffic|capacity|too many requests|rate.?limit|\b429\b|\b503\b|throttle)')
    }
    if ($isUnavail) { return "unavailable" }

    return ""
}

function Get-AgyAccountFailureLabel([string]$Kind) {
    switch ($Kind) {
        "quota_exhausted" { return "한도 소진" }
        "auth_expired"    { return "인증 만료" }
        "unavailable"     { return "과부하" }
        default           { return "" }
    }
}

function Get-AgySubFailureReasonCode([string]$Message) {
    if ([string]::IsNullOrWhiteSpace($Message)) { return "other" }
    $m = [string]$Message
    if ($m -match '(?i)(?:disabled in this account for violation of Terms of Service|terms\s+of\s+service)') {
        return "tos_disabled"
    }
    if ($m -match '(?i)(?:same_as_primary|주\s*계정과\s*동일)') {
        return "same_as_primary"
    }
    $isQuota = if (Get-Command Test-AgyQuotaExhaustedError -ErrorAction SilentlyContinue) {
        Test-AgyQuotaExhaustedError $m
    } else {
        [bool]($m -match '(?i)Individual quota reached|RESOURCE_EXHAUSTED|quota (?:exceeded|reached|exhausted)')
    }
    if ($isQuota -or $m -match '(?i)(?:quota\s*reached|resource.?exhausted|individual\s*quota|한도\s*소진|쿨다운|\bcooldown\b)') {
        return "quota_exhausted"
    }
    $isAuth = if (Get-Command Test-AgyAuthExpiredError -ErrorAction SilentlyContinue) {
        Test-AgyAuthExpiredError $m
    } else {
        [bool]($m -match '(?i)(?:unauthenticated|unauthorized|invalid.?credential|credential.*missing|login required|not logged in|oauth.*(?:fail|expired|missing)|token.?expired|\b401\b|\b403\b|permission_denied|authentication failed or timed out)')
    }
    if ($isAuth -or $m -match '(?i)(?:auth_required|auth_expired|인증\s*필요|인증\s*만료|로그인\s*필요|미로그인)') {
        return "auth_required"
    }
    $isUnavailable = if (Get-Command Test-AgyUnavailableError -ErrorAction SilentlyContinue) {
        Test-AgyUnavailableError $m
    } else {
        [bool]($m -match '(?i)(?:overloaded|unavailable|no capacity|high traffic|capacity|too many requests|rate.?limit|\b429\b|\b503\b|throttle)')
    }
    if ($isUnavailable) {
        return "overloaded"
    }
    if ($m -match '(?i)(?:pause\.flag|일시\s*정지|\bpaused\b)') {
        return "paused"
    }
    if ($m -match '(?i)(?:ack\s*timeout|ack\s*시간\s*초과|시간\s*초과|응답\s*없음|응답하지\s*않|워처\s*미응답|워처\s*꺼짐|무응답|미응답|timed\s*out|\btimeout\b|타임아웃|최대\s*대기\s*시간|진행하지\s*않아\s*중단|worker\s*died|result\s*missing|오프라인|\boffline\b)') {
        return "no_response"
    }
    if ($m -match '(?i)(?:모델\s*없음|같은\s*계열\s*모델|agy\s*models\s*미보유|사용할\s*수\s*없습니다.*모델|is\s*not\s*recognized\s*as\s*a\s*known\s*model|invalid\s*model\s*selection)') {
        return "no_model"
    }
    return "other"
}

function Format-AgyAccountNoteWithSlotReasons([string]$BaseNote, $SlotReasons) {
    $base = if ([string]::IsNullOrWhiteSpace($BaseNote)) { "" } else { $BaseNote.Trim() }
    if ($null -eq $SlotReasons) { return $base }
    $pairs = New-Object System.Collections.Generic.List[string]
    if ($SlotReasons -is [System.Collections.IDictionary]) {
        foreach ($k in $SlotReasons.Keys) {
            $ks = ([string]$k).Trim()
            $vs = ([string]$SlotReasons[$k]).Trim()
            if ($ks -and $vs) {
                [void]$pairs.Add(("{0}={1}" -f $ks, $vs))
            }
        }
    } elseif ($SlotReasons.PSObject) {
        foreach ($p in $SlotReasons.PSObject.Properties) {
            $ks = ([string]$p.Name).Trim()
            $vs = ([string]$p.Value).Trim()
            if ($ks -and $vs) {
                [void]$pairs.Add(("{0}={1}" -f $ks, $vs))
            }
        }
    }
    if ($pairs.Count -eq 0) { return $base }
    $tail = $pairs.ToArray() -join "; "
    if (-not $base) { return $tail }
    return ("{0}; {1}" -f $base, $tail)
}

function Get-AgySubSlotSkipInfo($SlotObj, [string]$BridgeRoot, [datetime]$NowUtc, [int]$HeartbeatMaxAgeSec = 60, $PrimaryQuota = $null) {
    $sid = ([string](Get-AgySubObjProp $SlotObj "Id" "")).Trim()
    if (-not $sid) { return $null }
    $lay = Get-AgySubSlotLayout $BridgeRoot $sid
    if (Test-Path -LiteralPath $lay.PauseFlag) {
        return @{ Id = $sid; ReasonText = "$sid 일시정지"; RawMessage = "pause.flag"; Code = (Get-AgySubFailureReasonCode "pause.flag"); IsBusy = $false }
    }
    if (-not (Test-AgySubSlotAlive $lay $NowUtc $HeartbeatMaxAgeSec)) {
        return @{ Id = $sid; ReasonText = "$sid 응답 없음(워처 꺼짐)"; RawMessage = "워처 미응답"; Code = (Get-AgySubFailureReasonCode "워처 미응답"); IsBusy = $false }
    }
    $blockMsg = Get-AgySubSlotBlockReason $lay $NowUtc $PrimaryQuota
    if ($blockMsg) {
        $rText = if ($blockMsg -like "*인증 필요*") {
            "$sid 인증 필요"
        } elseif ($blockMsg -like "*주 계정과 동일*") {
            "$sid 주 계정과 동일 계정"
        } else {
            "$sid 한도 소진 또는 쿨다운"
        }
        return @{ Id = $sid; ReasonText = $rText; RawMessage = $blockMsg; Code = (Get-AgySubFailureReasonCode $blockMsg); IsBusy = $false }
    }
    $maxP = [int](Get-AgySubObjProp $SlotObj "MaxParallel" 5)
    if ($maxP -lt 1) { $maxP = 5 }
    $runningCount = @(Get-ChildItem -LiteralPath $lay.RunningDir -Filter "*.json" -File -ErrorAction SilentlyContinue).Count
    $inboxCount   = @(Get-ChildItem -LiteralPath $lay.InboxDir -Filter "*.task.json" -File -ErrorAction SilentlyContinue).Count
    if (($runningCount + $inboxCount) -ge $maxP) {
        return @{ Id = $sid; ReasonText = "$sid 대기 포화"; RawMessage = ""; Code = ""; IsBusy = $true }
    }
    return $null
}

function Resolve-AgySubFallbackPlan($SubCfg, [string]$BridgeRoot, [string]$WantModel, [string[]]$Cwds = @(), [string]$SlashCmd = "", $ExistingSession = $null, [bool]$Upgrade = $false, [string]$TaskId = "", [datetime]$NowUtc = [datetime]::UtcNow, $PrimaryQuota = $null) {
    $cand = Test-AgySubAccountCandidate $SubCfg $WantModel $SlashCmd $Cwds $ExistingSession $Upgrade $true
    if (-not $cand.Eligible) {
        $reasonText = switch ([string]$cand.Reason) {
            "disabled"         { "부계정 사용 안 함" }
            "primary_only_cmd" { "주 계정 전용 명령(@cmd)" }
            "inaccessible_cwd" { "부계정이 접근할 수 없는 폴더" }
            "primary_session"  { "주 계정 대화를 이어가는 작업" }
            default            { [string]$cand.Reason }
        }
        return @{ Ok = $false; Reason = $reasonText; Slots = @(); SlotReasons = [ordered]@{} }
    }

    $families = @(Get-AgyModelFamilyList $WantModel)
    if ($families.Count -eq 0) {
        return @{ Ok = $false; Reason = ("계열을 알 수 없는 모델: {0}" -f $WantModel); Slots = @(); SlotReasons = [ordered]@{} }
    }

    $root = if ([string]::IsNullOrWhiteSpace($BridgeRoot)) { Get-AgySubBridgeRoot $SubCfg } else { $BridgeRoot.Trim() }
    $nowU = $NowUtc.ToUniversalTime()
    $orderedSlots = @(Select-AgySubSlotOrder $SubCfg $root $Cwds $TaskId $ExistingSession $nowU 60 $PrimaryQuota)

    $chosen = New-Object System.Collections.ArrayList
    $chosenIds = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($so in $orderedSlots) {
        $sid = ([string]$so.Id).Trim()
        if (-not $sid) { continue }
        $lay = Get-AgySubSlotLayout $root $sid
        $avail = @(Get-AgySubSlotAvailableModels $lay)
        $picked = Select-AgySubFamilyModel $WantModel $avail
        if ($picked) {
            [void]$chosen.Add(@{ Id = $sid; Model = $picked })
            [void]$chosenIds.Add($sid)
        }
    }

    $slots = @(Get-AgySubObjProp $SubCfg "Slots" @())
    $reasonParts = New-Object System.Collections.Generic.List[string]
    $planSlotReasons = [ordered]@{}
    foreach ($s in $slots) {
        $sid = ([string](Get-AgySubObjProp $s "Id" "")).Trim()
        if (-not $sid -or $chosenIds.Contains($sid)) { continue }
        $skip = Get-AgySubSlotSkipInfo $s $root $nowU 60 $PrimaryQuota
        if ($null -ne $skip) {
            [void]$reasonParts.Add($skip.ReasonText)
            if ($skip.Code) { $planSlotReasons[$sid] = [string]$skip.Code }
        } else {
            [void]$reasonParts.Add(("{0} {1} 모델 없음" -f $sid, $families[0]))
            $planSlotReasons[$sid] = Get-AgySubFailureReasonCode "같은 계열 모델 없음"
        }
    }

    if ($chosen.Count -gt 0) {
        return @{ Ok = $true; Reason = ""; Slots = @($chosen.ToArray()); SlotReasons = $planSlotReasons }
    }

    $reasonStr = if ($reasonParts.Count -gt 0) { $reasonParts.ToArray() -join "; " } else { "부계정 슬롯 없음" }
    return @{ Ok = $false; Reason = $reasonStr; Slots = @(); SlotReasons = $planSlotReasons }
}

function ConvertTo-BridgeHashtable($Obj) {
    $ht = [ordered]@{}
    if ($null -eq $Obj) { return $ht }
    if ($Obj -is [System.Collections.IDictionary]) {
        foreach ($k in $Obj.Keys) { $ht[[string]$k] = $Obj[$k] }
        return $ht
    }
    if ($Obj.PSObject) {
        foreach ($p in $Obj.PSObject.Properties) { $ht[$p.Name] = $p.Value }
    }
    return $ht
}

function Set-AgySubSlotCooldown([string]$BridgeRoot, [string]$SlotId, [int]$CooldownSec = 60, [string]$Reason = "", [datetime]$NowUtc = [datetime]::UtcNow) {
    $lay = Get-AgySubSlotLayout $BridgeRoot $SlotId
    Initialize-AgySubSlotDirectories $lay | Out-Null
    $existing = Read-BridgeJson $lay.StateFile
    $state = ConvertTo-BridgeHashtable $existing
    $utc = $NowUtc.ToUniversalTime()
    $sec = [Math]::Max(1, $CooldownSec)
    $state["slot_id"] = $lay.SlotId
    $state["cooldown_at"] = $utc.ToString("o")
    $state["cooldown_until"] = $utc.AddSeconds($sec).ToString("o")
    $state["cooldown_reason"] = [string]$Reason
    $state["updated_at"] = $utc.ToString("o")
    return (Write-BridgeJsonAtomic $lay.StateFile $state)
}

function Clear-AgySubSlotCooldown([string]$BridgeRoot, [string]$SlotId) {
    $lay = Get-AgySubSlotLayout $BridgeRoot $SlotId
    Initialize-AgySubSlotDirectories $lay | Out-Null
    $existing = Read-BridgeJson $lay.StateFile
    $state = ConvertTo-BridgeHashtable $existing
    $state["slot_id"] = $lay.SlotId
    $state["cooldown_at"] = ""
    $state["cooldown_until"] = ""
    $state["cooldown_reason"] = ""
    $state["updated_at"] = ([datetime]::UtcNow.ToString("o"))
    return (Write-BridgeJsonAtomic $lay.StateFile $state)
}

function Set-AgySubSlotDispatched([string]$BridgeRoot, [string]$SlotId, [datetime]$NowUtc = [datetime]::UtcNow) {
    $lay = Get-AgySubSlotLayout $BridgeRoot $SlotId
    Initialize-AgySubSlotDirectories $lay | Out-Null
    $existing = Read-BridgeJson $lay.StateFile
    $state = ConvertTo-BridgeHashtable $existing
    $utc = $NowUtc.ToUniversalTime()
    $state["slot_id"] = $lay.SlotId
    $state["last_dispatched_at"] = $utc.ToString("o")
    $state["updated_at"] = $utc.ToString("o")
    return (Write-BridgeJsonAtomic $lay.StateFile $state)
}

function Get-AgySubSlotBottleneckUsedPct([hashtable]$Layout, [datetime]$NowUtc) {
    if ($null -eq $Layout) { return 0.0 }
    $quota = Read-BridgeJson $Layout.QuotaFile
    if ($null -eq $quota) { return 0.0 }
    $nowU = $NowUtc.ToUniversalTime()

    $fiveEff = 0.0
    $fiveVal = 0.0
    if ([double]::TryParse([string](Get-AgySubObjProp $quota "five_used" ""), [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$fiveVal)) {
        $fiveResetUtc = Parse-BridgeUtcTimestamp ([string](Get-AgySubObjProp $quota "five_reset" ""))
        if ($null -eq $fiveResetUtc -or $fiveResetUtc -gt $nowU) {
            $fiveEff = [Math]::Max(0.0, [Math]::Min(100.0, $fiveVal))
        }
    }

    $weekEff = 0.0
    $weekVal = 0.0
    if ([double]::TryParse([string](Get-AgySubObjProp $quota "week_used" ""), [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$weekVal)) {
        $weekResetUtc = Parse-BridgeUtcTimestamp ([string](Get-AgySubObjProp $quota "week_reset" ""))
        if ($null -eq $weekResetUtc -or $weekResetUtc -gt $nowU) {
            $weekEff = [Math]::Max(0.0, [Math]::Min(100.0, $weekVal))
        }
    }

    return [Math]::Max($fiveEff, $weekEff)
}

function Get-AgySubSlotLastDispatchedTicks([hashtable]$Layout) {
    if ($null -eq $Layout) { return [long]0 }
    $state = Read-BridgeJson $Layout.StateFile
    if ($null -eq $state) { return [long]0 }
    $dt = Parse-BridgeUtcTimestamp ([string](Get-AgySubObjProp $state "last_dispatched_at" ""))
    if ($null -eq $dt) { return [long]0 }
    return [long]$dt.Ticks
}

function Parse-BridgeUtcTimestamp([string]$Value) {
    if ([string]::IsNullOrWhiteSpace($Value)) { return $null }
    $dto = [DateTimeOffset]::MinValue
    $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal
    if ([DateTimeOffset]::TryParse($Value.Trim(), [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$dto)) {
        return $dto.UtcDateTime
    }
    return $null
}

function Get-AgySubSlotHeartbeatUtc([hashtable]$Layout) {
    $files = @(Get-ChildItem -LiteralPath $Layout.HeartbeatDir -Filter "sub_*.txt" -File -ErrorAction SilentlyContinue)
    if ($files.Count -eq 0) { return $null }
    $latest = ($files | Sort-Object -Property LastWriteTimeUtc -Descending | Select-Object -First 1)
    if ($null -eq $latest) { return $null }
    return $latest.LastWriteTimeUtc
}

function Get-AgySubSlotSupervisorHeartbeatUtc([hashtable]$Layout) {
    $p = [string]$Layout["SupervisorHeartbeatFile"]
    if (-not $p -or -not [System.IO.File]::Exists($p)) { return $null }
    try { return [System.IO.File]::GetLastWriteTimeUtc($p) } catch { return $null }
}

# 워처가 유휴로 정상 종료했고(watcher_state=idle_stopped) 감시 래퍼가 살아 있으면 $true (= 꺼졌지만 사용 가능한 '대기(꺼짐)').
function Test-AgySubSlotIdleStopped([hashtable]$Layout, [datetime]$NowUtc, [int]$SupervisorMaxAgeSec = 60) {
    $state = Read-BridgeJson $Layout.StateFile
    if ($null -eq $state) { return $false }
    if (([string](Get-AgySubObjProp $state "watcher_state" "")) -ne "idle_stopped") { return $false }
    $supUtc = Get-AgySubSlotSupervisorHeartbeatUtc $Layout
    if ($null -eq $supUtc) { return $false }
    return ((($NowUtc.ToUniversalTime()) - $supUtc).TotalSeconds -le $SupervisorMaxAgeSec)
}

function Test-AgySubSlotAlive([hashtable]$Layout, [datetime]$NowUtc, [int]$HeartbeatMaxAgeSec = 60) {
    $hbUtc = Get-AgySubSlotHeartbeatUtc $Layout
    if ($null -ne $hbUtc -and ((($NowUtc.ToUniversalTime()) - $hbUtc).TotalSeconds -le $HeartbeatMaxAgeSec)) { return $true }
    return (Test-AgySubSlotIdleStopped $Layout $NowUtc)
}

# 감시 래퍼가 꺼진 워처를 다시 띄울 이유. 없으면 "". 신호는 마지막 기동 이후 것만 센다(지워지지 않는 옛 신호가 재기동을 반복시키지 않게).
# auth_required=true(로그아웃) 상태에서는 단순 기동·옛 신호·일반 inbox 로 깨우지 않고,
# (a) sub-state.json updated_at 이상인 최신 refresh.signal, (b) sub-quota.json measured_at 보다 새로운 quota-refresh.signal,
# 또는 명시적 restart.signal 이 있을 때만 깨운다.
function Get-AgySubSupervisorWakeReason([hashtable]$Layout, [datetime]$LastLaunchUtc) {
    $state = Read-BridgeJson $Layout.StateFile
    $isAuthReq = ($null -ne $state -and [bool](Get-AgySubObjProp $state "auth_required" $false))
    if (-not $isAuthReq) {
        try {
            foreach ($f in [System.IO.Directory]::EnumerateFiles([string]$Layout.InboxDir, "*.task.json")) { return "inbox" }
        } catch {}
        foreach ($pair in @(@("restart", [string]$Layout.RestartSignal), @("refresh", [string]$Layout.RefreshSignal), @("quota-refresh", [string]$Layout.QuotaRefreshSignal))) {
            try {
                if ([System.IO.File]::Exists($pair[1]) -and [System.IO.File]::GetLastWriteTimeUtc($pair[1]) -gt $LastLaunchUtc) { return $pair[0] }
            } catch {}
        }
        return ""
    }

    try {
        if ([System.IO.File]::Exists([string]$Layout.RestartSignal) -and [System.IO.File]::GetLastWriteTimeUtc([string]$Layout.RestartSignal) -gt $LastLaunchUtc) {
            return "restart"
        }
    } catch {}

    $updUtc = Parse-BridgeUtcTimestamp ([string](Get-AgySubObjProp $state "updated_at" ""))
    try {
        if ([System.IO.File]::Exists([string]$Layout.RefreshSignal)) {
            $refUtc = [System.IO.File]::GetLastWriteTimeUtc([string]$Layout.RefreshSignal)
            if ($refUtc -gt $LastLaunchUtc -and ($null -eq $updUtc -or $refUtc -ge $updUtc)) {
                return "refresh"
            }
        }
    } catch {}

    $quota = Read-BridgeJson $Layout.QuotaFile
    $measUtc = if ($null -ne $quota) { Parse-BridgeUtcTimestamp ([string](Get-AgySubObjProp $quota "measured_at" "")) } else { $null }
    try {
        if ([System.IO.File]::Exists([string]$Layout.QuotaRefreshSignal)) {
            $qUtc = [System.IO.File]::GetLastWriteTimeUtc([string]$Layout.QuotaRefreshSignal)
            if ($qUtc -gt $LastLaunchUtc -and ($null -eq $measUtc -or $qUtc -gt $measUtc)) {
                return "quota-refresh"
            }
        }
    } catch {}

    return ""
}

# 슬롯이 로그아웃(auth_required=true) 상태이고 미처리된 최신 refresh/quota-refresh 신호가 없으면 $true.
function Test-AgySubSlotShouldAuthIdleStop([hashtable]$Layout, [string]$HandledRefreshStamp = "", [string]$HandledQuotaStamp = "") {
    if ($null -eq $Layout) { return $false }
    $state = Read-BridgeJson $Layout.StateFile
    if ($null -eq $state -or -not [bool](Get-AgySubObjProp $state "auth_required" $false)) { return $false }
    $updUtc = Parse-BridgeUtcTimestamp ([string](Get-AgySubObjProp $state "updated_at" ""))

    if ([System.IO.File]::Exists([string]$Layout.RefreshSignal)) {
        try {
            $rItem = New-Object System.IO.FileInfo([string]$Layout.RefreshSignal)
            $rStamp = "{0}:{1}" -f $rItem.LastWriteTimeUtc.Ticks, $rItem.Length
            if (($rStamp -ne $HandledRefreshStamp) -and ($null -eq $updUtc -or $rItem.LastWriteTimeUtc -ge $updUtc)) {
                return $false
            }
        } catch {}
    }

    if ([System.IO.File]::Exists([string]$Layout.QuotaRefreshSignal)) {
        try {
            $qItem = New-Object System.IO.FileInfo([string]$Layout.QuotaRefreshSignal)
            $qStamp = "{0}|{1}" -f $qItem.Length, $qItem.LastWriteTimeUtc.Ticks
            if ($qStamp -ne $HandledQuotaStamp) {
                $quota = Read-BridgeJson $Layout.QuotaFile
                $measUtc = if ($null -ne $quota) { Parse-BridgeUtcTimestamp ([string](Get-AgySubObjProp $quota "measured_at" "")) } else { $null }
                if ($null -eq $measUtc -or $qItem.LastWriteTimeUtc -gt $measUtc) {
                    return $false
                }
            }
        } catch {}
    }

    return $true
}

# 부계정 예약 작업(samjil-agy-sub-<slot>)이 중지돼 있으면 best-effort 로 시작한다(권한 부족·미등록 시 조용히 $false).
function Start-AgySubWatcherTask([string]$SlotId) {
    $sid = ([string]$SlotId).Trim()
    if (-not $sid -or $sid -notmatch '^[A-Za-z0-9_-]{1,32}$') { return $false }
    $taskName = "samjil-agy-sub-$sid"
    try {
        $svc = New-Object -ComObject Schedule.Service
        $svc.Connect()
        $folder = $svc.GetFolder("\")
        $task = $folder.GetTask($taskName)
        if ($null -ne $task) {
            if ([int]$task.State -ne 4) {
                [void]$task.Run($null)
            }
            return $true
        }
    } catch {}
    return $false
}

function Test-AgySubWatcherIdleDue([datetime]$LastActivityUtc, [datetime]$NowUtc, [int]$IdleStopSeconds, [int]$ClaimCount, [int]$InboxCount, [int]$ActiveAcpTurns, [bool]$Stopping) {
    if ($IdleStopSeconds -le 0 -or $Stopping) { return $false }
    if ($ClaimCount -gt 0 -or $InboxCount -gt 0 -or $ActiveAcpTurns -gt 0) { return $false }
    return ((($NowUtc.ToUniversalTime()) - $LastActivityUtc.ToUniversalTime()).TotalSeconds -ge $IdleStopSeconds)
}

function Set-AgySubSlotWatcherState([string]$BridgeRoot, [string]$SlotId, [string]$WatcherState) {
    $lay = Get-AgySubSlotLayout $BridgeRoot $SlotId
    $state = ConvertTo-BridgeHashtable (Read-BridgeJson $lay.StateFile)
    $state["slot_id"] = $lay.SlotId
    $state["watcher_state"] = $WatcherState
    $state["watcher_state_at"] = ([datetime]::UtcNow.ToString("o"))
    return (Write-BridgeJsonAtomic $lay.StateFile $state)
}

function Test-AgySubSlotSameAsPrimary($SubQuota, $PrimaryQuota, [datetime]$NowUtc = [datetime]::UtcNow) {
    if ($null -eq $SubQuota -or $null -eq $PrimaryQuota) { return $false }
    if ([bool](Get-AgySubObjProp $SubQuota "auth_required" $false)) { return $false }

    $priGroup = ([string](Get-AgySubObjProp $PrimaryQuota "gemini_group_desc" "")).Trim()
    $subGroup = ([string](Get-AgySubObjProp $SubQuota "gemini_group_desc" "")).Trim()
    if ($priGroup -and $subGroup -and (-not [string]::Equals($priGroup, $subGroup, [StringComparison]::OrdinalIgnoreCase))) {
        return $false
    }

    $priWeekObj = Get-AgySubObjProp $PrimaryQuota "gemini_weekly" $null
    $priWeekResetStr = if ($null -ne $priWeekObj) { [string](Get-AgySubObjProp $priWeekObj "reset" "") } else { [string](Get-AgySubObjProp $PrimaryQuota "week_reset" "") }
    $subWeekResetStr = [string](Get-AgySubObjProp $SubQuota "week_reset" "")
    $priWeekUtc = Parse-BridgeUtcTimestamp $priWeekResetStr
    $subWeekUtc = Parse-BridgeUtcTimestamp $subWeekResetStr
    if ($null -eq $priWeekUtc -or $null -eq $subWeekUtc) { return $false }

    $weekDiffSec = [Math]::Abs(($priWeekUtc - $subWeekUtc).TotalSeconds)
    $weekAnchorMatch = ($weekDiffSec -le 2.0) -or ([Math]::Abs($weekDiffSec - 604800.0) -le 2.0)
    if (-not $weekAnchorMatch) { return $false }

    $nowU = $NowUtc.ToUniversalTime()
    $priFiveObj = Get-AgySubObjProp $PrimaryQuota "gemini_5h" $null
    $priFiveResetStr = if ($null -ne $priFiveObj) { [string](Get-AgySubObjProp $priFiveObj "reset" "") } else { [string](Get-AgySubObjProp $PrimaryQuota "five_reset" "") }
    $subFiveResetStr = [string](Get-AgySubObjProp $SubQuota "five_reset" "")
    $priFiveUtc = Parse-BridgeUtcTimestamp $priFiveResetStr
    $subFiveUtc = Parse-BridgeUtcTimestamp $subFiveResetStr

    if ($null -ne $priFiveUtc -and $null -ne $subFiveUtc -and $priFiveUtc -gt $nowU -and $subFiveUtc -gt $nowU) {
        $priFiveUsed = 0.0
        if ($null -ne $priFiveObj) {
            $priPct = 100.0
            if ([double]::TryParse([string](Get-AgySubObjProp $priFiveObj "pct" ""), [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$priPct)) {
                $priFiveUsed = [Math]::Max(0.0, 100.0 - $priPct)
            }
        } else {
            [void][double]::TryParse([string](Get-AgySubObjProp $PrimaryQuota "five_used" ""), [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$priFiveUsed)
        }
        $subFiveUsed = 0.0
        [void][double]::TryParse([string](Get-AgySubObjProp $SubQuota "five_used" ""), [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$subFiveUsed)

        if ($priFiveUsed -gt 0.0 -and $subFiveUsed -gt 0.0) {
            $fiveDiffSec = [Math]::Abs(($priFiveUtc - $subFiveUtc).TotalSeconds)
            if ($fiveDiffSec -gt 5.0) { return $false }
        }
    }

    return $true
}

function Get-AgySubSlotBlockReason([hashtable]$Layout, [datetime]$NowUtc, $PrimaryQuota = $null) {
    $nowU = $NowUtc.ToUniversalTime()
    $state = Read-BridgeJson $Layout.StateFile
    if ($null -ne $state) {
        if ([bool](Get-AgySubObjProp $state "auth_required" $false)) {
            $recoveredAuth = $false
            if (Test-Path -LiteralPath $Layout.RefreshSignal -PathType Leaf) {
                $sigUtc = (Get-Item -LiteralPath $Layout.RefreshSignal).LastWriteTimeUtc
                $updUtc = Parse-BridgeUtcTimestamp ([string](Get-AgySubObjProp $state "updated_at" ""))
                if ($null -eq $updUtc -or $sigUtc -ge $updUtc) { $recoveredAuth = $true }
            }
            if (-not $recoveredAuth) { return "인증 필요 (auth_required=true)" }
        }
        $coolUntil = Parse-BridgeUtcTimestamp ([string](Get-AgySubObjProp $state "cooldown_until" ""))
        if ($null -ne $coolUntil -and $nowU -lt $coolUntil) {
            $recoveredByRefresh = $false
            if (Test-Path -LiteralPath $Layout.RefreshSignal -PathType Leaf) {
                $sigUtc = (Get-Item -LiteralPath $Layout.RefreshSignal).LastWriteTimeUtc
                $recordedUtc = Parse-BridgeUtcTimestamp ([string](Get-AgySubObjProp $state "cooldown_at" ""))
                if ($null -eq $recordedUtc) {
                    $recordedUtc = Parse-BridgeUtcTimestamp ([string](Get-AgySubObjProp $state "updated_at" ""))
                }
                if ($null -eq $recordedUtc -and (Test-Path -LiteralPath $Layout.StateFile -PathType Leaf)) {
                    $recordedUtc = (Get-Item -LiteralPath $Layout.StateFile).LastWriteTimeUtc
                }
                if ($null -eq $recordedUtc -or $sigUtc -ge $recordedUtc) {
                    $recoveredByRefresh = $true
                }
            }
            if (-not $recoveredByRefresh) { return "쿨다운 중이라 건너뜀" }
        }
    }

    $quota = Read-BridgeJson $Layout.QuotaFile
    if ($null -ne $quota) {
        $measuredUtc = Parse-BridgeUtcTimestamp ([string](Get-AgySubObjProp $quota "measured_at" ""))
        $fiveUsedVal = 0.0
        $hasFive = [double]::TryParse([string](Get-AgySubObjProp $quota "five_used" ""), [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$fiveUsedVal)
        $weekUsedVal = 0.0
        $hasWeek = [double]::TryParse([string](Get-AgySubObjProp $quota "week_used" ""), [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$weekUsedVal)

        $fiveResetStr = [string](Get-AgySubObjProp $quota "five_reset" "")
        $fiveResetUtc = Parse-BridgeUtcTimestamp $fiveResetStr
        $fiveExhausted = $false
        if ($hasFive -and $fiveUsedVal -ge 100) {
            if ($null -ne $fiveResetUtc) {
                if ($fiveResetUtc -gt $nowU) { $fiveExhausted = $true }
            } elseif ([string]::IsNullOrWhiteSpace($fiveResetStr) -and $null -ne $measuredUtc) {
                if ([Math]::Abs(($nowU - $measuredUtc).TotalMinutes) -le 30) { $fiveExhausted = $true }
            }
        }

        $weekResetUtc = Parse-BridgeUtcTimestamp ([string](Get-AgySubObjProp $quota "week_reset" ""))
        $weekExhausted = ($hasWeek -and $weekUsedVal -ge 100 -and $null -ne $weekResetUtc -and $weekResetUtc -gt $nowU)

        if ($fiveExhausted -or $weekExhausted) {
            $recoveredByRefresh = $false
            if (Test-Path -LiteralPath $Layout.RefreshSignal -PathType Leaf) {
                $sigUtc = (Get-Item -LiteralPath $Layout.RefreshSignal).LastWriteTimeUtc
                if ($null -eq $measuredUtc -or $sigUtc -ge $measuredUtc) {
                    $recoveredByRefresh = $true
                }
            }
            if (-not $recoveredByRefresh) { return "한도 소진 (sub-quota 100%)" }
        }

        if ($null -ne $PrimaryQuota -and (Test-AgySubSlotSameAsPrimary $quota $PrimaryQuota $nowU)) {
            $recoveredByRefresh = $false
            if (Test-Path -LiteralPath $Layout.RefreshSignal -PathType Leaf) {
                $sigUtc = (Get-Item -LiteralPath $Layout.RefreshSignal).LastWriteTimeUtc
                if ($null -eq $measuredUtc -or $sigUtc -ge $measuredUtc) {
                    $recoveredByRefresh = $true
                }
            }
            if (-not $recoveredByRefresh) { return "주 계정과 동일 계정 (same_as_primary)" }
        }
    }

    return ""
}

function Test-AgySubSlotBlocked([hashtable]$Layout, [datetime]$NowUtc, $PrimaryQuota = $null) {
    return (-not [string]::IsNullOrEmpty((Get-AgySubSlotBlockReason $Layout $NowUtc $PrimaryQuota)))
}

function Get-AgySubSlotsBusyState($SubCfg, [string]$BridgeRoot, [datetime]$NowUtc = [datetime]::UtcNow, [int]$HeartbeatMaxAgeSec = 60, $PrimaryQuota = $null) {
    $res = @{
        HasBusyHealthySlot   = $false
        FailedOrExhaustedIds = [string[]]@()
    }
    if ($null -eq $SubCfg -or -not [bool](Get-AgySubObjProp $SubCfg "Enabled" $false)) { return $res }
    $slots = @(Get-AgySubObjProp $SubCfg "Slots" @())
    if ($slots.Count -eq 0) { return $res }

    $root = if ([string]::IsNullOrWhiteSpace($BridgeRoot)) { Get-AgySubBridgeRoot $SubCfg } else { $BridgeRoot.Trim() }
    $nowU = $NowUtc.ToUniversalTime()
    $failedList = New-Object System.Collections.Generic.List[string]

    foreach ($s in $slots) {
        $sid = ([string](Get-AgySubObjProp $s "Id" "")).Trim()
        if (-not $sid) { continue }
        $maxP = [int](Get-AgySubObjProp $s "MaxParallel" 5)
        if ($maxP -lt 1) { $maxP = 5 }

        $lay = Get-AgySubSlotLayout $root $sid
        if (Test-Path -LiteralPath $lay.PauseFlag) { continue }

        $hbUtc = Get-AgySubSlotHeartbeatUtc $lay
        if (-not (Test-AgySubSlotAlive $lay $nowU $HeartbeatMaxAgeSec)) {
            [void]$failedList.Add($sid)
            continue
        }

        if (Test-AgySubSlotBlocked $lay $nowU $PrimaryQuota) {
            [void]$failedList.Add($sid)
            continue
        }

        $runningCount = @(Get-ChildItem -LiteralPath $lay.RunningDir -Filter "*.json" -File -ErrorAction SilentlyContinue).Count
        $inboxCount   = @(Get-ChildItem -LiteralPath $lay.InboxDir -Filter "*.task.json" -File -ErrorAction SilentlyContinue).Count
        $loadCount    = $runningCount + $inboxCount
        if ($loadCount -ge $maxP) {
            $res.HasBusyHealthySlot = $true
        }
    }

    $res.FailedOrExhaustedIds = [string[]]@($failedList.ToArray())
    return $res
}

function Select-AgySubSlotOrder($SubCfg, [string]$BridgeRoot, [string[]]$Cwds = @(), [string]$TaskId = "", $ExistingSession = $null, [datetime]$NowUtc = [datetime]::UtcNow, [int]$HeartbeatMaxAgeSec = 60, $PrimaryQuota = $null) {
    if ($null -eq $SubCfg -or -not [bool](Get-AgySubObjProp $SubCfg "Enabled" $false)) { return @() }
    $slots = @(Get-AgySubObjProp $SubCfg "Slots" @())
    if ($slots.Count -eq 0) { return @() }

    $root = if ([string]::IsNullOrWhiteSpace($BridgeRoot)) { Get-AgySubBridgeRoot $SubCfg } else { $BridgeRoot.Trim() }
    $nowU = $NowUtc.ToUniversalTime()

    $sessAccount = ""
    if ($null -ne $ExistingSession) {
        $sessAccount = ([string](Get-AgySubObjProp $ExistingSession "account" "")).Trim().ToLowerInvariant()
    }

    $candidates = New-Object System.Collections.ArrayList
    foreach ($s in $slots) {
        $sid = ([string](Get-AgySubObjProp $s "Id" "")).Trim()
        if (-not $sid) { continue }
        $winUser = ([string](Get-AgySubObjProp $s "WindowsUser" "")).Trim()
        $lbl = ([string](Get-AgySubObjProp $s "Label" $sid)).Trim()
        $maxP = [int](Get-AgySubObjProp $s "MaxParallel" 5)
        if ($maxP -lt 1) { $maxP = 5 }

        $lay = Get-AgySubSlotLayout $root $sid
        if (Test-Path -LiteralPath $lay.PauseFlag) { continue }

        $hbUtc = Get-AgySubSlotHeartbeatUtc $lay
        if (-not (Test-AgySubSlotAlive $lay $nowU $HeartbeatMaxAgeSec)) { continue }

        $runningCount = @(Get-ChildItem -LiteralPath $lay.RunningDir -Filter "*.json" -File -ErrorAction SilentlyContinue).Count
        $inboxCount   = @(Get-ChildItem -LiteralPath $lay.InboxDir -Filter "*.task.json" -File -ErrorAction SilentlyContinue).Count
        $loadCount    = $runningCount + $inboxCount
        if ($loadCount -ge $maxP) { continue }

        if (Test-AgySubSlotBlocked $lay $nowU $PrimaryQuota) { continue }

        $usedPct = Get-AgySubSlotBottleneckUsedPct $lay $nowU
        $quotaBucket = [int][Math]::Floor($usedPct / 5.0)
        $lastDispTicks = Get-AgySubSlotLastDispatchedTicks $lay

        [void]$candidates.Add(@{
            Id                  = $sid
            WindowsUser         = $winUser
            Label               = $lbl
            RunningCount        = $loadCount
            MaxParallel         = $maxP
            SessionAffinity     = ($sessAccount -and ($sid.ToLowerInvariant() -eq $sessAccount))
            QuotaUsedPct        = $usedPct
            QuotaBucket         = $quotaBucket
            LastDispatchedTicks = $lastDispTicks
        })
    }

    if ($candidates.Count -eq 0) { return @() }

    # 동일 저장소(@cwd)에서도 한 슬롯으로 쏠리지 않도록 TaskId 우선 해시로 동률 분산
    $seed = ([string]$TaskId).Trim()
    if (-not $seed) {
        foreach ($c in @($Cwds)) {
            $norm = ConvertTo-NormalizedSubPath ([string]$c)
            if ($norm) { $seed = $norm.ToLowerInvariant(); break }
        }
    }

    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($seed))
        $hashNum = [System.BitConverter]::ToUInt32($bytes, 0)
    } finally {
        $sha.Dispose()
    }
    $nCand = $candidates.Count
    $anchor = [int]($hashNum % [uint32]$nCand)

    $scored = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt $nCand; $i++) {
        $c = $candidates[$i]
        $affRank = if ($c.SessionAffinity) { 0 } else { 1 }
        $tieRank = (($i - $anchor + $nCand) % $nCand)
        $c["AffRank"] = $affRank
        $c["TieRank"] = $tieRank
        $c["Score"]   = ($affRank * 1000000) + ($c.RunningCount * 10000) + ($c.QuotaBucket * 100) + $tieRank
        [void]$scored.Add($c)
    }

    $sorted = @($scored | Sort-Object -Property `
        @{ Expression = { $_.AffRank }; Ascending = $true }, `
        @{ Expression = { $_.RunningCount }; Ascending = $true }, `
        @{ Expression = { $_.QuotaBucket }; Ascending = $true }, `
        @{ Expression = { $_.LastDispatchedTicks }; Ascending = $true }, `
        @{ Expression = { $_.TieRank }; Ascending = $true })
    return $sorted
}
