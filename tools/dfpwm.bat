@echo off
chcp 65001 >nul
cd /d "%~dp0"

set count=0
for %%f in (*.mp3 *.mp4) do call :convert "%%f"

if %count%==0 echo No mp3 or mp4 files found in this folder.
echo.
echo Done: %count% file(s) converted.
pause
exit /b

:convert
echo Converting: %~1
ffmpeg -nostdin -hide_banner -loglevel error -y -i "%~1" -vn -ac 1 -ar 32768 -c:a dfpwm "%~n1.dfpwm"
if errorlevel 1 (
    echo   FAILED: %~1
) else (
    set /a count+=1
)
exit /b
