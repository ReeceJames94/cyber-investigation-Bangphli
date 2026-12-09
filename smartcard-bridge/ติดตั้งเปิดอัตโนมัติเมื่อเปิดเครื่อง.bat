@echo off
chcp 65001 >nul
title ติดตั้งเปิดระบบอ่านบัตร ปชช. อัตโนมัติ (สภ.บางพลี)

set "BRIDGE_DIR=%~dp0"
set "BRIDGE_PS=%BRIDGE_DIR%thai_id_bridge.ps1"
set "STARTUP_DIR=%APPDATA%\Microsoft\Windows\Start Menu\Programs\Startup"
set "VBS_FILE=%STARTUP_DIR%\BangphliSmartCardBridge.vbs"

echo ======================================================================
echo   ติดตั้งระบบอ่านบัตร ปชช. สภ.บางพลี ให้เปิดอัตโนมัติเมื่อเปิดเครื่อง
echo ======================================================================
echo.

if not exist "%BRIDGE_PS%" (
    echo [ผิดพลาด] ไม่พบไฟล์ thai_id_bridge.ps1 ในโฟลเดอร์เดียวกัน
    pause
    exit /b 1
)

powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "$vbsPath = $env:VBS_FILE; $psPath = $env:BRIDGE_PS; $content = 'Set WshShell = CreateObject(\"WScript.Shell\")' + [Environment]::NewLine + 'WshShell.Run \"powershell.exe -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File \"\"' + $psPath + '\"\" -Port 8000\", 0, False'; [System.IO.File]::WriteAllText($vbsPath, $content, [System.Text.Encoding]::Default)"

if exist "%VBS_FILE%" (
    echo [สำเร็จ] สร้างทางลัดเปิดอัตโนมัติเรียบร้อยแล้วที่:
    echo   %VBS_FILE%
    echo.
    echo กำลังเริ่มทำงานตัวเชื่อมอ่านบัตรทันทีในพื้นหลัง...
    wscript.exe "%VBS_FILE%"
    timeout /t 2 /nobreak >nul
    echo.
    echo ✅ เสร็จสมบูรณ์! ตั้งแต่ตอนนี้และทุกครั้งที่เปิดเครื่องคอมพิวเตอร์
    echo    สามารถเปิด https://cyberinvestigation.vercel.app/ แล้วกดปุ่ม "อ่านบัตร ปชช." ได้ทันที
    echo    (ข้อควรจำ: ห้ามย้ายหรือลบโฟลเดอร์ smartcard-bridge นี้หลังติดตั้ง)
) else (
    echo [ผิดพลาด] ไม่สามารถสร้างไฟล์ Startup ได้
)

echo.
pause
