param(
    [ValidateSet("status", "read")]
    [string]$Mode = "read",
    [switch]$IncludePhoto
)

$ErrorActionPreference = "Stop"
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$csCode = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

public class ThaiSmartCardReader
{
    private const uint SCARD_SCOPE_USER = 0;
    private const uint SCARD_SCOPE_SYSTEM = 2;
    private const uint SCARD_SHARE_SHARED = 2;
    private const uint SCARD_PROTOCOL_T0 = 1;
    private const uint SCARD_PROTOCOL_T1 = 2;
    private const uint SCARD_LEAVE_CARD = 0;

    [StructLayout(LayoutKind.Sequential)]
    public struct SCARD_IO_REQUEST
    {
        public uint dwProtocol;
        public uint cbPciLength;
    }

    [DllImport("winscard.dll")]
    private static extern uint SCardEstablishContext(uint dwScope, IntPtr pvReserved1, IntPtr pvReserved2, out IntPtr phContext);

    [DllImport("winscard.dll")]
    private static extern uint SCardReleaseContext(IntPtr hContext);

    [DllImport("winscard.dll", CharSet = CharSet.Unicode)]
    private static extern uint SCardListReaders(IntPtr hContext, string mszGroups, char[] mszReaders, ref uint pcchReaders);

    [DllImport("winscard.dll", CharSet = CharSet.Unicode)]
    private static extern uint SCardConnect(IntPtr hContext, string szReader, uint dwShareMode, uint dwPreferredProtocols, out IntPtr phCard, out uint pdwActiveProtocol);

    [DllImport("winscard.dll")]
    private static extern uint SCardDisconnect(IntPtr hCard, uint dwDisposition);

    [DllImport("winscard.dll")]
    private static extern uint SCardTransmit(IntPtr hCard, ref SCARD_IO_REQUEST pioSendPci, byte[] pbSendBuffer, uint cbSendLength, IntPtr pioRecvPci, byte[] pbRecvBuffer, ref uint pcbRecvLength);

    public class ReadResult
    {
        public bool Success;
        public string ErrorCode;
        public string ErrorMessage;
        public string ReaderName;
        public string[] Readers;
        public string Cid;
        public string ThaiNameRaw;
        public string EngNameRaw;
        public string DobRaw;
        public string GenderRaw;
        public string IssuerRaw;
        public string IssueDateRaw;
        public string ExpireDateRaw;
        public string AddressRaw;
        public string PhotoBase64;
    }

    private static uint EstablishContext(out IntPtr hContext)
    {
        uint rc = SCardEstablishContext(SCARD_SCOPE_USER, IntPtr.Zero, IntPtr.Zero, out hContext);
        if (rc != 0)
        {
            rc = SCardEstablishContext(SCARD_SCOPE_SYSTEM, IntPtr.Zero, IntPtr.Zero, out hContext);
        }
        return rc;
    }

    private static string[] ListReadersInternal(IntPtr hContext, out uint rc)
    {
        uint pcch = 0;
        rc = SCardListReaders(hContext, null, null, ref pcch);
        if (rc != 0 || pcch <= 2)
        {
            return new string[0];
        }
        char[] buf = new char[pcch];
        rc = SCardListReaders(hContext, null, buf, ref pcch);
        if (rc != 0)
        {
            return new string[0];
        }
        string raw = new string(buf, 0, (int)pcch);
        string[] parts = raw.Split(new char[] { '\0' }, StringSplitOptions.RemoveEmptyEntries);
        return parts;
    }

