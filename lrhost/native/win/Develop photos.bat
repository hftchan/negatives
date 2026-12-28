@echo off
rem Drag RAF scans onto this file. Each becomes a 16-bit TIFF next to the original, which is not changed.
if "%~1"=="" (
  echo Drag one or more RAF files onto this file to develop them.
  pause
  exit /b
)
:next
if "%~1"=="" goto done
echo Developing %~nx1
"%~dp0NegativesCLI-win64.exe" develop "%~f1" "%~dpn1.tif" --ca --dust 0.7
shift
goto next
:done
pause
