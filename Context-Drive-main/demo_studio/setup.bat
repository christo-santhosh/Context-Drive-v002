@echo off
setlocal enabledelayedexpansion
cd /d "%~dp0"

echo ============================================================
echo   ContextDrive Demo Studio - Portable Setup (Windows)
echo ============================================================
echo Working directory: %CD%

where py >nul 2>&1
if %ERRORLEVEL% EQU 0 (
    py -3.12 --version >nul 2>&1
    if %ERRORLEVEL% EQU 0 (
        set "PY_CMD=py -3.12"
        goto :found_python
    )
)

where python >nul 2>&1
if %ERRORLEVEL% EQU 0 (
    for /f "tokens=2 delims= " %%v in ('python --version 2^>^&1') do (
        echo %%v | findstr /b "3.12" >nul
        if !ERRORLEVEL! EQU 0 (
            set "PY_CMD=python"
            goto :found_python
        )
    )
)

echo [ERROR] Python 3.12 was not found on PATH or via the Windows 'py -3.12' launcher.
echo Please install Python 3.12 (64-bit) from https://www.python.org/downloads/
echo and re-run setup.bat.
pause
exit /b 1

:found_python
echo [OK] Using Python: %PY_CMD%
%PY_CMD% --version

if exist ".venv\Scripts\python.exe" (
    echo [INFO] Removing old .venv to ensure clean paths after any relocation...
    rmdir /s /q ".venv"
)

echo [STEP 1/3] Creating local virtual environment in "%CD%\.venv"...
%PY_CMD% -m venv .venv
if %ERRORLEVEL% NEQ 0 (
    echo [ERROR] Failed to create virtual environment.
    pause
    exit /b 1
)

echo [STEP 2/3] Upgrading pip inside .venv...
".venv\Scripts\python.exe" -m pip install --upgrade pip
if %ERRORLEVEL% NEQ 0 (
    echo [ERROR] Failed to upgrade pip.
    pause
    exit /b 1
)

echo [STEP 3/3] Installing dependencies from requirements.txt...
".venv\Scripts\python.exe" -m pip install -r requirements.txt
if %ERRORLEVEL% NEQ 0 (
    echo [ERROR] Dependency installation failed. Check internet connectivity and errors above.
    pause
    exit /b 1
)

echo.
echo ============================================================
echo [SUCCESS] Setup complete! Run run.bat to start Demo Studio.
echo ============================================================
if not defined DEMO_STUDIO_NONINTERACTIVE pause
exit /b 0
