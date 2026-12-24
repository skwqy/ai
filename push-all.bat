@echo off
setlocal EnableExtensions
REM Commit and push changes in both repositories to GitHub.
REM Usage:
REM   push-all.bat "commit message"        -> commit tracked changes only
REM   push-all.bat -a "commit message"     -> include untracked files too
REM   push-all.bat                         -> use default message

set "INCLUDE_UNTRACKED=0"
if /I "%~1"=="-a" (
  set "INCLUDE_UNTRACKED=1"
  set "MSG=%~2"
) else (
  set "MSG=%~1"
)
if not defined MSG set "MSG=docs: update notes"

echo.
echo Commit message: %MSG%
if "%INCLUDE_UNTRACKED%"=="1" (
  echo Mode: tracked + untracked files
) else (
  echo Mode: tracked files only ^(use -a to include untracked files^)
)

set "FAILED=0"
call :PushRepo "D:\ai" "%MSG%" "%INCLUDE_UNTRACKED%" || set "FAILED=1"
call :PushRepo "D:\code\workspace" "%MSG%" "%INCLUDE_UNTRACKED%" || set "FAILED=1"

echo.
if "%FAILED%"=="1" (
  echo [RESULT] One or more pushes FAILED.
) else (
  echo [RESULT] All repositories pushed successfully.
)
exit /b %FAILED%

:PushRepo
echo.
echo ========= Push: %~1 =========
if "%~3"=="1" (
  for /f "delims=" %%s in ('git -C "%~1" status --porcelain 2^>^&1') do goto :HasChanges
) else (
  for /f "delims=" %%s in ('git -C "%~1" status --porcelain -uno 2^>^&1') do goto :HasChanges
)
echo [SKIP] No tracked changes in %~1
exit /b 0

:HasChanges
git -C "%~1" status --short
if "%~3"=="1" (
  git -C "%~1" add -A
) else (
  git -C "%~1" add -u
)
if errorlevel 1 (
  echo [ERROR] git add failed: %~1
  exit /b 1
)
git -C "%~1" commit -m "%~2"
if errorlevel 1 (
  echo [ERROR] git commit failed: %~1
  exit /b 1
)
git -C "%~1" push
if errorlevel 1 (
  echo [ERROR] git push failed: %~1
  exit /b 1
)
echo [OK] Pushed: %~1
exit /b 0
