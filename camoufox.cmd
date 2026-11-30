@echo off
rem Camoufox launcher. No arguments: start the last used identity (or the menu if there is none).
rem With arguments: passed to launcher\launch-camoufox.ps1 (e.g. -Menu, -Validate).
mode con cols=110 lines=28 >nul
chcp 65001 >nul
if "%~1"=="" (
    if exist "%~dp0identities\.last" (
        powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0launcher\launch-camoufox.ps1" -Last
    ) else (
        powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0launcher\launch-camoufox.ps1"
    )
) else (
    powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0launcher\launch-camoufox.ps1" %*
)
if errorlevel 1 pause
