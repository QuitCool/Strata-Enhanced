@echo off
rem Double-click launcher: loads the model, starts the local server, wires OpenCode.
rem Extra arguments are passed through, e.g.  Start-Qwen4-OpenCode.cmd -Stop   or   ... -Port 8090
setlocal
chcp 65001 >nul
rem Defaults applied by Start-Qwen4-OpenCode.ps1: -Alpha 0.5, temperature 0.7, top_p 0.95, top_k 20
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Start-Qwen4-OpenCode.ps1" %*
if errorlevel 1 pause
