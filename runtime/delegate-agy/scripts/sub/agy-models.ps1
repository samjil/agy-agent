# agy-models.ps1
# TS 이식본: viewer-src/server/src/domain/models.ts — 고치면 parity-models 시험이 같이 확인
# agy 위임 모델 단계(quick · build · build-hard · feature · feature-carbon · think · think-carbon · deep)를 설정 파일에서 읽는 공용 헬퍼입니다.
# dot-source 해서 씁니다: `. (Join-Path $PSScriptRoot "agy-models.ps1")`
#   (watch-agy.ps1 · agy-autotier.ps1 · process-translate.ps1 · submit-task.ps1 · 뷰어가 씁니다)
#
# 설정 파일:
#   <delegate-agy>\config\models.json        기본값. sync-installed.ps1 · install.ps1 이 항상 덮어쓴다.
#   <delegate-agy>\config\models.local.json  사용자 덮어쓰기(선택). 동기화 · 설치가 만들지도 지우지도 않는다.
#     - tiers 는 단계 단위로 합친다: local 에 적은 단계만, 적은 필드만 기본값 위에 덮어쓴다.
#     - 그 밖의 최상위 항목(allowed · aliases · auto · escalate · translate)은 적었으면 통째로 바꾼다.
#   파일이 없으면 아래 내장 기본값, 깨졌으면 내장 기본값 + 경고(Warnings)를 쓴다. 설정 때문에 워처가 멈추지 않게 한다.
#   폴더는 환경변수 AGY_MODELS_CONFIG_DIR 로 바꿀 수 있다(시험용).
#
# 단계 이름 대신 모델 이름(allowed 목록)을 써도 된다. 그때는 그 모델 하나만 쓰고 폴백하지 않는다(원하지 않은 모델의 결과를 조용히 받지 않게).

$script:AgyModelsScriptDir = $PSScriptRoot

# models.json 과 같은 내용. 파일이 없거나 깨졌을 때 쓴다(시험이 둘이 같은지 확인한다).
function Get-AgyModelsBuiltinConfig {
    return @{
        tiers = [ordered]@{
            "quick"          = @{ model = "gemini-helium-low";            fallback = @("gemini-helium-medium", "gemini-4-neon-low");                                 wait_sec = 180 }
            "build"          = @{ model = "gemini-helium-medium";         fallback = @("gemini-helium-high", "gemini-4-neon-low");                                   wait_sec = 480 }
            "build-high"     = @{ model = "gemini-helium-high";           fallback = @("gemini-helium-medium", "gemini-4-neon-medium");                              wait_sec = 600 }
            "build-hard"     = @{ model = "gemini-4-neon-medium";         fallback = @("gemini-4-neon-high", "gemini-helium-xhigh", "gemini-4-carbon-medium");       wait_sec = 720 }
            "feature"        = @{ model = "gemini-pro-orchestrator-neon"; fallback = @("gemini-4-neon-high", "gemini-pro-orchestrator", "gemini-helium-high");       wait_sec = 1200 }
            "feature-carbon" = @{ model = "gemini-pro-orchestrator";      fallback = @("gemini-4-carbon-high", "gemini-pro-orchestrator-neon", "gemini-4-neon-high"); wait_sec = 1200 }
            "think"          = @{ model = "gemini-4-neon-high";           fallback = @("gemini-4-neon-medium", "gemini-4-carbon-high", "gemini-helium-high");        wait_sec = 1200 }
            "think-carbon"   = @{ model = "gemini-4-carbon-high";         fallback = @("gemini-4-carbon-medium", "gemini-4-neon-high", "gemini-4-neon-xhigh");       wait_sec = 1200 }
            "deep"           = @{ model = "gemini-4-neon-xhigh";          fallback = @("gemini-4-neon-high", "gemini-4-carbon-high", "gemini-helium-xhigh");         wait_sec = 1200 }
        }
        escalate        = @{ "build" = "build-hard"; "build-high" = "build-hard"; "build-hard" = "deep" }
        auto            = @{ read = "quick"; write = "build" }
        aliases         = @{ low = "quick"; medium = "build"; high = "build-hard"; "think-argon" = "think-carbon"; "feature-argon" = "feature-carbon" }
        translate       = "quick"
        allowed         = @(
            "gemini-helium-low", "gemini-helium-medium", "gemini-helium-high", "gemini-helium-xhigh",
            "gemini-4-hydrogen-low", "gemini-4-hydrogen-medium", "gemini-4-hydrogen-high", "gemini-4-hydrogen-xhigh",
            "gemini-4-neon-low", "gemini-4-neon-medium", "gemini-4-neon-high", "gemini-4-neon-xhigh",
            "gemini-4-carbon-low", "gemini-4-carbon-medium", "gemini-4-carbon-high",
            "gemini-pro-orchestrator-neon", "gemini-pro-orchestrator",
            "claude-sonnet-5-5-low", "claude-sonnet-5-5-medium", "claude-sonnet-5-5-high",
            "claude-opus-5-5-low", "claude-opus-5-5-medium", "claude-opus-5-5-high"
        )
    }
}

# 설정 폴더: AGY_MODELS_CONFIG_DIR > <이 파일>\..\..\config (scripts\sub 기준) > <이 파일>\..\config (scripts 기준)
function Get-AgyModelsConfigDir {
    if ($env:AGY_MODELS_CONFIG_DIR) { return [string]$env:AGY_MODELS_CONFIG_DIR }
    $base = [string]$script:AgyModelsScriptDir
    if (-not $base) { return "" }
    $c1 = Join-Path (Split-Path (Split-Path $base -Parent) -Parent) "config"
    if (Test-Path -LiteralPath (Join-Path $c1 "models.json")) { return $c1 }
    $c2 = Join-Path (Split-Path $base -Parent) "config"
    if (Test-Path -LiteralPath (Join-Path $c2 "models.json")) { return $c2 }
    return $c1
}

# PSCustomObject(ConvertFrom-Json 결과)를 hashtable · 배열로 바꾼다(PowerShell 5.1 에는 -AsHashtable 이 없다).
function ConvertTo-AgyModelsHashtable($obj) {
    if ($null -eq $obj) { return $null }
    if ($obj -is [System.Management.Automation.PSCustomObject]) {
        $h = [ordered]@{}
        foreach ($p in $obj.PSObject.Properties) { $h[$p.Name] = ConvertTo-AgyModelsHashtable $p.Value }
        return $h
    }
    if ($obj -is [System.Array]) { return , @($obj | ForEach-Object { ConvertTo-AgyModelsHashtable $_ }) }
    return $obj
}

function Read-AgyModelsJson([string]$Path, [System.Collections.ArrayList]$Warnings) {
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try {
        $text = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF)
        $obj = $text | ConvertFrom-Json -ErrorAction Stop
        if ($null -eq $obj -or -not ($obj -is [System.Management.Automation.PSCustomObject])) { throw "JSON 객체가 아닙니다" }
        return (ConvertTo-AgyModelsHashtable $obj)
    } catch {
        [void]$Warnings.Add("모델 설정 파일을 읽지 못해 무시합니다: $Path ($($_.Exception.Message))")
        return $null
    }
}

# 단계 하나를 검사해 정리한다. 모델이 없으면 $null(그 단계는 기본값을 쓴다).
function ConvertTo-AgyTierEntry($raw, $base, [string]$name, [System.Collections.ArrayList]$Warnings) {
    $model = if ($base) { [string]$base.model } else { "" }
    $fallback = if ($base) { @($base.fallback) } else { @() }
    $wait = if ($base) { [int]$base.wait_sec } else { 600 }
    if ($raw -is [System.Collections.IDictionary]) {
        if ($raw.Contains("model") -and ([string]$raw["model"]).Trim()) { $model = ([string]$raw["model"]).Trim() }
        if ($raw.Contains("fallback")) { $fallback = @(@($raw["fallback"]) | Where-Object { $_ -and ([string]$_).Trim() } | ForEach-Object { ([string]$_).Trim() }) }
        if ($raw.Contains("wait_sec")) {
            $w = 0
            if ([int]::TryParse([string]$raw["wait_sec"], [ref]$w) -and $w -gt 0) { $wait = $w }
            else { [void]$Warnings.Add("단계 '$name' 의 wait_sec 값이 올바르지 않아 $wait 초를 씁니다") }
        }
    }
    if (-not $model) { [void]$Warnings.Add("단계 '$name' 에 model 이 없어 무시합니다"); return $null }
    return @{ Model = $model; Fallback = @($fallback | Where-Object { $_ -ne $model } | Select-Object -Unique); WaitSec = $wait }
}

