# switch-sub-agy.ps1
# 소진·쿨다운된 부계정에서 다른 Google 계정으로 agy 를 다시 로그인한 뒤
# refresh.signal 을 남기고 cooldown_until 을 즉시 초기화합니다.
#
# 사용법:
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File switch-sub-agy.ps1            # 쿨다운 걸린 슬롯 자동 추천
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File switch-sub-agy.ps1 -Slot sub1
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File switch-sub-agy.ps1 -Slot sub1 -RefreshOnly
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File switch-sub-agy.ps1 -Slot sub1 -Logout   # agy 로그아웃만
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File switch-sub-agy.ps1 -ForgetPassword      # 저장한 부계정 Windows 비밀번호 지우기(-Slot 으로 하나만)
#
# 부계정 Windows 비밀번호는 처음 한 번만 묻는다. runas /savecred 가 받아 Windows 자격 증명 관리자에 저장하며,
# 이 스크립트는 비밀번호를 읽거나 남기지 않는다.

param(
    [string]$Slot = "",
    [string]$ModelsConfigDir = "",
    [string]$BridgeDir = "",
    [string]$ComputerName = $env:COMPUTERNAME,
    [switch]$RefreshOnly,
    [switch]$Logout,
    [switch]$ForgetPassword,
    [scriptblock]$InteractiveRunner = $null,
    [scriptblock]$ConfirmPrompt = $null
)

$ErrorActionPreference = "Stop"
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}

function New-SubLoginCommandContent {
    <# 부계정 runas 세션용 ASCII 전용 login.cmd 내용을 생성해 cmd.exe 코드페이지·중첩 따옴표 오류를 방지한다. #>
    param(
        [Parameter(Mandatory = $true)][string]$SlotId,
        [Parameter(Mandatory = $true)][string]$TargetAccount,
        [string]$AgyBinDir = "",
        [string]$StatusDir = "",
        [string]$UrlHelperPath = "",
        [string]$UrlFile = "",
        [switch]$Logout
    )
    $lines = New-Object System.Collections.ArrayList
    [void]$lines.Add("@echo off")
    [void]$lines.Add("title Samjil Agy Sub Login ($SlotId - $TargetAccount)")
    if (-not [string]::IsNullOrWhiteSpace($AgyBinDir)) {
        [void]$lines.Add(('set "PATH={0};%PATH%"' -f $AgyBinDir.Trim()))
    }
    [void]$lines.Add('cd /d "%USERPROFILE%"')
    if ($Logout) {
        [void]$lines.Add("echo [samjil] Signing out agy for $SlotId ($TargetAccount)...")
        [void]$lines.Add("call agy logout")
    } else {
        [void]$lines.Add("echo [samjil] Starting agy login session for $SlotId ($TargetAccount)...")
        [void]$lines.Add("echo [samjil] Please sign in with a DIFFERENT Google account in this session.")
        # 같은 콘솔에서 화면의 로그인 주소를 읽어 본계정 창에 넘긴다(입출력은 끊어 agy 화면을 건드리지 않는다).
        if (-not [string]::IsNullOrWhiteSpace($UrlHelperPath) -and -not [string]::IsNullOrWhiteSpace($UrlFile)) {
            $statusArg = if ([string]::IsNullOrWhiteSpace($StatusDir)) { "" } else { ' -StatusFile "{0}"' -f (Join-Path $StatusDir.Trim() "auth-status.json") }
            [void]$lines.Add(('start "" /b powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -OutFile "{1}"{2} <nul >nul 2>&1' -f $UrlHelperPath.Trim(), $UrlFile.Trim(), $statusArg))
        }
        [void]$lines.Add("call agy")
    }
    [void]$lines.Add('set "AGY_EC=%ERRORLEVEL%"')
    # 뷰어 인증 카드가 이메일을 보이도록 로그인 상태 출력을 슬롯 status 폴더에 남긴다(ASCII 경로, 따옴표로 감싼다).
    if (-not [string]::IsNullOrWhiteSpace($StatusDir)) {
        [void]$lines.Add(('call agy login --status > "{0}" 2>&1' -f (Join-Path $StatusDir.Trim() "auth-status.txt")))
    }
    [void]$lines.Add("echo.")
    [void]$lines.Add('if not "%AGY_EC%"=="0" (')
    [void]$lines.Add('    echo [!] agy exited with code %AGY_EC%.')
    [void]$lines.Add("    pause")
    [void]$lines.Add('    exit /b %AGY_EC%')
    [void]$lines.Add(")")
    [void]$lines.Add("echo [+] Login session closed. You may close this window.")
    [void]$lines.Add("pause >nul")
    return (($lines.ToArray()) -join "`r`n") + "`r`n"
}

