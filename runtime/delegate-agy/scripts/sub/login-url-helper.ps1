# login-url-helper.ps1
# 부계정 로그인 창(login.cmd) 안에서 함께 돌면서 화면에 나온 Google 로그인 주소를 읽어 파일로 남긴다.
# 본계정 창(switch-sub-agy.ps1)이 그 파일을 받아 본계정 브라우저로 연다.
# 주소를 남긴 뒤에는 로그인되는 순간 auth-status.json 을 남긴다(agy 는 로그인 뒤에도 대화 화면으로 계속 떠 있다).
# 로그인이 확인되거나, 로그인 창이 닫히거나, 시간이 지나면 끝난다. 실패해도 로그인에는 영향이 없다.

param(
    [Parameter(Mandatory = $true)][string]$OutFile,
    [string]$StatusFile = "",
    [int]$TimeoutSec = 600
)

$ErrorActionPreference = "Stop"

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class SamjilConsoleReader {
    [StructLayout(LayoutKind.Sequential)] struct COORD { public short X; public short Y; }
    [StructLayout(LayoutKind.Sequential)] struct RECT { public short Left; public short Top; public short Right; public short Bottom; }
    [StructLayout(LayoutKind.Sequential)] struct INFO { public COORD Size; public COORD Cursor; public ushort Attr; public RECT Window; public COORD Max; }
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern IntPtr CreateFileW(string name, uint access, uint share, IntPtr sec, uint disp, uint flags, IntPtr tmpl);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll")] static extern bool GetConsoleScreenBufferInfo(IntPtr h, out INFO info);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
    static extern bool ReadConsoleOutputCharacterW(IntPtr h, StringBuilder buf, uint len, COORD at, out uint read);
    // 보이는 영역(과 바로 위 100줄)을 한 줄씩 읽는다.
    public static string[] ReadRows(out int width) {
        width = 0;
        IntPtr h = CreateFileW("CONOUT$", 0xC0000000, 3, IntPtr.Zero, 3, 0, IntPtr.Zero);
        if (h == new IntPtr(-1)) return new string[0];
        try {
            INFO info;
            if (!GetConsoleScreenBufferInfo(h, out info)) return new string[0];
            width = info.Size.X;
            int top = Math.Max(0, info.Window.Top - 100);
            string[] rows = new string[info.Window.Bottom - top + 1];
            for (int i = 0; i < rows.Length; i++) {
                StringBuilder sb = new StringBuilder(width + 1);
                COORD at; at.X = 0; at.Y = (short)(top + i);
                uint read;
                rows[i] = ReadConsoleOutputCharacterW(h, sb, (uint)width, at, out read) ? sb.ToString() : "";
            }
            return rows;
        } finally { CloseHandle(h); }
    }
}
'@

function Join-LoginUrlFromRows {
    <# 창 너비에서 여러 줄로 꺾인 로그인 주소를 한 줄로 잇는다. 아직 다 그려지지 않았으면 빈 문자열. #>
    param([string[]]$Rows, [int]$Width)
    for ($i = $Rows.Count - 1; $i -ge 0; $i--) {
        $at = $Rows[$i].IndexOf("https://accounts.google.com/")
        if ($at -lt 0) { continue }
        $url = ""
        $row = $Rows[$i].Substring($at)
        $used = $at
        for ($j = $i; ; ) {
            $part = [regex]::Match($row, "^[A-Za-z0-9%&=._~+:/?-]*").Value
            $url += $part
            # 줄 끝까지 찼을 때만(여백 1칸 허용) 다음 줄로 이어진 것으로 본다
            if (($used + $part.Length) -lt ($Width - 1)) { break }
            $j++
            if ($j -ge $Rows.Count) { return "" }
            $row = $Rows[$j].TrimStart()
            $used = $Rows[$j].Length - $row.Length
            if ($used -gt 2) { break }
        }
        if ($url -match "[?&]client_id=" -and $url -match "[?&]redirect_uri=" -and $url -match "[?&]state=[^&]+") { return $url }
        return ""
    }
    return ""
}

