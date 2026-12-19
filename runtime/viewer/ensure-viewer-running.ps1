# ensure-viewer-running.ps1
# 통합 뷰어(server.mjs)가 꺼져 있으면 콘솔 창도 브라우저 탭도 없이 백그라운드로 켭니다. 이미 떠 있으면 아무것도 하지 않습니다.
# 뷰어는 켜질 때 agy 워처도 창 없이 함께 켭니다(manual_stop.flag 가 있으면 켜지 않음). 그래서 agy 위임을 쓰려고 "뷰어와 워처가 둘 다 꺼져 있을 때"는
# 이 스크립트 하나로 둘 다 백그라운드에서 켜집니다.
#
# 사용법:
#   .\ensure-viewer-running.ps1                  # 꺼져 있으면 창 없이 켜고, 응답할 때까지 기다림
#   .\ensure-viewer-running.ps1 -CheckOnly       # 켜지 않고 상태만 출력
#   .\ensure-viewer-running.ps1 -Stop            # 창 없이 떠 있는 뷰어를 종료(창이 없어서 Ctrl+C 로 끌 수 없으므로). -Port 의 뷰어만 끕니다
#   .\ensure-viewer-running.ps1 -Port 9000       # 포트 지정(기본 44080)
#
# 출력과 종료 코드:
#   ALIVE   (0)  이미 떠 있음(켜지 않음)           DEAD    (1)  꺼져 있음(-CheckOnly)
#   STARTED (0)  방금 켰고 응답함                  FAILED  (1)  켰지만 제한 시간 안에 응답하지 않음
#   STOPPED (0)  -Stop 으로 종료함                 NONE    (0)  -Stop 인데 떠 있는 뷰어가 없음
#
# 창이 뜨지 않게 하는 방법: WScript.Shell.Run(명령, 0)으로 숨김 실행합니다(콘솔 창을 만들지 않음). 실패하면 Start-Process -WindowStyle Hidden 으로 대체합니다.

param(
    [int]$Port = 44080,
    [switch]$CheckOnly = $false,
    [switch]$Stop = $false,
    [int]$WaitSeconds = 30,
    # 뷰어 명령줄 뒤에 그대로 덧붙일 인자 문자열(시험에서 -NoAgent -DataDir "C:\x" 또는 --no-agent --data-dir "C:\x" 처럼 줄 때 씁니다).
    # 한 문자열로 받는 이유: powershell.exe -File 로 부르면 배열이 여러 인자로 쪼개져 -NoAgent 같은 값이 이 스크립트의 매개변수로 읽힙니다.
    [string]$ViewerArgs = ""
)

$DefaultViewerPort = 44080
$LegacyViewerPort = 8787
$ViewerScript = Join-Path $PSScriptRoot "server.mjs"

# 테스트용 폴링 간격(ms) 환경변수 SAMJIL_TEST_VIEWER_POLL_MS 를 읽는다. 미설정이면 0.
function Get-EnsureViewerTestMs {
    $raw = [Environment]::GetEnvironmentVariable("SAMJIL_TEST_VIEWER_POLL_MS")
    if ($raw -match '^\d+$') {
        $v = [int]$raw
        if ($v -gt 0) { return $v }
    }
    return 0
}

# Node.js 24.15 이상이 PATH 에 있는지 확인한다.
function Test-ViewerNodeRuntime {
    $nodeCmd = Get-Command node -ErrorAction SilentlyContinue
    if (-not $nodeCmd) {
        return @{ Ok = $false; Version = "" }
    }
    $verText = ""
    $prevPref = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $verText = (& $nodeCmd.Source --version 2>$null | Out-String).Trim()
    } catch {
        $verText = ""
    } finally {
        $ErrorActionPreference = $prevPref
    }
    if ($verText -match '^v?(\d+)\.(\d+)\.(\d+)') {
        $major = [int]$Matches[1]
        $minor = [int]$Matches[2]
        $ok = ($major -gt 24 -or ($major -eq 24 -and $minor -ge 15))
        return @{ Ok = $ok; Version = $verText }
    }
    return @{ Ok = $false; Version = $verText }
}

