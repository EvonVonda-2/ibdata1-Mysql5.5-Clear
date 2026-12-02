@echo off
cd /d "%~dp0"

REM 需要管理员才能 Stop/Start MySQL 服务；未提权则自动 UAC 提权重开
net session >nul 2>&1
if errorlevel 1 (
  echo 需要管理员权限，正在请求提权...
  powershell.exe -NoProfile -ExecutionPolicy Bypass -Command ^
    "Start-Process -FilePath '%~f0' -Verb RunAs"
  exit /b
)

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0mysql55-reclaim-gui.ps1"
if errorlevel 1 pause