function Write-SharedTextFile {
    <# 파일을 바로 쓴다. 이름 바꾸기는 백신 등이 새 파일을 잡고 있으면 실패하므로 쓰지 않고, 막히면 잠시 뒤 다시 쓴다.
       쓰는 동안에는 파일이 쓰기로 열려 있어 받는 쪽이 잘린 내용을 읽지 못한다. #>
    param([string]$Path, [string]$Text, [int]$Attempts = 25, [int]$DelayMs = 200)
    for ($n = 1; ; $n++) {
        try {
            [System.IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($false)))
            return
        } catch {
            if ($n -ge $Attempts) { throw }
            Start-Sleep -Milliseconds $DelayMs
        }
    }
}

function Get-LoginStatusJson {
    <# `agy login --status` 출력이 로그인 상태면 auth-status.json 내용(감시 래퍼와 같은 모양), 아니면 빈 문자열. #>
    param([string]$Text)
    $m = [regex]::Match([string]$Text, '(?i)Signed in as\s+([^\s@()]+@[^\s()]+)')
    if (-not $m.Success) { return "" }
    return ([ordered]@{
            signed_in  = $true
            email      = $m.Groups[1].Value.TrimEnd('.', ',', ';')
            checked_at = [datetime]::UtcNow.ToString("o")
        } | ConvertTo-Json)
}

function Invoke-LoginStatus {
    <# 로그인 화면을 건드리지 않게 숨긴 콘솔에서 로그인 상태를 묻는다. 20초 안에 안 끝나면 빈 문자열. #>
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = Join-Path $env:SystemRoot "System32\cmd.exe"
    $psi.Arguments = "/d /c agy login --status <nul 2>nul"
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $proc = [System.Diagnostics.Process]::Start($psi)
    try {
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        if (-not $proc.WaitForExit(20000)) {
            & (Join-Path $env:SystemRoot "System32\taskkill.exe") /PID $proc.Id /T /F *> $null
            return ""
        }
        return [string]$outTask.Result
    } finally { $proc.Dispose() }
}

if ($MyInvocation.InvocationName -eq ".") { return }

try {
    $parentPid = [int](Get-CimInstance Win32_Process -Filter "ProcessId=$PID").ParentProcessId
    $deadline = [datetime]::UtcNow.AddSeconds($TimeoutSec)
    $last = ""
    $urlSent = $false
    while ([datetime]::UtcNow -lt $deadline) {
        if (-not (Get-Process -Id $parentPid -ErrorAction SilentlyContinue)) { break }
        if ($urlSent) {
            $statusJson = Get-LoginStatusJson (Invoke-LoginStatus)
            if ($statusJson) {
                Write-SharedTextFile -Path $StatusFile -Text $statusJson
                break
            }
            Start-Sleep -Milliseconds 2000
            continue
        }
        $width = 0
        $rows = [SamjilConsoleReader]::ReadRows([ref]$width)
        $url = if ($rows.Count -gt 0) { Join-LoginUrlFromRows -Rows $rows -Width $width } else { "" }
        # 그리는 도중의 잘린 주소를 넘기지 않도록 같은 값이 연속 두 번 나와야 쓴다
        if ($url -and $url -ceq $last) {
            Write-SharedTextFile -Path $OutFile -Text $url
            if (-not $StatusFile) { break }
            $urlSent = $true
            $deadline = [datetime]::UtcNow.AddSeconds($TimeoutSec)
        }
        $last = $url
        Start-Sleep -Milliseconds 400
    }
} catch {
    # 실패해도 주소를 직접 복사하면 된다. 본계정 창이 알리도록 이유만 남긴다(주소는 남기지 않는다).
    try { [System.IO.File]::WriteAllText("$OutFile.err", ("{0:o} {1}: {2}" -f [datetime]::UtcNow, $_.Exception.GetType().Name, $_.Exception.Message), (New-Object System.Text.UTF8Encoding($false))) } catch {}
}
