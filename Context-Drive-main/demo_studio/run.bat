@echo off
setlocal
cd /d "%~dp0"

if not exist ".venv\Scripts\python.exe" (
    echo [ERROR] Local virtual environment ".venv" not found in "%CD%".
    echo Please run setup.bat first ^(or re-run setup.bat if you copied this folder^).
    if not defined DEMO_STUDIO_NONINTERACTIVE pause
    exit /b 1
)

call ".venv\Scripts\activate.bat"
".venv\Scripts\python.exe" -u main.py
set "EXIT_CODE=%ERRORLEVEL%"

if %EXIT_CODE% NEQ 0 (
    echo.
    echo [ERROR] ContextDrive Demo Studio exited with code %EXIT_CODE%.
    echo Check "%CD%\logs\demo_studio.log" for details.
    if not defined DEMO_STUDIO_NONINTERACTIVE pause
)
exit /b %EXIT_CODE%
