@echo off
rem Double-click for an agent terminal on the reasoning side. It reconnects after a lost
rem connection. Extra arguments are passed to agent-terminal.ps1.
setlocal
title local-offload agent
call :find_pwsh || goto :no_pwsh
"%PWSH%" -NoProfile -ExecutionPolicy Bypass -File "%~dp0agent-terminal.ps1" %*
set "CODE=%ERRORLEVEL%"
if not "%CODE%"=="0" pause
exit /b %CODE%

:find_pwsh
set "PWSH="
for /f "delims=" %%P in ('where pwsh.exe 2^>nul') do if not defined PWSH set "PWSH=%%P"
if not defined PWSH if exist "%ProgramFiles%\PowerShell\7\pwsh.exe" set "PWSH=%ProgramFiles%\PowerShell\7\pwsh.exe"
if defined PWSH exit /b 0
exit /b 1

:no_pwsh
echo PowerShell 7 ^(pwsh.exe^) was not found. Install it with:
echo   winget install --id Microsoft.PowerShell --source winget
pause
exit /b 1
