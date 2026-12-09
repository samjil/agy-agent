# acp-commands-probe.ps1
# 백그라운드에서 agy acp 의 available_commands_update 를 조회해 캐시 파일에 원자 기록한다.
# 이름 있는 뮤텍스("Local\SamjilAcpCommandsProbe")로 동시에 하나만 실행된다.

param(
    [Parameter(Mandatory = $true)][string]$CachePath,
    [Parameter(Mandatory = $true)][string]$AgyExe,
    [string]$Arguments = "acp --dangerously-skip-permissions",
    [int]$TimeoutSec = 20
)

$ErrorActionPreference = "Stop"
try {
    $OutputEncoding = [System.Text.Encoding]::UTF8
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
} catch {}

$createdNew = $false
$mutex = $null
$acquired = $false

try {
    $mutex = New-Object System.Threading.Mutex($false, "Local\SamjilAcpCommandsProbe", [ref]$createdNew)
    try {
        $acquired = $mutex.WaitOne(0)
    } catch [System.Threading.AbandonedMutexException] {
        $acquired = $true
    }
    if (-not $acquired) {
        exit 0
    }

    $acpCands = @(
        (Join-Path $PSScriptRoot "agy-acp.ps1"),
        (Join-Path $env:USERPROFILE ".samjil\delegate-agy\scripts\sub\agy-acp.ps1")
    )
    $acpFile = $acpCands | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Leaf) } | Select-Object -First 1
    if (-not $acpFile) {
        exit 1
    }
    . $acpFile

    $stamp = ""
    $agyVer = ""
    if ($AgyExe -and (Test-Path -LiteralPath $AgyExe -PathType Leaf)) {
        try {
            $fi = Get-Item -LiteralPath $AgyExe -ErrorAction Stop
            $stamp = "{0}|{1}" -f $fi.Length, $fi.LastWriteTimeUtc.Ticks
        } catch {}
        try {
            $fvi = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($AgyExe)
            if ($fvi -and -not [string]::IsNullOrWhiteSpace($fvi.ProductVersion)) {
                $agyVer = $fvi.ProductVersion.Trim()
            }
        } catch {}
    }

    $res = Get-AgyAcpCommandList -FilePath $AgyExe -Arguments $Arguments -TimeoutSec $TimeoutSec
    $payload = [ordered]@{
        agy_exe_stamp = $stamp
        agy_version   = $agyVer
        updated_at    = [datetime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
        ok            = [bool]$res.Ok
        commands      = @($res.Commands)
    }

    $json = ConvertTo-Json -InputObject $payload -Depth 6 -Compress
    $dir = Split-Path -Path $CachePath -Parent
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        [void][System.IO.Directory]::CreateDirectory($dir)
    }

    $tmp = "{0}.{1}.{2}.tmp" -f $CachePath, $PID, ([Guid]::NewGuid().ToString("N"))
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    try {
        [System.IO.File]::WriteAllText($tmp, $json, $utf8NoBom)
        for ($i = 0; $i -lt 4; $i++) {
            try {
                if (Test-Path -LiteralPath $CachePath -PathType Leaf) {
                    [System.IO.File]::Replace($tmp, $CachePath, [NullString]::Value, $true)
                } else {
                    [System.IO.File]::Move($tmp, $CachePath)
                }
                break
            } catch [System.IO.IOException] {
                if ($i -ge 3) { throw }
                Start-Sleep -Milliseconds 30
            }
        }
    } finally {
        if (Test-Path -LiteralPath $tmp -PathType Leaf) {
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        }
    }
} finally {
    if ($acquired -and $mutex) {
        try { $mutex.ReleaseMutex() } catch {}
    }
    if ($mutex) {
        try { $mutex.Dispose() } catch {}
    }
}
