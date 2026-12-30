@echo off
rem Windows Updates - double-click to start it.
rem Each time, this makes (or refreshes) the Windows Updates shortcut in this folder and in the Start menu,
rem then starts Windows Updates from it. After the first run you can use the shortcut, the Start menu or
rem a pinned taskbar button instead: they start Windows Updates without a console window.
rem The execution-policy bypass applies to Windows Updates's own run only; no Windows settings are changed.
rem If Windows Updates doesn't open, run   "Windows Updates.cmd" debug   to start it in this window and see any errors.
setlocal
set "PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if /i "%~1"=="debug" (
    "%PS%" -NoProfile -ExecutionPolicy Bypass -STA -File "%~dp0Windows-Updates.ps1"
    pause
    exit /b
)
"%PS%" -NoProfile -ExecutionPolicy Bypass -File "%~dp0New-WindowsUpdatesShortcut.ps1" -Launch
if errorlevel 1 pause
