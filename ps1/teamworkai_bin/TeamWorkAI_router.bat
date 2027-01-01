@echo off
rem Copyright (c) 2026 fancyart3d.com - licensed under the GNU General Public License v3.0 only (GPL-3.0-only), see LICENSE in the repository root
rem ====================================================================
rem  TeamWorkAI router launcher (llama-server).
rem  Lives in the SAME folder as TeamWorkAI_models.ini and the
rem  TeamWorkAI*.ps1 scripts (teamworkai_bin). %~dp0 is the folder of
rem  THIS bat, so the models preset is always taken from next to it -
rem  no hardcoded ini path.
rem  Prefers TeamWorkAI_models.ini; falls back to models.ini (old
rem  name) if the renamed copy is not present in this folder yet.
rem  ASCII-only ON PURPOSE (cmd.exe code page).
rem ====================================================================
setlocal
set "PRESET=%~dp0TeamWorkAI_models.ini"
if not exist "%PRESET%" set "PRESET=%~dp0models.ini"
if not exist "%PRESET%" (
    echo [error] models preset not found next to this bat:
    echo         %~dp0TeamWorkAI_models.ini
    echo Put TeamWorkAI_models.ini ^(or models.ini^) in this folder.
    pause
    exit /b 1
)
echo [run] llama-server preset: %PRESET%
cd /d C:\llama

C:\llama_1_cuda\llama-server.exe ^
 --models-preset "%PRESET%" ^
 --models-max 1 ^
 --metrics ^
 --host 127.0.0.1 --port 8080 ^
 --api-key Q36 ^
 --timeout 21600

pause
endlocal
