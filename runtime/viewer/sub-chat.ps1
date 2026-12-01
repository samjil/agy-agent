# sub-chat.ps1
# 뷰어 내 부계정(sub1/sub2) 전용 Antigravity Desktop 스타일 채팅 저장 · 마크다운 내보내기(Desktop 에이전트 참조용) ·
# 작업 접수(inbox) · 실시간 진행/스트리밍 파싱 · 이미지 첨부 스테이징 모듈.

function Test-SubChatSafeId([string]$Id) {
    if ([string]::IsNullOrWhiteSpace($Id)) { return $false }
    if ($Id.Contains("..")) { return $false }
    return ($Id -match '^[A-Za-z0-9_-]{4,80}$')
}

function Get-SubChatDir([string]$DataDir) {
    $base = if ([string]::IsNullOrWhiteSpace($DataDir)) {
        Join-Path $env:USERPROFILE ".samjil\delegate-agy\data"
    } else {
        $DataDir.Trim()
    }
    return Join-Path $base "sub-chats"
}

function Resolve-SubChatBridgeRoot([string]$BridgeRoot = "", $SubAccountsCfg = $null) {
    if (-not [string]::IsNullOrWhiteSpace($BridgeRoot)) { return $BridgeRoot.Trim() }
    if ($null -ne $SubAccountsCfg -and (Get-Command Get-AgySubBridgeRoot -ErrorAction SilentlyContinue)) {
        return (Get-AgySubBridgeRoot $SubAccountsCfg)
    }
    if ($env:AGY_SUB_BRIDGE_DIR) { return $env:AGY_SUB_BRIDGE_DIR.Trim() }
    if (Get-Command Get-AgySubBridgeRoot -ErrorAction SilentlyContinue) {
        return (Get-AgySubBridgeRoot)
    }
    return "C:\ProgramData\samjil\sub-bridge"
}

function Get-SubChatProp($Obj, [string]$Key, $Default = $null) {
    if ($null -eq $Obj -or -not $Key) { return $Default }
    if ($Obj -is [System.Collections.IDictionary]) {
        if ($Obj.Contains($Key)) { return $Obj[$Key] }
        return $Default
    }
    if ($Obj.PSObject -and $Obj.PSObject.Properties[$Key]) { return $Obj.$Key }
    return $Default
}

function Test-SubChatHasActiveTurn($Turns) {
    foreach ($t in @($Turns)) {
        if ($t -and $t.status -in @("PENDING", "PROCESSING")) { return $true }
    }
    return $false
}

function Read-SubChatOutboxAnswer([string]$OutboxDir, [string]$TaskId) {
    if (-not $OutboxDir -or -not $TaskId) { return "" }
    $outFile = Join-Path $OutboxDir ("{0}.response.md" -f $TaskId)
    if (-not (Test-Path -LiteralPath $outFile -PathType Leaf)) { return "" }
    try {
        return [System.IO.File]::ReadAllText($outFile, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF)
    } catch {
        return ""
    }
}

function Get-SubChatAttachmentRoot([string]$BridgeRoot = "") {
    return (Join-Path (Resolve-SubChatBridgeRoot $BridgeRoot) "attachments")
}

function Write-SubChatFileAtomic([string]$Path, [string]$Text) {
    $dir = Split-Path -Path $Path -Parent
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        [void][System.IO.Directory]::CreateDirectory($dir)
    }
    $tmp = "{0}.{1}.{2}.tmp" -f $Path, $PID, ([Guid]::NewGuid().ToString("N"))
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    try {
        [System.IO.File]::WriteAllText($tmp, $Text, $utf8NoBom)
        for ($i = 0; $i -lt 4; $i++) {
            try {
                if (Test-Path -LiteralPath $Path -PathType Leaf) {
                    [System.IO.File]::Replace($tmp, $Path, [NullString]::Value, $true)
                } else {
                    [System.IO.File]::Move($tmp, $Path)
                }
                return $true
            } catch [System.IO.IOException] {
                if ($i -ge 3) { throw }
                Start-Sleep -Milliseconds 30
            }
        }
        return $false
    } catch {
        return $false
    } finally {
        if (Test-Path -LiteralPath $tmp -PathType Leaf) {
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        }
    }
}

function Read-SubChatJson([string]$Path) {
    if (-not $Path -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    try {
        $raw = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF)
        if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
        return (ConvertFrom-Json -InputObject $raw)
    } catch {
        return $null
    }
}

function ConvertTo-SubChatTitle([string]$Prompt, [int]$MaxLen = 44) {
    if ([string]::IsNullOrWhiteSpace($Prompt)) { return "새 대화" }
    $line = (($Prompt -replace '\r?\n', ' ') -replace '\s+', ' ').Trim()
    if ($line.Length -gt $MaxLen) { return ($line.Substring(0, $MaxLen - 1).TrimEnd() + "…") }
    return $line
}

function Get-SubChatSlotAvailableModels([string]$BridgeRoot, [string]$SlotId) {
    $root = Resolve-SubChatBridgeRoot $BridgeRoot
    $statusDir = Join-Path (Join-Path (Join-Path $root "slots") $SlotId) "status"
    foreach ($fname in @("sub-state.json", "agy-models-available.json")) {
        $p = Join-Path $statusDir $fname
        $obj = Read-SubChatJson $p
        if ($null -ne $obj -and $obj.PSObject.Properties['models'] -and $obj.models) {
            $arr = @($obj.models | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ -ne "" } | Select-Object -Unique)
            if ($arr.Count -gt 0) { return $arr }
        }
    }
    return @()
}