    private static byte[] TransmitApdu(IntPtr hCard, uint activeProtocol, byte[] apdu, out byte sw1, out byte sw2)
    {
        SCARD_IO_REQUEST pci = new SCARD_IO_REQUEST();
        pci.dwProtocol = activeProtocol;
        pci.cbPciLength = (uint)Marshal.SizeOf(typeof(SCARD_IO_REQUEST));

        byte[] recv = new byte[512];
        uint recvLen = (uint)recv.Length;
        uint rc = SCardTransmit(hCard, ref pci, apdu, (uint)apdu.Length, IntPtr.Zero, recv, ref recvLen);
        if (rc != 0 || recvLen < 2)
        {
            sw1 = 0;
            sw2 = 0;
            throw new Exception("SCardTransmit failed (0x" + rc.ToString("X8") + ")");
        }

        sw1 = recv[recvLen - 2];
        sw2 = recv[recvLen - 1];

        // Standard T=0: 61 XX -> GET RESPONSE
        if (sw1 == 0x61)
        {
            byte[] getResp = new byte[] { 0x00, 0xC0, 0x00, 0x00, sw2 };
            byte[] respBuf = new byte[512];
            uint respLen = (uint)respBuf.Length;
            rc = SCardTransmit(hCard, ref pci, getResp, (uint)getResp.Length, IntPtr.Zero, respBuf, ref respLen);
            if (rc != 0 || respLen < 2)
            {
                sw1 = 0;
                sw2 = 0;
                throw new Exception("GET RESPONSE failed (0x" + rc.ToString("X8") + ")");
            }
            sw1 = respBuf[respLen - 2];
            sw2 = respBuf[respLen - 1];
            byte[] data = new byte[respLen - 2];
            Array.Copy(respBuf, 0, data, 0, data.Length);
            return data;
        }

        // Wrong Le: 6C XX -> retry with exact Le
        if (sw1 == 0x6C && apdu.Length > 0)
        {
            byte[] retry = (byte[])apdu.Clone();
            retry[retry.Length - 1] = sw2;
            return TransmitApdu(hCard, activeProtocol, retry, out sw1, out sw2);
        }

        byte[] direct = new byte[recvLen - 2];
        Array.Copy(recv, 0, direct, 0, direct.Length);
        return direct;
    }

    private static string ReadTextField(IntPtr hCard, uint activeProtocol, byte[] cmd, Encoding tis620)
    {
        byte sw1, sw2;
        byte[] data = TransmitApdu(hCard, activeProtocol, cmd, out sw1, out sw2);
        if (sw1 != 0x90 || sw2 != 0x00) return "";
        return tis620.GetString(data).Trim('\0', ' ');
    }

    public static ReadResult GetStatus()
    {
        var res = new ReadResult { Readers = new string[0] };
        IntPtr hContext = IntPtr.Zero;
        try
        {
            uint rc = EstablishContext(out hContext);
            if (rc != 0)
            {
                res.Success = true;
                res.ErrorCode = "SERVICE_STOPPED";
                res.ErrorMessage = "ยังไม่พบเครื่องอ่านบัตรหรือบริการ Smart Card (SCardSvr) ยังไม่เริ่มทำงาน";
                return res;
            }
            uint listRc;
            res.Readers = ListReadersInternal(hContext, out listRc);
            res.Success = true;
            if (res.Readers.Length == 0)
            {
                res.ErrorCode = "NO_READER";
                res.ErrorMessage = "ยังไม่พบเครื่องอ่านบัตร Smart Card เชื่อมต่ออยู่";
            }
            return res;
        }
        finally
        {
            if (hContext != IntPtr.Zero) SCardReleaseContext(hContext);
        }
    }

