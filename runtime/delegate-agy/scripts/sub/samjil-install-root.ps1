# samjil-install-root.ps1
# 설치 루트(기본 ~\.samjil)를 정하는 공용 함수. install-gemini-cli.ps1 · update-check.ps1 이 dot-source 해서 같이 쓴다.

function Get-SamjilDefaultInstallRoot([string]$InstallRoot = "") {
    if ($InstallRoot) { return $InstallRoot }
    if ($env:SAMJIL_INSTALL_ROOT) { return $env:SAMJIL_INSTALL_ROOT }
    $home_ = if ($env:USERPROFILE) { $env:USERPROFILE } else { $HOME }
    return (Join-Path $home_ ".samjil")
}
