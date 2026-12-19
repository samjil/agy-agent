@echo off
setlocal
chcp 65001 >nul
title samjil Unified Dashboard
where node >nul 2>nul
if errorlevel 1 (
    echo [오류] Node.js 를 찾지 못했습니다. Node.js 24.15 이상이 필요합니다.
    echo        설치: winget install OpenJS.NodeJS.LTS
    pause
    exit /b 1
)
set "NODE_VER="
for /f "delims=" %%V in ('node -v 2^>nul') do set "NODE_VER=%%V"
node -e "const p=process.versions.node.split('.').map(Number);process.exit((p[0]>24||(p[0]===24&&p[1]>=15))?0:1)" >nul 2>nul
if errorlevel 1 (
    echo [오류] Node.js 24.15 이상이 필요합니다. ^(현재: %NODE_VER%^)
    echo        업데이트: winget install OpenJS.NodeJS.LTS
    pause
    exit /b 1
)
set "OPEN_BROWSER=1"
set "PORT=44080"
set "EXPECT_PORT="
for %%A in (%*) do (
    if defined EXPECT_PORT (
        set "PORT=%%~A"
        set "EXPECT_PORT="
    ) else (
        if /i "%%~A"=="--no-open" set "OPEN_BROWSER=0"
        if /i "%%~A"=="--help" set "OPEN_BROWSER=0"
        if /i "%%~A"=="-h" set "OPEN_BROWSER=0"
        if /i "%%~A"=="--port" set "EXPECT_PORT=1"
        if /i "%%~A"=="-Port" set "EXPECT_PORT=1"
    )
)
echo(%PORT%| findstr /r "^[0-9][0-9]*$" >nul || set "PORT=44080"
if "%OPEN_BROWSER%"=="1" start "" /b cmd /c "ping -n 2 127.0.0.1 >nul & start "" http://127.0.0.1:%PORT%"
node --expose-gc "%~dp0server.mjs" %*