# 옛 PowerShell 뷰어 식 인자(-DataDir "C:\x" -NoAgent 등)를 Node 서버 인자(--data-dir "C:\x" --no-agent 등)로 바꾼다.
function ConvertTo-ViewerNodeArgs([string]$ViewerArgs) {
    if ([string]::IsNullOrWhiteSpace($ViewerArgs)) { return "" }
    $tokens = @([regex]::Matches($ViewerArgs, '"(?:[^"\\]|\\.)*"|\S+') | ForEach-Object { $_.Value })
    $out = New-Object System.Collections.ArrayList
    $valueMap = @{
        "-datadir"              = "--data-dir"
        "-runtimedir"           = "--runtime-dir"
        "-webdir"               = "--web-dir"
        "-claudeprojectsdir"    = "--claude-projects-dir"
        "-agyappdir"            = "--agy-app-dir"
        "-watchercheckseconds"  = "--watcher-check-seconds"
        "-idlegcseconds"        = "--idle-gc-seconds"
    }
    for ($i = 0; $i -lt $tokens.Count; $i++) {
        $tok = $tokens[$i]
        $lower = $tok.ToLowerInvariant()
        if ($lower -eq "-noagent") {
            [void]$out.Add("--no-agent")
        } elseif ($lower -eq "-nobrowser") {
            continue
        } elseif ($valueMap.ContainsKey($lower)) {
            [void]$out.Add($valueMap[$lower])
            if (($i + 1) -lt $tokens.Count) {
                $i++
                [void]$out.Add($tokens[$i])
            }
        } else {
            [void]$out.Add($tok)
        }
    }
    return ($out -join " ")
}

# 이 주소가 우리 뷰어인지 확인한다: /api/v2/status 가 JSON 으로 응답하고 watcherAlive 항목이 있어야 한다(다른 프로그램이 같은 포트를 쓰는 경우를 거른다).
function Test-ViewerAlive([int]$Port) {
    try {
        $r = Invoke-WebRequest -UseBasicParsing -Uri ("http://127.0.0.1:{0}/api/v2/status" -f $Port) -TimeoutSec 3 -ErrorAction Stop
        if ($r.StatusCode -ne 200) { return $false }
        $j = $r.Content | ConvertFrom-Json -ErrorAction Stop
        return ($null -ne $j.PSObject.Properties["watcherAlive"])
    } catch { return $false }
}

# 뷰어를 창 없이 띄우는 명령줄(Node --expose-gc).
function Get-ViewerLaunchCommand([string]$ViewerScript, [int]$Port, [string]$ViewerArgs = "") {
    $q = [char]34
    $cmd = "node --expose-gc $q$ViewerScript$q --port $Port"
    $mapped = ConvertTo-ViewerNodeArgs $ViewerArgs
    if ($mapped) { $cmd += " " + $mapped }
    return $cmd
}

