@echo off
rem Copyright (c) 2026 fancyart3d.com - licensed under the GNU General Public License v3.0 only (GPL-3.0-only), see LICENSE in the repository root
rem ====================================================================
rem  TeamWorkAI start hidden - one-click hidden cascade launcher.
rem  Starts, in order (service windows hidden, no taskbar entries):
rem    1) llama-server router (port 8080, --metrics)  -> router.log
rem    2) chat server TeamWorkAI.Chat.ps1 (port 8090) -> chat.log
rem    3) runner TeamWorkAI.ps1 (task-wait mode)      -> runner.log
rem  The runner sees port 8090 already busy and REUSES the chat started
rem  here instead of starting its own minimized copy (Run.ps1 port check).
rem  The runner opens the browser chat tab itself (dedup-aware).
rem  TWAI-TABDEDUP3: exactly one chat tab. The chat stamps its claim in
rem  memory at startup (before its 3-sec probe window) and reports the claim
rem  age as browser_opened_age_sec on /api/version. The runner opens a tab
rem  only when the tab is dead AND the claim is older than 30 seconds (or
rem  missing). No more duplicate tabs on cold browser start.
rem  THIS window is the control window: press any key to stop the whole
rem  cascade (runs TeamWorkAI_stop.bat). Closing with X does NOT stop
rem  the services - use the key or TeamWorkAI_stop.bat.
rem  TEAMWORKAI_API_TOKEN is required by the runner (same as TeamWorkAI.bat).
rem  ASCII-only ON PURPOSE (cmd.exe code page).
rem ====================================================================
setlocal
chcp 65001 >nul
title TeamWorkAI - hidden start

cd /d "%~dp0"

set "TEAMWORKAI_API_TOKEN=Q36"
rem Workspace root for the runner: two levels up from this bat
rem (teamworkai_bin -> ps1 -> buildMe). Must match the chat workspace
rem (pointer/sessions/layout live there). env TEAMWORKAI_ROOT wins over
rem the runner default (Documents\TeamWorkAI) - see TeamWorkAI.ps1.
for /f "usebackq delims=" %%a in (`powershell.exe -NoProfile -Command "[System.IO.Path]::GetFullPath('%~dp0..\..\')"`) do set "TEAMWORKAI_ROOT=%%a"

set "LOGDIR=%~dp0..\..\tmp\teamworkai\bridge\telemetry"
if not exist "%LOGDIR%" mkdir "%LOGDIR%"
rem --- TWAI-CONLOG-ROTATE1: console_live.log of the previous cascade generation ---
rem moves to the archive as well: the Dispatcher / Console Live tabs read its tail,
rem and stale history looked like a live run. Any failure is non-fatal.
set "CONLOG=%~dp0..\..\tmp\teamworkai\logs\console_live.log"

rem --- TWAI-BINCLEAR3: archive previous cascade telemetry (keep 2 generations) ---
rem Services are stopped at this point (control window key or TeamWorkAI_stop.bat), so the
rem whole telemetry folder moves atomically. Any failure is non-fatal: the
rem cascade still starts and the service redirects re-create/truncate the logs.
set "TELARCH=%~dp0..\..\tmp\teamworkai\archive\telemetry"
set "ROTSTAMP="
for /f "usebackq delims=" %%a in (`powershell.exe -NoProfile -Command "Get-Date -Format 'yyyyMMdd-HHmmss'"`) do set "ROTSTAMP=%%a"
set "ROTATE=0"
for %%F in ("%LOGDIR%\router.log" "%LOGDIR%\runner.log" "%LOGDIR%\chat.log") do if exist %%~F if %%~zF GTR 0 set "ROTATE=1"
if not "%ROTSTAMP%"=="" if "%ROTATE%"=="1" (
    if not exist "%TELARCH%" mkdir "%TELARCH%"
    move /y "%LOGDIR%" "%TELARCH%\%ROTSTAMP%" >nul 2>&1
    if not exist "%LOGDIR%" mkdir "%LOGDIR%"
    rem keep only the 2 newest generations (names are timestamp-prefixed)
    for /f "skip=2 delims=" %%D in ('dir /b /o-n /ad "%TELARCH%" 2^>nul') do rd /s /q "%TELARCH%\%%D"
)
rem --- TWAI-CONLOG-ROTATE1: move console_live.log next to the generation archive ---
if not "%ROTSTAMP%"=="" if exist "%CONLOG%" (
    if not exist "%TELARCH%" mkdir "%TELARCH%"
    move /y "%CONLOG%" "%TELARCH%\%ROTSTAMP%__console_live.log" >nul 2>&1
    rem keep only the 2 newest rotated console logs (sort by timestamp name)
    for /f "skip=2 delims=" %%L in ('dir /b /o-n "%TELARCH%\*__console_live.log" 2^>nul') do del /f /q "%TELARCH%\%%L" >nul 2>&1
)

echo [1/3] Starting router: llama-server (hidden, port 8080)...
start /b "" cmd /c "C:\llama_1_cuda\llama-server.exe --models-preset %~dp0TeamWorkAI_models.ini --models-max 1 --metrics --host 127.0.0.1 --port 8080 --api-key Q36 --timeout 21600 > %LOGDIR%\router.log 2>&1"

call :wait_port 8080 120
if "%PORT_OK%"=="1" (
    echo     Router is up on port 8080.
) else (
    echo [ERROR] llama-server did not bind port 8080 within 120 sec.
    echo [hint ] Read %LOGDIR%\router.log and check llama-server arguments.
)

echo [2/3] Starting chat server: TeamWorkAI.Chat.ps1 (hidden, port 8090)...
start /b "" cmd /c "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0TeamWorkAI.Chat.ps1" > "%LOGDIR%\chat.log" 2>&1"

call :wait_port 8090 30
if "%PORT_OK%"=="1" (
    echo     Chat is up on port 8090.
) else (
    echo [ERROR] chat server did not bind port 8090 within 30 sec.
    echo [hint ] Read %LOGDIR%\chat.log.
)

echo [3/3] Starting runner: TeamWorkAI.ps1 (hidden, task-wait mode)...
start /b "" cmd /c "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0TeamWorkAI.ps1" > "%LOGDIR%\runner.log" 2>&1"

echo.
echo All services started hidden. Browser chat (runner opens the tab):
echo   http://127.0.0.1:8090/
echo.
echo Logs:
echo   router: %LOGDIR%\router.log
echo   chat  : %LOGDIR%\chat.log
echo   runner: %LOGDIR%\runner.log
echo.
echo To stop everything: press any key in this window (runs TeamWorkAI_stop.bat)
echo or run TeamWorkAI_stop.bat in another window.
echo.
pause >nul

call "%~dp0TeamWorkAI_stop.bat"

endlocal
exit /b

:wait_port
rem Wait up to %2 seconds for 127.0.0.1:%1 to accept TCP connections.
rem Sets PORT_OK=1 on success, 0 on timeout. ASCII-only on purpose.
set "PORT_OK=0"
for /L %%i in (1,1,%2) do (
    powershell.exe -NoProfile -Command "if ((Test-NetConnection -ComputerName 127.0.0.1 -Port %1 -WarningAction SilentlyContinue).TcpTestSucceeded) { exit 0 } else { exit 1 }" >nul 2>&1
    if not errorlevel 1 (
        set "PORT_OK=1"
        goto :wait_port_done
    )
    timeout /t 1 /nobreak >nul
)
:wait_port_done
exit /b