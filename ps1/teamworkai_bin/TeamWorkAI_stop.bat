@echo off
rem Copyright (c) 2026 fancyart3d.com - licensed under the GNU General Public License v3.0 only (GPL-3.0-only), see LICENSE in the repository root
rem ====================================================================
rem  TeamWorkAI_stop.bat - stops the whole cascade started by
rem  TeamWorkAI_start.bat (or any of its parts): llama-server
rem  (router), the runner (TeamWorkAI.ps1) and the chat
rem  (TeamWorkAI.Chat.ps1), then closes their console windows.
rem  Optional argument "browser": also close the browser window that
rem  shows the chat tab.
rem  Automatically closes this window 2 seconds after completion.
rem  ASCII-only ON PURPOSE (cmd.exe code page).
rem ====================================================================
setlocal
title TeamWorkAI - stop

rem TWAI-TABCLOSE1: optional "browser" argument - also close the browser
rem window that shows the chat tab (invoked hidden from the chat tab).
set "STOPBROWSER=0"
if /i "%~1"=="browser" set "STOPBROWSER=1"

echo [1/4] Stopping llama-server (router)...
taskkill /F /IM llama-server.exe >nul 2>&1

echo [2/4] Stopping runner and chat (PowerShell by command line)...
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Get-CimInstance Win32_Process -Filter \"Name='powershell.exe'\" | Where-Object { $_.CommandLine -match 'TeamWorkAI\.ps1|TeamWorkAI\.Chat\.ps1' -and $_.ProcessId -ne $PID } | ForEach-Object { Write-Host ('  stopping pid ' + $_.ProcessId); Stop-Process -Id $_.ProcessId -Force }"

echo [3/4] Closing leftover console windows...
taskkill /F /FI "WINDOWTITLE eq TeamWorkAI router*" >nul 2>&1
taskkill /F /FI "WINDOWTITLE eq buildMe teamworkai*" >nul 2>&1

echo [4/4] Closing browser window with the chat tab...
if "%STOPBROWSER%"=="1" (
    powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Get-Process | Where-Object { $_.MainWindowTitle -like '*TeamWorkAI Chat*' } | ForEach-Object { Write-Host ('  closing browser window pid ' + $_.ProcessId); [void]$_.CloseMainWindow(); Start-Sleep -Milliseconds 800; if (-not $_.HasExited) { Stop-Process -Id $_.ProcessId -Force } }"
) else (
    echo Browser tab stays open - close it manually.
)

echo.
echo ==========================================
echo [DONE] TeamWorkAI shutdown completed.
echo ==========================================
echo Closing window in 2 seconds...

timeout /t 2 /nobreak >nul

endlocal
exit /b 0