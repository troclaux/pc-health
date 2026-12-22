@echo off
rem Double-click this file to run pc-health-windows.ps1 as Administrator.
rem Both files must be in the same folder.
set "PC_HEALTH_SCRIPT=%~dp0pc-health-windows.ps1"
if exist "%PC_HEALTH_SCRIPT%" goto start
echo pc-health-windows.ps1 was not found next to this file.
echo If you opened this from inside a ZIP, extract the ZIP first.
pause
exit /b 1

:start
echo Click Yes when Windows asks for permission.
powershell -NoProfile -Command "$quote = [char]34; Start-Process cmd -Verb RunAs -ErrorAction Stop -ArgumentList ('/c powershell -NoProfile -ExecutionPolicy Bypass -File ' + $quote + $env:PC_HEALTH_SCRIPT + $quote + ' -Days 30 & pause')"
if not errorlevel 1 exit /b 0
echo Administrator permission was not given, so nothing was run.
pause
exit /b 1
