# gemini-api-key.ps1
# Gemini API 키를 Windows DPAPI(현재 사용자)로 암호화해 <데이터 폴더>\secrets\gemini-api-key.dpapi 에 보관합니다.
# 키는 로그 · 화면 · 예외 메시지에 남기지 않으며, CLI 호출 시에는 stdin 으로만 받습니다.
# dot-source 하면(-Action 없이) 함수만 정의합니다.

param(
    [ValidateSet('', 'get', 'set', 'remove', 'test', 'enable', 'disable')]
    [string]$Action = '',
    [string]$DataDir = ''
)

if (-not (Get-Command Get-AgyDataDir -ErrorAction SilentlyContinue)) {
    $layoutPath = Join-Path $PSScriptRoot "agy-layout.ps1"
    if (Test-Path -LiteralPath $layoutPath -PathType Leaf) {
        . $layoutPath
    }
}

function Get-GeminiDataDir([string]$DataDir = '') {
    if (-not [string]::IsNullOrWhiteSpace($DataDir)) {
        return $DataDir.Trim()
    }
    if (-not [string]::IsNullOrWhiteSpace($env:AGY_DELEGATE_DATA)) {
        return $env:AGY_DELEGATE_DATA.Trim()
    }
    $rt = if (-not [string]::IsNullOrWhiteSpace($env:AGY_DELEGATE_RUNTIME)) {
        $env:AGY_DELEGATE_RUNTIME.Trim()
    } else {
        Join-Path $env:USERPROFILE ".samjil\delegate-agy\runtime"
    }
    if (Get-Command Get-AgyDataDir -ErrorAction SilentlyContinue) {
        return (Get-AgyDataDir $rt)
    }
    return (Join-Path $env:USERPROFILE ".samjil\delegate-agy\data")
}

function Get-GeminiApiKeyPath([string]$DataDir = '') {
    $resolvedDataDir = Get-GeminiDataDir -DataDir $DataDir
    return (Join-Path (Join-Path $resolvedDataDir "secrets") "gemini-api-key.dpapi")
}

