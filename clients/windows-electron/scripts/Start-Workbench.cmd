@echo off
chcp 65001 >nul
if not exist "%~dp0SMS Success Monitor\SMS Success Monitor.exe" (
  echo 请右键点击 ZIP，选择「全部解压」，然后从解压后的文件夹打开。
  pause
  exit /b 1
)
start "" "%~dp0SMS Success Monitor\SMS Success Monitor.exe"
