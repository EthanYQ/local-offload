@echo off
rem Double-click to start the local-offload bridge: Mutagen sync, the SSH reverse
rem tunnel and the GPU debug Chrome. Safe to run again at any time; it only starts
rem what is not running. Extra arguments are passed to start-bridge.ps1.
setlocal
title local-offload bridge
call :find_pwsh || goto :no_pwsh
"%PWSH%" -NoProfile -ExecutionPolicy Bypass -File "%~dp0start-bridge.ps1" %*
set "CODE=%ERRORLEVEL%"
echo.
if not "%CODE%"=="0" goto :failed
echo Bridge is up. Claude Code on the reasoning side can work now. Closing in 5 seconds...
timeout /t 5 >nul
exit /b 0

:failed
rem Kept out of a ( ) block: a ")" in the checkout path would end the block early.
echo The bridge is not fully up (exit %CODE%). Read the messages above.
echo Logs: "%~dp0ssh-tunnel.err.log" and "%~dp0chrome-cdp.log"
pause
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
