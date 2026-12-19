# sub-supervisor.ps1 — 부계정 Windows 계정별 작업 스케줄러 감시 래퍼(Supervisor loop).
# 예약 작업(LogonType=Password)이 이 래퍼를 띄우며, 비관리자인 주 계정 사용자는 pause.flag · restart.signal 로 재시작·일시정지를 제어한다.

param(
    [Parameter(Mandatory = $true)][string]$SubSlot,
    [string]$BridgeDir = "",
    [string]$WatcherPath = "",
    [int]$PollSeconds = 2,
    [switch]$Once
)

$ErrorActionPreference = "Stop"

$bridgeLib = Join-Path $PSScriptRoot "agy-sub-bridge.ps1"
if (-not (Test-Path -LiteralPath $bridgeLib)) { $bridgeLib = Join-Path (Split-Path $PSScriptRoot -Parent) "agy-sub-bridge.ps1" }
. $bridgeLib

$bridgeRoot = if (-not [string]::IsNullOrWhiteSpace($BridgeDir)) { $BridgeDir.Trim() } else { Get-AgySubBridgeRoot $null }
$layout = Get-AgySubSlotLayout $bridgeRoot $SubSlot
Initialize-AgySubSlotDirectories $layout | Out-Null

$modelsLib = Join-Path $PSScriptRoot "agy-models.ps1"
if (-not (Test-Path -LiteralPath $modelsLib)) { $modelsLib = Join-Path (Split-Path $PSScriptRoot -Parent) "agy-models.ps1" }
$cfgDirSup = Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) "config"
if ((Test-Path -LiteralPath $modelsLib -PathType Leaf) -and (Test-Path -LiteralPath $cfgDirSup -PathType Container)) {
    try {
        . $modelsLib
        $supCfg = Get-AgyModelConfig $cfgDirSup
        if ($supCfg -and $supCfg.SubAccounts -and $supCfg.SubAccounts.AgyBinDir) {
            $bDir = [string]$supCfg.SubAccounts.AgyBinDir
            if ((Test-Path -LiteralPath $bDir -PathType Container) -and ($env:PATH -notlike "*$bDir*")) {
                $env:PATH = "$bDir;$env:PATH"
            }
        }
    } catch {}
}

if (-not $WatcherPath) {
    $WatcherPath = Join-Path $PSScriptRoot "watch-agy.ps1"
    if (-not (Test-Path -LiteralPath $WatcherPath)) {
        $WatcherPath = Join-Path (Split-Path $PSScriptRoot -Parent) "watch-agy.ps1"
    }
}
if (-not (Test-Path -LiteralPath $WatcherPath -PathType Leaf)) {
    throw "부계정 워처 스크립트를 찾을 수 없습니다: $WatcherPath"
}

$stopFlag = Join-Path $layout.StatusDir "stop.flag"
$waitSleepMs = [Math]::Max(500, [Math]::Min(2000, $PollSeconds * 1000))
$idlePollMs = $waitSleepMs

function ConvertTo-SupervisorArg([string]$Arg) {
    if ($null -eq $Arg) { return '""' }
    if ($Arg.Length -gt 0 -and $Arg -notmatch '[\s"]') { return $Arg }
    return ('"' + ($Arg -replace '(\\*)"', '$1$1\"') + '"')
}

$script:LastLaunchUtc = [datetime]::MinValue
$script:LastSupHbUtc = [datetime]::MinValue
function Write-SupervisorHeartbeat {
    $now = [datetime]::UtcNow
    if (($now - $script:LastSupHbUtc).TotalSeconds -lt 10) { return }
    $script:LastSupHbUtc = $now
    try { [System.IO.File]::WriteAllText($layout.SupervisorHeartbeatFile, $now.ToString("o")) } catch {}
}
function Write-SupervisorLog([string]$Text) {
    try {
        $lp = Join-Path $layout.StatusDir "sub-supervisor.log"
        if ((Test-Path -LiteralPath $lp -PathType Leaf) -and (Get-Item -LiteralPath $lp).Length -gt 204800) { Remove-Item -LiteralPath $lp -Force -ErrorAction SilentlyContinue }
        [System.IO.File]::AppendAllText($lp, ("[{0}] {1}`r`n" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Text), (New-Object System.Text.UTF8Encoding($false)))
    } catch {}
}

