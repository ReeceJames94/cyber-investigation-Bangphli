@echo off
chcp 65001 >nul
title ระบบสนับสนุนงานสืบสวนสอบสวนคดีออนไลน์ สภ.บางพลี (Port 8000)

cd /d "%~dp0"

echo ======================================================================
echo   ระบบสนับสนุนงานสืบสวนสอบสวนคดีออนไลน์ สภ.บางพลี
echo   กำลังตรวจสอบสภาพแวดล้อมและเริ่มระบบบนพอร์ต 8000...
echo ======================================================================
echo.

where node >nul 2>&1
if %errorlevel%==0 (
    echo [OK] พบ Node.js — กำลังเปิดเซิร์ฟเวอร์เต็มรูปแบบ + ระบบอ่านบัตร ปชช.
    start "" cmd /c "timeout /t 2 /nobreak >nul && start http://localhost:8000/"
    node server.js
) else (
    echo [INFO] เครื่องนี้ไม่ได้ติดตั้ง Node.js
    echo [OK] กำลังเปิดโหมด "ตัวเชื่อมอ่านบัตร ปชช." แทน และเปิดเว็บ https://cyberinvestigation.vercel.app/
    start "" cmd /c "timeout /t 2 /nobreak >nul && start https://cyberinvestigation.vercel.app/"
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0smartcard-bridge\thai_id_bridge.ps1" -Port 8000
)

echo.
pause
