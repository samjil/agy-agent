if ($MyInvocation.MyCommand.Path -and (-not $env:SAMJIL_UTF8_ACTIVE)) {
    # 이 파일은 BOM 없이 저장돼 있습니다(의도적). Windows PowerShell 5.1이 로컬 .ps1 파일을
    # 시스템 기본 코드페이지(예: CP949)로 읽어서 한글이 깨질 수 있는데, BOM을 붙이면 그건
    # 막지만 대신 `irm | iex`로 원격 실행할 때 문자열 맨 앞에 BOM 문자(U+FEFF)가 남아
    # 첫 줄 "if"가 예약어로 인식되지 않는 오류가 생깁니다. 그래서 BOM 대신, 로컬 파일로
    # 실행될 때만 자기 자신을 UTF-8로 다시 읽어 재실행해서 두 경로 모두 오류 없이 해결합니다.
    $env:SAMJIL_UTF8_ACTIVE = "1"
    $env:SAMJIL_SCRIPT_DIR = Split-Path -Parent $MyInvocation.MyCommand.Path
    try {
        $utf8Content = [System.IO.File]::ReadAllText($MyInvocation.MyCommand.Path, [System.Text.Encoding]::UTF8)
        $sb = [scriptblock]::Create($utf8Content)
        & $sb @args
        exit $LASTEXITCODE
    } finally {
        $env:SAMJIL_UTF8_ACTIVE = $null
        $env:SAMJIL_SCRIPT_DIR = $null
    }
}

# install.ps1
# Agy Agent 전역 설치 스크립트 (Antigravity & Claude Code)
#
# [사용법 1: 로컬 실행]
#   저장소를 clone한 폴더에서:
#   .\install.ps1
#   (옵션: -AlwaysOff, -NoUpdateCheck, -NoStart, -SkipChecks, -ReplyLanguage <언어>, -Full, -Uninstall)
#
# [사용법 2: 원격 웹 원라이너 (새 PC 등)]
#   저장소를 clone하지 않고 PowerShell에서 바로 실행:
#   irm https://raw.githubusercontent.com/samjil/agy-agent/main/install.ps1 | iex
#   (환경변수: SAMJIL_ALWAYS_OFF=1, SAMJIL_NO_UPDATE_CHECK=1, SAMJIL_FULL=1)

$OutputEncoding = [System.Text.Encoding]::UTF8
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
[Console]::InputEncoding  = [System.Text.Encoding]::UTF8

$ScriptDir = if ($env:SAMJIL_SCRIPT_DIR) { $env:SAMJIL_SCRIPT_DIR } elseif ($PSScriptRoot) { $PSScriptRoot } else { "" }
$TargetDir = ""
$Uninstall = $false
# -Full: the author's complete setup (~/.claude/skills and ~/.gemini/config/skills become junctions to ~/.agents/skills, Antigravity skills.json,
#        legacy cleanup, session hook always on). Default (simple): copy the skills into ~/.claude/skills and the runtime
#        into ~/.samjil, plus one SessionStart hook entry in ~/.claude/settings.json (backed up first). Env: SAMJIL_FULL=1 for `irm | iex`.
# -AlwaysOff: do not register the SessionStart hook (default: registered, so Claude delegates by default in every session)
#        and remove it if an earlier install registered it. Env: SAMJIL_ALWAYS_OFF=1. (-AlwaysOn is still accepted and means the default.)
# -NoUpdateCheck: disable daily GitHub VERSION update check (~/.samjil/no-update-check). Env: SAMJIL_NO_UPDATE_CHECK=1 for `irm | iex`.
$Full = ($env:SAMJIL_FULL -eq "1")
$AlwaysOff = ($env:SAMJIL_ALWAYS_OFF -eq "1")
$NoUpdateCheck = ($env:SAMJIL_NO_UPDATE_CHECK -eq "1")
$NoStart = $false
$SkipChecks = $false
$ReplyLanguage = ""
if ($args) {
    for ($i = 0; $i -lt $args.Count; $i++) {
        if ($args[$i] -eq "-TargetDir" -and ($i + 1) -lt $args.Count) {
            $TargetDir = $args[++$i]
        } elseif ($args[$i] -eq "-Full") {
            $Full = $true
        } elseif ($args[$i] -eq "-AlwaysOn") {
            $AlwaysOff = $false
        } elseif ($args[$i] -eq "-AlwaysOff") {
            $AlwaysOff = $true
        } elseif ($args[$i] -eq "-NoUpdateCheck") {
            $NoUpdateCheck = $true
        } elseif ($args[$i] -eq "-NoStart") {
            $NoStart = $true
        } elseif ($args[$i] -eq "-SkipChecks") {
            $SkipChecks = $true
        } elseif ($args[$i] -eq "-ReplyLanguage" -and ($i + 1) -lt $args.Count) {
            $ReplyLanguage = [string]$args[++$i]
        } elseif ($args[$i] -eq "-Uninstall") {
            $Uninstall = $true
        }
    }
}

$AlwaysOn = -not $AlwaysOff