function Get-SubRunasArguments {
    <# runas.exe 가 중첩 따옴표 없이 부계정 프로필(/profile)로 login.cmd 를 실행하도록 인자 배열을 만든다. #>
    param(
        [Parameter(Mandatory = $true)][string]$TargetAccount,
        [Parameter(Mandatory = $true)][string]$LoginCmdPath
    )
    $cmdSpec = if ($LoginCmdPath -match '\s') {
        'cmd.exe /c \"' + $LoginCmdPath + '\"'
    } else {
        "cmd.exe /c $LoginCmdPath"
    }
    return @("/profile", "/savecred", "/user:$TargetAccount", $cmdSpec)
}

function Invoke-SubCmdKey {
    <# cmdkey.exe 출력 줄을 돌려준다. #>
    param([string[]]$Arguments)
    $ErrorActionPreference = "Continue"
    return @(& (Join-Path $env:SystemRoot "System32\cmdkey.exe") @Arguments 2>$null)
}

function Get-SubSavedPasswordTarget {
    <# runas /savecred 가 저장한 항목 이름(Domain:interactive=PC\계정). 없으면 빈 문자열. #>
    param(
        [Parameter(Mandatory = $true)][string]$TargetAccount,
        [scriptblock]$CmdKey = { param($a) Invoke-SubCmdKey $a }
    )
    $pattern = '(?i)(?:^|\s)(\S*interactive=' + [regex]::Escape($TargetAccount) + ')\s*$'
    foreach ($line in @(& $CmdKey @("/list"))) {
        if ([string]$line -match $pattern) { return $Matches[1] }
    }
    return ""
}

function Remove-SubSavedPassword {
    <# 저장한 비밀번호를 지운다. 저장된 것이 있어서 지웠으면 $true. #>
    param(
        [Parameter(Mandatory = $true)][string]$TargetAccount,
        [scriptblock]$CmdKey = { param($a) Invoke-SubCmdKey $a }
    )
    $target = Get-SubSavedPasswordTarget -TargetAccount $TargetAccount -CmdKey $CmdKey
    if (-not $target) { return $false }
    [void](& $CmdKey @("/delete:$target"))
    if (Get-SubSavedPasswordTarget -TargetAccount $TargetAccount -CmdKey $CmdKey) {
        throw "저장한 비밀번호를 지우지 못했습니다 ($TargetAccount). Windows 자격 증명 관리자에서 직접 지워 주세요."
    }
    return $true
}

function Start-SubRunas {
    <# runas.exe 를 이 콘솔에 바로 붙여 실행하고 종료 코드를 준다. & 로 부르면 출력이 붙잡혀 비밀번호 안내가 보이지 않는다. #>
    param([Parameter(Mandatory = $true)][string[]]$Arguments)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = Join-Path $env:SystemRoot "System32\runas.exe"
    $psi.Arguments = (@($Arguments | ForEach-Object { if ($_ -match '\s') { '"' + $_ + '"' } else { $_ } }) -join " ")
    $psi.WorkingDirectory = $env:SystemRoot
    $psi.UseShellExecute = $false
    $proc = [System.Diagnostics.Process]::Start($psi)
    try {
        $proc.WaitForExit()
        return $proc.ExitCode
    } finally { $proc.Dispose() }
}