function Start-ViewerHidden([string]$ViewerScript, [int]$Port, [string]$ViewerArgs = "") {
    $cmd = Get-ViewerLaunchCommand $ViewerScript $Port $ViewerArgs
    try {
        $sh = New-Object -ComObject WScript.Shell
        [void]$sh.Run($cmd, 0, $false)   # 0 = 창을 만들지 않음
        return $true
    } catch {
        try {
            $mapped = ConvertTo-ViewerNodeArgs $ViewerArgs
            $nodeArgs = "--expose-gc `"$ViewerScript`" --port $Port"
            if ($mapped) { $nodeArgs += " " + $mapped }
            Start-Process -FilePath "node" -WindowStyle Hidden -ArgumentList $nodeArgs | Out-Null
            return $true
        } catch { return $false }
    }
}

# 명령줄이 이 포트의 뷰어를 가리키는지. 포트를 따로 주지 않고 켠 뷰어는 기본 포트($DefaultViewerPort)의 것이다.
function Test-ViewerCommandLineForPort([string]$CommandLine, [int]$Port) {
    if (-not $CommandLine) { return $false }
    if ($CommandLine -match '(?:--port|-Port)[\s=]+(\d+)') { return ([int]$Matches[1] -eq $Port) }
    return ($Port -eq $DefaultViewerPort)
}

# node.exe 명령줄이 우리 뷰어인지 판별한다(--port 미지정 기본 포트 매칭 시 타 프로젝트의 node server.mjs 오종료 방지).
function Test-ViewerNodeProcess([string]$CommandLine) {
    if (-not $CommandLine -or $CommandLine -notmatch 'server\.mjs') { return $false }
    if ($CommandLine -match '(?:--port|-Port)[\s=]+\d+') { return $true }
    if ($CommandLine -match '(?:^|\s)--expose-gc(?:\s|$)') { return $true }
    if ($ViewerScript -and $CommandLine.IndexOf($ViewerScript, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { return $true }
    if ($CommandLine -match '(?i)[\\/]viewer[\\/]server\.mjs') { return $true }
    return $false
}

# 이 설치 위치의 server.mjs($ScriptPath 전체 경로)를 옛 기본 포트($LegacyViewerPort)로 돌리는 node 명령줄인지 판별한다.
# 다른 폴더의 뷰어 · 다른 프로그램 · 다른 포트로 일부러 켠 뷰어는 매칭하지 않는다.
function Test-LegacyViewerCommandLine([string]$CommandLine, [string]$ScriptPath = $ViewerScript) {
    if (-not $CommandLine -or -not $ScriptPath) { return $false }
    $idx = $CommandLine.IndexOf($ScriptPath, [System.StringComparison]::OrdinalIgnoreCase)
    if ($idx -lt 0) { return $false }
    if ($idx -gt 0) {
        $prevCh = $CommandLine[$idx - 1]
        if ($prevCh -ne '"' -and $prevCh -ne "'" -and -not [char]::IsWhiteSpace($prevCh)) { return $false }
    }
    $afterIdx = $idx + $ScriptPath.Length
    if ($afterIdx -lt $CommandLine.Length) {
        $nextCh = $CommandLine[$afterIdx]
        if ($nextCh -ne '"' -and $nextCh -ne "'" -and -not [char]::IsWhiteSpace($nextCh)) { return $false }
    }
    return ($CommandLine -match '(?:--port|-Port)[\s=]+(\d+)' -and [int]$Matches[1] -eq $LegacyViewerPort)
}

# 대상 포트가 기본 포트일 때만 이 설치 위치의 server.mjs 를 옛 포트($LegacyViewerPort)로 돌리는 node 프로세스를 찾는다.
function Get-LegacyViewerProcesses([int]$Port, [string]$ScriptPath = $ViewerScript) {
    if ($Port -ne $DefaultViewerPort) { return @() }
    return @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
        $_.ProcessId -ne $PID -and $_.Name -eq 'node.exe' -and $_.CommandLine -and
        (Test-LegacyViewerCommandLine $_.CommandLine $ScriptPath)
    })
}

# 기본 포트 이전 정리: 같은 설치 위치의 옛 포트($LegacyViewerPort) 뷰어 node 프로세스를 종료한다.
function Stop-LegacyViewerProcesses([int]$Port, [string]$ScriptPath = $ViewerScript) {
    $legacy = @(Get-LegacyViewerProcesses $Port $ScriptPath)
    foreach ($p in $legacy) { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue }
    return $legacy.Count
}

# 이 포트의 뷰어 프로세스(node server.mjs, 교체 중 옛 powershell serve-viewer.ps1, cmd serve-viewer.bat)를 찾는다.
# 대상 포트가 기본 포트이면 이 설치 위치의 server.mjs 를 옛 포트($LegacyViewerPort)로 돌리는 node 프로세스도 함께 찾는다.
# 다른 폴더의 뷰어 · 다른 프로그램 · 다른 포트의 뷰어는 건드리지 않는다.
function Get-ViewerProcesses([int]$Port) {
    return @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
        $_.ProcessId -ne $PID -and $_.CommandLine -and (
            (
                (
                    ($_.Name -eq 'node.exe' -and (Test-ViewerNodeProcess $_.CommandLine)) -or
                    ($_.Name -eq 'powershell.exe' -and $_.CommandLine -match 'serve-viewer\.ps1') -or
                    ($_.Name -eq 'cmd.exe' -and $_.CommandLine -match 'serve-viewer\.bat')
                ) -and (Test-ViewerCommandLineForPort $_.CommandLine $Port)
            ) -or (
                $Port -eq $DefaultViewerPort -and $_.Name -eq 'node.exe' -and (Test-LegacyViewerCommandLine $_.CommandLine)
            )
        )
    })
}

# ---- 본체: 인자 없이 dot-source 하면 함수만 정의합니다(시험용). 점(.)으로 불렀는지는 InvocationName 으로 구분합니다. ----
if ($MyInvocation.InvocationName -ne '.') {
    if ($Stop) {
        $procs = @(Get-ViewerProcesses $Port)   # 뷰어가 하나뿐이면 함수가 배열을 풀어 돌려주므로 배열로 받는다
        if ($procs.Count -eq 0) { Write-Output "NONE"; exit 0 }
        foreach ($p in $procs) { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue }
        $tMs = Get-EnsureViewerTestMs
        if ($tMs -gt 0) { Start-Sleep -Milliseconds $tMs } else { Start-Sleep -Seconds 1 }
        Write-Output "STOPPED"
        exit 0
    }

    if (Test-ViewerAlive $Port) {
        # 기본 포트 기동 시 이미 새 뷰어가 떠 있으면, 같은 설치 위치의 옛 포트 뷰어만 정리한다(-CheckOnly 는 아무것도 끄지 않음).
        if (-not $CheckOnly) { [void](Stop-LegacyViewerProcesses $Port) }
        Write-Output "ALIVE"
        exit 0
    }
    if ($CheckOnly) { Write-Output "DEAD"; exit 1 }

    $nodeCheck = Test-ViewerNodeRuntime
    if (-not $nodeCheck.Ok) {
        Write-Output "FAILED"
        [Console]::Error.WriteLine("Node.js 24.15 이상이 필요합니다: winget install OpenJS.NodeJS.LTS")
        exit 1
    }

    if (-not (Test-Path -LiteralPath $ViewerScript)) {
        Write-Output "FAILED"
        [Console]::Error.WriteLine("server.mjs 을 찾지 못했습니다: $ViewerScript")
        exit 1
    }
    if (-not (Start-ViewerHidden $ViewerScript $Port $ViewerArgs)) {
        Write-Output "FAILED"
        [Console]::Error.WriteLine("뷰어를 숨김 실행하지 못했습니다.")
        exit 1
    }
    $tMs = Get-EnsureViewerTestMs
    $pollMs = if ($tMs -gt 0) { $tMs } else { 500 }
    $maxTries = [Math]::Max(1, [int][Math]::Ceiling(($WaitSeconds * 1000) / [double]$pollMs))
    for ($i = 0; $i -lt $maxTries; $i++) {
        Start-Sleep -Milliseconds $pollMs
        if (Test-ViewerAlive $Port) {
            # 새 뷰어가 응답한 뒤에 같은 설치 위치의 옛 포트 뷰어를 끈다.
            [void](Stop-LegacyViewerProcesses $Port)
            Write-Output "STARTED"
            exit 0
        }
    }
    Write-Output "FAILED"
    [Console]::Error.WriteLine("뷰어를 켰지만 ${WaitSeconds}초 안에 http://127.0.0.1:$Port 가 응답하지 않았습니다.")
    exit 1
}
