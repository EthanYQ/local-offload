@echo off
rem Double-click to stop the local-offload bridge: the tunnel, Mutagen (paused,
rem not deleted), the extension tunnel and the debug Chrome. Your everyday Chrome is
rem not touched. Extra arguments are passed to stop-bridge.ps1.
setlocal
title local-offload bridge (stop)
set "PWSH="
for /f "delims=" %%P in ('where pwsh.exe 2^>nul') do if not defined PWSH set "PWSH=%%P"
if not defined PWSH if exist "%ProgramFiles%\PowerShell\7\pwsh.exe" set "PWSH=%ProgramFiles%\PowerShell\7\pwsh.exe"
if not defined PWSH (
  echo PowerShell 7 ^(pwsh.exe^) was not found.
  pause
  exit /b 1
)
"%PWSH%" -NoProfile -ExecutionPolicy Bypass -File "%~dp0stop-bridge.ps1" -StopChrome %*
set "CODE=%ERRORLEVEL%"
echo.
if not "%CODE%"=="0" goto :failed
echo Bridge stopped. Closing in 3 seconds...
timeout /t 3 >nul
exit /b 0

:failed
echo Stopping reported a problem (exit %CODE%). Read the messages above.
pause
exit /b %CODE%
