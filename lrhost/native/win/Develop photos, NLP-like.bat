@echo off
rem Drag RAF scans onto this file. Each becomes a 16-bit TIFF in the NLP-like style next to the original, which is not changed.
rem A file roll.cal from the mini PC next to the photos or next to this file also takes out the dust on the sensor.
if "%~1"=="" (
  echo Drag one or more RAF files onto this file to develop them.
  pause
  exit /b
)
:next
if "%~1"=="" goto done
echo Developing %~nx1
set "SENSOR="
if exist "%~dp0roll.cal" set SENSOR=--sensor "%~dp0roll.cal"
if exist "%~dp1roll.cal" set SENSOR=--sensor "%~dp1roll.cal"
"%~dp0NegativesCLI-win64.exe" develop "%~f1" "%~dpn1 NLP-like.tif" --style 10 --ca --dust 0.7 %SENSOR%
shift
goto next
:done
pause