# 설정을 읽어 정리한 결과를 돌려준다.
# 반환: @{ Tiers = @{ <단계> = @{ Model; Fallback; WaitSec } }; TierNames; Escalate; Auto; Aliases; Translate; Allowed; Warnings; Sources }
function Get-AgyModelConfig([string]$ConfigDir = "") {
    if (-not $ConfigDir) { $ConfigDir = Get-AgyModelsConfigDir }
    $warnings = New-Object System.Collections.ArrayList
    $builtin = Get-AgyModelsBuiltinConfig
    $sources = @()
    $main = $null
    $local = $null
    if ($ConfigDir) {
        $mainPath = Join-Path $ConfigDir "models.json"
        $main = Read-AgyModelsJson $mainPath $warnings
        if ($main) { $sources += $mainPath }
        $localPath = Join-Path $ConfigDir "models.local.json"
        $local = Read-AgyModelsJson $localPath $warnings
        if ($local) { $sources += $localPath }
    }

    $tiers = [ordered]@{}
    foreach ($k in $builtin.tiers.Keys) {
        $tiers[$k] = @{ Model = $builtin.tiers[$k].model; Fallback = @($builtin.tiers[$k].fallback); WaitSec = [int]$builtin.tiers[$k].wait_sec }
    }
    $top = @{}
    foreach ($key in @("escalate", "auto", "aliases", "translate", "allowed")) { $top[$key] = $builtin[$key] }

    foreach ($layer in @($main, $local)) {
        if (-not ($layer -is [System.Collections.IDictionary])) { continue }
        if ($layer.Contains("tiers") -and ($layer["tiers"] -is [System.Collections.IDictionary])) {
            foreach ($tn in @($layer["tiers"].Keys)) {
                $name = ([string]$tn).Trim().ToLowerInvariant()
                if (-not $name) { continue }
                $baseT = if ($tiers.Contains($name)) { @{ model = $tiers[$name].Model; fallback = $tiers[$name].Fallback; wait_sec = $tiers[$name].WaitSec } } else { $null }
                $entry = ConvertTo-AgyTierEntry $layer["tiers"][$tn] $baseT $name $warnings
                if ($entry) { $tiers[$name] = $entry }
            }
        }
        foreach ($key in @("escalate", "auto", "aliases")) {
            if ($layer.Contains($key) -and ($layer[$key] -is [System.Collections.IDictionary])) {
                $h = @{}
                foreach ($kk in $layer[$key].Keys) { $h[([string]$kk).ToLowerInvariant()] = ([string]$layer[$key][$kk]).Trim().ToLowerInvariant() }
                $top[$key] = $h
            }
        }
        foreach ($key in @("translate")) {
            if ($layer.Contains($key) -and ([string]$layer[$key]).Trim()) { $top[$key] = ([string]$layer[$key]).Trim().ToLowerInvariant() }
        }
        if ($layer.Contains("allowed")) {
            $al = @(@($layer["allowed"]) | Where-Object { $_ -and ([string]$_).Trim() } | ForEach-Object { ([string]$_).Trim() })
            if ($al.Count -gt 0) { $top["allowed"] = $al }
        }
    }

    # 단계에 쓰인 모델은 허용 목록에 없어도 쓸 수 있게 넣는다(설정끼리 어긋나도 단계는 돌아가게).
    $allowed = New-Object System.Collections.ArrayList
    foreach ($m in @($top["allowed"])) { if (-not ($allowed -icontains $m)) { [void]$allowed.Add([string]$m) } }
    foreach ($t in $tiers.Values) { foreach ($m in @(@($t.Model) + @($t.Fallback))) { if ($m -and -not ($allowed -icontains $m)) { [void]$allowed.Add([string]$m) } } }

    $subAccounts = Resolve-AgySubAccountsConfig $main $local $warnings

    return @{
        Tiers          = $tiers
        TierNames      = @($tiers.Keys)
        Escalate       = $top["escalate"]
        Auto           = $top["auto"]
        Aliases        = $top["aliases"]
        Translate      = [string]$top["translate"]
        Allowed        = @($allowed)
        SubAccounts    = $subAccounts
        Warnings       = @($warnings)
        Sources        = @($sources)
    }
}

