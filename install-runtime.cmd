@echo off
rem Installs portable Python + camoucore (identity generator) into runtime\.
rem Keys: launcher\install-runtime.ps1 (-Check, -Force).
chcp 65001 >nul
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0launcher\install-runtime.ps1" %*
echo.
pause
