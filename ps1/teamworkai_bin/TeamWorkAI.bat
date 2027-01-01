@echo off
rem Copyright (c) 2026 fancyart3d.com - licensed under the GNU General Public License v3.0 only (GPL-3.0-only), see LICENSE in the repository root
rem ====================================================================
rem  buildMe teamworkai - launcher for teamworkai.ps1 (keep it in the SAME
rem  folder as teamworkai.ps1: D:\ai\buildMe\ps1\).
rem
rem  ASCII-only ON PURPOSE: cmd.exe renders non-ASCII echo lines
rem  according to the current console code page and turns them into
rem  mojibake. UTF-8 code page is set below; the Cyrillic-capable
rem  TrueType font is switched by teamworkai.ps1 itself at startup.
rem ====================================================================
setlocal
chcp 65001 >nul
color 0F
title buildMe teamworkai

cd /d "%~dp0"

set "TEAMWORKAI_API_TOKEN=Q36"

set "PS1=teamworkai.ps1"
if not exist "%PS1%" (
    echo [error] teamworkai.ps1 not found next to this bat: "%PS1%"
    echo [hint ] teamworkai.bat must live in D:\ai\buildMe\ps1\
    pause
    exit /b 1
)

echo [run] %PS1%
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%PS1%"
set "EC=%ERRORLEVEL%"
echo.
echo [exit] code %EC% - press any key to close this window
pause >nul
endlocal & exit /b %EC%