function Build-SubChatFamilies([string[]]$ModelList) {
    $set = New-Object System.Collections.Generic.HashSet[string]([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($m in @($ModelList)) {
        $ms = ([string]$m).Trim()
        if ($ms) { [void]$set.Add($ms) }
    }
    $familyMeta = [ordered]@{
        hydrogen = @{ id = "hydrogen"; label = "Gemini 4 Hydrogen"; short = "Hydrogen"; desc = "빠르고 한도 절감 (일상 질문·코드)" }
        neon     = @{ id = "neon";     label = "Gemini 4 Neon";     short = "Neon";     desc = "균형 잡힌 추론·구현" }
        carbon   = @{ id = "carbon";   label = "Gemini 4 Carbon";   short = "Carbon";   desc = "최상위 깊은 추론·설계" }
    }
    $effortOrder = @("low", "medium", "high", "xhigh")
    $effortLabels = @{ low = "Low"; medium = "Medium"; high = "High"; xhigh = "XHigh" }

    $families = New-Object System.Collections.ArrayList
    foreach ($fk in $familyMeta.Keys) {
        $meta = $familyMeta[$fk]
        $effs = New-Object System.Collections.ArrayList
        foreach ($ef in $effortOrder) {
            $mid = "gemini-4-$fk-$ef"
            if ($set.Contains($mid)) {
                [void]$effs.Add([ordered]@{ id = $ef; label = $effortLabels[$ef]; model_id = $mid })
            }
        }
        if ($effs.Count -gt 0) {
            [void]$families.Add([ordered]@{
                id      = $meta.id
                label   = $meta.label
                short   = $meta.short
                desc    = $meta.desc
                efforts = @($effs)
            })
        }
    }
    return @($families)
}

function Get-SubChatModelCatalog([string]$ConfigDir = "", [string]$BridgeRoot = "") {
    $cfg = $null
    if (Get-Command Get-AgyModelConfig -ErrorAction SilentlyContinue) {
        try { $cfg = Get-AgyModelConfig $ConfigDir } catch { $cfg = $null }
    }
    $allowed = New-Object System.Collections.Generic.List[string]
    if ($cfg -and $cfg.Allowed) {
        foreach ($m in @($cfg.Allowed)) {
            $ms = ([string]$m).Trim()
            if ($ms -and -not $allowed.Contains($ms)) { [void]$allowed.Add($ms) }
        }
    }
    if ($allowed.Count -eq 0) {
        foreach ($d in @(
            "gemini-4-hydrogen-low", "gemini-4-hydrogen-medium", "gemini-4-hydrogen-high", "gemini-4-hydrogen-xhigh",
            "gemini-4-neon-low", "gemini-4-neon-medium", "gemini-4-neon-high", "gemini-4-neon-xhigh",
            "gemini-4-carbon-low", "gemini-4-carbon-medium", "gemini-4-carbon-high"
        )) { [void]$allowed.Add($d) }
    }

    $bRoot = Resolve-SubChatBridgeRoot $BridgeRoot $(if ($cfg) { $cfg.SubAccounts } else { $null })

    $slotEntries = New-Object System.Collections.ArrayList
    $unionAutoModels = New-Object System.Collections.Generic.List[string]
    $configuredSlotCount = 0
    if ($cfg -and $cfg.SubAccounts -and $cfg.SubAccounts.Enabled -and $cfg.SubAccounts.Slots) {
        foreach ($slot in @($cfg.SubAccounts.Slots)) {
            $sid = ([string]$slot.Id).Trim()
            if (-not $sid) { continue }
            $configuredSlotCount++
            $slotStDir = Join-Path (Join-Path (Join-Path $bRoot "slots") $sid) "status"
            $stObj = Read-SubChatJson (Join-Path $slotStDir "sub-state.json")
            $qtObj = Read-SubChatJson (Join-Path $slotStDir "sub-quota.json")
            $isLo = ($null -ne $stObj -and $stObj.PSObject.Properties['auth_required'] -and [bool]$stObj.auth_required) -or ($null -ne $qtObj -and $qtObj.PSObject.Properties['auth_required'] -and [bool]$qtObj.auth_required)
            if ($isLo) { continue }
            $sShort = if ($sid -match '^sub(\d+)$') { "Sub$($Matches[1])" } else { $sid }
            $sLabel = if ($sid -match '^sub(\d+)$') { "부계정 $($Matches[1])" } else { $sid }
            $rawAvail = @(Get-SubChatSlotAvailableModels $bRoot $sid)
            $effModels = if ($rawAvail.Count -gt 0) {
                @($rawAvail | Where-Object { $allowed.Contains($_) -or ($_ -match '^gemini-4-(hydrogen|neon|carbon)-(low|medium|high|xhigh)$') })
            } else {
                @($allowed.ToArray())
            }
            if ($effModels.Count -eq 0) { $effModels = @($allowed.ToArray()) }
            if ($rawAvail.Count -gt 0) {
                foreach ($em in $effModels) {
                    if (-not $unionAutoModels.Contains($em)) { [void]$unionAutoModels.Add($em) }
                }
            }
            [void]$slotEntries.Add([ordered]@{
                id          = $sid
                short_label = $sShort
                label       = $sLabel
                models      = @($effModels)
                families    = @(Build-SubChatFamilies $effModels)
            })
        }
    }

    $allSlotsLoggedOut = ($configuredSlotCount -gt 0 -and $slotEntries.Count -eq 0)
    $autoModels = if ($allSlotsLoggedOut) {
        @()
    } elseif ($unionAutoModels.Count -gt 0) {
        @($unionAutoModels.ToArray())
    } else {
        @($allowed.ToArray())
    }
    $autoFamilies = @(Build-SubChatFamilies $autoModels)

    $accounts = New-Object System.Collections.ArrayList
    if (-not $allSlotsLoggedOut) {
        [void]$accounts.Add([ordered]@{
            id          = "sub-auto"
            short_label = "자동"
            label       = "부계정 자동 (여유 한도 우선)"
            models      = @($autoModels)
            families    = @($autoFamilies)
        })
        foreach ($se in $slotEntries) { [void]$accounts.Add($se) }
    }

    $defModel = if ($allSlotsLoggedOut) {
        ""
    } elseif ($autoModels -contains "gemini-4-hydrogen-medium") {
        "gemini-4-hydrogen-medium"
    } elseif ($autoModels.Count -gt 0) {
        [string]$autoModels[0]
    } else {
        "gemini-4-hydrogen-medium"
    }

    return [ordered]@{
        has_available_slot = (-not $allSlotsLoggedOut)
        default_model      = $defModel
        default_account    = if ($allSlotsLoggedOut) { "" } else { "sub-auto" }
        families           = @($autoFamilies)
        allowed            = @($allowed)
        accounts           = @($accounts)
    }
}

function Write-SubChatIndex([string]$DataDir) {
    try {
        $dir = Get-SubChatDir $DataDir
        $items = @(Get-SubChatList $DataDir)
        $idxJson = (@{ updated_at = [datetime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ"); chats = $items } | ConvertTo-Json -Depth 6)
        [void](Write-SubChatFileAtomic (Join-Path $dir "index.json") $idxJson)
    } catch {}
}

function Save-SubChatRecord([string]$DataDir, $Chat) {
    $dir = Get-SubChatDir $DataDir
    $jsonPath = Join-Path $dir ("{0}.json" -f $Chat.id)
    [void](Write-SubChatFileAtomic $jsonPath ($Chat | ConvertTo-Json -Depth 10))
    return (Export-SubChatMarkdown $DataDir $Chat)
}

function Export-SubChatMarkdown([string]$DataDir, $Chat) {
    if ($null -eq $Chat -or -not $Chat.id) { return "" }
    $dir = Get-SubChatDir $DataDir
    if (-not (Test-Path -LiteralPath $dir)) {
        [void][System.IO.Directory]::CreateDirectory($dir)
    }
    $mdPath = Join-Path $dir ("{0}.md" -f $Chat.id)
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine("---")
    [void]$sb.AppendLine("chat_id: $($Chat.id)")
    [void]$sb.AppendLine("title: $(($Chat.title -replace '[\r\n]+', ' ').Trim())")
    [void]$sb.AppendLine("account: $($Chat.account)")
    [void]$sb.AppendLine("model: $($Chat.model)")
    if ($Chat.cwd) { [void]$sb.AppendLine("cwd: $($Chat.cwd)") }
    [void]$sb.AppendLine("created_at: $($Chat.created_at)")
    [void]$sb.AppendLine("updated_at: $($Chat.updated_at)")
    [void]$sb.AppendLine("---")
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("# $($Chat.title)")
    [void]$sb.AppendLine("")

    $turns = @($Chat.turns)
    for ($i = 0; $i -lt $turns.Count; $i++) {
        $t = $turns[$i]
        $num = $i + 1
        $usedAcct = if ($t.account_used) { $t.account_used } else { $t.account_requested }
        $usedModel = if ($t.model_used) { $t.model_used } else { $t.model_requested }
        [void]$sb.AppendLine("## Turn $num ($usedAcct · $usedModel · $($t.status))")
        [void]$sb.AppendLine("")
        [void]$sb.AppendLine("### User")
        if ($t.attachments -and @($t.attachments).Count -gt 0) {
            foreach ($att in @($t.attachments)) {
                [void]$sb.AppendLine("- Attachment: ``$($att.path)`` ($($att.name))")
            }
            [void]$sb.AppendLine("")
        }
        [void]$sb.AppendLine([string]$t.prompt)
        [void]$sb.AppendLine("")
        [void]$sb.AppendLine("### Assistant")
        if (-not [string]::IsNullOrWhiteSpace([string]$t.answer)) {
            [void]$sb.AppendLine([string]$t.answer)
        } elseif ($t.status -in @("PENDING", "PROCESSING")) {
            [void]$sb.AppendLine("_(응답 생성 중…)_")
        } else {
            [void]$sb.AppendLine("_(응답 없음)_")
        }
        [void]$sb.AppendLine("")
    }

    $mdText = $sb.ToString()
    [void](Write-SubChatFileAtomic $mdPath $mdText)
    [void](Write-SubChatFileAtomic (Join-Path $dir "latest.md") $mdText)
    Write-SubChatIndex $DataDir
    return $mdPath
}

function Format-SubChatToolStep($ToolCall) {
    $tName = if ($ToolCall -and $ToolCall.PSObject.Properties['name'] -and $ToolCall.name) { [string]$ToolCall.name } else { "tool" }
    $argsObj = if ($ToolCall -and $ToolCall.PSObject.Properties['args']) { $ToolCall.args } else { $null }
    $summary = ""
    $detail  = ""
    $kind    = "tool"

    if ($null -ne $argsObj) {
        $pSummary = [string](Get-SubChatProp $argsObj 'toolSummary' '')
        $pAction  = [string](Get-SubChatProp $argsObj 'toolAction' '')
        $pCmd     = [string](Get-SubChatProp $argsObj 'CommandLine' '')
        $pPath    = [string](Get-SubChatProp $argsObj 'Path' '')
        $pQuery   = [string](Get-SubChatProp $argsObj 'query' '')
        $pPrompt  = [string](Get-SubChatProp $argsObj 'Prompt' '')
        $pDur     = Get-SubChatProp $argsObj 'DurationSeconds' $null
        $pCron    = [string](Get-SubChatProp $argsObj 'CronExpression' '')
        $pFocus   = [string](Get-SubChatProp $argsObj 'focus' '')
        $pRole    = [string](Get-SubChatProp $argsObj 'Role' '')
        $pType    = [string](Get-SubChatProp $argsObj 'TypeName' '')

        switch ($tName) {
            "update_focus" {
                $kind = "focus"
                $summary = if ($pFocus) { $pFocus } else { "작업 진행 중" }
            }
            "run_command" {
                $summary = if ($pAction) { $pAction } elseif ($pSummary) { $pSummary } else { "명령 실행" }
                $detail = $pCmd
            }
            "read_file" {
                $leaf = if ($pPath) { [System.IO.Path]::GetFileName($pPath) } else { "" }
                $summary = if ($leaf) { "파일 읽기 · $leaf" } else { "파일 읽기" }
                $detail = $pPath
            }
            "edit_file" {
                $leaf = if ($pPath) { [System.IO.Path]::GetFileName($pPath) } else { "" }
                $summary = if ($leaf) { "파일 수정 · $leaf" } else { "파일 수정" }
                $detail = $pPath
            }
            "write_file" {
                $leaf = if ($pPath) { [System.IO.Path]::GetFileName($pPath) } else { "" }
                $summary = if ($leaf) { "파일 작성 · $leaf" } else { "파일 작성" }
                $detail = $pPath
            }
            "schedule" {
                if ($null -ne $pDur -and [string]$pDur -ne "") {
                    $summary = "타이머 대기 (${pDur}초)"
                } elseif ($pCron) {
                    $summary = "스케줄 ($pCron)"
                } else {
                    $summary = "타이머 설정"
                }
                $detail = $pPrompt
            }
            "search_web" {
                $summary = "웹 검색"
                $detail = $pQuery
            }
            "invoke_subagent" {
                $summary = if ($pRole) { "서브에이전트 · $pRole" } elseif ($pType) { "서브에이전트 · $pType" } else { "서브에이전트 실행" }
                $detail = $pType
            }
            default {
                $summary = if ($pAction) { $pAction } elseif ($pSummary) { $pSummary } else { $tName }
                $detail = if ($pPath) { $pPath } elseif ($pCmd) { $pCmd } elseif ($pQuery) { $pQuery } else { "" }
            }
        }
    }

    if ([string]::IsNullOrWhiteSpace($summary)) { $summary = $tName }
    $summary = (($summary -replace '\r?\n', ' ') -replace '\s+', ' ').Trim()
    if ($summary.Length -gt 140) { $summary = $summary.Substring(0, 140) + "…" }
    if ($detail) {
        $detail = (($detail -replace '\r?\n', ' ') -replace '\s+', ' ').Trim()
        if ($detail.Length -gt 260) { $detail = $detail.Substring(0, 260) + "…" }
    }

    return [ordered]@{
        kind   = $kind
        tool   = $tName
        text   = $summary
        detail = $detail
        status = "running"
    }
}

function Resolve-SubChatTranscriptPath($Turn, [string]$BridgeRoot = "") {
    if ($null -eq $Turn -or -not $Turn.task_id) { return "" }
    $bRoot = Resolve-SubChatBridgeRoot $BridgeRoot
    $candidates = @()
    if ($Turn.account_used -and $Turn.account_used -notin @("primary", "sub-auto")) { $candidates += [string]$Turn.account_used }
    if ($Turn.account_requested -and $Turn.account_requested -notin @("primary", "sub-auto") -and ($candidates -notcontains [string]$Turn.account_requested)) {
        $candidates += [string]$Turn.account_requested
    }
    foreach ($acct in $candidates) {
        $p = Join-Path (Join-Path (Join-Path (Join-Path $bRoot "slots") $acct) "transcripts") ("{0}.jsonl" -f $Turn.task_id)
        if (Test-Path -LiteralPath $p -PathType Leaf) { return $p }
    }
    return ""
}

function Get-SubChatTranscriptLive([string]$TranscriptPath, [switch]$Finalized) {
    $res = [ordered]@{
        thinking       = ""
        partial_answer = ""
        steps          = @()
        state          = ""
        current_action = ""
    }
    if ([string]::IsNullOrWhiteSpace($TranscriptPath) -or -not (Test-Path -LiteralPath $TranscriptPath -PathType Leaf)) {
        return $res
    }

    $objs = New-Object System.Collections.Generic.List[object]
    $lastUserIdx = -1
    try {
        $fs = New-Object System.IO.FileStream($TranscriptPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
        try {
            while (-not $sr.EndOfStream) {
                $line = $sr.ReadLine()
                if ([string]::IsNullOrWhiteSpace($line)) { continue }
                $obj = $null
                try { $obj = ConvertFrom-Json -InputObject $line } catch { continue }
                if ($null -eq $obj) { continue }
                [void]$objs.Add($obj)
                if ($obj.PSObject.Properties['type'] -and $obj.type -and ([string]$obj.type).ToLowerInvariant() -eq "user_input") {
                    $lastUserIdx = $objs.Count - 1
                }
            }
        } finally {
            $sr.Dispose()
            $fs.Dispose()
        }
    } catch {}

    $thinkParts = New-Object System.Collections.Generic.List[string]
    $ansParts   = New-Object System.Collections.Generic.List[string]
    $stepList   = New-Object System.Collections.Generic.List[object]
    $lastState  = ""
    $startIdx   = if ($lastUserIdx -ge 0) { $lastUserIdx + 1 } else { 0 }

    for ($idx = $startIdx; $idx -lt $objs.Count; $idx++) {
        $obj = $objs[$idx]
        $evType = if ($obj.PSObject.Properties['type'] -and $obj.type) { ([string]$obj.type).ToLowerInvariant() } else { "" }
        $role   = if ($obj.PSObject.Properties['role'] -and $obj.role) { ([string]$obj.role).ToLowerInvariant() } else { "" }

        # 0) Antigravity native transcript format (PLANNER_RESPONSE / GENERIC / SYSTEM_MESSAGE)
        if ($evType -eq "planner_response") {
            # Mark any previously running tool steps as done when planner responds again
            foreach ($prevSt in $stepList) {
                if ($prevSt['status'] -eq "running") { $prevSt['status'] = "done" }
            }
            $hasThinking = ($obj.PSObject.Properties['thinking'] -and -not [string]::IsNullOrWhiteSpace([string]$obj.thinking))
            $calls = @(if ($obj.PSObject.Properties['tool_calls'] -and $obj.tool_calls) { $obj.tool_calls })
            $hasContent = ($obj.PSObject.Properties['content'] -and -not [string]::IsNullOrWhiteSpace([string]$obj.content))

            if ($hasThinking) {
                $th = ([string]$obj.thinking).Trim()
                [void]$thinkParts.Add($th)
                $thClip = if ($th.Length -gt 1200) { $th.Substring(0, 1200) + "…" } else { $th }
                [void]$stepList.Add([ordered]@{ kind = "thinking"; tool = ""; text = $thClip; detail = ""; status = "done" })
                $lastState = "thinking"
            }
            if ($calls.Count -gt 0) {
                foreach ($tc in $calls) {
                    if ($null -eq $tc) { continue }
                    [void]$stepList.Add((Format-SubChatToolStep $tc))
                }
                $lastState = "tool"
            }
            if ($hasContent) {
                $ct = ([string]$obj.content).Trim()
                if ($calls.Count -gt 0 -or $idx -lt ($objs.Count - 1)) {
                    $ctClip = if ($ct.Length -gt 300) { $ct.Substring(0, 300) + "…" } else { $ct }
                    [void]$stepList.Add([ordered]@{ kind = "message"; tool = ""; text = $ctClip; detail = ""; status = "done" })
                }
                $ansParts.Clear()
                [void]$ansParts.Add($ct)
                if ($calls.Count -eq 0) { $lastState = "writing" }
            }
            continue
        }

        if ($evType -eq "generic") {
            $gStatus = if ($obj.PSObject.Properties['status'] -and $obj.status) { ([string]$obj.status).ToUpperInvariant() } else { "" }
            $gContent = if ($obj.PSObject.Properties['content'] -and $obj.content) { [string]$obj.content } else { "" }
            if ($gStatus -eq "RUNNING") {
                $taskDesc = ""
                if ($gContent -match '(?m)^Task Description:\s*(.+)$') {
                    $taskDesc = $Matches[1].Trim()
                    if ($taskDesc.Length -gt 160) { $taskDesc = $taskDesc.Substring(0, 160) + "…" }
                }
                $updated = $false
                for ($si = $stepList.Count - 1; $si -ge 0; $si--) {
                    if ($stepList[$si]['kind'] -eq "tool") {
                        $stepList[$si]['status'] = "running"
                        if ($taskDesc -and -not $stepList[$si]['detail']) { $stepList[$si]['detail'] = $taskDesc }
                        $updated = $true
                        break
                    }
                }
                if (-not $updated -and $taskDesc) {
                    [void]$stepList.Add([ordered]@{ kind = "tool"; tool = "background"; text = "백그라운드 작업 실행 중"; detail = $taskDesc; status = "running" })
                }
                $lastState = "tool"
            } elseif ($gStatus -eq "DONE") {
                for ($si = $stepList.Count - 1; $si -ge 0; $si--) {
                    if ($stepList[$si]['status'] -eq "running") { $stepList[$si]['status'] = "done" }
                }
                $lastState = "thinking"
            }
            continue
        }

        if ($evType -eq "system_message") {
            $sContent = if ($obj.PSObject.Properties['content'] -and $obj.content) { [string]$obj.content } else { "" }
            if ($sContent -match 'sender=[^\s]+/task-\d+') {
                for ($si = $stepList.Count - 1; $si -ge 0; $si--) {
                    if ($stepList[$si]['status'] -eq "running") { $stepList[$si]['status'] = "done" }
                }
                [void]$stepList.Add([ordered]@{ kind = "system"; tool = ""; text = "백그라운드 작업 완료 알림 수신"; detail = ""; status = "done" })
                $lastState = "thinking"
            }
            continue
        }

        # 1) Direct thinking/thought event or assistant content blocks (Claude stream-json compatibility)
        if ($evType -in @("thinking", "thought", "reasoning") -and $obj.PSObject.Properties['text'] -and $obj.text) {
            [void]$thinkParts.Add([string]$obj.text)
            $lastState = "thinking"
            continue
        }
        if ($evType -eq "tool_use" -or $evType -eq "tool_call") {
            $tName = if ($obj.PSObject.Properties['name'] -and $obj.name) { [string]$obj.name } elseif ($obj.PSObject.Properties['tool'] -and $obj.tool) { [string]$obj.tool } else { "tool" }
            [void]$stepList.Add([ordered]@{ kind = "tool"; tool = $tName; text = $tName; detail = ""; status = "done" })
            $lastState = "tool"
            continue
        }

        # 2) Claude/agy stream-json assistant/message envelope
        $msgObj = if ($obj.PSObject.Properties['message'] -and $obj.message) { $obj.message } else { $obj }
        if ($msgObj -and $msgObj.PSObject.Properties['content'] -and $null -ne $msgObj.content) {
            $content = $msgObj.content
            if ($content -is [string] -and ($evType -eq "assistant" -or $role -eq "assistant" -or $evType -eq "message")) {
                if ($content.Trim()) {
                    [void]$ansParts.Add($content)
                    $lastState = "writing"
                }
            } elseif ($content -is [System.Collections.IEnumerable]) {
                foreach ($blk in @($content)) {
                    if ($null -eq $blk) { continue }
                    $bt = if ($blk.PSObject.Properties['type'] -and $blk.type) { ([string]$blk.type).ToLowerInvariant() } else { "" }
                    if ($bt -in @("thinking", "thought", "reasoning")) {
                        $tt = if ($blk.PSObject.Properties['thinking'] -and $blk.thinking) { [string]$blk.thinking } elseif ($blk.PSObject.Properties['text'] -and $blk.text) { [string]$blk.text } else { "" }
                        if ($tt) { [void]$thinkParts.Add($tt); $lastState = "thinking" }
                    } elseif ($bt -eq "text" -and ($evType -eq "assistant" -or $role -eq "assistant" -or $evType -eq "message" -or $evType -eq "content_block_delta")) {
                        $tx = if ($blk.PSObject.Properties['text'] -and $blk.text) { [string]$blk.text } else { "" }
                        if ($tx) { [void]$ansParts.Add($tx); $lastState = "writing" }
                    } elseif ($bt -in @("tool_use", "function_call")) {
                        $tn = if ($blk.PSObject.Properties['name'] -and $blk.name) { [string]$blk.name } else { "tool" }
                        [void]$stepList.Add([ordered]@{ kind = "tool"; tool = $tn; text = $tn; detail = ""; status = "done" })
                        $lastState = "tool"
                    }
                }
            }
        } elseif ($evType -eq "result" -and $obj.PSObject.Properties['result'] -and $obj.result) {
            $ansParts.Clear()
            [void]$ansParts.Add([string]$obj.result)
            $lastState = "writing"
        } elseif ($evType -eq "assistant" -and $obj.PSObject.Properties['text'] -and $obj.text) {
            [void]$ansParts.Add([string]$obj.text)
            $lastState = "writing"
        }
    }

    if ($Finalized) {
        foreach ($st in $stepList) {
            if ($st['status'] -eq "running") { $st['status'] = "done" }
        }
    }

    $res['thinking'] = ($thinkParts.ToArray() -join "`n").Trim()
    if ($res['thinking'].Length -gt 12000) { $res['thinking'] = $res['thinking'].Substring($res['thinking'].Length - 12000) }
    $res['partial_answer'] = ($ansParts.ToArray() -join "").Trim()
    if ($stepList.Count -gt 40) {
        $res['steps'] = @($stepList.GetRange($stepList.Count - 40, 40).ToArray())
    } else {
        $res['steps'] = @($stepList.ToArray())
    }
    $res['state'] = $lastState

    if ($stepList.Count -gt 0) {
        $lastStep = $stepList[$stepList.Count - 1]
        if ($lastStep['kind'] -in @("tool", "focus", "system", "message")) {
            $res['current_action'] = [string]$lastStep['text']
        } elseif ($lastStep['kind'] -eq "thinking" -and $lastStep['text']) {
            $firstLine = (([string]$lastStep['text']) -split '\r?\n')[0].Trim()
            if ($firstLine.Length -gt 80) { $firstLine = $firstLine.Substring(0, 80) + "…" }
            $res['current_action'] = $firstLine
        }
    }
    return $res
}

function ConvertTo-MutableSubChat($Obj) {
    $turnsOut = New-Object System.Collections.ArrayList
    if ($Obj -and $Obj.PSObject.Properties['turns'] -and $Obj.turns) {
        foreach ($t in @($Obj.turns)) {
            $atts = New-Object System.Collections.ArrayList
            if ($t.PSObject.Properties['attachments'] -and $t.attachments) {
                foreach ($a in @($t.attachments)) {
                    [void]$atts.Add([ordered]@{
                        name = [string]$a.name
                        file = [string]$a.file
                        path = [string]$a.path
                    })
                }
            }
            $savedSteps = New-Object System.Collections.ArrayList
            if ($t.PSObject.Properties['steps'] -and $t.steps) {
                foreach ($st in @($t.steps)) {
                    if ($null -eq $st) { continue }
                    [void]$savedSteps.Add([ordered]@{
                        kind   = [string](Get-SubChatProp $st 'kind' 'tool')
                        tool   = [string](Get-SubChatProp $st 'tool' '')
                        text   = [string](Get-SubChatProp $st 'text' '')
                        detail = [string](Get-SubChatProp $st 'detail' '')
                        status = [string](Get-SubChatProp $st 'status' 'done')
                    })
                }
            }
            [void]$turnsOut.Add([ordered]@{
                task_id           = [string]$t.task_id
                prompt            = [string]$t.prompt
                attachments       = @($atts)
                account_requested = [string]$t.account_requested
                account_used      = [string]$t.account_used
                model_requested   = [string]$t.model_requested
                model_used        = [string]$t.model_used
                status            = [string]$t.status
                thinking          = [string]$t.thinking
                steps             = @($savedSteps)
                answer            = [string]$t.answer
                elapsed_sec       = $t.elapsed_sec
                total_tokens      = $t.total_tokens
                created_at        = [string]$t.created_at
                completed_at      = [string]$t.completed_at
            })
        }
    }
    $isArchived = $false
    if ($Obj.PSObject.Properties['archived']) { $isArchived = [bool]$Obj.archived }
    return [ordered]@{
        id         = [string]$Obj.id
        title      = [string]$Obj.title
        account    = [string]$Obj.account
        model      = [string]$Obj.model
        cwd        = [string]$Obj.cwd
        archived   = $isArchived
        created_at = [string]$Obj.created_at
        updated_at = [string]$Obj.updated_at
        turns      = @($turnsOut)
    }
}

function Sync-SubChatTurns([string]$DataDir, [string]$RuntimeDir, [string]$DbPath, $Chat) {
    if ($null -eq $Chat) { return @{ Changed = $false; Live = $null } }
    $changed = $false
    $liveOut = $null
    $outboxDir = Join-Path (Join-Path $DataDir "tasks") "outbox"
    $runningDir = if ($RuntimeDir) { Join-Path $RuntimeDir "running" } else { "" }
    $inboxDir   = if ($RuntimeDir) { Join-Path $RuntimeDir "inbox" } else { "" }

    $turns = @($Chat.turns)
    for ($i = 0; $i -lt $turns.Count; $i++) {
        $t = $turns[$i]
        $tid = [string]$t.task_id
        if (-not $tid) { continue }
        if ($t.status -eq "OK" -and [string]::IsNullOrWhiteSpace([string]$t.answer)) {
            $healTxt = Read-SubChatOutboxAnswer $outboxDir $tid
            if (-not [string]::IsNullOrWhiteSpace($healTxt)) {
                $t.answer = $healTxt
                $changed = $true
            }
        }
        if ($t.status -in @("OK", "ERROR") -and ((-not $t.steps) -or @($t.steps).Count -eq 0)) {
            $bfPath = Resolve-SubChatTranscriptPath $t
            if ($bfPath) {
                $bfLive = Get-SubChatTranscriptLive $bfPath -Finalized
                if ($bfLive.steps -and @($bfLive.steps).Count -gt 0) {
                    $t.steps = @($bfLive.steps)
                    $changed = $true
                }
                if (-not $t.thinking -and $bfLive.thinking) {
                    $t.thinking = $bfLive.thinking
                    $changed = $true
                }
            }
        }
        if ($t.status -notin @("PENDING", "PROCESSING")) { continue }

        # 1) Check DB for completed record
        $dbRow = $null
        if ($DbPath -and (Test-Path -LiteralPath $DbPath -PathType Leaf) -and (Get-Command Open-AgyDbReadOnly -ErrorAction SilentlyContinue)) {
            try {
                $db = Open-AgyDbReadOnly $DbPath
                try {
                    $rows = @($db.Query("SELECT status, model, answer, elapsed_sec, total_tokens, account, timestamp FROM tasks WHERE task_id = ? LIMIT 1", [object[]]@($tid)))
                    if ($rows.Count -gt 0) { $dbRow = $rows[0] }
                } finally { $db.Dispose() }
            } catch {}
        }

        if ($null -ne $dbRow) {
            $dbStatus = if ($dbRow['status']) { [string]$dbRow['status'] } else { "OK" }
            $dbAnswer = if ($null -ne $dbRow['answer']) { [string]$dbRow['answer'] } else { "" }
            if ([string]::IsNullOrWhiteSpace($dbAnswer)) {
                $dbAnswer = Read-SubChatOutboxAnswer $outboxDir $tid
            }
            # Write-UsageRow 직후 Complete-TaskQaRecord 전 짧은 창에서는 answer/outbox 가 아직 비어 있을 수 있으므로 한 틱 더 기다린다
            if ($dbStatus -eq "OK" -and [string]::IsNullOrWhiteSpace($dbAnswer)) {
                $stillClaim = ($runningDir -and (Test-Path -LiteralPath (Join-Path $runningDir ("{0}.json" -f $tid)) -PathType Leaf))
                if ($stillClaim) { continue }
            }
            $t.status = $dbStatus
            if ($dbRow['model']) { $t.model_used = [string]$dbRow['model'] }
            if ($dbRow['account']) { $t.account_used = [string]$dbRow['account'] }
            $t.answer = $dbAnswer
            if ($null -ne $dbRow['elapsed_sec'] -and [string]$dbRow['elapsed_sec'] -ne "") {
                try { $t.elapsed_sec = [math]::Round([double]$dbRow['elapsed_sec'], 1) } catch {}
            }
            if ($null -ne $dbRow['total_tokens'] -and [string]$dbRow['total_tokens'] -ne "") {
                try { $t.total_tokens = [int64]$dbRow['total_tokens'] } catch {}
            }
            $t.completed_at = [datetime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
            # Try to capture final thinking & steps from bridge transcript if still on disk
            $trPath = Resolve-SubChatTranscriptPath $t
            if ($trPath) {
                $trLive = Get-SubChatTranscriptLive $trPath -Finalized
                if ($trLive.thinking) { $t.thinking = $trLive.thinking }
                if ($trLive.steps -and @($trLive.steps).Count -gt 0) { $t.steps = @($trLive.steps) }
            }
            $changed = $true
            continue
        }

        # 2) Fallback: check outbox response file directly
        $outFile = Join-Path $outboxDir ("{0}.response.md" -f $tid)
        if (Test-Path -LiteralPath $outFile -PathType Leaf) {
            $outAns = Read-SubChatOutboxAnswer $outboxDir $tid
            $t.answer = $outAns
            $errFile = Join-Path $outboxDir ("{0}.error.log" -f $tid)
            $t.status = if (Test-Path -LiteralPath $errFile -PathType Leaf) { "ERROR" } else { "OK" }
            $t.completed_at = [datetime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
            $trPath2 = Resolve-SubChatTranscriptPath $t
            if ($trPath2) {
                $trLive2 = Get-SubChatTranscriptLive $trPath2 -Finalized
                if ($trLive2.thinking) { $t.thinking = $trLive2.thinking }
                if ($trLive2.steps -and @($trLive2.steps).Count -gt 0) { $t.steps = @($trLive2.steps) }
            }
            $changed = $true
            continue
        }

        # 3) Still running: read running claim & live transcript
        $claimPath = if ($runningDir) { Join-Path $runningDir ("{0}.json" -f $tid) } else { "" }
        $claim = Read-SubChatJson $claimPath
        if ($null -ne $claim) {
            if ($t.status -ne "PROCESSING") {
                $t.status = "PROCESSING"
                $changed = $true
            }
            $acctNow = if ($claim.PSObject.Properties['account'] -and $claim.account) { [string]$claim.account } else { $t.account_requested }
            $modNow  = if ($claim.PSObject.Properties['model'] -and $claim.model) { [string]$claim.model } else { $t.model_requested }
            $trNow   = if ($claim.PSObject.Properties['bridge_transcript'] -and $claim.bridge_transcript) { [string]$claim.bridge_transcript } else { "" }
            $probeSt = if ($claim.PSObject.Properties['probe_state'] -and $claim.probe_state) { [string]$claim.probe_state } else { "" }
            $trData  = Get-SubChatTranscriptLive $trNow
            $elSec   = 0
            try {
                $cDt = [datetime]::Parse([string]$t.created_at, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)
                $elSec = [math]::Max(0, [math]::Round(([datetime]::UtcNow - $cDt).TotalSeconds, 1))
            } catch {}
            $liveOut = [ordered]@{
                task_id        = $tid
                state          = if ($trData.state) { $trData.state } elseif ($probeSt) { $probeSt } else { "running" }
                account        = $acctNow
                model          = $modNow
                elapsed_sec    = $elSec
                thinking       = $trData.thinking
                partial_answer = $trData.partial_answer
                steps          = @($trData.steps)
                current_action = $trData.current_action
            }
            if ($trData.thinking) { $t.thinking = $trData.thinking }
            if ($trData.steps -and @($trData.steps).Count -gt 0) { $t.steps = @($trData.steps) }
            if ($acctNow -and $acctNow -ne "primary") { $t.account_used = $acctNow }
        } else {
            $inboxPath = if ($inboxDir) { Join-Path $inboxDir ("{0}.txt" -f $tid) } else { "" }
            if ($inboxPath -and (Test-Path -LiteralPath $inboxPath -PathType Leaf)) {
                $elSec = 0
                try {
                    $cDt = [datetime]::Parse([string]$t.created_at, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)
                    $elSec = [math]::Max(0, [math]::Round(([datetime]::UtcNow - $cDt).TotalSeconds, 1))
                } catch {}
                $liveOut = [ordered]@{
                    task_id        = $tid
                    state          = "queued"
                    account        = $t.account_requested
                    model          = $t.model_requested
                    elapsed_sec    = $elSec
                    thinking       = ""
                    partial_answer = ""
                    steps          = @()
                    current_action = ""
                }
            }
        }
    }

    if ($changed) {
        $Chat.updated_at = [datetime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
        [void](Save-SubChatRecord $DataDir $Chat)
    }

    return @{ Changed = $changed; Live = $liveOut }
}

function Get-SubChatList([string]$DataDir, [string]$RuntimeDir = "", [string]$DbPath = "") {
    $dir = Get-SubChatDir $DataDir
    if (-not (Test-Path -LiteralPath $dir)) { return @() }
    $list = New-Object System.Collections.ArrayList
    foreach ($f in @(Get-ChildItem -LiteralPath $dir -Filter "*.json" -File -ErrorAction SilentlyContinue)) {
        if ($f.Name -eq "index.json") { continue }
        $obj = Read-SubChatJson $f.FullName
        if ($null -eq $obj -or -not $obj.id) { continue }
        $turns = @($obj.turns)
        $isActive = Test-SubChatHasActiveTurn $turns
        if ($isActive -and ($RuntimeDir -or $DbPath)) {
            $mut = ConvertTo-MutableSubChat $obj
            [void](Sync-SubChatTurns $DataDir $RuntimeDir $DbPath $mut)
            $obj = $mut
            $turns = @($obj.turns)
            $isActive = Test-SubChatHasActiveTurn $turns
        }
        $isArch = [bool](Get-SubChatProp $obj 'archived' $false)
        [void]$list.Add([ordered]@{
            id         = [string]$obj.id
            title      = [string]$obj.title
            account    = [string]$obj.account
            model      = [string]$obj.model
            cwd        = [string]$obj.cwd
            archived   = $isArch
            turn_count = $turns.Count
            active     = $isActive
            created_at = [string]$obj.created_at
            updated_at = [string]$obj.updated_at
            md_path    = (Join-Path $dir ("{0}.md" -f $obj.id))
        })
    }
    return @($list | Sort-Object { $_.updated_at } -Descending)
}

function Get-SubChatDetail([string]$DataDir, [string]$RuntimeDir, [string]$DbPath, [string]$ChatId) {
    if (-not (Test-SubChatSafeId $ChatId)) { return $null }
    $dir = Get-SubChatDir $DataDir
    $jsonPath = Join-Path $dir ("{0}.json" -f $ChatId)
    $raw = Read-SubChatJson $jsonPath
    if ($null -eq $raw) { return $null }
    $chat = ConvertTo-MutableSubChat $raw
    $sync = Sync-SubChatTurns $DataDir $RuntimeDir $DbPath $chat
    $mdPath = Join-Path $dir ("{0}.md" -f $ChatId)
    if (-not (Test-Path -LiteralPath $mdPath -PathType Leaf)) {
        $mdPath = Export-SubChatMarkdown $DataDir $chat
    }
    return [ordered]@{
        chat    = $chat
        live    = $sync.Live
        md_path = $mdPath
    }
}

$script:SubChatAclGrantedRoots = @{}
function Ensure-SubChatAttachmentAcl([string]$AttRoot, [string]$ConfigDir = "") {
    if ([string]::IsNullOrWhiteSpace($AttRoot) -or $script:SubChatAclGrantedRoots.ContainsKey($AttRoot)) { return }
    $script:SubChatAclGrantedRoots[$AttRoot] = $true
    if (-not (Test-Path -LiteralPath $AttRoot -PathType Container)) { return }
    $users = New-Object System.Collections.Generic.List[string]
    if (Get-Command Get-AgyModelConfig -ErrorAction SilentlyContinue) {
        try {
            $cfg = Get-AgyModelConfig $ConfigDir
            if ($cfg -and $cfg.SubAccounts -and $cfg.SubAccounts.Slots) {
                foreach ($slot in @($cfg.SubAccounts.Slots)) {
                    $wu = ([string]$slot.WindowsUser).Trim()
                    if ($wu -and -not $users.Contains($wu)) { [void]$users.Add($wu) }
                }
            }
        } catch {}
    }
    if ($users.Count -eq 0) { return }
    $icArgs = New-Object System.Collections.Generic.List[string]
    [void]$icArgs.Add($AttRoot)
    foreach ($u in $users) {
        [void]$icArgs.Add("/grant")
        [void]$icArgs.Add("${u}:(OI)(CI)R")
    }
    try { & icacls.exe @icArgs 2>$null | Out-Null } catch {}
}

function Save-SubChatAttachment([string]$BridgeRoot, [string]$ChatId, [string]$FileName, [string]$Base64Data, [string]$ConfigDir = "") {
    if (-not (Test-SubChatSafeId $ChatId)) { throw "Invalid chat_id" }
    if ([string]::IsNullOrWhiteSpace($Base64Data)) { throw "Empty image data" }
    $cleanB64 = $Base64Data.Trim()
    if ($cleanB64 -match '^data:image/([a-zA-Z0-9+.-]+);base64,(.+)$') {
        $cleanB64 = $Matches[2]
    }
    $rawBytes = [Convert]::FromBase64String($cleanB64)
    if ($rawBytes.Length -eq 0 -or $rawBytes.Length -gt 8388608) {
        throw "이미지 크기는 8MB 이하여야 합니다."
    }

    $ext = [System.IO.Path]::GetExtension($FileName)
    if ([string]::IsNullOrWhiteSpace($ext)) { $ext = ".png" }
    $ext = $ext.ToLowerInvariant()
    if ($ext -notin @(".png", ".jpg", ".jpeg", ".webp", ".gif")) {
        throw "지원하지 않는 이미지 형식입니다: $ext"
    }
    $stem = ([System.IO.Path]::GetFileNameWithoutExtension($FileName) -replace '[^A-Za-z0-9가-힣_-]', '_')
    if (-not $stem) { $stem = "image" }
    if ($stem.Length -gt 40) { $stem = $stem.Substring(0, 40) }
    $storedFile = "{0}_{1}{2}" -f ([datetime]::UtcNow.ToString("yyyyMMddHHmmssfff")), $stem, $ext

    $attRootDir = Get-SubChatAttachmentRoot $BridgeRoot
    if (-not (Test-Path -LiteralPath $attRootDir)) {
        [void][System.IO.Directory]::CreateDirectory($attRootDir)
    }
    Ensure-SubChatAttachmentAcl $attRootDir $ConfigDir
    $attDir = Join-Path $attRootDir $ChatId
    if (-not (Test-Path -LiteralPath $attDir)) {
        [void][System.IO.Directory]::CreateDirectory($attDir)
    }
    $fullPath = Join-Path $attDir $storedFile
    [System.IO.File]::WriteAllBytes($fullPath, $rawBytes)
    return [ordered]@{
        name = if ($FileName) { $FileName } else { $storedFile }
        file = $storedFile
        path = $fullPath
        size = $rawBytes.Length
    }
}

function Start-SubChatTurn(
    [string]$DataDir,
    [string]$RuntimeDir,
    [string]$ConfigDir,
    [string]$BridgeRoot,
    [hashtable]$Params
) {
    $prompt  = if ($Params['prompt']) { ([string]$Params['prompt']).Trim() } else { "" }
    $chatId  = if ($Params['chat_id']) { ([string]$Params['chat_id']).Trim() } else { "" }
    $account = if ($Params['account']) { ([string]$Params['account']).Trim().ToLowerInvariant() } else { "sub-auto" }
    $model   = if ($Params['model']) { ([string]$Params['model']).Trim() } else { "gemini-4-hydrogen-medium" }
    $cwd     = if ($Params['cwd']) { ([string]$Params['cwd']).Trim() } else { "" }
    $attsIn  = if ($Params['attachments']) { @($Params['attachments']) } else { @() }

    if (-not $prompt -and $attsIn.Count -eq 0) {
        throw "질문 내용이나 첨부 이미지가 필요합니다."
    }
    if ($account -ne "sub-auto" -and $account -notmatch '^sub[a-z0-9_-]+$') {
        throw "허용되지 않는 계정 지정입니다: $account"
    }
    $cat = Get-SubChatModelCatalog $ConfigDir $BridgeRoot
    $acctEntry = @($cat.accounts | Where-Object { $_.id -eq $account }) | Select-Object -First 1
    $allowedForAcct = if ($acctEntry -and $acctEntry.models -and @($acctEntry.models).Count -gt 0) { @($acctEntry.models) } else { @($cat.allowed) }
    if ($allowedForAcct -notcontains $model) {
        throw "선택한 계정($account)에서 사용할 수 없는 모델입니다: $model"
    }
    if ($cwd -and -not (Test-Path -LiteralPath $cwd -PathType Container)) {
        throw "지정한 작업 폴더를 찾을 수 없습니다: $cwd"
    }

    $dir = Get-SubChatDir $DataDir
    if (-not (Test-Path -LiteralPath $dir)) {
        [void][System.IO.Directory]::CreateDirectory($dir)
    }

    $nowIso = [datetime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
    $chat = $null
    if ($chatId) {
        if (-not (Test-SubChatSafeId $chatId)) { throw "Invalid chat_id" }
        $existing = Read-SubChatJson (Join-Path $dir ("{0}.json" -f $chatId))
        if ($null -ne $existing) { $chat = ConvertTo-MutableSubChat $existing }
    }
    if ($null -eq $chat) {
        if (-not $chatId) {
            $chatId = "chat_{0}_{1}" -f ([datetime]::UtcNow.ToString("yyyyMMdd_HHmmss")), ([Guid]::NewGuid().ToString("N").Substring(0, 6))
        }
        $chat = [ordered]@{
            id         = $chatId
            title      = (ConvertTo-SubChatTitle $(if ($prompt) { $prompt } else { "이미지 질문" }))
            account    = $account
            model      = $model
            cwd        = $cwd
            created_at = $nowIso
            updated_at = $nowIso
            turns      = @()
        }
    } else {
        $chat.account = $account
        $chat.model = $model
        if ($Params.ContainsKey('cwd')) { $chat.cwd = $cwd }
        $chat.updated_at = $nowIso
    }

    # Save any inline base64 attachments or validate already-uploaded ones
    $savedAtts = New-Object System.Collections.ArrayList
    $attRoot = Get-SubChatAttachmentRoot $BridgeRoot
    foreach ($a in $attsIn) {
        if ($null -eq $a) { continue }
        $aData = [string](Get-SubChatProp $a 'data' '')
        $aName = [string](Get-SubChatProp $a 'name' 'image.png')
        $aFile = [string](Get-SubChatProp $a 'file' '')
        if ($aData) {
            $saved = Save-SubChatAttachment $BridgeRoot $chatId $aName $aData $ConfigDir
            [void]$savedAtts.Add([ordered]@{ name = $saved.name; file = $saved.file; path = $saved.path })
        } elseif ($aFile -and $aFile -match '^[A-Za-z0-9가-힣_.-]{1,120}$' -and -not $aFile.Contains("..")) {
            $p = Join-Path (Join-Path $attRoot $chatId) $aFile
            if (Test-Path -LiteralPath $p -PathType Leaf) {
                [void]$savedAtts.Add([ordered]@{ name = $(if ($aName) { $aName } else { $aFile }); file = $aFile; path = $p })
            }
        }
    }

    $taskId = "subchat_{0}_{1}" -f ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds()), (Get-Random -Minimum 10000 -Maximum 99999)
    $turn = [ordered]@{
        task_id           = $taskId
        prompt            = $prompt
        attachments       = @($savedAtts)
        account_requested = $account
        account_used      = ""
        model_requested   = $model
        model_used        = ""
        status            = "PENDING"
        thinking          = ""
        steps             = @()
        answer            = ""
        elapsed_sec       = $null
        total_tokens      = $null
        created_at        = $nowIso
        completed_at      = ""
    }

    $newTurns = New-Object System.Collections.ArrayList
    foreach ($ot in @($chat.turns)) { [void]$newTurns.Add($ot) }
    [void]$newTurns.Add($turn)
    $chat.turns = @($newTurns)

    # Build inbox task file for watch-agy.ps1
    $inboxDir = Join-Path $RuntimeDir "inbox"
    if (-not (Test-Path -LiteralPath $inboxDir)) {
        [void][System.IO.Directory]::CreateDirectory($inboxDir)
    }
    $dirLines = New-Object System.Collections.Generic.List[string]
    [void]$dirLines.Add("@session: subchat_$chatId")
    [void]$dirLines.Add("@account: $account")
    [void]$dirLines.Add("@model: $model")
    [void]$dirLines.Add("@upgrade: true")
    [void]$dirLines.Add("@raw: true")
    if ($chat.cwd) {
        [void]$dirLines.Add("@cwd: $($chat.cwd)")
    }
    [void]$dirLines.Add("")
    if ($savedAtts.Count -gt 0) {
        [void]$dirLines.Add("[첨부 이미지 — read_file 도구로 직접 확인한 뒤 답변하세요]")
        foreach ($sa in $savedAtts) {
            [void]$dirLines.Add("- $($sa.path)")
        }
        [void]$dirLines.Add("")
    }
    [void]$dirLines.Add($prompt)

    $inboxPath = Join-Path $inboxDir ("{0}.txt" -f $taskId)
    [void](Write-SubChatFileAtomic $inboxPath (($dirLines -join "`r`n") + "`r`n"))

    # Persist chat JSON and Markdown transcript
    $mdPath = Save-SubChatRecord $DataDir $chat

    return [ordered]@{
        chat_id = $chatId
        task_id = $taskId
        chat    = $chat
        md_path = $mdPath
    }
}

function Stop-SubChatTurn([string]$DataDir, [string]$RuntimeDir, [string]$ChatId, [string]$TaskId) {
    if (-not (Test-SubChatSafeId $TaskId)) { return $false }
    $inboxPath = Join-Path (Join-Path $RuntimeDir "inbox") ("{0}.txt" -f $TaskId)
    $runDir    = Join-Path $RuntimeDir "running"
    $cancelPath = Join-Path $runDir ("{0}.cancel" -f $TaskId)
    $cancelledQueued = $false

    if (Test-Path -LiteralPath $inboxPath -PathType Leaf) {
        try {
            Remove-Item -LiteralPath $inboxPath -Force -ErrorAction Stop
            $cancelledQueued = $true
        } catch {}
    }
    if (-not $cancelledQueued) {
        if (-not (Test-Path -LiteralPath $runDir)) { [void][System.IO.Directory]::CreateDirectory($runDir) }
        [void](Write-SubChatFileAtomic $cancelPath "cancelled from viewer sub-chat`r`n")
    }

    if (Test-SubChatSafeId $ChatId) {
        $dir = Get-SubChatDir $DataDir
        $jsonPath = Join-Path $dir ("{0}.json" -f $ChatId)
        $raw = Read-SubChatJson $jsonPath
        if ($null -ne $raw) {
            $chat = ConvertTo-MutableSubChat $raw
            $changed = $false
            foreach ($t in @($chat.turns)) {
                if ($t.task_id -eq $TaskId -and $cancelledQueued) {
                    $t.status = "CANCELLED"
                    $t.answer = "사용자 요청으로 취소했습니다."
                    $t.completed_at = [datetime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
                    $changed = $true
                }
            }
            if ($changed) {
                $chat.updated_at = [datetime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
                [void](Save-SubChatRecord $DataDir $chat)
            }
        }
    }
    return $true
}

function Rename-SubChat([string]$DataDir, [string]$ChatId, [string]$Title) {
    if (-not (Test-SubChatSafeId $ChatId)) { return $false }
    $cleanTitle = (($Title -replace '[\r\n]+', ' ') -replace '\s+', ' ').Trim()
    if (-not $cleanTitle) { return $false }
    if ($cleanTitle.Length -gt 80) { $cleanTitle = $cleanTitle.Substring(0, 80) }
    $dir = Get-SubChatDir $DataDir
    $raw = Read-SubChatJson (Join-Path $dir ("{0}.json" -f $ChatId))
    if ($null -eq $raw) { return $false }
    $chat = ConvertTo-MutableSubChat $raw
    $chat.title = $cleanTitle
    $chat.updated_at = [datetime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
    [void](Save-SubChatRecord $DataDir $chat)
    return $true
}

function Set-SubChatArchived([string]$DataDir, [string]$ChatId, [bool]$Archived) {
    if (-not (Test-SubChatSafeId $ChatId)) { return $false }
    $dir = Get-SubChatDir $DataDir
    $raw = Read-SubChatJson (Join-Path $dir ("{0}.json" -f $ChatId))
    if ($null -eq $raw) { return $false }
    $chat = ConvertTo-MutableSubChat $raw
    $chat.archived = [bool]$Archived
    $chat.updated_at = [datetime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
    [void](Save-SubChatRecord $DataDir $chat)
    return $true
}

function Remove-SubChat([string]$DataDir, [string]$ChatId, [string]$BridgeRoot = "") {
    if (-not (Test-SubChatSafeId $ChatId)) { return $false }
    $dir = Get-SubChatDir $DataDir
    $jsonPath = Join-Path $dir ("{0}.json" -f $ChatId)
    $mdPath   = Join-Path $dir ("{0}.md" -f $ChatId)
    $removed = $false
    if (Test-Path -LiteralPath $jsonPath -PathType Leaf) {
        Remove-Item -LiteralPath $jsonPath -Force -ErrorAction SilentlyContinue
        $removed = $true
    }
    if (Test-Path -LiteralPath $mdPath -PathType Leaf) {
        Remove-Item -LiteralPath $mdPath -Force -ErrorAction SilentlyContinue
    }
    $attChatDir = Join-Path (Get-SubChatAttachmentRoot $BridgeRoot) $ChatId
    if (Test-Path -LiteralPath $attChatDir -PathType Container) {
        Remove-Item -LiteralPath $attChatDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ($removed) { Write-SubChatIndex $DataDir }
    return $removed
}
