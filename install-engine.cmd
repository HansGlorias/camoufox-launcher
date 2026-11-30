@echo off
rem Installs the Camoufox engine from github.com/daijro/camoufox releases into
rem engine\<version>\ and applies engine-overrides\. Keys: launcher\install-engine.ps1
rem (-List, -Version x, -Pre, -Apply, -ZipPath zip, -Force).
chcp 65001 >nul
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0launcher\install-engine.ps1" %*
echo.
pause
