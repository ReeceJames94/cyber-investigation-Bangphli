@echo off
chcp 65001 >nul
title ยกเลิกเปิดระบบอ่านบัตร ปชช. อัตโนมัติ (สภ.บางพลี)

set "STARTUP_DIR=%APPDATA%\Microsoft\Windows\Start Menu\Programs\Startup"
set "VBS_FILE=%STARTUP_DIR%\BangphliSmartCardBridge.vbs"

echo ======================================================================
echo   ยกเลิกการเปิดอัตโนมัติและหยุดตัวเชื่อมอ่านบัตร ปชช. (สภ.บางพลี)
echo ======================================================================
echo.

if exist "%VBS_FILE%" (
    del /f /q "%VBS_FILE%"
    echo [สำเร็จ] ลบทางลัดเปิดอัตโนมัติเรียบร้อยแล้ว
) else (
    echo [ข้อมูล] ไม่พบทางลัดเปิดอัตโนมัติในเครื่องนี้
)

powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -like '*thai_id_bridge.ps1*' } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue; Write-Host ('[หยุดโปรเซส] PID ' + $_.ProcessId) }"

echo.
echo เสร็จสิ้นครับ
pause
