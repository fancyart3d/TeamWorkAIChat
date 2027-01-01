@echo off
rem Copyright (c) 2026 fancyart3d.com - licensed under the GNU General Public License v3.0 only (GPL-3.0-only), see LICENSE in the repository root
setlocal
cd /d "%~dp0"
echo TeamWorkAI Chat v3.1.0
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0TeamWorkAI.Chat.ps1" %*
set "CHAT_EXIT_CODE=%ERRORLEVEL%"
echo.
if not "%CHAT_EXIT_CODE%"=="0" (
    echo TeamWorkAI Chat exited with code %CHAT_EXIT_CODE%.
)
echo Press any key to close this window.
pause >nul
exit /b %CHAT_EXIT_CODE%