    public static ReadResult ReadCard(bool includePhoto)
    {
        var res = new ReadResult { Readers = new string[0] };
        IntPtr hContext = IntPtr.Zero;
        IntPtr hCard = IntPtr.Zero;
        try
        {
            uint rc = EstablishContext(out hContext);
            if (rc != 0)
            {
                res.Success = false;
                res.ErrorCode = "SERVICE_STOPPED";
                res.ErrorMessage = "ไม่พบบริการ Windows Smart Card (SCardSvr) — กรุณาเสียบเครื่องอ่านบัตรประชาชน USB ก่อนลองใหม่";
                return res;
            }

            uint listRc;
            res.Readers = ListReadersInternal(hContext, out listRc);
            if (res.Readers.Length == 0)
            {
                res.Success = false;
                res.ErrorCode = "NO_READER";
                res.ErrorMessage = "ยังไม่พบเครื่องอ่านบัตร Smart Card เชื่อมต่อกับคอมพิวเตอร์ กรุณาเสียบสาย USB เครื่องอ่านบัตร";
                return res;
            }

            uint activeProtocol = 0;
            string connectedReader = null;
            uint lastConnRc = 0;
            foreach (string r in res.Readers)
            {
                uint cRc = SCardConnect(hContext, r, SCARD_SHARE_SHARED, SCARD_PROTOCOL_T0 | SCARD_PROTOCOL_T1, out hCard, out activeProtocol);
                if (cRc == 0)
                {
                    connectedReader = r;
                    break;
                }
                lastConnRc = cRc;
            }

            if (string.IsNullOrEmpty(connectedReader) || hCard == IntPtr.Zero)
            {
                res.Success = false;
                res.ErrorCode = "NO_CARD";
                res.ErrorMessage = "พบเครื่องอ่านบัตร (" + string.Join(", ", res.Readers) + ") แล้ว แต่ยังไม่ได้เสียบบัตรประชาชน (0x" + lastConnRc.ToString("X8") + ")";
                return res;
            }

            res.ReaderName = connectedReader;

            // Select Thai National ID Applet (MOI: A0 00 00 00 54 48 00 01)
            byte[] selectApplet = new byte[] { 0x00, 0xA4, 0x04, 0x00, 0x08, 0xA0, 0x00, 0x00, 0x00, 0x54, 0x48, 0x00, 0x01 };
            byte sw1, sw2;
            TransmitApdu(hCard, activeProtocol, selectApplet, out sw1, out sw2);
            if (sw1 != 0x90 || sw2 != 0x00)
            {
                res.Success = false;
                res.ErrorCode = "NOT_THAI_ID";
                res.ErrorMessage = "ไม่สามารถอ่าน Applet บัตรประชาชนไทยได้ กรุณาตรวจสอบว่าเสียบด้านชิปทองหงายขึ้นและหน้าสัมผัสสะอาด";
                return res;
            }

            Encoding tis620 = Encoding.GetEncoding(874);

            res.Cid = ReadTextField(hCard, activeProtocol, new byte[] { 0x80, 0xB0, 0x00, 0x04, 0x02, 0x00, 0x0D }, tis620);
            res.ThaiNameRaw = ReadTextField(hCard, activeProtocol, new byte[] { 0x80, 0xB0, 0x00, 0x11, 0x02, 0x00, 0x64 }, tis620);
            res.EngNameRaw = ReadTextField(hCard, activeProtocol, new byte[] { 0x80, 0xB0, 0x00, 0x75, 0x02, 0x00, 0x64 }, tis620);
            res.DobRaw = ReadTextField(hCard, activeProtocol, new byte[] { 0x80, 0xB0, 0x00, 0xD9, 0x02, 0x00, 0x08 }, tis620);
            res.GenderRaw = ReadTextField(hCard, activeProtocol, new byte[] { 0x80, 0xB0, 0x00, 0xE1, 0x02, 0x00, 0x01 }, tis620);
            res.IssuerRaw = ReadTextField(hCard, activeProtocol, new byte[] { 0x80, 0xB0, 0x00, 0xF6, 0x02, 0x00, 0x64 }, tis620);
            res.IssueDateRaw = ReadTextField(hCard, activeProtocol, new byte[] { 0x80, 0xB0, 0x01, 0x67, 0x02, 0x00, 0x08 }, tis620);
            res.ExpireDateRaw = ReadTextField(hCard, activeProtocol, new byte[] { 0x80, 0xB0, 0x01, 0x6F, 0x02, 0x00, 0x08 }, tis620);
            res.AddressRaw = ReadTextField(hCard, activeProtocol, new byte[] { 0x80, 0xB0, 0x15, 0x79, 0x02, 0x00, 0x64 }, tis620);

            if (includePhoto)
            {
                var photoBytes = new List<byte>(5200);
                int offset = 0x017B;
                for (int i = 0; i < 20; i++)
                {
                    int len = (i == 19) ? 0xFF : 0xFF;
                    byte p1 = (byte)((offset >> 8) & 0xFF);
                    byte p2 = (byte)(offset & 0xFF);
                    byte[] chunk = TransmitApdu(hCard, activeProtocol, new byte[] { 0x80, 0xB0, p1, p2, 0x02, 0x00, (byte)len }, out sw1, out sw2);
                    if (sw1 == 0x90 && sw2 == 0x00 && chunk.Length > 0)
                    {
                        photoBytes.AddRange(chunk);
                    }
                    offset += len;
                }
                if (photoBytes.Count > 0)
                {
                    res.PhotoBase64 = Convert.ToBase64String(photoBytes.ToArray());
                }
            }

            res.Success = true;
            return res;
        }
        catch (Exception ex)
        {
            res.Success = false;
            res.ErrorCode = "READ_EXCEPTION";
            res.ErrorMessage = "เกิดข้อผิดพลาดขณะอ่านบัตรประชาชน: " + ex.Message;
            return res;
        }
        finally
        {
            if (hCard != IntPtr.Zero) SCardDisconnect(hCard, SCARD_LEAVE_CARD);
            if (hContext != IntPtr.Zero) SCardReleaseContext(hContext);
        }
    }
}
'@

