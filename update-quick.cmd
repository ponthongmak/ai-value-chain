@echo off
rem Quick update: financial figures (Yahoo, no AI) + news for all 7 layers (light AI).
rem Parts that are still fresh are skipped. Safe to run every day.
rem AI analyses and AI judgment are long and token-heavy: run them from the Update panel, one stock or one sector at a time.
cd /d "%~dp0"
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0tools\update.ps1" -Scope quick
pause