$script:LastAuthStatusUtc = [datetime]::MinValue
# 로그인 상태 파일(auth-status.json)을 갱신한다. -Force 가 아니면 30분에 한 번만. 실패해도 감시 래퍼는 멈추지 않는다.
function Update-SubAuthStatus([switch]$Force) {
    try {
        $now = [datetime]::UtcNow
        if (-not $Force -and ($now - $script:LastAuthStatusUtc).TotalMinutes -lt 30) { return }
        $script:LastAuthStatusUtc = $now
        [void](Write-AgySubAuthStatus $layout)
    } catch {}
}

$script:PausedQuotaStamp = ""
$script:PausedQuotaProc = $null
# 꺼짐(pause.flag) 동안에도 로그인된 계정이면 quota-refresh.signal 을 받아 한도만 한 번 잰다. 워처는 띄우지 않는다.
# 로그아웃(auth_required · signed_in=false)이면 신호를 그대로 두어 켜질 때 원래 흐름(깨움)에 맡긴다.
function Invoke-PausedQuotaRefresh {
    $sig = [string]$layout.QuotaRefreshSignal
    if (-not [System.IO.File]::Exists($sig)) { $script:PausedQuotaStamp = ""; return }
    $item = Get-Item -LiteralPath $sig -ErrorAction SilentlyContinue
    if ($null -eq $item) { return }
    $stamp = "{0}|{1}" -f $item.Length, $item.LastWriteTimeUtc.Ticks
    if ($stamp -eq $script:PausedQuotaStamp) { return }
    if ($null -ne $script:PausedQuotaProc) {
        $running = $false
        try { $running = -not $script:PausedQuotaProc.HasExited } catch {}
        if ($running) { return }
        try { $script:PausedQuotaProc.Dispose() } catch {}
        $script:PausedQuotaProc = $null
    }
    $state = Read-BridgeJson $layout.StateFile
    if ($null -ne $state -and [bool](Get-AgySubObjProp $state "auth_required" $false)) { return }
    $auth = Read-BridgeJson (Join-Path $layout.StatusDir "auth-status.json")
    if ($null -ne $auth -and -not [bool](Get-AgySubObjProp $auth "signed_in" $true)) { return }

    $workerPath = Join-Path $PSScriptRoot "agy-task-worker.ps1"
    if (-not (Test-Path -LiteralPath $workerPath -PathType Leaf)) { return }
    $usageArgs = @(
        "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $workerPath,
        "-SubSlot", $layout.SlotId,
        "-SubBridgeDir", $bridgeRoot,
        "-SubUsageTaskId", ("paused_" + [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()),
        "-SubUsageSlotFile", $layout.QuotaFile
    )
    try {
        $qpsi = New-Object System.Diagnostics.ProcessStartInfo
        $qpsi.FileName = "powershell.exe"
        $qpsi.Arguments = (@($usageArgs | ForEach-Object { ConvertTo-SupervisorArg ([string]$_) }) -join ' ')
        $qpsi.UseShellExecute = $false
        $qpsi.CreateNoWindow = $true
        $qpsi.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden
        $qpsi.WorkingDirectory = [string]$layout.SlotRoot
        $script:PausedQuotaProc = [System.Diagnostics.Process]::Start($qpsi)
        Write-SupervisorLog "꺼짐 상태에서 quota-refresh.signal 감지 -> 한도만 측정"
    } catch {
        Write-SupervisorLog ("꺼짐 상태 한도 측정 시작 실패: " + $_.Exception.Message)
    }
    try {
        Remove-Item -LiteralPath $sig -Force -ErrorAction Stop
        $script:PausedQuotaStamp = ""
    } catch {
        # 지우지 못하면 같은 신호로 다시 재지 않게 표시만 남긴다.
        $script:PausedQuotaStamp = $stamp
    }
}

Write-SupervisorHeartbeat
$script:InitialAuthWaitChecked = $false
Update-SubAuthStatus -Force

while ($true) {
    if (Test-Path -LiteralPath $stopFlag) { break }

    while (Test-Path -LiteralPath $layout.PauseFlag) {
        if (Test-Path -LiteralPath $stopFlag) { break }
        Write-SupervisorHeartbeat
        Update-SubAuthStatus
        Invoke-PausedQuotaRefresh
        Start-Sleep -Milliseconds $waitSleepMs
    }
    if (Test-Path -LiteralPath $stopFlag) { break }

    if (-not $script:InitialAuthWaitChecked) {
        $script:InitialAuthWaitChecked = $true
        $initState = Read-BridgeJson $layout.StateFile
        $initAuthReq = ($null -ne $initState -and [bool](Get-AgySubObjProp $initState "auth_required" $false))
        if ($initAuthReq) {
            $initWake = Get-AgySubSupervisorWakeReason $layout $script:LastLaunchUtc
            if (-not $initWake) {
                if (([string](Get-AgySubObjProp $initState "watcher_state" "")) -ne "idle_stopped") {
                    try { [void](Set-AgySubSlotWatcherState $bridgeRoot $layout.SlotId "idle_stopped") } catch {}
                }
                Write-SupervisorLog "기동 시 로그아웃 상태(auth_required=true) 확인 -> 워처 미기동 대기 진입"
                $wakeReason = ""
                while ($true) {
                    if (Test-Path -LiteralPath $stopFlag) { break }
                    Write-SupervisorHeartbeat
                    Update-SubAuthStatus
                    if (-not (Test-Path -LiteralPath $layout.PauseFlag)) {
                        $wakeReason = Get-AgySubSupervisorWakeReason $layout $script:LastLaunchUtc
                        if ($wakeReason) { break }
                    }
                    Start-Sleep -Milliseconds $idlePollMs
                }
                if (Test-Path -LiteralPath $stopFlag) { break }
                if ($wakeReason -eq "restart") { try { Remove-Item -LiteralPath $layout.RestartSignal -Force -ErrorAction Stop } catch {} }
                Write-SupervisorLog "깨움: $wakeReason"
                if ($wakeReason -eq "refresh" -or $wakeReason -eq "restart") { Update-SubAuthStatus -Force }
            }
        }
    }

    $childArgs = @(
        "-NoProfile", "-ExecutionPolicy", "Bypass",
        "-File", $WatcherPath,
        "-SubSlot", $layout.SlotId,
        "-SubBridgeDir", $bridgeRoot,
        "-PollSeconds", ([string]$PollSeconds)
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = "powershell.exe"
    $psi.Arguments = (@($childArgs | ForEach-Object { ConvertTo-SupervisorArg ([string]$_) }) -join ' ')
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden

    $proc = $null
    $exitCode = 0
    try {
        $script:LastLaunchUtc = [datetime]::UtcNow
        $proc = [System.Diagnostics.Process]::Start($psi)
        while (-not $proc.WaitForExit(1000)) {
            Write-SupervisorHeartbeat
            if (Test-Path -LiteralPath $stopFlag) {
                try { & taskkill /PID $proc.Id /T /F 2>$null | Out-Null } catch {}
                try { $null = $proc.WaitForExit(3000) } catch {}
                break
            }
        }
        $proc.Refresh()
        if ($proc.HasExited) { $exitCode = [int]$proc.ExitCode }
    } finally {
        if ($proc) { try { $proc.Dispose() } catch {} }
    }

    if (Test-Path -LiteralPath $stopFlag) { break }
    if ($exitCode -eq 42) {
        # restart.signal 정상 재시작 요청: 바로 새 워처를 띄운다
        Start-Sleep -Milliseconds 200
        continue
    }
    if ($exitCode -eq 43) {
        # 유휴 종료: 일이 생기면(inbox · 신호) 다시 띄운다. 종료 직후 바로 한 번 확인하므로 종료 중에 도착한 작업을 놓치지 않는다.
        $wakeReason = ""
        while ($true) {
            if (Test-Path -LiteralPath $stopFlag) { break }
            Write-SupervisorHeartbeat
            Update-SubAuthStatus
            if (-not (Test-Path -LiteralPath $layout.PauseFlag)) {
                $wakeReason = Get-AgySubSupervisorWakeReason $layout $script:LastLaunchUtc
                if ($wakeReason) { break }
            } else {
                Invoke-PausedQuotaRefresh
            }
            Start-Sleep -Milliseconds $idlePollMs
        }
        if (Test-Path -LiteralPath $stopFlag) { break }
        if ($wakeReason -eq "restart") { try { Remove-Item -LiteralPath $layout.RestartSignal -Force -ErrorAction Stop } catch {} }
        Write-SupervisorLog "깨움: $wakeReason"
        if ($wakeReason -eq "refresh" -or $wakeReason -eq "restart") { Update-SubAuthStatus -Force }
        continue
    }
    if ($Once) { break }
    Start-Sleep -Seconds 2
}

exit 0