function Invoke-SubRunas {
    <# 저장한 비밀번호로 열고, 없으면 한 번 묻는다. 저장한 비밀번호로 실패하면(비밀번호 변경 등) 지우고 한 번 더 묻는다. #>
    param(
        [Parameter(Mandatory = $true)][string]$TargetAccount,
        [Parameter(Mandatory = $true)][string]$LoginCmdPath,
        [scriptblock]$Runner = { param($a) Start-SubRunas -Arguments $a },
        [scriptblock]$CmdKey = { param($a) Invoke-SubCmdKey $a }
    )
    $runasArgs = @(Get-SubRunasArguments -TargetAccount $TargetAccount -LoginCmdPath $LoginCmdPath)
    $askText = "[i] 아래에 부계정({0}) Windows 비밀번호를 입력하세요. 입력 중에는 보이지 않고, 이 PC에 저장되어 다음부터는 묻지 않습니다." -f $TargetAccount
    $hadSaved = [bool](Get-SubSavedPasswordTarget -TargetAccount $TargetAccount -CmdKey $CmdKey)
    if ($hadSaved) {
        Write-Host ("[i] 저장된 비밀번호로 부계정({0}) 창을 엽니다." -f $TargetAccount) -ForegroundColor Cyan
    } else {
        Write-Host $askText -ForegroundColor Yellow
    }
    $code = [int](& $Runner $runasArgs)
    if ($code -ne 0 -and $hadSaved) {
        [void](Remove-SubSavedPassword -TargetAccount $TargetAccount -CmdKey $CmdKey)
        Write-Host "[!] 저장된 비밀번호로 열지 못해 지웠습니다. 비밀번호를 다시 입력해 주세요." -ForegroundColor Yellow
        Write-Host $askText -ForegroundColor Yellow
        $code = [int](& $Runner $runasArgs)
    }
    if ($code -ne 0) {
        # 잘못 입력한 비밀번호가 저장된 채 남지 않게 한다
        [void](Remove-SubSavedPassword -TargetAccount $TargetAccount -CmdKey $CmdKey)
        throw "부계정 로그인 실행이 종료 코드 $code 로 끝났습니다 ($TargetAccount)."
    }
}

function Test-SubLoginUrl {
    <# 부계정이 쓴 파일을 그대로 믿지 않는다: Google OAuth 동의 화면 주소 모양일 때만 연다. #>
    param([string]$Url)
    if ([string]::IsNullOrEmpty($Url) -or $Url.Length -gt 4096) { return $false }
    return [bool]($Url -cmatch '\Ahttps://accounts\.google\.com/o/oauth2/[A-Za-z0-9/_-]+\?[A-Za-z0-9%&=._~+:/-]+\z')
}

function Get-SubLoginUrlParam {
    <# 주소의 쿼리 값 하나를 풀어서 돌려준다. 없으면 빈 문자열. #>
    param([string]$Url, [string]$Name)
    $q = $Url.Substring($Url.IndexOf('?') + 1)
    foreach ($pair in $q.Split('&')) {
        $kv = $pair.Split('=', 2)
        if ($kv.Count -eq 2 -and $kv[0] -ceq $Name) { return [uri]::UnescapeDataString($kv[1].Replace('+', ' ')) }
    }
    return ""
}

