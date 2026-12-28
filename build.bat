@echo off
setlocal enabledelayedexpansion

REM Usage: build.bat [device_id]
REM Default device: fenix7pro
set "DEVICE=%~1"
if "%DEVICE%"=="" set "DEVICE=fenix7pro"

set "SCRIPT_DIR=%~dp0"
set "CFG_FILE=%APPDATA%\Garmin\ConnectIQ\current-sdk.cfg"

if not exist "%CFG_FILE%" (
    echo [ERROR] Connect IQ SDK config not found: %CFG_FILE%
    exit /b 1
)

set /p SDK_HOME=<"%CFG_FILE%"
set "MONKEYC=%SDK_HOME%\bin\monkeyc.bat"
set "CONNECTIQ=%SDK_HOME%\bin\connectiq.bat"
set "MONKEYDO=%SDK_HOME%\bin\monkeydo.bat"

REM Use existing developer key (parent folder or project folder)
if exist "%SCRIPT_DIR%developer_key.der" (
    set "DEV_KEY=%SCRIPT_DIR%developer_key.der"
) else if exist "%SCRIPT_DIR%..\developer_key" (
    set "DEV_KEY=%SCRIPT_DIR%..\developer_key"
) else if exist "%SCRIPT_DIR%..\developer_key.der" (
    set "DEV_KEY=%SCRIPT_DIR%..\developer_key.der"
) else (
    echo [ERROR] Developer key not found!
    exit /b 1
)

if not exist "%SCRIPT_DIR%bin" mkdir "%SCRIPT_DIR%bin"

echo [1/3] Compiling SkiTelemetry for %DEVICE%...
call "%MONKEYC%" -d %DEVICE% -f "%SCRIPT_DIR%monkey.jungle" -o "%SCRIPT_DIR%bin\SkiTelemetry.prg" -y "%DEV_KEY%" -w
if errorlevel 1 (
    echo [ERROR] Compilation failed!
    exit /b %errorlevel%
)
echo [OK] Built %SCRIPT_DIR%bin\SkiTelemetry.prg

echo [2/3] Launching Connect IQ Simulator...
tasklist /FI "IMAGENAME eq simulator.exe" 2>NUL | find /I "simulator.exe" >NUL
if errorlevel 1 (
    start "" "%CONNECTIQ%"
    timeout /t 4 /nobreak >NUL
)

echo [3/3] Loading SkiTelemetry.prg into simulator (%DEVICE%)...
call "%MONKEYDO%" "%SCRIPT_DIR%bin\SkiTelemetry.prg" %DEVICE%
if errorlevel 1 (
    echo [WARN] monkeydo returned exit code %errorlevel%.
    exit /b %errorlevel%
)

echo [DONE] SkiTelemetry is running on %DEVICE%!
endlocal