if ($Uninstall) {
    $uninstallScript = Join-Path $ScriptDir "uninstall.ps1"
    if (-not [string]::IsNullOrEmpty($ScriptDir) -and (Test-Path $uninstallScript)) {
        & $uninstallScript
    } else {
        $rawUninstall = (Invoke-RestMethod -Uri "https://raw.githubusercontent.com/samjil/agy-agent/main/uninstall.ps1" -UseBasicParsing)
        Invoke-Expression $rawUninstall
    }
    exit 0
}

Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host "  Agy Agent Installer" -ForegroundColor Cyan
Write-Host "  (Antigravity & Claude Code 전역 설치기)" -ForegroundColor Cyan
Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host ""

$isRemote = [string]::IsNullOrEmpty($ScriptDir) -or (-not (Test-Path (Join-Path $ScriptDir "samjil-delegate-agy")))

if ($isRemote) {
    # 원격 실행 모드: GitHub에서 최신 소스 다운로드
    Write-Host "[*] 원격 설치 모드로 최신 패키지 다운로드 중..." -ForegroundColor Yellow
    $zipUrl = "https://github.com/samjil/agy-agent/archive/refs/heads/main.zip"
    $tempZip = Join-Path $env:TEMP "agy-agent-main.zip"
    $tempExtract = Join-Path $env:TEMP "agy-agent-extract"

    try {
        Invoke-WebRequest -Uri $zipUrl -OutFile $tempZip -UseBasicParsing
        if (Test-Path $tempExtract) { Remove-Item -Recurse -Force $tempExtract }
        Expand-Archive -LiteralPath $tempZip -DestinationPath $tempExtract -Force

        $extractedRoot = Join-Path $tempExtract "agy-agent-main"
        if (-not (Test-Path $extractedRoot)) {
            $sub = Get-ChildItem -LiteralPath $tempExtract -Directory | Select-Object -First 1
            if ($sub) { $extractedRoot = $sub.FullName }
        }
        $SkillsSourceDir = $extractedRoot
        Write-Host "[+] 최신 패키지 다운로드 완료!" -ForegroundColor Green
    } catch {
        Write-Error "GitHub 패키지 다운로드 실패: $($_.Exception.Message)"
        exit 1
    }
} else {
    # 로컬 저장소 모드 (저장소는 소스 관리 전용)
    $SkillsSourceDir = $ScriptDir
    Write-Host "[*] 로컬 설치 소스 패키지: $SkillsSourceDir" -ForegroundColor Gray
}

$SkillsSourceDir = (Resolve-Path $SkillsSourceDir).Path

