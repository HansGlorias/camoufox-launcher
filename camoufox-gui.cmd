@echo off
rem Camoufox launcher window (WPF). Camoufox.exe next to this file does the same
rem without any console; it is built on the first start of the window.
rem Command-line keys (-Validate, -Generate, -List...) are in camoufox.cmd.
if exist "%~dp0Camoufox.exe" (
    start "" "%~dp0Camoufox.exe" %*
) else (
    start "" powershell -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "%~dp0launcher\camoufox-gui.ps1" %*
)
