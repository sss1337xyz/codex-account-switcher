@echo off
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0codex_accounts.ps1" %*
if errorlevel 1 pause
