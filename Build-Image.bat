@echo off
setlocal
pwsh -NoProfile -File "%~dp0Build-Image.ps1" %*
exit /b %ERRORLEVEL%