# sub_accounts / 구 sub_account 설정을 읽어 정규화된 해시테이블을 돌려준다. 미설정이면 $null.
function Resolve-AgySubAccountsConfig($Main, $Local, [System.Collections.ArrayList]$Warnings) {
    $cfg = @{
        Enabled           = $false
        BridgeDir         = "C:\ProgramData\samjil\sub-bridge"
        SharedDelegateDir = "C:\ProgramData\samjil\delegate-agy"
        AgyBinDir         = ""
        AckTimeoutSec     = 12
        CooldownSec       = 60
        IdleStopMinutes   = 10
        FallbackToPrimary = $true
        AsyncUsageCheck   = $true
        PrimaryOnlyCmds   = @("browser")
        AllowedSubtrees   = @()
        Slots             = @()
    }
    $slotsMap = [ordered]@{}
    $sawSub = $false

    foreach ($layerInfo in @(@{ Label = "models.json"; Data = $Main }, @{ Label = "models.local.json"; Data = $Local })) {
        $layer = $layerInfo.Data
        if (-not ($layer -is [System.Collections.IDictionary])) { continue }
        $isPlural = $layer.Contains("sub_accounts")
        $isSingle = (-not $isPlural) -and $layer.Contains("sub_account")
        if (-not $isPlural -and -not $isSingle) { continue }
        $raw = if ($isPlural) { $layer["sub_accounts"] } else { $layer["sub_account"] }
        if ($null -eq $raw) { continue }
        if (-not ($raw -is [System.Collections.IDictionary])) {
            if ($null -ne $Warnings) { [void]$Warnings.Add("$($layerInfo.Label) 의 sub_accounts 형식이 올바르지 않아 무시합니다") }
            continue
        }
        $sawSub = $true

        if ($raw.Contains("enabled") -and $null -ne $raw["enabled"]) { $cfg.Enabled = [bool]$raw["enabled"] }
        if ($raw.Contains("bridge_dir") -and -not [string]::IsNullOrWhiteSpace([string]$raw["bridge_dir"])) {
            $cfg.BridgeDir = ([string]$raw["bridge_dir"]).Trim()
        }
        if ($raw.Contains("shared_delegate_dir") -and -not [string]::IsNullOrWhiteSpace([string]$raw["shared_delegate_dir"])) {
            $cfg.SharedDelegateDir = ([string]$raw["shared_delegate_dir"]).Trim()
        }
        if ($raw.Contains("agy_bin_dir") -and -not [string]::IsNullOrWhiteSpace([string]$raw["agy_bin_dir"])) {
            $cfg.AgyBinDir = ([string]$raw["agy_bin_dir"]).Trim()
        }
        if ($raw.Contains("ack_timeout_sec") -and $null -ne $raw["ack_timeout_sec"]) {
            $n = 0
            if ([int]::TryParse([string]$raw["ack_timeout_sec"], [ref]$n) -and $n -gt 0) { $cfg.AckTimeoutSec = $n }
            elseif ($null -ne $Warnings) { [void]$Warnings.Add("$($layerInfo.Label) 의 ack_timeout_sec 값이 올바르지 않아 $($cfg.AckTimeoutSec)초를 씁니다") }
        }
        if ($raw.Contains("cooldown_sec") -and $null -ne $raw["cooldown_sec"]) {
            $n = 0
            if ([int]::TryParse([string]$raw["cooldown_sec"], [ref]$n) -and $n -ge 0) { $cfg.CooldownSec = $n }
            elseif ($null -ne $Warnings) { [void]$Warnings.Add("$($layerInfo.Label) 의 cooldown_sec 값이 올바르지 않아 $($cfg.CooldownSec)초를 씁니다") }
        }
        if ($raw.Contains("idle_stop_minutes") -and $null -ne $raw["idle_stop_minutes"]) {
            $n = 0
            if ([int]::TryParse([string]$raw["idle_stop_minutes"], [ref]$n) -and $n -ge 0) { $cfg.IdleStopMinutes = $n }
            elseif ($null -ne $Warnings) { [void]$Warnings.Add("$($layerInfo.Label) 의 idle_stop_minutes 값이 올바르지 않아 $($cfg.IdleStopMinutes)분을 씁니다") }
        }
        if ($raw.Contains("fallback_to_primary") -and $null -ne $raw["fallback_to_primary"]) {
            $cfg.FallbackToPrimary = [bool]$raw["fallback_to_primary"]
        }
        if ($raw.Contains("async_usage_check") -and $null -ne $raw["async_usage_check"]) {
            $cfg.AsyncUsageCheck = [bool]$raw["async_usage_check"]
        }
        if ($raw.Contains("primary_only_cmds")) {
            $cmds = New-Object System.Collections.ArrayList
            foreach ($c in @($raw["primary_only_cmds"])) {
                $cs = ([string]$c).Trim().TrimStart('/')
                if ($cs -and ($cmds -notcontains $cs)) { [void]$cmds.Add($cs) }
            }
            $cfg.PrimaryOnlyCmds = @($cmds)
        }
        if ($raw.Contains("allowed_subtrees")) {
            $subtrees = New-Object System.Collections.ArrayList
            foreach ($st in @($raw["allowed_subtrees"])) {
                if ($null -eq $st) { continue }
                $sts = ([string]$st).Trim()
                if ($sts -and ($subtrees -notcontains $sts)) { [void]$subtrees.Add($sts) }
            }
            $cfg.AllowedSubtrees = @($subtrees)
        }

        if ($isPlural) {
            if ($raw.Contains("slots")) {
                $slotsMap.Clear()
                foreach ($s in @($raw["slots"])) {
                    if ($null -eq $s) { continue }
                    if (-not ($s -is [System.Collections.IDictionary])) {
                        if ($null -ne $Warnings) { [void]$Warnings.Add("$($layerInfo.Label) 의 sub_accounts.slots 항목이 객체가 아니어서 건너뜁니다") }
                        continue
                    }
                    $sid = if ($s.Contains("id")) { ([string]$s["id"]).Trim() } else { "" }
                    if (-not $sid) { $sid = "sub$($slotsMap.Count + 1)" }
                    if ($sid -notmatch '^[A-Za-z0-9_-]{1,32}$') {
                        if ($null -ne $Warnings) { [void]$Warnings.Add("$($layerInfo.Label) 의 sub_accounts 슬롯 ID '$sid' 형식이 올바르지 않아 건너뜁니다") }
                        continue
                    }
                    $winUser = if ($s.Contains("windows_user")) { ([string]$s["windows_user"]).Trim() } else { "" }
                    if (-not $winUser) {
                        if ($null -ne $Warnings) { [void]$Warnings.Add("$($layerInfo.Label) 의 sub_accounts 슬롯 '$sid' 에 windows_user 가 없어 건너뜁니다") }
                        continue
                    }
                    $lbl = if ($s.Contains("label") -and -not [string]::IsNullOrWhiteSpace([string]$s["label"])) {
                        ([string]$s["label"]).Trim()
                    } elseif ($sid -match '^sub(\d+)$') {
                        "부계정 $($Matches[1])"
                    } else {
                        $sid
                    }
                    $mp = 5
                    if ($s.Contains("max_parallel") -and $null -ne $s["max_parallel"]) {
                        $mpParsed = 0
                        if ([int]::TryParse([string]$s["max_parallel"], [ref]$mpParsed) -and $mpParsed -gt 0) { $mp = $mpParsed }
                        elseif ($null -ne $Warnings) { [void]$Warnings.Add("$($layerInfo.Label) 의 슬롯 '$sid' max_parallel 값이 잘못되어 5를 씁니다") }
                    }
                    $slotsMap[$sid] = @{
                        Id          = $sid
                        WindowsUser = $winUser
                        Label       = $lbl
                        MaxParallel = $mp
                    }
                }
            }
        } else {
            # 구 단일 sub_account 키를 slots 1개 배열로 변환
            $slotsMap.Clear()
            $sid = if ($raw.Contains("id") -and -not [string]::IsNullOrWhiteSpace([string]$raw["id"])) { ([string]$raw["id"]).Trim() } else { "sub1" }
            $winUser = if ($raw.Contains("windows_user")) { ([string]$raw["windows_user"]).Trim() } else { "" }
            if ($winUser) {
                $lbl = if ($raw.Contains("label") -and -not [string]::IsNullOrWhiteSpace([string]$raw["label"])) {
                    ([string]$raw["label"]).Trim()
                } elseif ($sid -match '^sub(\d+)$') {
                    "부계정 $($Matches[1])"
                } else {
                    $sid
                }
                $mp = 5
                if ($raw.Contains("max_parallel") -and $null -ne $raw["max_parallel"]) {
                    $mpParsed = 0
                    if ([int]::TryParse([string]$raw["max_parallel"], [ref]$mpParsed) -and $mpParsed -gt 0) { $mp = $mpParsed }
                }
                $slotsMap[$sid] = @{
                    Id          = $sid
                    WindowsUser = $winUser
                    Label       = $lbl
                    MaxParallel = $mp
                }
            } elseif ($null -ne $Warnings) {
                [void]$Warnings.Add("$($layerInfo.Label) 의 sub_account 에 windows_user 가 없어 무시합니다")
            }
        }
    }

    if (-not $sawSub) { return $null }
    $cfg.Slots = @($slotsMap.Values)
    if ($cfg.Enabled -and @($cfg.Slots).Count -eq 0) {
        $cfg.Enabled = $false
        if ($null -ne $Warnings) { [void]$Warnings.Add("sub_accounts.enabled=true 이지만 유효한 slots 가 없어 비활성화합니다") }
    }
    return $cfg
}

# 단계의 모델 순서(주 모델 + 폴백). $Available(agy models 결과)이 있으면 없는 모델을 뺀다.
# 다 빠지면 원래 순서를 그대로 돌려준다(목록이 틀렸을 수도 있으니 막지 않는다).
function Get-AgyTierChain($Config, [string]$Tier, [string[]]$Available = @()) {
    if (-not $Config -or -not $Config.Tiers.Contains($Tier)) { return @() }
    $t = $Config.Tiers[$Tier]
    $chain = @(@($t.Model) + @($t.Fallback) | Where-Object { $_ } | Select-Object -Unique)
    if (@($Available).Count -gt 0) {
        $kept = @($chain | Where-Object { $Available -icontains $_ })
        if ($kept.Count -gt 0) { return $kept }
    }
    return $chain
}

# @model 값(단계 이름 · 별칭 · 모델 이름)을 해석한다.
# 반환: $null(빈 값) 또는 @{ Kind = 'tier'|'model'|'unknown'; Tier; Model; Chain; WaitSec; Error }
#   tier  : 단계 이름이나 별칭(low · medium · high). Chain 은 폴백을 포함한 순서, Model 은 첫 모델.
#   model : 허용 목록의 모델 이름. Chain 은 그 모델 하나(폴백 없음). Tier 는 그 모델을 주 모델로 쓰는 단계(없으면 "").
function Resolve-AgyModelSpec([string]$Value, $Config, [string[]]$Available = @()) {
    $v = ([string]$Value).Trim()
    if (-not $v) { return $null }
    if (-not $Config) { $Config = Get-AgyModelConfig }
    $lower = $v.ToLowerInvariant()
    $tier = ""
    if ($Config.Tiers.Contains($lower)) { $tier = $lower }
    elseif ($Config.Aliases -and $Config.Aliases.Contains($lower) -and $Config.Tiers.Contains([string]$Config.Aliases[$lower])) { $tier = [string]$Config.Aliases[$lower] }
    if ($tier) {
        $chain = @(Get-AgyTierChain $Config $tier $Available)
        return @{ Kind = "tier"; Tier = $tier; Model = $chain[0]; Chain = $chain; WaitSec = [int]$Config.Tiers[$tier].WaitSec; Error = $null }
    }
    $canonical = @($Config.Allowed | Where-Object { $_ -ieq $v }) | Select-Object -First 1
    if ($canonical) {
        $ownTier = ""
        foreach ($tn in $Config.TierNames) { if ($Config.Tiers[$tn].Model -ieq $canonical) { $ownTier = $tn; break } }
        $wait = if ($ownTier) { [int]$Config.Tiers[$ownTier].WaitSec } else { 0 }
        return @{ Kind = "model"; Tier = $ownTier; Model = [string]$canonical; Chain = @([string]$canonical); WaitSec = $wait; Error = $null }
    }
    return @{ Kind = "unknown"; Tier = ""; Model = $null; Chain = @(); WaitSec = 0; Error = "지정한 @model 을 쓸 수 없습니다: $v (단계: $($Config.TierNames -join ', ') / 모델: $($Config.Allowed -join ', '))" }
}