# -----------------------------------------------------------------------------
# 1. Antigravity 설정 정리 및 ~/.agents/skills 등록 보장
# -----------------------------------------------------------------------------
# 저장소 자체(clone 한 폴더)는 스킬 경로로 직접 연결하지 않으므로 skills.json에서 제거합니다.
$GeminiConfigDir = Join-Path $env:USERPROFILE ".gemini\config"
$SkillsJsonPath = Join-Path $GeminiConfigDir "skills.json"
if ($Full) {

if (-not (Test-Path $GeminiConfigDir)) {
    New-Item -ItemType Directory -Force -Path $GeminiConfigDir | Out-Null
}

$configObj = $null
if (Test-Path $SkillsJsonPath) {
    try {
        $rawJson = Get-Content -LiteralPath $SkillsJsonPath -Raw -Encoding UTF8
        if ($rawJson -and $rawJson.Trim()) {
            $configObj = $rawJson | ConvertFrom-Json
        }
    } catch {}
}

if (-not $configObj) {
    $configObj = [PSCustomObject]@{ entries = @() }
}
if (-not $configObj.entries) {
    $configObj | Add-Member -MemberType NoteProperty -Name "entries" -Value @() -Force
}

# 저장소 경로나 samjil 관련 이전 직접 참조 항목 제거
$cleanedEntries = @()
$hasAgentsSkills = $false
foreach ($entry in $configObj.entries) {
    if ($entry -and $entry.path) {
        $p = [string]$entry.path
        if ($p -eq "~/.agents/skills" -or $p -eq ((Join-Path $env:USERPROFILE ".agents\skills").Replace('\', '/'))) {
            $hasAgentsSkills = $true
            $cleanedEntries += $entry
        } elseif ($p -match "samjil" -or $p -match "github.com/samjil") {
            # 저장소 직접 연결 해제
            Write-Host "[*] Antigravity skills.json 등록 해제: $p" -ForegroundColor Gray
        } else {
            $cleanedEntries += $entry
        }
    }
}

if (-not $hasAgentsSkills) {
    $cleanedEntries += [PSCustomObject]@{ path = "~/.agents/skills" }
    Write-Host "[+] Antigravity skills.json 에 ~/.agents/skills 등록 완료" -ForegroundColor Green
}

$configObj.entries = $cleanedEntries
$jsonOutput = $configObj | ConvertTo-Json -Depth 10
# [System.Text.Encoding]::UTF8은 BOM을 함께 씁니다. 이 파일은 Antigravity(Gemini CLI)가
# 별도로 읽는 설정 파일이라, 그쪽 JSON 파서가 BOM을 벗기지 않으면 파싱이 깨질 수 있습니다.
# UTF8Encoding($false)로 BOM 없이 순수 UTF-8로만 써도 한글 등 비ASCII 문자는 그대로
# 정확하게 인코딩되므로(깨짐 방지 목적은 그대로 유지), 여기서는 BOM만 뺍니다.
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText($SkillsJsonPath, $jsonOutput, $utf8NoBom)
}   # end if ($Full): Antigravity skills.json

# -----------------------------------------------------------------------------
# 2. 에이전트 스킬 배포 (Claude Code & Antigravity AGY)
#    -> 스킬 폴더에는 순수 SKILL.md 만 배치
# -----------------------------------------------------------------------------
$ClaudeSkillsRoot = Join-Path $env:USERPROFILE ".claude\skills"
$GeminiSkillsRoot = Join-Path $env:USERPROFILE ".gemini\config\skills"
$AgentsSkillsRoot = Join-Path $env:USERPROFILE ".agents\skills"

if ($Full) {
New-Item -ItemType Directory -Force -Path $AgentsSkillsRoot | Out-Null

# 구버전 스킬 정리 (agent-handoff, agent-delegate-agy, samjil-handoff)
$legacySkills = @("agent-handoff", "agent-delegate-agy", "samjil-handoff")
foreach ($old in $legacySkills) {
    foreach ($rootDir in @($ClaudeSkillsRoot, $GeminiSkillsRoot)) {
        $oldPath = Join-Path $rootDir $old
        if (Test-Path $oldPath) {
            $item = Get-Item -LiteralPath $oldPath -Force
            if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) { cmd /c rmdir "$oldPath" 2>&1 | Out-Null }
            else { Remove-Item -Recurse -Force -LiteralPath $oldPath -ErrorAction SilentlyContinue }
        }
    }
    $aOld = Join-Path $AgentsSkillsRoot $old
    if (Test-Path $aOld) {
        Remove-Item -Recurse -Force -LiteralPath $aOld -ErrorAction SilentlyContinue
    }
}
$oldHandoffPump = Join-Path $env:USERPROFILE ".samjil\delegate-agy\scripts\sub\handoff-pump.ps1"
if (Test-Path -LiteralPath $oldHandoffPump) {
    Remove-Item -Force -LiteralPath $oldHandoffPump -ErrorAction SilentlyContinue
    if (-not (Test-Path -LiteralPath $oldHandoffPump)) {
        Write-Host "[*] 구버전 스크립트를 정리했습니다: ~/.samjil/delegate-agy/scripts/sub/handoff-pump.ps1" -ForegroundColor Green
    }
}
}   # end if ($Full): legacy skill cleanup

$targetSkills = @("samjil-delegate-agy", "samjil-git-commit")

# 대상 스킬 폴더를 ~/.agents/skills 로 가는 정션 하나로 둔다. 이미 정션이면 그대로 둔다.
# 일반 폴더면 안에 든 것을 지우지 않고 ~/.agents/skills 로 옮긴 뒤 정션으로 바꾼다 — 사용자가 직접
# 넣은 스킬도 들어 있을 수 있고, 지우면 되살릴 곳이 없다. 이 저장소가 관리하는 스킬이 겹치면
# 아래 배포 단계에서 최신본으로 덮어쓰므로 바로 비우고, 그 외 사용자 스킬이 겹칠 때만 보관한다.
function Convert-SkillsDirToJunction([string]$LinkRoot, [string]$Label) {
    New-Item -ItemType Directory -Force -Path (Split-Path $LinkRoot -Parent) | Out-Null

    if (Test-Path -LiteralPath $LinkRoot) {
        $cItem = Get-Item -LiteralPath $LinkRoot -Force
        if ($cItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) { return }

        $backupDir = "$LinkRoot.bak-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
        foreach ($child in @(Get-ChildItem -LiteralPath $LinkRoot -Force)) {
            if ($child.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
                # 예전 설치가 스킬마다 만든 정션이다. 링크만 걷고 원본(~/.agents/skills)은 둔다
                cmd /c "rmdir `"$($child.FullName)`"" 2>&1 | Out-Null
                continue
            }
            $dest = Join-Path $AgentsSkillsRoot $child.Name
            if (Test-Path -LiteralPath $dest) {
                if ($targetSkills -contains $child.Name) {
                    Remove-Item -LiteralPath $child.FullName -Recurse -Force
                } else {
                    New-Item -ItemType Directory -Force -Path $backupDir | Out-Null
                    Move-Item -LiteralPath $child.FullName -Destination (Join-Path $backupDir $child.Name) -Force
                    Write-Host "[!] ~/.agents/skills 에 같은 이름이 있어 보관만 했습니다: $($child.Name) -> $backupDir" -ForegroundColor Yellow
                }
            } else {
                Move-Item -LiteralPath $child.FullName -Destination $dest
                Write-Host "[+] ~/.agents/skills 로 옮겼습니다: $($child.Name)" -ForegroundColor Green
            }
        }
        if (@(Get-ChildItem -LiteralPath $LinkRoot -Force).Count -gt 0) {
            throw "$LinkRoot 를 비우지 못해 정션으로 바꾸지 않았습니다. 남은 항목을 확인해 주세요: $LinkRoot"
        }
        Remove-Item -LiteralPath $LinkRoot -Force
    }

    cmd /c mklink /J "$LinkRoot" "$AgentsSkillsRoot" 2>&1 | Out-Null
    $made = Get-Item -LiteralPath $LinkRoot -Force -ErrorAction SilentlyContinue
    if (-not $made -or -not ($made.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
        throw "$Label 정션을 만들지 못했습니다. 스킬은 ~/.agents/skills 에 그대로 있습니다."
    }
    Write-Host "[+] $Label 단일 정션(Junction) 연결 완료: $LinkRoot -> ~/.agents/skills" -ForegroundColor Green
}

if ($Full) {
    Convert-SkillsDirToJunction $ClaudeSkillsRoot "Claude Code"
    Convert-SkillsDirToJunction $GeminiSkillsRoot "Antigravity"
} else {
    New-Item -ItemType Directory -Force -Path $ClaudeSkillsRoot | Out-Null
}

foreach ($sName in $targetSkills) {
    $srcSkillDir = Join-Path $SkillsSourceDir $sName
    $srcSkillMd = Join-Path $srcSkillDir "SKILL.md"

    if (-not (Test-Path $srcSkillMd)) { continue }

    # (1) 공용 스킬 저장소: ~/.agents/skills/<skill-name>/
    $aDestDir = Join-Path $(if ($Full) { $AgentsSkillsRoot } else { $ClaudeSkillsRoot }) $sName
    if (Test-Path $aDestDir) {
        $subDirsToClean = @((Join-Path $aDestDir "scripts"), (Join-Path $aDestDir "viewer"), (Join-Path $aDestDir "templates"))
        foreach ($sd in $subDirsToClean) {
            if (Test-Path $sd) { Remove-Item -Recurse -Force -LiteralPath $sd -ErrorAction SilentlyContinue }
        }
    } else {
        New-Item -ItemType Directory -Force -Path $aDestDir | Out-Null
    }
    Copy-Item -Force -LiteralPath $srcSkillMd -Destination (Join-Path $aDestDir "SKILL.md")
    $srcRefs = Join-Path $srcSkillDir "references"
    if (Test-Path -LiteralPath $srcRefs) {
        $dstRefs = Join-Path $aDestDir "references"
        New-Item -ItemType Directory -Force -Path $dstRefs | Out-Null
        Copy-Item -Recurse -Force -Path (Join-Path $srcRefs "*") -Destination $dstRefs
    }
    Write-Host "[+] 공용 스킬 저장소 배치 완료: $sName (SKILL.md)" -ForegroundColor Green
}

# Antigravity 전역 부계정 자동 위임 플러그인 배치 (~/.gemini/config/plugins/samjil-delegate-sub/)
$srcAgyPlugin = Join-Path $SkillsSourceDir "runtime\delegate-agy\plugin"
if (Test-Path -LiteralPath $srcAgyPlugin -PathType Container) {
    $dstAgyPlugin = Join-Path $env:USERPROFILE ".gemini\config\plugins\samjil-delegate-sub"
    New-Item -ItemType Directory -Force -Path $dstAgyPlugin | Out-Null
    Copy-Item -Recurse -Force -Path (Join-Path $srcAgyPlugin "*") -Destination $dstAgyPlugin
    Write-Host "[+] Antigravity 전역 위임 플러그인 배치 완료: $dstAgyPlugin" -ForegroundColor Green
}
$legacyAgyRule = Join-Path $env:USERPROFILE ".gemini\config\rules\samjil-delegate-sub.md"
if (Test-Path -LiteralPath $legacyAgyRule -PathType Leaf) {
    Remove-Item -Force -LiteralPath $legacyAgyRule -ErrorAction SilentlyContinue
    Write-Host "[+] 기존 레거시 Antigravity 위임 규칙 정리: $legacyAgyRule" -ForegroundColor Green
}

# -----------------------------------------------------------------------------
# 3. 부속 도구 및 스크립트, 웹 파일 설치 (~/.samjil/)
# -----------------------------------------------------------------------------
$SamjilRoot = Join-Path $env:USERPROFILE ".samjil"
New-Item -ItemType Directory -Force -Path $SamjilRoot | Out-Null

# 3-1. 런타임 배치 (~/.samjil/delegate-agy)
$srcRuntime = Join-Path $SkillsSourceDir "runtime"
if (Test-Path $srcRuntime) {
    $srcDelegate = Join-Path $srcRuntime "delegate-agy"
    if (Test-Path $srcDelegate) {
        $destDelegate = Join-Path $SamjilRoot "delegate-agy"
        New-Item -ItemType Directory -Force -Path $destDelegate | Out-Null
        Copy-Item -Recurse -Force -Path (Join-Path $srcDelegate "*") -Destination $destDelegate
        Write-Host "[+] delegate-agy 런타임 및 스크립트 배치 완료 (~/.samjil/delegate-agy)" -ForegroundColor Green

        # 3-1a. 세션 시작 훅: 새 Claude 세션이 열릴 때 agy 워처를 창 없이 켜고 samjil-delegate-agy 스킬을 먼저 따르게 한다.
        #       Claude Code 설정을 바꾸므로 등록 전에 settings.json 을 백업한다(register-session-hook.ps1). 끄려면 uninstall.ps1.
        $regSession = Join-Path $destDelegate "scripts\sub\register-session-hook.ps1"
        $hookPresent = $false
        if (Test-Path $regSession) {
            try { $hookPresent = ((& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $regSession -Check 2>&1 | Out-String).Trim() -eq "PRESENT") } catch {}
        }
        if ((Test-Path $regSession) -and $AlwaysOff -and $hookPresent) {
            try {
                $offOut = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $regSession -Remove 2>&1 | Out-String).Trim()
                Write-Host "[+] SessionStart hook removed (-AlwaysOff): $offOut" -ForegroundColor Green
            } catch {
                Write-Warning "SessionStart hook removal failed: $_"
            }
        } elseif ((Test-Path $regSession) -and $AlwaysOn) {
            try {
                $sessOut = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $regSession 2>&1 | Out-String).Trim()
                Write-Host "[+] agy 워처 SessionStart 훅 등록: $sessOut (~/.claude/settings.json)" -ForegroundColor Green
            } catch {
                Write-Warning "agy 워처 SessionStart 훅 등록 중 오류: $_"
            }
        }

        # 3-1b. 옛 버전이 넣어 둔 "질문마다 예상 기록 강제" 훅(estimate-guard)이 settings.json 에 남아 있으면 지운다.
        #       예상 기록 장치는 없어졌다. 바꾸기 전에 settings.json 을 백업한다(remove-estimate-guard.ps1).
        $rmGuard = Join-Path $destDelegate "scripts\sub\remove-estimate-guard.ps1"
        if (Test-Path $rmGuard) {
            try {
                $guardRes = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $rmGuard 2>&1 | Out-String).Trim()
                if ($guardRes -eq "REMOVED") { Write-Host "[+] 옛 예상 기록 강제 훅 제거 (~/.claude/settings.json, 백업: settings.json.bak-*)" -ForegroundColor Green }
            } catch {
                Write-Warning "옛 예상 기록 강제 훅 제거 중 오류: $_"
            }
        }

        # 3-1c. Claude 한도 사용률 수집용 statusLine 등록: 기존 statusLine 이 없거나 우리 것(claude-statusline.js / statusline-probe.js)일 때만 등록한다.
        $regStatus = Join-Path $destDelegate "scripts\sub\register-statusline.ps1"
        if (Test-Path $regStatus) {
            try {
                $slOut = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $regStatus 2>&1 | Out-String).Trim()
                if ($slOut -in @("ADDED", "UPDATED", "UNCHANGED")) {
                    Write-Host "[+] Claude statusLine 등록: $slOut (~/.claude/settings.json)" -ForegroundColor Green
                } elseif ($slOut -eq "SKIPPED") {
                    Write-Host "[i] statusLine 이 이미 다른 설정으로 등록돼 있어 건너뜁니다 (~/.claude/settings.json)" -ForegroundColor Gray
                }
            } catch {
                Write-Warning "Claude statusLine 등록 중 오류: $_"
            }
        }
    }

    $srcViewer = Join-Path $srcRuntime "viewer"
    if (Test-Path $srcViewer) {
        $destViewer = Join-Path $SamjilRoot "viewer"
        New-Item -ItemType Directory -Force -Path $destViewer | Out-Null
        Copy-Item -Recurse -Force -Path (Join-Path $srcViewer "*") -Destination $destViewer

        # 구 Vite 빌드 해시 청크(web\assets\*) 자동 정리: 소스에 없는 구 에셋만 삭제
        $srcAssetsDir = Join-Path $srcViewer "web\assets"
        $destAssetsDir = Join-Path $destViewer "web\assets"
        if ((Test-Path -LiteralPath $srcAssetsDir -PathType Container) -and (Test-Path -LiteralPath $destAssetsDir -PathType Container)) {
            # 원격 설치는 $env:TEMP 의 짧은 8.3 이름(C:\Users\ABCDEF~1\... 같은 형태) 아래에 풀리는데 Get-ChildItem 의 FullName 은 긴 이름으로 돌아온다.
            # 길이를 경로 문자열 그대로 재면 상대 경로가 어긋나 새 에셋까지 "구 에셋"으로 지워지므로, 실제 폴더의 FullName 으로 잰다.
            $srcAssetsDir = (Get-Item -LiteralPath $srcAssetsDir).FullName
            $destAssetsDir = (Get-Item -LiteralPath $destAssetsDir).FullName
            $srcAssetRelSet = @{}
            $srcAssetsPrefixLen = $srcAssetsDir.TrimEnd('\').Length + 1
            foreach ($saf in @(Get-ChildItem -LiteralPath $srcAssetsDir -Recurse -File -ErrorAction SilentlyContinue)) {
                $srcAssetRelSet[$saf.FullName.Substring($srcAssetsPrefixLen).ToLowerInvariant()] = $true
            }
            $destAssetsPrefixLen = $destAssetsDir.TrimEnd('\').Length + 1
            foreach ($daf in @(Get-ChildItem -LiteralPath $destAssetsDir -Recurse -File -ErrorAction SilentlyContinue)) {
                $dRel = $daf.FullName.Substring($destAssetsPrefixLen).ToLowerInvariant()
                if (-not $srcAssetRelSet.ContainsKey($dRel)) {
                    Remove-Item -Force -LiteralPath $daf.FullName -ErrorAction SilentlyContinue
                }
            }
        }

        # 옛 PowerShell 뷰어 파일 및 병행 기간 v2 폴더만 명시 목록으로 정리(폴더 통째 삭제 금지)
        $oldViewerFiles = @(
            "serve-viewer.ps1",
            "sub-chat.ps1",
            "claude-sessions.ps1",
            "claude-usage.ps1",
            "watcher-health.ps1",
            "limits-estimate.ps1",
            "acp-commands-probe.ps1",
            "scan-claude-links.ps1",
            "web\app.js",
            "web\style.css"
        )
        foreach ($ovf in $oldViewerFiles) {
            $ovPath = Join-Path $destViewer $ovf
            if (Test-Path -LiteralPath $ovPath -PathType Leaf) {
                Remove-Item -Force -LiteralPath $ovPath -ErrorAction SilentlyContinue
            }
        }
        $oldViewerV2Dir = Join-Path $destViewer "v2"
        if (Test-Path -LiteralPath $oldViewerV2Dir -PathType Container) {
            Remove-Item -Recurse -Force -LiteralPath $oldViewerV2Dir -ErrorAction SilentlyContinue
        }

        Write-Host "[+] 통합 웹 뷰어 배치 완료 (~/.samjil/viewer)" -ForegroundColor Green

        # Node.js 24.15 이상 확인: 없거나 버전이 낮아도 워처·스킬 설치는 계속하고 뷰어 기동만 건너뛴다
        $nodeCmd = Get-Command node -ErrorAction SilentlyContinue
        $nodeVerText = ""
        $nodeOk = $false
        if ($nodeCmd) {
            try {
                $nodeVerText = (& $nodeCmd.Source --version 2>$null | Out-String).Trim()
                if ($nodeVerText -match '^v?(\d+)\.(\d+)\.(\d+)') {
                    $nMaj = [int]$Matches[1]
                    $nMin = [int]$Matches[2]
                    $nodeOk = ($nMaj -gt 24 -or ($nMaj -eq 24 -and $nMin -ge 15))
                }
            } catch {}
        }
        if (-not $nodeOk) {
            $foundDesc = if ($nodeVerText) { "현재 $nodeVerText" } else { "not installed" }
            Write-Host "[!] 웹 뷰어에는 Node.js 24.15 이상이 필요합니다 ($foundDesc). 워처와 스킬 설치는 계속하며 뷰어 기동만 건너뜁니다." -ForegroundColor Yellow
            Write-Host "    설치: winget install OpenJS.NodeJS.LTS" -ForegroundColor Yellow
        }
    }
}

# 3-2. 중복/구버전 스크립트 및 이전 루트 파일 정리 (~/.samjil/)
$oldRedundantFiles = @(
    (Join-Path $SamjilRoot "serve-viewer.ps1"),
    (Join-Path $SamjilRoot "serve-viewer.bat"),
    (Join-Path $SamjilRoot "serve-dashboard.bat"),
    (Join-Path $SamjilRoot "delegate-agy\scripts\start-agy.bat"),
    (Join-Path $SamjilRoot "delegate-agy\scripts\stop-agy.bat"),
    (Join-Path $SamjilRoot "delegate-agy\scripts\restart-agy.bat"),
    (Join-Path $SamjilRoot "delegate-agy\scripts\serve-dashboard.bat"),
    (Join-Path $SamjilRoot "delegate-agy\scripts\serve-report.bat"),
    (Join-Path $SamjilRoot "delegate-agy\scripts\check-and-start.ps1"),
    (Join-Path $SamjilRoot "delegate-agy\scripts\restart-agy.ps1"),
    (Join-Path $SamjilRoot "delegate-agy\scripts\stop-watchdog.ps1"),
    (Join-Path $SamjilRoot "delegate-agy\scripts\sub\agy-acp.ps1"),
    (Join-Path $SamjilRoot "delegate-agy\scripts\sub\acp-commands-probe.ps1")
)
foreach ($orf in $oldRedundantFiles) {
    if (Test-Path -LiteralPath $orf) {
        Remove-Item -Force -LiteralPath $orf -ErrorAction SilentlyContinue
    }
}
$oldRootWeb = Join-Path $SamjilRoot "web"
if (Test-Path -LiteralPath $oldRootWeb) {
    Remove-Item -Recurse -Force -LiteralPath $oldRootWeb -ErrorAction SilentlyContinue
}

# 3-4. 기존 레거시 데이터 자동 마이그레이션 (QA 로그 보존)
$oldDelegateLogs = Join-Path $SamjilRoot "samjil-delegate-agy\runtime\logs"
$newDelegateLogs = Join-Path $SamjilRoot "delegate-agy\runtime\logs"
if (Test-Path $oldDelegateLogs) {
    if (-not (Test-Path $newDelegateLogs)) {
        New-Item -ItemType Directory -Force -Path (Join-Path $SamjilRoot "delegate-agy\runtime") | Out-Null
        Copy-Item -Recurse -Force -LiteralPath $oldDelegateLogs -Destination $newDelegateLogs
        Write-Host "[*] 기존 위임 로그를 ~/.samjil/delegate-agy 로 이전했습니다" -ForegroundColor Green
    }
    Remove-Item -Recurse -Force -LiteralPath (Join-Path $SamjilRoot "samjil-delegate-agy") -ErrorAction SilentlyContinue
}

# -----------------------------------------------------------------------------
# 4. Post-install: unblock downloaded files, answer language, agy check, watcher self-test
#    (messages are ASCII on purpose)
# -----------------------------------------------------------------------------
$problems = New-Object System.Collections.ArrayList
Get-ChildItem -LiteralPath $SamjilRoot -Recurse -File -ErrorAction SilentlyContinue | ForEach-Object {
    try { Unblock-File -LiteralPath $_.FullName -ErrorAction SilentlyContinue } catch {}
}
$versionSrc = Join-Path $SkillsSourceDir "VERSION"
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
if (Test-Path -LiteralPath $versionSrc) {
    $vText = [System.IO.File]::ReadAllText($versionSrc, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF).Trim()
    if ($vText -and $vText -notmatch '\$Format') {
        [System.IO.File]::WriteAllText((Join-Path $SamjilRoot "VERSION"), $vText + "`r`n", $utf8NoBom)
    } elseif ($vText -match '\$Format') {
        try {
            $prevEap = $ErrorActionPreference
            $ErrorActionPreference = "Continue"
            try {
                $gitHash = (& git -C $SkillsSourceDir rev-parse --short HEAD 2>$null | Out-String).Trim()
                $hashOk = ($LASTEXITCODE -eq 0)
                $gitDate = (& git -C $SkillsSourceDir log -1 --format=%cs 2>$null | Out-String).Trim()
                $dateOk = ($LASTEXITCODE -eq 0)
            } finally {
                $ErrorActionPreference = $prevEap
            }
            if ($hashOk -and $dateOk -and $gitHash -match '^[0-9a-f]{7,40}$' -and $gitDate -match '^\d{4}-\d{2}-\d{2}$') {
                $semverPrefix = if ($vText -match '^(\d+\.\d+\.\d+)\s+') { $matches[1] + " " } else { "" }
                [System.IO.File]::WriteAllText((Join-Path $SamjilRoot "VERSION"), "${semverPrefix}${gitHash} ${gitDate} dev`r`n", $utf8NoBom)
            }
        } catch {}
    }
}
# 업데이트 확인 캐시를 지운다. 같은 날 다시 배포한 릴리스는 날짜가 같고 해시만 달라서, 설치 전에 받아 둔 옛 최신 버전과
# 새로 설치한 버전을 비교하면 "새 버전 있음"으로 잘못 판단한다. 지우면 다음 확인 때 GitHub 에서 바로 다시 받는다.
try { Remove-Item -LiteralPath (Join-Path $SamjilRoot "cache\update-check.json") -Force -ErrorAction SilentlyContinue } catch {}
# 원격 설치 임시 파일 정리 (VERSION 복사까지 끝낸 뒤 지운다)
if ($isRemote) {
    Remove-Item -Force $tempZip -ErrorAction SilentlyContinue
    Remove-Item -Recurse -Force $tempExtract -ErrorAction SilentlyContinue
}
if ($NoUpdateCheck) {
    if (-not (Test-Path -LiteralPath $SamjilRoot)) { New-Item -ItemType Directory -Force -Path $SamjilRoot | Out-Null }
    [System.IO.File]::WriteAllText((Join-Path $SamjilRoot "no-update-check"), "", $utf8NoBom)
    Write-Host "[+] Update check disabled (~/.samjil/no-update-check created)." -ForegroundColor Green
}

$delegateHome = Join-Path $SamjilRoot "delegate-agy"
if (Test-Path -LiteralPath $delegateHome) {
    $langFile = Join-Path $delegateHome "reply-language.txt"
    if (-not $ReplyLanguage -and (Test-Path -LiteralPath $langFile)) {
        $ReplyLanguage = ([string](@(Get-Content -LiteralPath $langFile -Encoding UTF8 -TotalCount 1)[0])).Trim()   # re-running keeps the chosen language
    }
    # "auto" (the default) follows the Windows region (format) setting at run time, so changing the PC region changes agy's answers too.
    if (-not $ReplyLanguage -or $ReplyLanguage -notmatch '^[A-Za-z][A-Za-z \-]{1,30}$') { $ReplyLanguage = "auto" }
    [System.IO.File]::WriteAllText($langFile, $ReplyLanguage + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
    $shown = $ReplyLanguage
    if ($ReplyLanguage -ieq "auto") {
        try {
            . (Join-Path $delegateHome "scripts\sub\agy-rules.ps1")
            $shown = "auto, currently " + (Get-AgyOsLanguage) + ", from the Windows region setting"
        } catch {}
    }
    Write-Host "[+] agy answers in: $shown (edit $langFile to change; write a language name such as English to fix it)" -ForegroundColor Green
    $localModelsPath = Join-Path $delegateHome "config\models.local.json"
    if (Test-Path -LiteralPath $localModelsPath -PathType Leaf) {
        try {
            $localCfgObj = ([System.IO.File]::ReadAllText($localModelsPath, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF)) | ConvertFrom-Json
            if ($localCfgObj.sub_accounts -and $localCfgObj.sub_accounts.enabled) {
                $sharedDirShow = if ($localCfgObj.sub_accounts.shared_delegate_dir) { [string]$localCfgObj.sub_accounts.shared_delegate_dir } else { "C:\ProgramData\samjil\delegate-agy" }
                Write-Host "[i] Multi-account (sub_accounts) is enabled in models.local.json. Run setup-sub-accounts.ps1 (Admin) or sync-installed.ps1 to update $sharedDirShow." -ForegroundColor Cyan
            }
        } catch {}
    }
}

$agyOk = $true
if (-not $SkipChecks) {
    $agyCmd = Get-Command agy -ErrorAction SilentlyContinue
    if (-not $agyCmd) {
        $agyOk = $false
        [void]$problems.Add("agy was not found on PATH. Install the Antigravity CLI, open a NEW terminal, run 'agy' once to sign in, then run Install.cmd again.")
    } else {
        $job = Start-Job -ScriptBlock { & agy models 2>&1 | Out-String }
        if (Wait-Job $job -Timeout 25) {
            if ((Receive-Job $job) -match "gemini") { Write-Host "[+] agy found and signed in: $($agyCmd.Source)" -ForegroundColor Green }
            else { $agyOk = $false; [void]$problems.Add("agy is installed but did not list models. Run 'agy' once in a terminal and sign in, then run Install.cmd again.") }
        } else {
            Stop-Job $job
            $agyOk = $false
            [void]$problems.Add("'agy models' did not answer within 25 seconds. Check your network and sign-in, then run Install.cmd again.")
        }
        Remove-Job $job -Force -ErrorAction SilentlyContinue
    }
}

if (-not $NoStart -and $agyOk -and (Test-Path -LiteralPath $delegateHome)) {
    $ensure = Join-Path $delegateHome "scripts\sub\ensure-agy-running.ps1"
    try {
        Start-Process -FilePath "powershell.exe" -WindowStyle Hidden -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "`"$ensure`"", "-ConfirmDelaySeconds", "0", "-StaleThresholdSeconds", "0") | Out-Null
        $watcherOk = $false
        for ($w = 0; $w -lt 10; $w++) {
            Start-Sleep -Seconds 3
            if ((& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $ensure -CheckOnly -StaleThresholdSeconds 0 2>$null | Out-String).Trim() -eq "ALIVE") { $watcherOk = $true; break }
        }
        if ($watcherOk) { Write-Host "[+] Watcher is running (ALIVE)." -ForegroundColor Green }
        else { [void]$problems.Add("The watcher did not start within 30 seconds. See $delegateHome\runtime\logs\watchdog.log") }
    } catch { [void]$problems.Add("Could not start the watcher: $_") }
}

if (-not $Full) {
    Write-Host ""
    Write-Host "==========================================================" -ForegroundColor Cyan
    if ($problems.Count -eq 0) {
        Write-Host "  Done. Open Claude Code and say:  ask agy to say hello" -ForegroundColor Green
    } else {
        Write-Host "  Installed, but one thing needs your attention:" -ForegroundColor Yellow
        foreach ($p in $problems) { Write-Host "   - $p" -ForegroundColor Yellow }
    }
    Write-Host "  Skills : ~/.claude/skills/ (samjil-delegate-agy, samjil-git-commit)" -ForegroundColor Gray
    Write-Host "  Tools  : ~/.samjil/   Remove skills and tools: Uninstall.cmd" -ForegroundColor Gray
    Write-Host "  Viewer : http://127.0.0.1:44080  (~/.samjil/viewer/serve-viewer.bat)" -ForegroundColor Gray
    if ($AlwaysOn) { Write-Host "  Mode   : always on (Claude delegates by default in every session). Switch to on-request: Install.cmd -AlwaysOff" -ForegroundColor Gray }
    else { Write-Host "  Mode   : on request (-AlwaysOff). Delegation happens when you ask. Switch back: Install.cmd" -ForegroundColor Gray }
    Write-Host "==========================================================" -ForegroundColor Cyan
}

if ($Full) {
Write-Host ""
Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host "  설치가 성공적으로 완료되었습니다!" -ForegroundColor Green
Write-Host "  [스킬 (순수 SKILL.md)]" -ForegroundColor White
Write-Host "    - Claude Code        : ~/.claude/skills/ -> ~/.agents/skills/ (단일 정션)" -ForegroundColor Gray
Write-Host "    - Antigravity Skills : ~/.gemini/config/skills/ -> ~/.agents/skills/ (단일 정션, skills.json 연동)" -ForegroundColor Gray
Write-Host "  [도구 및 웹 파일 (~/.samjil)]" -ForegroundColor White
Write-Host "    - 통합 웹 뷰어 실행 : ~/.samjil/viewer/serve-viewer.bat (http://127.0.0.1:44080, Node.js 24.15 이상 필요)" -ForegroundColor Cyan
Write-Host "      (브라우저에서 대시보드 · 에이전트 위임 · 실측 통계 열람)" -ForegroundColor Gray
Write-Host "      (창·브라우저 탭 없이 백그라운드로 켜기: ~/.samjil/viewer/ensure-viewer-running.ps1 또는 더블클릭 start-viewer-hidden.vbs — 워처도 함께 켜짐, 끄기는 -Stop)" -ForegroundColor Gray
Write-Host "    - 위임 워처 시작/재시작 : ~/.samjil/delegate-agy/scripts/start-agy.ps1" -ForegroundColor Gray
Write-Host "      (창 없이 시작하려면 -Hidden)" -ForegroundColor Gray
Write-Host "    - 위임 워처 안전 중지   : ~/.samjil/delegate-agy/scripts/stop-agy.ps1" -ForegroundColor Gray
Write-Host "    - 멀티 계정 부계정 풀  : ~/.samjil/delegate-agy/scripts/setup-sub-accounts.ps1 (관리자 최초 1회) · switch-sub-agy.ps1" -ForegroundColor Gray
Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host ""
}   # end if ($Full): original summary