function Set-GeminiApiKey {
    param(
        [string]$Key = '',
        [switch]$FromStdin,
        [string]$DataDir = ''
    )
    $raw = if ($FromStdin) { (New-Object System.IO.StreamReader([Console]::OpenStandardInput(), (New-Object System.Text.UTF8Encoding $false), $true)).ReadToEnd() } else { $Key }
    if ($null -ne $raw) { $raw = $raw.TrimStart([char]0xFEFF) }
    $trimmed = if ($null -eq $raw) { '' } else { $raw.Trim() }
    if ([string]::IsNullOrWhiteSpace($trimmed)) {
        throw "Gemini API 키가 비어 있습니다."
    }
    if ($trimmed -match '[\r\n]') {
        throw "Gemini API 키 형식이 올바르지 않습니다."
    }

    $keyPath = Get-GeminiApiKeyPath -DataDir $DataDir
    $dirPath = Split-Path -Parent $keyPath
    $tmpPath = "$keyPath.$PID.tmp"
    try {
        if (-not (Test-Path -LiteralPath $dirPath -PathType Container)) {
            New-Item -ItemType Directory -Force -Path $dirPath | Out-Null
        }
        $secure = ConvertTo-SecureString -String $trimmed -AsPlainText -Force
        $encrypted = ConvertFrom-SecureString -SecureString $secure
        if ([string]::IsNullOrWhiteSpace($encrypted)) {
            throw "DPAPI 암호화 결과가 비어 있습니다."
        }
        [System.IO.File]::WriteAllText($tmpPath, $encrypted, (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $tmpPath -Destination $keyPath -Force
    } catch {
        if (Test-Path -LiteralPath $tmpPath -PathType Leaf) {
            Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue
        }
        throw "Gemini API 키를 암호화해 저장하지 못했습니다."
    }
}

# 사용 끔 표시 파일. 키는 그대로 두고 과정 번역 · Hydrogen API 위임 · 한도 카드만 끈다.
function Get-GeminiApiDisabledFlagPath([string]$DataDir = '') {
    $resolvedDataDir = Get-GeminiDataDir -DataDir $DataDir
    return (Join-Path (Join-Path $resolvedDataDir "secrets") "gemini-api.disabled")
}

function Test-GeminiApiEnabled([string]$DataDir = '') {
    return (-not (Test-Path -LiteralPath (Get-GeminiApiDisabledFlagPath -DataDir $DataDir) -PathType Leaf))
}

function Set-GeminiApiEnabled([bool]$Enabled, [string]$DataDir = '') {
    $flag = Get-GeminiApiDisabledFlagPath -DataDir $DataDir
    if ($Enabled) {
        if (Test-Path -LiteralPath $flag -PathType Leaf) { Remove-Item -LiteralPath $flag -Force }
    } else {
        $dir = Split-Path -Parent $flag
        if (-not (Test-Path -LiteralPath $dir -PathType Container)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        [System.IO.File]::WriteAllText($flag, (Get-Date).ToString("o"), (New-Object System.Text.UTF8Encoding($false)))
    }
}

# 사용을 꺼 두면 키가 있어도 $null 을 돌려준다(쓰는 곳 모두 "키 없음"과 같게 동작). -IncludeDisabled 는 설정 화면 상태 확인용.
function Get-GeminiApiKey {
    param(
        [string]$DataDir = '',
        [switch]$IncludeDisabled
    )
    if (-not $IncludeDisabled -and -not (Test-GeminiApiEnabled -DataDir $DataDir)) {
        return $null
    }
    $keyPath = Get-GeminiApiKeyPath -DataDir $DataDir
    if (-not (Test-Path -LiteralPath $keyPath -PathType Leaf)) {
        return $null
    }
    $bstr = [IntPtr]::Zero
    try {
        $encrypted = [System.IO.File]::ReadAllText($keyPath, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF).Trim()
        if ([string]::IsNullOrWhiteSpace($encrypted)) {
            return $null
        }
        $secure = ConvertTo-SecureString -String $encrypted -ErrorAction Stop
        $bstr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
        $plain = [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
        if ([string]::IsNullOrWhiteSpace($plain)) {
            return $null
        }
        return $plain.Trim()
    } catch {
        return $null
    } finally {
        if ($bstr -ne [IntPtr]::Zero) {
            [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
        }
    }
}

function Remove-GeminiApiKey {
    param(
        [string]$DataDir = ''
    )
    $keyPath = Get-GeminiApiKeyPath -DataDir $DataDir
    if (Test-Path -LiteralPath $keyPath -PathType Leaf) {
        Remove-Item -LiteralPath $keyPath -Force -ErrorAction SilentlyContinue
    }
}

function Test-GeminiApiKeySet {
    param(
        [string]$DataDir = ''
    )
    $keyPath = Get-GeminiApiKeyPath -DataDir $DataDir
    if (-not (Test-Path -LiteralPath $keyPath -PathType Leaf)) {
        return $false
    }
    $k = Get-GeminiApiKey -DataDir $DataDir
    return (-not [string]::IsNullOrWhiteSpace($k))
}

if ($Action) {
    switch ($Action) {
        'test' {
            # configured: 키가 저장돼 있는지(사용 여부와 무관), enabled: 사용 켜짐 여부
            $stored = -not [string]::IsNullOrWhiteSpace((Get-GeminiApiKey -DataDir $DataDir -IncludeDisabled))
            $enabled = Test-GeminiApiEnabled -DataDir $DataDir
            [Console]::Out.Write((ConvertTo-Json -InputObject ([ordered]@{ configured = [bool]$stored; enabled = [bool]$enabled }) -Compress))
        }
        'enable' {
            Set-GeminiApiEnabled -Enabled $true -DataDir $DataDir
            [Console]::Out.Write('{"enabled":true}')
        }
        'disable' {
            Set-GeminiApiEnabled -Enabled $false -DataDir $DataDir
            [Console]::Out.Write('{"enabled":false}')
        }
        'set' {
            try {
                Set-GeminiApiKey -FromStdin -DataDir $DataDir
                [Console]::Out.Write('{"configured":true}')
            } catch {
                [Console]::Error.WriteLine($_.Exception.Message)
                exit 1
            }
        }
        'remove' {
            try {
                Remove-GeminiApiKey -DataDir $DataDir
                [Console]::Out.Write('{"configured":false}')
            } catch {
                [Console]::Error.WriteLine("Gemini API 키를 삭제하지 못했습니다.")
                exit 1
            }
        }
        'get' {
            $k = Get-GeminiApiKey -DataDir $DataDir
            if ($null -ne $k) {
                [Console]::Out.Write($k)
            }
        }
    }
}