# 실패한 단계를 한 단계 올려 다시 보낼 곳(build -> build-hard -> deep). 없으면 "".
function Get-AgyEscalationTier($Config, [string]$Tier) {
    if (-not $Config -or -not $Tier) { return "" }
    $t = $Tier.ToLowerInvariant()
    if ($Config.Escalate -and $Config.Escalate.Contains($t)) {
        $next = [string]$Config.Escalate[$t]
        if ($Config.Tiers.Contains($next)) { return $next }
    }
    return ""
}

# `agy models` 출력에서 모델 ID 를 뽑는다(줄 첫 낱말이 소문자 · 숫자 · 점 · 하이픈으로 된 것).
function ConvertFrom-AgyModelsList([string]$Text) {
    $ids = @()
    foreach ($line in ([string]$Text -split "`r?`n")) {
        # -cmatch: 대소문자를 가린다("Fetching available models..." 같은 머리 줄을 모델로 읽지 않게). ID 에는 하이픈이 하나 이상 있다.
        if ($line -cmatch '^\s*([a-z0-9][a-z0-9.]*(?:-[a-z0-9.]+)+)(\s|$)') { $ids += $Matches[1] }
    }
    return @($ids | Select-Object -Unique)
}

# `agy models` 를 불러 쓸 수 있는 모델 ID 목록을 돌려준다. 실패하거나 시간 안에 끝나지 않으면 $null.
# 창이 없는 백그라운드 워처에서도 콘솔 창이 깜빡이지 않도록 Win32 무창 분리 실행(agy-spawn.ps1)으로 실행한다.
function Get-AgyAvailableModels([string]$AgyExe = "agy", [int]$TimeoutSec = 20) {
    if (-not (Get-Command Invoke-AgyHiddenWithOutput -ErrorAction SilentlyContinue)) {
        $spawnLib = Join-Path $PSScriptRoot "agy-spawn.ps1"
        if (-not (Test-Path $spawnLib)) { $spawnLib = Join-Path (Split-Path $PSScriptRoot -Parent) "agy-spawn.ps1" }
        if (Test-Path $spawnLib) { . $spawnLib }
    }
    if (Get-Command Invoke-AgyHiddenWithOutput -ErrorAction SilentlyContinue) {
        $res = Invoke-AgyHiddenWithOutput -FilePath $AgyExe -ArgumentList @("models") -TimeoutSeconds $TimeoutSec
        # Pid -1 = 헬퍼 자체가 실패(실행 파일 없음 · Add-Type 실패 등): 아래 기본 방식으로 한 번 더 해 본다
        if ($res -and $res.Pid -ge 0) {
            # 시간 초과면 트리째 끝낸 뒤 바로 돌아온다. 그때 받은 일부 출력은 믿지 않는다(예전과 같이 $null).
            if ($res.TimedOut) { return $null }
            if ($res.ExitCode -eq 0 -and $res.StdOut) {
                $ids = @(ConvertFrom-AgyModelsList $res.StdOut)
                if ($ids.Count -gt 0) { return $ids }
            }
            return $null
        }
    }
    $p = $null
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName               = $AgyExe
        $psi.Arguments              = "models"
        $psi.UseShellExecute        = $false
        $psi.CreateNoWindow         = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError  = $true
        $psi.RedirectStandardInput  = $true
        $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
        $psi.StandardErrorEncoding  = [System.Text.Encoding]::UTF8
        $p = New-Object System.Diagnostics.Process
        $p.StartInfo = $psi
        [void]$p.Start()
        $outTask = $p.StandardOutput.ReadToEndAsync()
        $errTask = $p.StandardError.ReadToEndAsync()
        try { $p.StandardInput.Close() } catch {}
        if (-not $p.WaitForExit($TimeoutSec * 1000)) {
            try { $p.Kill() } catch {}
            return $null
        }
        $p.WaitForExit()
        $ids = @(ConvertFrom-AgyModelsList ([string]$outTask.Result))
        if ($ids.Count -eq 0) { return $null }
        return $ids
    } catch {
        return $null
    } finally {
        if ($p) { try { $p.Dispose() } catch {} }
    }
}

