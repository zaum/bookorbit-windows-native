@echo off
rem Starts BookOrbit through cmd.exe so a restrictive PowerShell execution policy
rem cannot block the start script. The script waits for the health endpoint and
rem exits non-zero when a step fails.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0start-bookorbit.ps1"
exit /b %ERRORLEVEL%