Add-Type -TypeDefinition $csCode -Language CSharp

function Format-ThaiShortDateBE([string]$yyyymmdd) {
    if ([string]::IsNullOrWhiteSpace($yyyymmdd) -or $yyyymmdd.Length -lt 8) { return "" }
    if ($yyyymmdd -eq "99999999") { return "ตลอดชีพ" }
    $beYear = $yyyymmdd.Substring(0, 4)
    $month = [int]$yyyymmdd.Substring(4, 2)
    $day = [int]$yyyymmdd.Substring(6, 2)
    $months = @("", "ม.ค.", "ก.พ.", "มี.ค.", "เม.ย.", "พ.ค.", "มิ.ย.", "ก.ค.", "ส.ค.", "ก.ย.", "ต.ค.", "พ.ย.", "ธ.ค.")
    if ($month -ge 1 -and $month -le 12 -and $day -ge 1 -and $day -le 31) {
        return "$day $($months[$month]) $beYear"
    }
    return $yyyymmdd
}

if ($Mode -eq "status") {
    $st = [ThaiSmartCardReader]::GetStatus()
    $out = [ordered]@{
        success = $true
        hasReader = ($st.Readers.Length -gt 0)
        readers = @($st.Readers)
        errorCode = $st.ErrorCode
        message = if ($st.Readers.Length -gt 0) { "พบเครื่องอ่านบัตร: $($st.Readers -join ', ')" } else { $st.ErrorMessage }
    }
    Write-Output ($out | ConvertTo-Json -Depth 4 -Compress)
    exit 0
}

$raw = [ThaiSmartCardReader]::ReadCard([bool]$IncludePhoto)
if (-not $raw.Success) {
    $errOut = [ordered]@{
        success = $false
        errorCode = $raw.ErrorCode
        error = $raw.ErrorMessage
        readers = @($raw.Readers)
    }
    Write-Output ($errOut | ConvertTo-Json -Depth 4 -Compress)
    exit 0
}

$cidClean = ($raw.Cid -replace '[^0-9]', '')
$cidFormatted = if ($cidClean.Length -eq 13) {
    "$($cidClean.Substring(0,1))-$($cidClean.Substring(1,4))-$($cidClean.Substring(5,5))-$($cidClean.Substring(10,2))-$($cidClean.Substring(12,1))"
} else { $cidClean }

$thParts = ($raw.ThaiNameRaw -split '#')
$prefix = if ($thParts.Length -gt 0) { $thParts[0].Trim() } else { "" }
$firstName = if ($thParts.Length -gt 1) { $thParts[1].Trim() } else { "" }
$middleName = if ($thParts.Length -gt 2) { $thParts[2].Trim() } else { "" }
$lastName = if ($thParts.Length -gt 3) { $thParts[3].Trim() } else { "" }
$fullName = (($prefix, $firstName, $middleName, $lastName) | Where-Object { $_ }) -join ' '

$enParts = ($raw.EngNameRaw -split '#') | ForEach-Object { $_.Trim() } | Where-Object { $_ }
$engFullName = $enParts -join ' '

$birthDateIso = ""
$ageStr = ""
if ($raw.DobRaw -and $raw.DobRaw.Length -eq 8 -and $raw.DobRaw -match '^\d{8}$') {
    $beY = [int]$raw.DobRaw.Substring(0, 4)
    $ceY = $beY - 543
    $m = [int]$raw.DobRaw.Substring(4, 2)
    $d = [int]$raw.DobRaw.Substring(6, 2)
    if ($ceY -gt 1900 -and $m -ge 1 -and $m -le 12 -and $d -ge 1 -and $d -le 31) {
        $birthDateIso = "{0:D4}-{1:D2}-{2:D2}" -f $ceY, $m, $d
        $dobDt = New-Object DateTime($ceY, $m, $d)
        $today = Get-Date
        $age = $today.Year - $dobDt.Year
        if ($today.Month -lt $dobDt.Month -or ($today.Month -eq $dobDt.Month -and $today.Day -lt $dobDt.Day)) { $age-- }
        if ($age -ge 0 -and $age -le 130) { $ageStr = [string]$age }
    }
}

