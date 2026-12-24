@echo off
setlocal EnableExtensions
REM Pull latest changes for both repositories.
REM Usage: pull-all.bat

set "FAILED=0"
call :PullRepo "D:\ai" || set "FAILED=1"
call :PullRepo "D:\code\workspace" || set "FAILED=1"

echo.
if "%FAILED%"=="1" (
  echo [RESULT] One or more pulls FAILED.
) else (
  echo [RESULT] All repositories pulled successfully.
)
exit /b %FAILED%

:PullRepo
echo.
echo ========= Pull: %~1 =========
git -C "%~1" pull
if errorlevel 1 (
  echo [ERROR] Pull failed: %~1
  exit /b 1
)
echo [OK] Pull succeeded: %~1
exit /b 0
