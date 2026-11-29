@echo off
rem Run ./infra with Git for Windows bash, from PowerShell or cmd:  .\infra.cmd up
setlocal
set "GITBASH=%ProgramFiles%\Git\bin\bash.exe"
if not exist "%GITBASH%" for /f "delims=" %%G in ('where git.exe 2^>nul') do if not defined FOUND set "FOUND=1" & set "GITBASH=%%~dpG..\bin\bash.exe"
if not exist "%GITBASH%" (
  echo Khong tim thay Git Bash. Cai Git for Windows: winget install Git.Git 1>&2
  exit /b 1
)
"%GITBASH%" "%~dp0infra" %*
exit /b %ERRORLEVEL%