$gender = if ($raw.GenderRaw -eq "1") { "ชาย" } elseif ($raw.GenderRaw -eq "2") { "หญิง" } else { "" }

# Address parts: [0]=HouseNo, [1]=Moo, [2]=Trok, [3]=Soi, [4]=Road, [5]=Tambon, [6]=Amphoe, [7]=Province (some cards have empty slot at [5])
$addrRawParts = @($raw.AddressRaw -split '#')
$houseNo = if ($addrRawParts.Length -gt 0) { $addrRawParts[0].Trim() } else { "" }
$mooRaw = if ($addrRawParts.Length -gt 1) { $addrRawParts[1].Trim() } else { "" }
$moo = ($mooRaw -replace '^(หมู่ที่|หมู่|ม\.)\s*', '').Trim()
$trok = if ($addrRawParts.Length -gt 2) { $addrRawParts[2].Trim() } else { "" }
$soi = if ($addrRawParts.Length -gt 3) { $addrRawParts[3].Trim() } else { "" }
$road = if ($addrRawParts.Length -gt 4) { $addrRawParts[4].Trim() } else { "" }
$nonEmptyTail = @()
for ($i = 5; $i -lt $addrRawParts.Length; $i++) {
    $val = $addrRawParts[$i].Trim()
    if ($val) { $nonEmptyTail += $val }
}
$tambon = ""
$amphoe = ""
$province = ""
foreach ($seg in $nonEmptyTail) {
    if ($seg -match '^(ตำบล|แขวง)') { $tambon = ($seg -replace '^(ตำบล|แขวง)\s*', '').Trim() }
    elseif ($seg -match '^(อำเภอ|เขต)') { $amphoe = ($seg -replace '^(อำเภอ|เขต)\s*', '').Trim() }
    elseif ($seg -match '^จังหวัด') { $province = ($seg -replace '^จังหวัด\s*', '').Trim() }
    elseif ($seg -match '^กรุงเทพมหานคร') { $province = "กรุงเทพมหานคร" }
}
if (-not $tambon -and $nonEmptyTail.Length -ge 1) { $tambon = ($nonEmptyTail[0] -replace '^(ตำบล|แขวง)\s*', '').Trim() }
if (-not $amphoe -and $nonEmptyTail.Length -ge 2) { $amphoe = ($nonEmptyTail[1] -replace '^(อำเภอ|เขต)\s*', '').Trim() }
if (-not $province -and $nonEmptyTail.Length -ge 3) { $province = ($nonEmptyTail[2] -replace '^จังหวัด\s*', '').Trim() }

$addrFull = (($addrRawParts | ForEach-Object { $_.Trim() } | Where-Object { $_ }) -join ' ')

$resultObj = [ordered]@{
    success = $true
    reader = $raw.ReaderName
    cid = $cidClean
    cidFormatted = $cidFormatted
    prefix = $prefix
    firstName = $firstName
    middleName = $middleName
    lastName = $lastName
    fullName = $fullName
    engFullName = $engFullName
    birthDate = $birthDateIso
    dobBE = $raw.DobRaw
    age = $ageStr
    gender = $gender
    issuer = ($raw.IssuerRaw -replace '#', ' ').Trim()
    issueDateRaw = $raw.IssueDateRaw
    issueDateThai = Format-ThaiShortDateBE $raw.IssueDateRaw
    expireDateRaw = $raw.ExpireDateRaw
    expireDateThai = Format-ThaiShortDateBE $raw.ExpireDateRaw
    address = [ordered]@{
        full = $addrFull
        houseNo = $houseNo
        moo = $moo
        trok = $trok
        soi = $soi
        road = $road
        tambon = $tambon
        amphoe = $amphoe
        province = $province
    }
    photoDataUrl = if ($raw.PhotoBase64) { "data:image/jpeg;base64,$($raw.PhotoBase64)" } else { $null }
}

Write-Output ($resultObj | ConvertTo-Json -Depth 5 -Compress)