# FileSystemProvider(Remove-Item) 이 부모 (NP)(X) 폴더에서 Access is denied 로 중단되는 경우를 피해
# .NET File.Delete 로 단일 파일을 안전하게 지운다 (읽기 전용 해제 · 예외 비전파).
function Remove-AgyFileSafe([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    try {
        if ([System.IO.File]::Exists($Path)) {
            try {
                $attrs = [System.IO.File]::GetAttributes($Path)
                if ($attrs -band [System.IO.FileAttributes]::ReadOnly) {
                    [System.IO.File]::SetAttributes($Path, ($attrs -band (-bnot [System.IO.FileAttributes]::ReadOnly)))
                }
            } catch {}
            [System.IO.File]::Delete($Path)
        }
        return (-not [System.IO.File]::Exists($Path))
    } catch {
        return $false
    }
}

# 워처가 켜질 때 쓸 수 있는 모델 목록을 확인해 $File 에 적는다. 목록(배열)을 돌려주고, 확인하지 못하면 $null.
# - 늘 `agy models` 를 새로 부른다. agy 계정을 바꾸면 쓸 수 있는 모델이 달라지므로 예전 결과(다른 계정 · 지난 실행)를 다시 쓰지 않는다.
# - 기본(-KeepOnFailure 꺼짐)은 먼저 예전 파일을 지운다. 확인에 실패하거나 시간 안에 끝나지 않으면 파일이 없는 채로 남아 작업자는 모델을 거르지 않는다.
# - -KeepOnFailure 를 켜면 시작할 때 예전 파일을 지우지 않고, 목록 조회나 파일 쓰기에 실패해도 예전 파일을 그대로 둔 채 $null 을 돌려준다.
# - 파일에는 확인 시각과 모델 ID 만 적는다(계정 · 이메일은 적지 않는다).
# - 임시 파일에 다 쓴 뒤 이름을 바꿔, 작업자가 쓰다 만 파일을 읽지 않게 한다.
# $Lister: 시험용. 지정하면 `agy models` 대신 이 스크립트 블록의 결과를 목록으로 쓴다.
function Update-AgyAvailableModelsFile([string]$File, [string]$AgyExe = "agy", [int]$TimeoutSec = 20, [scriptblock]$Lister = $null, [switch]$KeepOnFailure) {
    if (-not $KeepOnFailure) {
        [void](Remove-AgyFileSafe $File)
    }
    $avail = $null
    try {
        if ($Lister) { $avail = & $Lister } else { $avail = Get-AgyAvailableModels $AgyExe $TimeoutSec }
    } catch { $avail = $null }
    $ids = @(@($avail) | Where-Object { $_ } | ForEach-Object { [string]$_ })
    if ($ids.Count -eq 0) { return $null }
    $tmp = "$File.$PID.tmp"
    try {
        $json = [ordered]@{ checked_at = (Get-Date -Format "yyyy-MM-dd HH:mm:ss"); models = $ids } | ConvertTo-Json -Compress
        [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
        if ([System.IO.File]::Exists($File)) {
            [System.IO.File]::Replace($tmp, $File, [NullString]::Value, $true)
        } else {
            [System.IO.File]::Move($tmp, $File)
        }
    } catch {
        [void](Remove-AgyFileSafe $tmp)
        if (-not $KeepOnFailure) {
            [void](Remove-AgyFileSafe $File)
        }
        return $null
    }
    return $ids
}

# 주계정 워처가 유휴 상태에서 모델 목록을 주기 갱신할 시점인지 판단한다(순수 함수).
function Test-AgyModelsRefreshDue([datetime]$NowUtc, $LastOkUtc, $LastTryUtc, [int]$RunningCount, [int]$InboxCount, [double]$IntervalHours = 6, [double]$RetryMinutes = 30) {
    if ($RunningCount -gt 0 -or $InboxCount -gt 0) { return $false }
    if ($null -ne $LastTryUtc) {
        if (($NowUtc - [datetime]$LastTryUtc).TotalMinutes -lt $RetryMinutes) { return $false }
    }
    if ($null -eq $LastOkUtc) { return $true }
    return (($NowUtc - [datetime]$LastOkUtc).TotalHours -ge $IntervalHours)
}

# 이번 워처 기동 때 확인한 모델 목록을 읽는다. 파일이 없거나 못 읽으면 빈 배열(= 확인하지 않은 것으로 보고 거르지 않는다).
function Read-AgyAvailableModelsFile([string]$File) {
    try {
        if (-not (Test-Path -LiteralPath $File)) { return @() }
        $j = [System.IO.File]::ReadAllText($File, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF) | ConvertFrom-Json
        return @(@($j.models) | Where-Object { $_ } | ForEach-Object { [string]$_ })
    } catch { return @() }
}

# 설정의 모델 중 $Available 에 없는 것들. 반환: @{ <단계> = @(<없는 모델>...) } (없으면 빈 표)
function Get-AgyMissingTierModels($Config, [string[]]$Available) {
    $missing = [ordered]@{}
    if (@($Available).Count -eq 0) { return $missing }
    foreach ($tn in $Config.TierNames) {
        $t = $Config.Tiers[$tn]
        $gone = @(@(@($t.Model) + @($t.Fallback)) | Where-Object { $_ -and -not ($Available -icontains $_) })
        if ($gone.Count -gt 0) { $missing[$tn] = $gone }
    }
    return $missing
}

# 화면 · 로그용 짧은 이름(gemini- 접두사만 뺀다): gemini-4-hydrogen-xhigh -> 4-hydrogen-extra, gemini-4-neon-xhigh -> 4-neon-extra,
# gemini-4-carbon-high -> 4-carbon-high, gemini-4-neon-medium -> 4-neon-medium,
# gemini-4-hydrogen (Text) · gemini-4-hydrogen (Text) (API) -> 4-hydrogen (Text) (API),
# gemini-4-hydrogen (API) · antigravity-preview-latest · antigravity-preview-09-2026 -> 4-hydrogen (API),
# gemini-decision-1 -> decision-1 (API), gemini-3.5-flash-lite -> 3.5-flash-lite (API),
# gemini-pro-orchestrator-neon -> orchestrator-neon, gemini-pro-orchestrator -> orchestrator-carbon,
# gemini-pro-orchestrator-argon -> orchestrator-argon (예전 g1-pro -> orchestrator, gemini-3.8-flash-medium -> 3.8-flash-medium). 모르는 이름은 그대로.
function Get-AgyModelShortName([string]$Model) {
    $m = ([string]$Model).Trim()
    # Google AI Studio 한도 표의 이름. 기록에는 예전 문자열(gemini-4-hydrogen (API), antigravity-preview-09-2026)이 그대로 남으므로 표시에서만 바꾼다.
    if ($m -match '^(?i)gemini-helium\s*\(Text\)(?:\s*\(API\))?$') { return "helium (Text) (API)" }
    if ($m -match '^(?i)gemini-helium\s*\(API\)$') { return "helium (API)" }
    if ($m -match '^(?i)gemini-4-hydrogen\s*\(Text\)(?:\s*\(API\))?$') { return "4-hydrogen (Text) (API)" }
    if ($m -match '^(?i)(?:gemini-4-hydrogen\s*\(API\)|(?:antigravity-preview-09-2026|antigravity-agent|antigravity-preview-latest)(?:\s*\(API\))?)$') { return "4-hydrogen (API)" }
    if ($m -match '^(?i)gemini-(decision-[12]|3\.5-flash-lite)$') { return ("{0} (API)" -f $Matches[1].ToLowerInvariant()) }
    if ($m -match '^(?i)gemini-helium(?:-tiered)?-xhigh$') { return "helium-extra" }
    if ($m -match '^(?i)gemini-helium(?:-tiered)?-(\w+)$') { return ("helium-{0}" -f $Matches[1].ToLowerInvariant()) }
    if ($m -match '^(?i)gemini-helium(\s*\(API\))?$') { return ("helium{0}" -f $(if ($Matches[1]) { " (API)" } else { "" })) }
    if ($m -match '^(?i)gemini-4-(hydrogen|neon|carbon|argon)(?:-tiered)?-xhigh$') { return ("4-{0}-extra" -f $Matches[1].ToLowerInvariant()) }
    if ($m -match '^(?i)gemini-4-(hydrogen|neon|carbon|argon)(?:-tiered)?-(\w+)$') { return ("4-{0}-{1}" -f $Matches[1].ToLowerInvariant(), $Matches[2].ToLowerInvariant()) }
    if ($m -match '^(?i)gemini-4-(hydrogen|neon|carbon|argon)(\s*\(API\))?$') { return ("4-{0}{1}" -f $Matches[1].ToLowerInvariant(), $(if ($Matches[2]) { " (API)" } else { "" })) }
    if ($m -match '^(?i)orchestrator:(.+)$') {
        $inner = $Matches[1].Trim()
        $innerShort = if ($inner -match '^(?i)claude-') {
            ($inner -replace '^(?i)claude-', '') -replace '-\d{8}$', ''
        } else {
            Get-AgyModelShortName $inner
        }
        if ($innerShort) { return ("orchestrator ({0})" -f $innerShort) }
        return "orchestrator"
    }
    if ($m -match '^(?i)gemini-pro-orchestrator-neon$') { return "orchestrator-neon" }
    if ($m -match '^(?i)gemini-pro-orchestrator$') { return "orchestrator-carbon" }
    if ($m -match '^(?i)gemini-pro-orchestrator-argon$') { return "orchestrator-argon" }
    if ($m -match '^(?i)gemini-pro-orchestrator') { return "orchestrator" }
    if ($m -match '^(?i)gemini-(\d+(?:\.\d+)?)-(flash|pro|lite)-(\w+)$') { return ("{0}-{1}-{2}" -f $Matches[1], $Matches[2].ToLowerInvariant(), $Matches[3].ToLowerInvariant()) }
    return $m
}

function Test-AgyCallerLevelMatchEnabled {
    $v = ([string]$env:AGY_MATCH_CALLER_LEVEL).Trim()
    return -not ($v -match '^(?i:off|0|false|no)$')
}

function Get-AgyMetaFieldValue($Obj, [string]$Name) {
    if ($null -eq $Obj) { return "" }
    if ($Obj -is [System.Collections.IDictionary]) {
        if ($Obj.Contains($Name) -and $null -ne $Obj[$Name]) { return [string]$Obj[$Name] }
        return ""
    }
    $prop = $Obj.PSObject.Properties[$Name]
    if ($null -ne $prop -and $null -ne $prop.Value) { return [string]$prop.Value }
    return ""
}

# 호출 세션(Antigravity/Claude)의 추론 수준(high/xhigh 등)에 맞춰 위임 단계/체인을 동급 이상으로 맞춘다.
# 반환: $null(변경 없음) 또는 @{ Kind = 'tier'; Tier; Model; Chain; WaitSec; CallerDesc }
function Resolve-AgyCallerSameLevelSpec($Config, [string[]]$Available = @(), $CallerMeta = $null, [string]$RequestedValue = "", [string]$CurrentTier = "", [string]$CurrentKind = "") {
    if (-not (Test-AgyCallerLevelMatchEnabled)) { return $null }
    if ($null -eq $CallerMeta -or -not $Config) { return $null }
    if ($CurrentKind -eq "model") { return $null }

    $srcClient  = (Get-AgyMetaFieldValue $CallerMeta 'src_client').Trim()
    $agentModel = (Get-AgyMetaFieldValue $CallerMeta 'agent_model').Trim()
    $srcModel   = (Get-AgyMetaFieldValue $CallerMeta 'src_model').Trim()
    $claudeMod  = (Get-AgyMetaFieldValue $CallerMeta 'model').Trim()
    $callerModel  = if ($agentModel) { $agentModel } elseif ($srcModel) { $srcModel } else { $claudeMod }
    $callerEffort = if ($agentModel) { (Get-AgyMetaFieldValue $CallerMeta 'agent_effort').Trim() } elseif ($srcModel) { (Get-AgyMetaFieldValue $CallerMeta 'src_effort').Trim() } else { (Get-AgyMetaFieldValue $CallerMeta 'effort').Trim() }

    $normModel  = ($callerModel.ToLowerInvariant() -replace '-tiered-', '-')
    $normEffort = $callerEffort.ToLowerInvariant()
    if (-not $normModel -and -not $normEffort) { return $null }

    $reqTrim = ([string]$RequestedValue).Trim()
    $targetTier = ""
    $customChain = @()

    if ($srcClient -ieq "antigravity" -and $normModel) {
        $innerOrch = if ($normModel -match '^orchestrator:(.+)$') { $Matches[1].Trim() } else { "" }
        if (-not $reqTrim) {
            if ($CurrentTier -eq "quick") { return $null }
            if ($innerOrch) {
                if ($innerOrch -like 'gemini-4-carbon*') { $targetTier = "feature-carbon" }
                elseif ($innerOrch -like 'gemini-4-neon*') { $targetTier = "feature" }
                else { $normModel = $innerOrch }
            }
            if (-not $targetTier) {
            switch ($normModel) {
                "gemini-helium-low"            { $targetTier = "quick" }
                "gemini-helium-medium"         { $targetTier = "build" }
                "gemini-helium-high"           { $targetTier = "build-high" }
                "gemini-helium-xhigh"          { $targetTier = "build-high"; $customChain = @("gemini-helium-xhigh", "gemini-helium-high", "gemini-helium-medium") }
                "gemini-4-hydrogen-low"        { $targetTier = "quick" }
                "gemini-4-hydrogen-medium"     { $targetTier = "build" }
                "gemini-4-hydrogen-high"       { $targetTier = "build-high" }
                "gemini-4-hydrogen-xhigh"      { $targetTier = "build-high"; $customChain = @("gemini-helium-xhigh", "gemini-helium-high", "gemini-helium-medium") }
                "gemini-4-neon-low"            { $targetTier = "build-hard"; $customChain = @("gemini-4-neon-low", "gemini-4-neon-medium", "gemini-helium-high") }
                "gemini-4-neon-medium"         { $targetTier = "build-hard" }
                "gemini-4-neon-high"           { $targetTier = "think" }
                "gemini-4-neon-xhigh"          { $targetTier = "deep" }
                "gemini-pro-orchestrator-neon" { $targetTier = "feature" }
                "gemini-pro-orchestrator"      { $targetTier = "feature-carbon" }
                "orchestrator"                 { $targetTier = "feature" }
                "gemini-4-carbon-low"          { $targetTier = "think-carbon"; $customChain = @($normModel, "gemini-4-carbon-high", "gemini-4-neon-high") }
                "gemini-4-carbon-medium"       { $targetTier = "think-carbon"; $customChain = @($normModel, "gemini-4-carbon-high", "gemini-4-neon-high") }
                "gemini-4-carbon-high"         { $targetTier = "think-carbon" }
            }
            }
        } elseif ($CurrentTier -eq "build") {
            if ($normModel -in @("gemini-helium-xhigh", "gemini-4-hydrogen-xhigh", "gemini-4-neon-xhigh") -or $innerOrch -eq "gemini-4-neon-xhigh") {
                $targetTier = "build-high"
                $customChain = @("gemini-helium-xhigh", "gemini-helium-high", "gemini-helium-medium")
            } elseif ($normModel -match '-(high|xhigh)$' -or $normModel -like 'gemini-pro-orchestrator*' -or $normModel -like 'orchestrator*') {
                $targetTier = "build-high"
            }
        } elseif ($CurrentTier -eq "build-hard") {
            if ($normModel -eq "gemini-4-neon-xhigh" -or $innerOrch -eq "gemini-4-neon-xhigh") {
                $targetTier = "deep"
            } elseif ($normModel -in @("gemini-4-neon-high", "gemini-4-carbon-high") -or $normModel -like 'gemini-pro-orchestrator*' -or $normModel -like 'orchestrator*') {
                $targetTier = "think"
            }
        }
    }
    # Claude 세션은 effort(대부분 기본값 high)로 단계를 올리지 않는다: Claude 가 브리프의 @model 로 단계를 직접 고른다(2026-11-27 결정).

    if (-not $targetTier -or -not $Config.Tiers.Contains($targetTier)) { return $null }
    if ($targetTier -eq $CurrentTier -and $customChain.Count -eq 0) { return $null }

    $chain = if ($customChain.Count -gt 0) {
        if (@($Available).Count -gt 0) {
            $kept = @($customChain | Where-Object { $Available -icontains $_ })
            if ($kept.Count -gt 0) { $kept } else { $customChain }
        } else { $customChain }
    } else {
        @(Get-AgyTierChain $Config $targetTier $Available)
    }
    if ($chain.Count -eq 0) { return $null }

    $callerDesc = if ($normModel -and $normEffort) { "$normModel ($normEffort)" } elseif ($normModel) { $normModel } else { $normEffort }
    return @{
        Kind       = "tier"
        Tier       = $targetTier
        Model      = [string]$chain[0]
        Chain      = @($chain)
        WaitSec    = [int]$Config.Tiers[$targetTier].WaitSec
        CallerDesc = $callerDesc
    }
}

# 모델 ID 를 한도 묶음 이름으로 바꾼다. Gemini 계열은 모두 같은 한도("gemini")를 쓴다.
function Get-AgyQuotaGroup([string]$Model) {
    $m = ([string]$Model).Trim().ToLowerInvariant()
    if (-not $m) { return "" }
    if ($m -match '^orchestrator:(.+)$') { return (Get-AgyQuotaGroup $Matches[1]) }
    if ($m -eq "orchestrator") { return "gemini" }
    if ($m.StartsWith("gemini-") -or $m.StartsWith("gemini-pro-orchestrator")) { return "gemini" }
    return $m
}

# 한도 묶음(실행 판단용): Claude 모델은 모두 "claude" 한 묶음, 나머지는 Get-AgyQuotaGroup 과 같다.
# (Get-AgyQuotaGroup 은 뷰어 TS 이식본과 대조하는 함수라 그대로 두고, 워처가 한도 소진으로 건너뛸 후보를 고를 때는 이 함수를 쓴다.)
function Get-AgyLimitGroup([string]$Model) {
    $m = ([string]$Model).Trim().ToLowerInvariant()
    if (-not $m) { return "" }
    if ($m.StartsWith("claude-")) { return "claude" }
    return (Get-AgyQuotaGroup $m)
}

# --- Claude 폴백 (주 계정 Gemini 한도가 거의 찼거나 소진됐을 때 Agy 안의 Claude 모델로 한 번 실행) ---
# 설정: models.json 의 "claude_fallback" 블록. models.local.json 에 적은 항목만 덮어쓴다(항목 단위, tiers 는 단계 단위).
#   enabled(true/false) · near_exhausted_pct(1~100, 5시간 · 주간 사용률 중 큰 값이 이 값 이상이면 "거의 소진") · tiers(단계 -> claude-* 모델)
# Get-AgyModelConfig 의 반환에는 넣지 않는다(뷰어 TS 이식본과 대조하는 모양이라서). 이 함수로 따로 읽는다.
function Get-AgyClaudeFallbackBuiltin {
    return @{
        enabled            = $true
        near_exhausted_pct = 95
        skip_cmds          = @("goal", "swarm", "run-workflow", "boost")
        tiers              = [ordered]@{
            "quick"          = "claude-sonnet-5-5-low"
            "build"          = "claude-sonnet-5-5-medium"
            "build-high"     = "claude-sonnet-5-5-high"
        }
    }
}

# 반환: @{ Enabled; NearExhaustedPct; SkipCmds; Tiers = [ordered]@{ <단계> = <Claude 모델> }; Warnings }
function Get-AgyClaudeFallbackConfig([string]$ConfigDir = "") {
    if (-not $ConfigDir) { $ConfigDir = Get-AgyModelsConfigDir }
    $warnings = New-Object System.Collections.ArrayList
    $b = Get-AgyClaudeFallbackBuiltin
    $enabled = [bool]$b.enabled
    $pct = [double]$b.near_exhausted_pct
    $skipCmds = @($b.skip_cmds)
    $tiers = [ordered]@{}
    foreach ($k in $b.tiers.Keys) { $tiers[$k] = [string]$b.tiers[$k] }
    if ($ConfigDir) {
        foreach ($spec in @(@{ Label = "models.json"; File = "models.json" }, @{ Label = "models.local.json"; File = "models.local.json" })) {
            $layer = Read-AgyModelsJson (Join-Path $ConfigDir $spec.File) $warnings
            if (-not ($layer -is [System.Collections.IDictionary])) { continue }
            if (-not $layer.Contains("claude_fallback")) { continue }
            $raw = $layer.Item("claude_fallback")
            if ($null -eq $raw) { continue }
            if (-not ($raw -is [System.Collections.IDictionary])) {
                [void]$warnings.Add("$($spec.Label) 의 claude_fallback 형식이 올바르지 않아 무시합니다")
                continue
            }
            if ($raw.Contains("enabled")) {
                $ev = $raw["enabled"]
                if ($ev -is [bool]) { $enabled = $ev }
                elseif ("$ev".Trim().ToLowerInvariant() -in @("true", "false")) { $enabled = ("$ev".Trim().ToLowerInvariant() -eq "true") }
                else { [void]$warnings.Add("$($spec.Label) 의 claude_fallback.enabled 값이 올바르지 않아 무시합니다: $ev") }
            }
            if ($raw.Contains("near_exhausted_pct")) {
                $pv = 0.0
                if ([double]::TryParse([string]$raw["near_exhausted_pct"], [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$pv) -and $pv -ge 1 -and $pv -le 100) { $pct = $pv }
                else { [void]$warnings.Add("$($spec.Label) 의 claude_fallback.near_exhausted_pct 값이 올바르지 않아 $pct 를 씁니다: $($raw['near_exhausted_pct'])") }
            }
            if ($raw.Contains("skip_cmds")) {
                if ($raw["skip_cmds"] -is [System.Array]) {
                    $skipCmds = @(@($raw["skip_cmds"]) | Where-Object { $_ -and ([string]$_).Trim() } | ForEach-Object { ([string]$_).Trim().TrimStart("/").ToLowerInvariant() })
                } else {
                    [void]$warnings.Add("$($spec.Label) 의 claude_fallback.skip_cmds 형식이 올바르지 않아 무시합니다")
                }
            }
            if ($raw.Contains("tiers")) {
                if ($raw["tiers"] -is [System.Collections.IDictionary]) {
                    foreach ($tk in @($raw["tiers"].Keys)) {
                        $tn = ([string]$tk).Trim().ToLowerInvariant()
                        $tm = ([string]$raw["tiers"][$tk]).Trim()
                        if (-not $tn) { continue }
                        if ($tm -match '^(?i)claude-[a-z0-9.\-]+$') { $tiers[$tn] = $tm.ToLowerInvariant() }
                        else { [void]$warnings.Add("$($spec.Label) 의 claude_fallback.tiers.$tn 값이 Claude 모델 이름이 아니라 무시합니다: $tm") }
                    }
                } else {
                    [void]$warnings.Add("$($spec.Label) 의 claude_fallback.tiers 형식이 올바르지 않아 무시합니다")
                }
            }
        }
    }
    return @{ Enabled = $enabled; NearExhaustedPct = $pct; Tiers = $tiers; SkipCmds = @($skipCmds | ForEach-Object { ([string]$_).Trim().TrimStart("/").ToLowerInvariant() }); Warnings = @($warnings) }
}

# 단계의 Claude 모델. 설정에 없으면 빈 문자열(그 단계는 Claude 폴백 없음).
function Get-AgyClaudeFallbackModel($ClaudeCfg, [string]$Tier) {
    if ($null -eq $ClaudeCfg -or -not $ClaudeCfg.Tiers) { return "" }
    $t = ([string]$Tier).Trim().ToLowerInvariant()
    if (-not $t -or -not $ClaudeCfg.Tiers.Contains($t)) { return "" }
    return [string]$ClaudeCfg.Tiers[$t]
}

# 이 작업이 Claude 폴백 대상인가(순수 함수). 직접 지정한 모델(@model 모델 이름) · 지정 계정(@account) · 이어가는 대화 · 부계정 워처는 제외.
# 반환: @{ Eligible; Model; Reason }  Reason: "" | disabled | long_cmd | no_tier_model | explicit_model | explicit_account | conversation | sub_watcher
function Test-AgyClaudeFallbackEligible($ClaudeCfg, [string]$Tier, [string]$ModelKind, [string]$RequestedAccount, [bool]$HasConversation, [bool]$IsSubWatcher, [string]$SlashCmd = "") {
    $none = { param($r) return @{ Eligible = $false; Model = ""; Reason = $r } }
    if ($null -eq $ClaudeCfg -or -not $ClaudeCfg.Enabled) { return (& $none "disabled") }
    if ($IsSubWatcher) { return (& $none "sub_watcher") }
    if (([string]$ModelKind) -eq "model") { return (& $none "explicit_model") }
    if (-not [string]::IsNullOrWhiteSpace($RequestedAccount)) { return (& $none "explicit_account") }
    if ($HasConversation) { return (& $none "conversation") }
    $cmdKey = ([string]$SlashCmd).Trim().TrimStart("/").ToLowerInvariant()
    if ($cmdKey -and @($ClaudeCfg.SkipCmds) -contains $cmdKey) { return (& $none "long_cmd") }
    $m = Get-AgyClaudeFallbackModel $ClaudeCfg $Tier
    if (-not $m) { return (& $none "no_tier_model") }
    return @{ Eligible = $true; Model = $m; Reason = "" }
}

# 주 계정 Gemini 사용률(%) = 100 - min(5시간 남은 %, 주간 남은 %). 캐시(agy-quota.json) 스냅샷에서 읽는다.
# 재설정 시각이 이미 지난 창은 새로 시작된 것으로 보고 뺀다. 읽을 값이 없으면 $null.
function Get-AgyGeminiUsedPct($Snapshot, [datetime]$NowUtc = [datetime]::MinValue) {
    if ($null -eq $Snapshot) { return $null }
    $now = if ($NowUtc -eq [datetime]::MinValue) { [datetime]::UtcNow } else { $NowUtc.ToUniversalTime() }
    $used = New-Object System.Collections.ArrayList
    foreach ($k in @("gemini_5h", "gemini_weekly")) {
        $e = $null
        if ($Snapshot -is [System.Collections.IDictionary]) { if ($Snapshot.Contains($k)) { $e = $Snapshot[$k] } }
        elseif ($Snapshot.PSObject.Properties[$k]) { $e = $Snapshot.$k }
        if ($null -eq $e) { continue }
        $pctRaw = $null; $resetRaw = ""
        if ($e -is [System.Collections.IDictionary]) { if ($e.Contains("pct")) { $pctRaw = $e["pct"] }; if ($e.Contains("reset")) { $resetRaw = [string]$e["reset"] } }
        else { if ($e.PSObject.Properties["pct"]) { $pctRaw = $e.pct }; if ($e.PSObject.Properties["reset"]) { $resetRaw = [string]$e.reset } }
        if ($null -eq $pctRaw) { continue }
        $rem = 0.0
        if (-not [double]::TryParse([string]$pctRaw, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$rem)) { continue }
        if ($resetRaw) {
            $rdt = [DateTimeOffset]::MinValue
            if ([DateTimeOffset]::TryParse($resetRaw, [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal), [ref]$rdt) -and $rdt.UtcDateTime -le $now) { continue }
        }
        [void]$used.Add([Math]::Round([Math]::Max(0.0, [Math]::Min(100.0, 100.0 - $rem)), 2))
    }
    if ($used.Count -eq 0) { return $null }
    return [double](($used | Measure-Object -Maximum).Maximum)
}

# 주 계정 Gemini 가 거의 소진인지(사용률 >= 기준). 반환: @{ Near; UsedPct }
function Test-AgyGeminiNearExhausted($Snapshot, [double]$ThresholdPct, [datetime]$NowUtc = [datetime]::MinValue) {
    $u = Get-AgyGeminiUsedPct $Snapshot $NowUtc
    if ($null -eq $u) { return @{ Near = $false; UsedPct = $null } }
    return @{ Near = [bool]($u -ge $ThresholdPct); UsedPct = $u }
}

# agy-quota.json 캐시를 읽어 스냅샷을 돌려준다(agy /usage 를 새로 부르지 않는다). 없거나 깨졌거나 checked_at 이 $MaxAgeSec 보다 오래됐으면 $null.
function Read-AgyGeminiQuotaCacheFresh([string]$CacheFile, [int]$MaxAgeSec = 1800, [datetime]$NowUtc = [datetime]::MinValue) {
    if (-not $CacheFile -or -not (Test-Path -LiteralPath $CacheFile -PathType Leaf)) { return $null }
    $now = if ($NowUtc -eq [datetime]::MinValue) { [datetime]::UtcNow } else { $NowUtc.ToUniversalTime() }
    try {
        $raw = [System.IO.File]::ReadAllText($CacheFile, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF)
        $obj = $raw | ConvertFrom-Json -ErrorAction Stop
        if ($null -eq $obj -or -not $obj.PSObject.Properties['checked_at'] -or -not $obj.checked_at) { return $null }
        $dto = [DateTimeOffset]::MinValue
        if (-not [DateTimeOffset]::TryParse([string]$obj.checked_at, [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal), [ref]$dto)) { return $null }
        if (($now - $dto.UtcDateTime).TotalSeconds -gt $MaxAgeSec) { return $null }
        return $obj
    } catch { return $null }
}
# Claude 한도 묶음이 소진으로 알려져 있는가(agy-quota-exhausted-claude.json 의 until 이 아직 안 지남). 지난 표시 파일은 지운다.
function Test-AgyClaudeKnownExhausted([string]$RuntimeDir, [datetime]$NowUtc = [datetime]::MinValue) {
    if (-not $RuntimeDir) { return $false }
    $p = Join-Path $RuntimeDir "agy-quota-exhausted-claude.json"
    if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { return $false }
    $now = if ($NowUtc -eq [datetime]::MinValue) { [datetime]::UtcNow } else { $NowUtc.ToUniversalTime() }
    $until = $null
    try {
        $raw = [System.IO.File]::ReadAllText($p, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF)
        $obj = $raw | ConvertFrom-Json -ErrorAction Stop
        $dto = [DateTimeOffset]::MinValue
        if ($obj -and $obj.until -and [DateTimeOffset]::TryParse([string]$obj.until, [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal), [ref]$dto)) { $until = $dto.UtcDateTime }
    } catch { $until = $null }
    if ($null -ne $until -and $until -gt $now) { return $true }
    [void](Remove-AgyFileSafe $p)
    return $false
}

# 작업 기록(account_note)에 남기는 글. $UsedPct 가 $null 이면 "소진으로", 있으면 "NN%로".
# 부계정 사유 꼬리($Prev)가 있으면 그 뒤에 "; " 로 이어 붙인다. $Failed 면 끝에 " 실패".
function Format-AgyClaudeFallbackNote([string]$ClaudeModel, $UsedPct, [string]$Prev = "", [bool]$Failed = $false) {
    $why = if ($null -eq $UsedPct) { "소진으로" } else { ("{0}%로" -f [int][Math]::Floor([double]$UsedPct)) }
    $note = "주 계정 Gemini 한도 $why Claude $ClaudeModel 사용"
    if ($Failed) { $note += " 실패" }
    $p = ([string]$Prev).Trim()
    if ($p) { return "$p; $note" }
    return $note
}

# 부계정을 못 쓰고 주 계정 폴백도 꺼진(fallback_to_primary=false) 작업을 Claude 폴백으로 돌릴지 정한다(순수 함수).
# $ClaudeElig = Test-AgyClaudeFallbackEligible 결과, $ClaudeKnownExhausted = Claude 한도 소진이 알려져 있는지.
# 반환: @{ UseClaude; Model; Why }  Why 는 Claude 를 못 쓸 때의 사람이 읽는 사유.
function Resolve-AgyNoSubClaudeFallback($ClaudeElig, [bool]$ClaudeKnownExhausted = $false) {
    if ($null -ne $ClaudeElig -and $ClaudeElig.Eligible -and -not $ClaudeKnownExhausted) {
        return @{ UseClaude = $true; Model = [string]$ClaudeElig.Model; Why = "" }
    }
    $reason = if ($null -ne $ClaudeElig -and $ClaudeElig.Eligible -and $ClaudeKnownExhausted) { "claude_exhausted" } elseif ($null -ne $ClaudeElig) { [string]$ClaudeElig.Reason } else { "error" }
    $label = switch ($reason) {
        "disabled"         { "claude_fallback 이 꺼져 있음" }
        "claude_exhausted" { "Claude 한도 소진이 알려져 있음" }
        "long_cmd"         { "긴 작업 명령은 Claude 폴백 대상이 아님" }
        "no_tier_model"    { "이 단계에 지정된 Claude 모델이 없음" }
        "explicit_model"   { "@model 로 모델을 직접 지정함" }
        "explicit_account" { "@account 를 직접 지정함" }
        "conversation"     { "이어가는 대화" }
        "sub_watcher"      { "부계정 워처" }
        default            { "판정 오류($reason)" }
    }
    return @{ UseClaude = $false; Model = ""; Why = $label }
}

# 위 경로에서 Claude 도 못 써서 실패로 끝낼 때의 오류 글.
function Format-AgyNoSubErrorMessage([string]$FallbackFrom, [string]$ClaudeWhy, [string]$ClaudeError = "") {
    $msg = "가용 부계정($FallbackFrom)이 모두 한도 소진/오프라인이며 fallback_to_primary=false 로 주 계정 폴백이 비활성화되어 있습니다."
    if ($ClaudeError) { return "$msg Claude 폴백도 실패했습니다: $ClaudeError" }
    return "$msg Claude 폴백도 쓸 수 없습니다($ClaudeWhy)."
}

# 오류 문자열 안의 "Resets in 1h35m43s" / "Resets in 45m" / "Resets in 30s" 를 찾아 $NowUtc + 그 시간(UTC DateTime)을 돌려준다. 없으면 $null.
function ConvertFrom-AgyResetsInText([string]$Text, [datetime]$NowUtc = [datetime]::MinValue) {
    if (-not $Text) { return $null }
    $baseUtc = if ($NowUtc -eq [datetime]::MinValue) {
        [datetime]::UtcNow
    } elseif ($NowUtc.Kind -eq [System.DateTimeKind]::Local) {
        $NowUtc.ToUniversalTime()
    } else {
        [datetime]::SpecifyKind($NowUtc, [System.DateTimeKind]::Utc)
    }
    if ($Text -match '(?i)Resets\s+in\s+(?=\d+\s*[hms])(?:(?<h>\d+)\s*h)?\s*(?:(?<m>\d+)\s*m)?\s*(?:(?<s>\d+)\s*s)?') {
        $h = if ($Matches.ContainsKey('h') -and $Matches['h']) { [double]$Matches['h'] } else { 0 }
        $m = if ($Matches.ContainsKey('m') -and $Matches['m']) { [double]$Matches['m'] } else { 0 }
        $s = if ($Matches.ContainsKey('s') -and $Matches['s']) { [double]$Matches['s'] } else { 0 }
        return $baseUtc.AddHours($h).AddMinutes($m).AddSeconds($s)
    }
    return $null
}

# 한도 소진 · 인증 만료 · 일시 불가 판정 정규식.
$script:AgyQuotaExhaustedPattern  = '(?i)Individual quota reached|RESOURCE_EXHAUSTED|quota (?:exceeded|reached|exhausted)'
$script:AgyAuthExpiredPattern     = '(?i)(?:unauthenticated|unauthorized|invalid.?credential|credential.*missing|login required|not logged in|oauth.*(?:fail|expired|missing)|token.?expired|\b401\b|\b403\b|permission_denied|authentication failed or timed out)'
$script:AgyUnavailableErrorPattern = '(?i)(?:overloaded|unavailable|no capacity|high traffic|capacity|too many requests|rate.?limit|\b429\b|\b503\b|throttle)'

# 한도 소진 오류인지 판정한다(503 "No capacity" · "high traffic" 등 서버 과부하는 $false).
function Test-AgyQuotaExhaustedError([string]$Text) {
    if (-not $Text) { return $false }
    return [bool]($Text -match $script:AgyQuotaExhaustedPattern)
}

# 인증 만료 / 미로그인 오류인지 판정한다(401/403/OAuth 만료/unauthenticated 등).
function Test-AgyAuthExpiredError([string]$Text) {
    if (-not $Text) { return $false }
    return [bool]($Text -match $script:AgyAuthExpiredPattern)
}

# Google 이 계정 본인 확인을 요구하는 오류인지 판정한다. 사람이 직접 풀어야 하므로 재시도나 단계 올리기는 소용없다.
function Test-AgyAccountVerificationError([string]$Text) {
    if (-not $Text) { return $false }
    return [bool]($Text -match '(?i)verification required|verify your account')
}

# 일시 과부하 / 503 / rate-limit 오류인지 판정한다.
function Test-AgyUnavailableError([string]$Text) {
    if (-not $Text) { return $false }
    return [bool]($Text -match $script:AgyUnavailableErrorPattern)
}