function Test-SubLoginUrlTrusted {
    <# 부계정이 넘긴 주소는 믿지 않는다: Agy 공식 콜백으로 돌아오는 동의 화면이고, 앱 ID(client_id)가 처음 본 값과 같을 때만 연다.
       처음 본 앱 ID 는 부계정이 고칠 수 없는 본계정 설정 폴더($PinFile)에 기억한다. Agy 가 앱 ID 를 바꾸면 이 파일을 지우면 된다. #>
    param([string]$Url, [string]$PinFile)
    if (-not (Test-SubLoginUrl $Url)) { return $false }
    # 같은 이름이 두 번 나오면 어느 값이 쓰일지 장담할 수 없으므로 열지 않는다
    $names = @($Url.Substring($Url.IndexOf('?') + 1).Split('&') | ForEach-Object { $_.Split('=', 2)[0] })
    if (@($names | Select-Object -Unique).Count -ne $names.Count) { return $false }
    if ((Get-SubLoginUrlParam $Url "redirect_uri") -cne "https://antigravity.google/oauth-callback") { return $false }
    if ((Get-SubLoginUrlParam $Url "response_type") -cne "code") { return $false }
    $clientId = Get-SubLoginUrlParam $Url "client_id"
    if ($clientId -cnotmatch '\A[0-9]+-[a-z0-9]+\.apps\.googleusercontent\.com\z') { return $false }
    if (-not $PinFile) { return $false }
    if (Test-Path -LiteralPath $PinFile -PathType Leaf) {
        $known = @([System.IO.File]::ReadAllLines($PinFile) | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        return ($known -ccontains $clientId)
    }
    try {
        New-Item -ItemType Directory -Force -Path (Split-Path $PinFile -Parent) | Out-Null
        [System.IO.File]::WriteAllText($PinFile, $clientId + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
    } catch {}
    return $true
}

function Write-SubSharedFile {
    <# 부계정도 고칠 수 있는 폴더에 쓸 때: 있던 것(링크 포함)을 지우고 새로 만들기로만 쓴다. 그 사이 누가 다시 만들면 실패한다. #>
    param([Parameter(Mandatory = $true)][string]$Path, [Parameter(Mandatory = $true)][byte[]]$Bytes)
    Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    try { $fs.Write($Bytes, 0, $Bytes.Length) } finally { $fs.Dispose() }
}

function Receive-SubLoginUrl {
    <# 도우미가 남긴 주소 파일을 한 번 읽고 지운다. 올바른 주소가 아니면 빈 문자열. #>
    param([Parameter(Mandatory = $true)][string]$UrlFile)
    if (-not (Test-Path -LiteralPath $UrlFile -PathType Leaf)) { return "" }
    $url = ""
    try { $url = ([System.IO.File]::ReadAllText($UrlFile, [System.Text.Encoding]::UTF8)).Trim() } catch { return "" }
    Remove-Item -LiteralPath $UrlFile -Force -ErrorAction SilentlyContinue
    if (Test-SubLoginUrl $url) { return $url }
    return ""
}

function Test-SubLoginRecorded {
    <# $SinceUtc 뒤에 로그인됨으로 기록된 auth-status.json 이 있는지 본다. #>
    param([string]$StatusFile, [datetime]$SinceUtc)
    try {
        if (-not $StatusFile -or [System.IO.File]::GetLastWriteTimeUtc($StatusFile) -le $SinceUtc) { return $false }
        return ((([System.IO.File]::ReadAllText($StatusFile, [System.Text.Encoding]::UTF8)) | ConvertFrom-Json).signed_in -eq $true)
    } catch { return $false }
}

function Wait-SubLoginFinished {
    <# Enter 를 기다리는 동안 로그인 주소가 들어오면 본계정 기본 브라우저로 한 번 열고, 로그인이 확인되면 스스로 끝낸다.
       스스로 끝냈으면 $true, Enter 로 끝났으면 $false. #>
    param(
        [Parameter(Mandatory = $true)][string]$PromptText,
        [string]$UrlFile = "",
        [string]$StatusFile = "",
        [string]$PinFile = ""
    )
    if (-not $UrlFile -or [Console]::IsInputRedirected) {
        [void](Read-Host $PromptText)
        return $false
    }
    Write-Host $PromptText
    $opened = $false
    $warned = $false
    while ($true) {
        while ([Console]::KeyAvailable) {
            if ([Console]::ReadKey($true).Key -eq [ConsoleKey]::Enter) { return $false }
        }
        if (-not $opened) {
            $url = Receive-SubLoginUrl -UrlFile $UrlFile
            if ($url -and -not (Test-SubLoginUrlTrusted -Url $url -PinFile $PinFile)) {
                $opened = $true
                $openedUtc = [datetime]::UtcNow
                Write-Host "[!] 넘겨받은 주소가 Agy 로그인 주소와 달라 열지 않았습니다. 새 창의 주소를 확인하고 직접 여세요." -ForegroundColor Yellow
            } elseif ($url) {
                $opened = $true
                $openedUtc = [datetime]::UtcNow
                try {
                    Start-Process -FilePath $url
                    Write-Host "[+] 로그인 주소를 브라우저로 열었습니다. 로그인한 뒤 나오는 인증 코드를 새 창에 붙여 넣으세요." -ForegroundColor Green
                } catch {
                    Write-Host "[!] 브라우저를 열지 못했습니다. 새 창의 주소를 직접 복사해 여세요." -ForegroundColor Yellow
                }
            } elseif (-not $warned -and (Test-Path -LiteralPath "$UrlFile.err" -PathType Leaf)) {
                $warned = $true
                Write-Host "[!] 로그인 주소를 넘겨받지 못했습니다. 새 창의 주소를 직접 복사해 여세요. (이유: $UrlFile.err)" -ForegroundColor Yellow
            }
        } elseif (Test-SubLoginRecorded -StatusFile $StatusFile -SinceUtc $openedUtc) {
            Write-Host "[+] 로그인을 확인했습니다. Agy 가 떠 있는 새 창은 닫아도 됩니다." -ForegroundColor Green
            return $true
        }
        Start-Sleep -Milliseconds 200
    }
}

function Clear-SubAuthRequired {
    <# 로그인 필요 표시(auth_required)를 세운 측정보다 뒤에 로그인됨이 기록됐으면 표시를 지운다.
       꺼 둔 슬롯은 이 표시가 있으면 한도를 재지 않아, 지우지 않으면 켤 때까지 로그아웃으로 보인다.
       실제로 인증이 안 되면 다음 한도 측정이 다시 세운다. 지웠으면 $true. #>
    param([Parameter(Mandatory = $true)][hashtable]$Layout)
    $quota = Read-BridgeJson $Layout.QuotaFile
    $since = [datetime]::MinValue
    if ($null -ne $quota) {
        $measured = Parse-BridgeUtcTimestamp ([string](Get-AgySubObjProp $quota "measured_at" ""))
        if ($null -ne $measured) { $since = $measured }
    }
    if (-not (Test-SubLoginRecorded -StatusFile (Join-Path $Layout.StatusDir "auth-status.json") -SinceUtc $since)) { return $false }
    $cleared = $false
    foreach ($file in @($Layout.StateFile, $Layout.QuotaFile)) {
        $data = Read-BridgeJson $file
        if ($null -eq $data -or -not [bool](Get-AgySubObjProp $data "auth_required" $false)) { continue }
        $ht = ConvertTo-BridgeHashtable $data
        $ht["auth_required"] = $false
        # 다른 프로그램이 파일을 잠깐 잡고 있으면 쓰기가 실패할 수 있어 몇 번 다시 시도한다
        for ($n = 0; $n -lt 5; $n++) {
            if (Write-BridgeJsonAtomic $file $ht) { $cleared = $true; break }
            Start-Sleep -Milliseconds 200
        }
    }
    return $cleared
}

function Select-SubSwitchSlot {
    param(
        [Parameter(Mandatory = $true)]$SubCfg,
        [Parameter(Mandatory = $true)][string]$BridgeRoot,
        [string]$ExplicitSlot = ""
    )
    $slots = @($SubCfg.Slots)
    if ($slots.Count -eq 0) {
        throw "models.local.json 의 sub_accounts.slots 에 등록된 부계정이 없습니다."
    }

    if ($ExplicitSlot) {
        foreach ($s in $slots) {
            if ($s.Id -eq $ExplicitSlot) { return $s }
        }
        $avail = ($slots | ForEach-Object { $_.Id }) -join ", "
        throw "알 수 없는 슬롯 ID 입니다: [$ExplicitSlot] (등록된 슬롯: $avail)"
    }

    $nowUtc = [datetime]::UtcNow
    $cooled = @()
    $errored = @()
    foreach ($s in $slots) {
        $lay = Get-AgySubSlotLayout -BridgeRoot $BridgeRoot -SlotId $s.Id
        $st = Read-BridgeJson $lay.StateFile
        if (-not $st) { continue }
        $isCooled = $false
        $cdVal = if ($st -is [System.Collections.IDictionary]) { $st["cooldown_until"] } else { $st.cooldown_until }
        if ($cdVal) {
            try {
                $cd = [datetime]::Parse([string]$cdVal, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)
                if ($cd -gt $nowUtc) { $isCooled = $true; $cooled += [pscustomobject]@{ Slot = $s; Until = $cd } }
            } catch {}
        }
        $errVal = if ($st -is [System.Collections.IDictionary]) { $st["last_error"] } else { $st.last_error }
        if (-not $isCooled -and $errVal) {
            $errored += $s
        }
    }

    if ($cooled.Count -gt 0) {
        $best = $cooled | Sort-Object Until | Select-Object -First 1
        return $best.Slot
    }
    if ($errored.Count -gt 0) {
        return $errored[0]
    }
    return $slots[0]
}

function Invoke-SubAccountSwitch {
    param(
        [string]$Slot = "",
        [string]$ModelsConfigDir = "",
        [string]$BridgeDir = "",
        [string]$ComputerName = $env:COMPUTERNAME,
        [switch]$RefreshOnly,
        [switch]$Logout,
        [switch]$ForgetPassword,
        [scriptblock]$CmdKey = { param($a) Invoke-SubCmdKey $a },
        [scriptblock]$InteractiveRunner = $null,
        [scriptblock]$ConfirmPrompt = $null
    )
    $cfgDir = if ($ModelsConfigDir) {
        $ModelsConfigDir
    } elseif ($env:AGY_MODELS_CONFIG_DIR) {
        $env:AGY_MODELS_CONFIG_DIR
    } else {
        Join-Path (Split-Path $PSScriptRoot -Parent) "config"
    }

    $cfg = Get-AgyModelConfig $cfgDir
    if (-not $cfg -or -not $cfg.SubAccounts -or -not $cfg.SubAccounts.Enabled) {
        throw "sub_accounts 가 활성화되어 있지 않습니다 ($cfgDir\models.local.json)."
    }

    if ($ForgetPassword) {
        $targets = @($cfg.SubAccounts.Slots | Where-Object { -not $Slot -or $_.Id -eq $Slot })
        if ($targets.Count -eq 0) { throw "알 수 없는 슬롯 ID 입니다: [$Slot]" }
        foreach ($s in $targets) {
            $account = "{0}\{1}" -f $ComputerName, $s.WindowsUser
            if (Remove-SubSavedPassword -TargetAccount $account -CmdKey $CmdKey) {
                Write-Host ("[+] 부계정 [{0}] ({1}) 의 저장된 비밀번호를 지웠습니다. 다음 로그인 때 다시 묻습니다." -f $s.Id, $account) -ForegroundColor Green
            } else {
                Write-Host ("[i] 부계정 [{0}] ({1}) 에는 저장된 비밀번호가 없습니다." -f $s.Id, $account) -ForegroundColor Gray
            }
        }
        return
    }

    $bridgeRoot = if ($BridgeDir) { $BridgeDir } else { Get-AgySubBridgeRoot $cfg.SubAccounts }
    $slotObj = Select-SubSwitchSlot -SubCfg $cfg.SubAccounts -BridgeRoot $bridgeRoot -ExplicitSlot $Slot
    $layout = Get-AgySubSlotLayout -BridgeRoot $bridgeRoot -SlotId $slotObj.Id
    [void](Initialize-AgySubSlotDirectories $layout)

    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $autoFinished = $false

    if (-not $RefreshOnly) {
        if ($Logout) {
            Write-Host ("[i] 부계정 [{0}] ({1}\{2}) 에서 Agy 로그아웃 창을 엽니다..." -f $slotObj.Id, $ComputerName, $slotObj.WindowsUser) -ForegroundColor Cyan
        } else {
            Write-Host ("[i] 부계정 [{0}] ({1}\{2}) 로 Agy 로그인 세션을 엽니다. 다른 Google 계정으로 로그인한 뒤 창을 닫아 주세요..." -f $slotObj.Id, $ComputerName, $slotObj.WindowsUser) -ForegroundColor Cyan
        }
        if ($null -ne $InteractiveRunner) {
            & $InteractiveRunner $slotObj.WindowsUser $ComputerName
        } else {
            $targetAccount = "{0}\{1}" -f $ComputerName, $slotObj.WindowsUser
            $agyBin = if ($cfg.SubAccounts.AgyBinDir) { [string]$cfg.SubAccounts.AgyBinDir } else { "" }
            if (-not $agyBin) {
                $agyFound = Get-Command agy -ErrorAction SilentlyContinue
                if ($agyFound -and $agyFound.Source) { $agyBin = Split-Path $agyFound.Source -Parent }
            }
            $loginCmdPath = Join-Path $layout.StatusDir "login.cmd"
            # 부계정은 본계정 프로필의 스크립트를 못 읽으므로 도우미를 공유 status 폴더에 잠시 복사한다.
            $urlHelperPath = ""
            $urlFile = ""
            if (-not $Logout) {
                try {
                    $urlHelperPath = Join-Path $layout.StatusDir "login-url-helper.ps1"
                    $urlFile = Join-Path $layout.StatusDir "login-url.txt"
                    foreach ($f in @($urlFile, "$urlFile.tmp", "$urlFile.err")) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
                    Write-SubSharedFile -Path $urlHelperPath -Bytes ([System.IO.File]::ReadAllBytes((Join-Path $PSScriptRoot "sub\login-url-helper.ps1")))
                } catch {
                    $urlHelperPath = ""
                    $urlFile = ""
                }
            }
            $loginCmdText = New-SubLoginCommandContent -SlotId $slotObj.Id -TargetAccount $targetAccount -AgyBinDir $agyBin -StatusDir $layout.StatusDir -UrlHelperPath $urlHelperPath -UrlFile $urlFile -Logout:$Logout
            Write-SubSharedFile -Path $loginCmdPath -Bytes ($utf8NoBom.GetBytes($loginCmdText))
            try {
                Invoke-SubRunas -TargetAccount $targetAccount -LoginCmdPath $loginCmdPath
                # runas.exe 는 새 콘솔 창을 띄우고 즉시 반환되므로, 실제 로그인 완료 후 Enter 를 기다린다
                if ($null -ne $ConfirmPrompt) {
                    & $ConfirmPrompt $slotObj.WindowsUser $ComputerName
                } else {
                    $promptText = if ($Logout) { "새 창($targetAccount)에서 로그아웃이 끝난 뒤 Enter 를 누르세요 (취소: Ctrl+C)" } else { "새 창($targetAccount)에서 Google 계정으로 로그인하세요. 로그인이 확인되면 이 창은 저절로 닫힙니다. (바로 끝내기: Enter, 취소: Ctrl+C)" }
                    $autoFinished = [bool](Wait-SubLoginFinished -PromptText $promptText -UrlFile $urlFile -StatusFile (Join-Path $layout.StatusDir "auth-status.json") -PinFile (Join-Path $cfgDir "sub-login-client-id.txt"))
                }
            } finally {
                # 스스로 끝낸 때는 새 창이 아직 login.cmd 를 실행 중이라 남겨 둔다(다음에 덮어쓴다)
                foreach ($f in @($(if (-not $autoFinished) { $loginCmdPath }), $urlHelperPath, $urlFile)) {
                    if ($f) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
                }
            }
        }
    }

    # 쿨다운을 먼저 초기화해 sub-state.json 의 updated_at 보다 refresh/quota-refresh 신호 시각이 항상 최신이 되게 한다.
    [void](Clear-AgySubSlotCooldown -BridgeRoot $bridgeRoot -SlotId $slotObj.Id)
    if (-not $Logout) { [void](Clear-SubAuthRequired -Layout $layout) }
    New-Item -ItemType Directory -Force -Path (Split-Path $layout.RefreshSignal -Parent) | Out-Null
    $signalStamp = ([datetime]::UtcNow.ToString("o") + "`r`n")
    [System.IO.File]::WriteAllText($layout.RefreshSignal, $signalStamp, $utf8NoBom)
    [System.IO.File]::WriteAllText($layout.QuotaRefreshSignal, $signalStamp, $utf8NoBom)

    # 감시 래퍼(예약 작업) 자체가 꺼져 있는 경우에만 best-effort 로 깨운다(테스트용 -BridgeDir/-InteractiveRunner 에서는 건드리지 않음).
    $taskWoken = $false
    if ([string]::IsNullOrWhiteSpace($BridgeDir) -and $null -eq $InteractiveRunner -and (Get-Command Start-AgySubWatcherTask -ErrorAction SilentlyContinue)) {
        $slotAlive = $false
        try { $slotAlive = [bool](Test-AgySubSlotAlive $layout ([datetime]::UtcNow)) } catch { $slotAlive = $false }
        if (-not $slotAlive) {
            try { $taskWoken = [bool](Start-AgySubWatcherTask $slotObj.Id) } catch { $taskWoken = $false }
        }
    }

    Write-Host ("[+] 부계정 [{0}] ({1}) 갱신 완료: refresh.signal / quota-refresh.signal 기록 및 쿨다운 초기화" -f $slotObj.Id, $slotObj.WindowsUser) -ForegroundColor Green
    if ($autoFinished) { Start-Sleep -Seconds 3 }   # 창이 닫히기 전에 결과를 읽을 시간
    return [pscustomobject]@{
        SlotId             = $slotObj.Id
        WindowsUser        = $slotObj.WindowsUser
        RefreshSignal      = $layout.RefreshSignal
        QuotaRefreshSignal = $layout.QuotaRefreshSignal
        CooldownCleared    = $true
        WatcherTaskWoken   = $taskWoken
    }
}

if ($MyInvocation.InvocationName -eq '.') { return }

. (Join-Path $PSScriptRoot "sub\agy-models.ps1")
. (Join-Path $PSScriptRoot "sub\agy-sub-bridge.ps1")

# 뷰어가 띄운 창은 끝나면 닫히므로, 오류가 나면 메시지를 읽을 수 있게 Enter 를 기다린다.
try {
    [void](Invoke-SubAccountSwitch -Slot $Slot -ModelsConfigDir $ModelsConfigDir -BridgeDir $BridgeDir -ComputerName $ComputerName -RefreshOnly:$RefreshOnly -Logout:$Logout -ForgetPassword:$ForgetPassword -InteractiveRunner $InteractiveRunner -ConfirmPrompt $ConfirmPrompt)
} catch {
    Write-Host ("[!] " + $_.Exception.Message) -ForegroundColor Red
    [void](Read-Host "Enter 를 누르면 창을 닫습니다")
    exit 1
}
