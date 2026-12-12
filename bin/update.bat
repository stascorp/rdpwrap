@echo off
if not exist "%~dp0Update-RDPWrapIni.ps1" goto :legacy
if not "%~1"=="" goto :versioned
if defined RDPWRAP_INI_URL goto :versioned
for /f "tokens=3" %%B in ('reg query "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion" /v CurrentBuild 2^>nul') do if %%B GEQ 22000 goto :versioned

:legacy
if not exist "%~dp0RDPWInst.exe" goto :error
"%~dp0RDPWInst" -w
echo.
goto :anykey
:error
echo [-] Installer executable not found.
echo Please extract all files from the downloaded package or check your anti-virus.
:anykey
pause
exit /b

:versioned
powershell.exe -NoLogo -NoProfile -NonInteractive -File "%~dp0Update-RDPWrapIni.ps1" %*
set "rdpwrapUpdateResult=%errorlevel%"
if "%~1"=="" pause
exit /b %rdpwrapUpdateResult%
