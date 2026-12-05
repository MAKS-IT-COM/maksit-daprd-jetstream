@echo off
setlocal
pwsh -NoProfile -File "%~dp0Build-Image.ps1" -Push %*
exit /b %ERRORLEVEL%
