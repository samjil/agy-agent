# install-gemini-cli.ps1
# Google gemini-api CLI(API 위임 에이전트)를 고정 버전 · 해시 확인으로 <InstallRoot>\delegate-agy\bin 에 설치합니다.
# 내려받은 실행 파일은 실행하지 않고, PATH 도 건드리지 않습니다.
# 시험용: AGY_TEST_GEMINI_CLI_ZIP(로컬 zip 경로) / AGY_TEST_GEMINI_CLI_SHA256(기대 해시) 가 있으면 내려받지 않고 그 zip 을 씁니다.
param(
    [string]$InstallRoot = "",
    [switch]$Json
)

$ErrorActionPreference = "Stop"
$script:CliVersion = "v0.7.0"
$script:CliTable = @{
    "x86_64" = @{
        Url    = "https://github.com/google-gemini/gemini-api-cli/releases/download/v0.7.0/gemini-api_Windows_x86_64.zip"
        Sha256 = "fe1e33bfb6b250c3ecac7b2366e14ad2110195b46a1dd8a61e2680f1f531e309"
    }
    "arm64"  = @{
        Url    = "https://github.com/google-gemini/gemini-api-cli/releases/download/v0.7.0/gemini-api_Windows_arm64.zip"
        Sha256 = "cde331b2ca216d0ed4e4016ac222c7f27fe9f44dff80e751c672e494b8777741"
    }
}

function Get-SamjilDefaultInstallRoot([string]$InstallRoot = "") {
    if ($InstallRoot) { return $InstallRoot }
    if ($env:SAMJIL_INSTALL_ROOT) { return $env:SAMJIL_INSTALL_ROOT }
    $home_ = if ($env:USERPROFILE) { $env:USERPROFILE } else { $HOME }
    return (Join-Path $home_ ".samjil")
}

function Get-CliArch {
    $arch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
    if ($arch -and $arch.ToUpperInvariant() -eq "ARM64") { return "arm64" }
    return "x86_64"
}

function Write-Result([bool]$Ok, [string]$Path, [string]$Message) {
    if ($Json) {
        $obj = [ordered]@{ ok = $Ok; version = $script:CliVersion; path = $Path; message = $Message }
        Write-Output ($obj | ConvertTo-Json -Compress)
    } else {
        if ($Ok) { Write-Host $Message } else { Write-Host $Message -ForegroundColor Red }
    }
}

$root = Get-SamjilDefaultInstallRoot $InstallRoot
$binDir = Join-Path $root "delegate-agy\bin"
$destExe = Join-Path $binDir "gemini-api.exe"
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("gemini-cli-" + [Guid]::NewGuid().ToString("N"))
$ok = $false
$message = ""

try {
    try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch {}
    New-Item -ItemType Directory -Force -Path $tmp | Out-Null

    $entry = $script:CliTable[(Get-CliArch)]
    $zipPath = Join-Path $tmp "gemini-api.zip"
    $expected = $entry.Sha256

    if ($env:AGY_TEST_GEMINI_CLI_ZIP) {
        if (-not (Test-Path -LiteralPath $env:AGY_TEST_GEMINI_CLI_ZIP -PathType Leaf)) { throw "시험용 zip 파일을 찾지 못했습니다." }
        Copy-Item -LiteralPath $env:AGY_TEST_GEMINI_CLI_ZIP -Destination $zipPath -Force
        if ($env:AGY_TEST_GEMINI_CLI_SHA256) { $expected = $env:AGY_TEST_GEMINI_CLI_SHA256 }
    } else {
        try {
            Invoke-WebRequest -UseBasicParsing -Uri $entry.Url -OutFile $zipPath -TimeoutSec 120 | Out-Null
        } catch {
            throw ("내려받지 못했습니다. 네트워크를 확인해 주세요. ({0})" -f $_.Exception.Message)
        }
    }

    $actual = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash
    if ($actual -ne $expected -and $actual.ToLowerInvariant() -ne ([string]$expected).ToLowerInvariant()) {
        Remove-Item -LiteralPath $zipPath -Force -ErrorAction SilentlyContinue
        throw "해시가 맞지 않습니다. 내려받은 파일을 쓰지 않고 지웠습니다."
    }

    $extractDir = Join-Path $tmp "extract"
    Expand-Archive -LiteralPath $zipPath -DestinationPath $extractDir -Force
    $found = Get-ChildItem -LiteralPath $extractDir -Recurse -File -Filter "gemini-api.exe" -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $found) { throw "압축 파일에서 gemini-api.exe 를 찾지 못했습니다." }

    New-Item -ItemType Directory -Force -Path $binDir | Out-Null
    try {
        Copy-Item -LiteralPath $found.FullName -Destination $destExe -Force
    } catch {
        throw "gemini-api.exe 를 덮어쓰지 못했습니다. 실행 중인 위임 작업이 끝난 뒤 다시 시도해 주세요."
    }
    [IO.File]::WriteAllText((Join-Path $binDir "gemini-api.version"), $script:CliVersion, (New-Object System.Text.UTF8Encoding($false)))

    $ok = $true
    $message = "gemini-api CLI $($script:CliVersion) 를 설치했습니다."
}
catch {
    $ok = $false
    $message = [string]$_.Exception.Message
}
finally {
    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Result $ok $(if ($ok) { $destExe } else { "" }) $message
if ($ok) { exit 0 } else { exit 1 }
