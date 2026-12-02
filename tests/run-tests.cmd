@echo off
rem Launcher tests (Pester 3.4, ships with Windows)
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0run-tests.ps1" %*
