@echo off
rem ssh ProxyCommand for local-offload, written into ~/.ssh/config by `run-task.ps1 -Task proxy-apply`:
rem   ProxyCommand "<skill>\working\proxy-connect.cmd" "<connect.exe>" %h %p
rem Reads the proxy URL (scheme://host:port; http, socks5 or socks5h) from
rem %LOCAL_OFFLOAD_PROXY_FILE%, default %USERPROFILE%\.local-offload\proxy.url, and connects
rem through it with connect.exe (Git for Windows). No file or an empty one: a direct connection.
rem Never prints the proxy.
setlocal EnableExtensions DisableDelayedExpansion
set "CONNECT=%~1"
set "PF=%LOCAL_OFFLOAD_PROXY_FILE%"
if not defined PF set "PF=%USERPROFILE%\.local-offload\proxy.url"
set "URL="
if exist "%PF%" set /p URL=<"%PF%"
if not defined URL goto direct
set "SCHEME=" & set "PHOST=" & set "PPORT="
for /f "tokens=1-3 delims=:/" %%a in ("%URL%") do (
  set "SCHEME=%%a"
  set "PHOST=%%b"
  set "PPORT=%%c"
)
if not defined PPORT goto bad
if /i "%SCHEME%"=="http" "%CONNECT%" -H "%PHOST%:%PPORT%" %2 %3 & exit /b
if /i "%SCHEME%"=="socks5" "%CONNECT%" -S "%PHOST%:%PPORT%" %2 %3 & exit /b
if /i "%SCHEME%"=="socks5h" "%CONNECT%" -R remote -S "%PHOST%:%PPORT%" %2 %3 & exit /b
:bad
>&2 echo local-offload: the proxy file is not a valid http, socks5 or socks5h URL; not connecting.
exit /b 2
:direct
"%CONNECT%" %2 %3
exit /b
