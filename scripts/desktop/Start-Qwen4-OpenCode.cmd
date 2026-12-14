@echo off
rem Double-click launcher: loads the model, starts the local server, wires OpenCode.
rem Extra arguments are passed through, e.g.  Start-Qwen4-OpenCode.cmd -Stop   or   ... -Port 8090
setlocal
chcp 65001 >nul
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Start-Qwen4-OpenCode.ps1" %*
if errorlevel 1 pause
