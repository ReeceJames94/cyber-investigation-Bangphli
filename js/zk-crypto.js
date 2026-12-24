/**
 * =========================================================================================
 * 🛡️ ZERO-KNOWLEDGE CLIENT-SIDE ENCRYPTION ENGINE (Web Crypto API - AES-256-GCM + HKDF)
 * สถานีตำรวจภูธรบางพลี (POLICE-STN-BANGPHLI-001)
 * =========================================================================================
 * ใช้ Web Crypto API (crypto.subtle) เข้ารหัสข้อมูลส่วนบุคคลสำคัญ:
 *  - เลขบัตรประจำตัวประชาชน 13 หลัก (national_id_enc)
 *  - ที่อยู่ตามทะเบียนราษฎร์/ที่เกิดเหตุ (address_enc)
 *  - เบอร์โทรศัพท์ (phone_enc)
 *  - เลขบัญชีธนาคาร (bank_account_enc)
 *  - ชื่อ-นามสกุล และรายละเอียดสำนวน (full_name_enc, summary_enc)
 * ด้วยกุญแจหลักของสถานี (Station Master Key) ภายในหน่วยความจำของเบราว์เซอร์เท่านั้น (RAM-only)
 * - ไม่ฝังรหัสผ่านเก่า (Legacy Key) เป็น Plaintext ในซอร์สโค้ด (ตรวจสอบผ่าน One-Way SHA-256 Hash)
 * - ไม่เก็บ Master Key ลง localStorage / sessionStorage (ล้างอัตโนมัติเมื่อปิดแท็บหรือออกจากระบบ)
 * - สุ่ม Salt 128-bit และ IV 96-bit ใหม่ทุกรายการผ่าน PBKDF2-SHA256 + HKDF-SHA256 (รองรับถอดรหัสข้อมูลเดิม zk:v1:)
 */
(function (root, factory) {
    if (typeof module === 'object' && module.exports) {
        module.exports = factory();
    } else {
        root.ZeroKnowledgeCrypto = factory();
    }
})(typeof self !== 'undefined' ? self : this, function () {
    'use strict';

    const DEFAULT_STATION_CODE = 'POLICE-STN-BANGPHLI-001';
    // One-way SHA-256 hashes of disallowed legacy/weak master keys (plaintext is never stored in source)
    const LEGACY_KEY_HASH_BLOCKLIST = new Set([
        'cb9e17a3e1e2bd1a4127542388a3514d121325e6baabc196fb74271a9490e0ff'
    ]);
    const PBKDF2_ITERATIONS = 100000;
    const ZK_PREFIX = 'zk:v1:';
    const ZK_SALTED_PREFIX = 'zk:v1:s:';
    const ZK_V2_PREFIX = 'zk:v2:';
    const LEGACY_STORAGE_KEY = 'cyber_zk_station_master_key';

    // เก็บเฉพาะใน Closure RAM เท่านั้น (ไม่บันทึกลง localStorage / sessionStorage)
    let _inMemoryMasterKey = '';

    // ล้าง Master Key เก่าที่อาจเคยถูกบันทึกไว้ใน Browser Storage จากเวอร์ชันก่อนหน้าทันที
    function purgeLegacyBrowserStorageKeys() {
        try {
            if (typeof sessionStorage !== 'undefined') sessionStorage.removeItem(LEGACY_STORAGE_KEY);
        } catch (_) {}
        try {
            if (typeof localStorage !== 'undefined') localStorage.removeItem(LEGACY_STORAGE_KEY);
        } catch (_) {}
    }
    purgeLegacyBrowserStorageKeys();

    // รองรับทั้ง Browser (window.crypto) และ Node.js (crypto.webcrypto)
    function getWebCrypto() {
        if (typeof window !== 'undefined' && window.crypto && window.crypto.subtle) {
            return window.crypto;
        }
        if (typeof globalThis !== 'undefined' && globalThis.crypto && globalThis.crypto.subtle) {
            return globalThis.crypto;
        }
        if (typeof require === 'function') {
            return require('node:crypto').webcrypto;
        }
        throw new Error('Web Crypto API (crypto.subtle) ไม่รองรับในสภาพแวดล้อมนี้');
    }

    function bytesToBase64(bytes) {
        if (typeof Buffer !== 'undefined') {
            return Buffer.from(bytes).toString('base64');
        }
        let binary = '';
        const len = bytes.byteLength;
        for (let i = 0; i < len; i++) {
            binary += String.fromCharCode(bytes[i]);
        }
        return btoa(binary);
    }

    function base64ToBytes(base64) {
        if (typeof Buffer !== 'undefined') {
            return new Uint8Array(Buffer.from(base64, 'base64'));
        }
        const binary = atob(base64);
        const bytes = new Uint8Array(binary.length);
        for (let i = 0; i < binary.length; i++) {
            bytes[i] = binary.charCodeAt(i);
        }
        return bytes;
    }

    async function sha256Hex(text) {
        const webCrypto = getWebCrypto();
        const encoder = new TextEncoder();
        const hashBuffer = await webCrypto.subtle.digest('SHA-256', encoder.encode(String(text || '')));
        return Array.from(new Uint8Array(hashBuffer)).map(b => b.toString(16).padStart(2, '0')).join('');
    }

    // Cache derived non-extractable CryptoKeys in memory (indexed by hashed cache ID, never raw passphrase)
    const legacyV1KeyCache = new Map();
    const hkdfRootKeyCache = new Map();

    async function computeCacheId(kind, station, pass) {
        return sha256Hex(`${kind}:${station}:${pass}`);
    }

    /**
     * สร้างกุญแจ AES-256-GCM (Legacy v1) สำหรับถอดรหัสข้อมูลเดิมรูปแบบ zk:v1:<iv>:<cipher>
     */
    async function deriveStationKey(masterPassphrase, stationCode) {
        const pass = String(masterPassphrase || getSavedMasterKey() || '').trim();
        if (!pass) {
            const err = new Error('ยังไม่ได้ตั้งค่ารหัสผ่านหลักของสถานี (Station Master Key) สำหรับเข้ารหัส/ถอดรหัส Zero-Knowledge');
            err.code = 'MASTER_KEY_NOT_CONFIGURED';
            throw err;
        }
        const station = (stationCode || DEFAULT_STATION_CODE).trim();
        const cacheId = await computeCacheId('v1', station, pass);

        if (legacyV1KeyCache.has(cacheId)) {
            return legacyV1KeyCache.get(cacheId);
        }

        const webCrypto = getWebCrypto();
        const encoder = new TextEncoder();
        const keyMaterial = await webCrypto.subtle.importKey(
            'raw',
            encoder.encode(pass),
            { name: 'PBKDF2' },
            false,
            ['deriveKey']
        );

        const salt = encoder.encode(`ZK-SALT-V1-${station}`);
        const derivedKey = await webCrypto.subtle.deriveKey(
            {
                name: 'PBKDF2',
                salt: salt,
                iterations: PBKDF2_ITERATIONS,
                hash: 'SHA-256'
            },
            keyMaterial,
            { name: 'AES-GCM', length: 256 },
            false,
            ['encrypt', 'decrypt']
        );

        legacyV1KeyCache.set(cacheId, derivedKey);
        return derivedKey;
    }

    /**
     * สร้าง Non-Extractable HKDF Root Key ด้วย PBKDF2-SHA256 (100,000 รอบ)
     * จากนั้นสร้างกุญแจ AES-256-GCM เฉพาะรายการด้วย Random Salt 128-bit ต่อข้อมูลทุกฟิลด์
     */
    async function deriveMasterHkdfKey(masterPassphrase, stationCode) {
        const pass = String(masterPassphrase || getSavedMasterKey() || '').trim();
        if (!pass) {
            const err = new Error('ยังไม่ได้ตั้งค่ารหัสผ่านหลักของสถานี (Station Master Key) สำหรับเข้ารหัส/ถอดรหัส Zero-Knowledge');
            err.code = 'MASTER_KEY_NOT_CONFIGURED';
            throw err;
        }
        const station = (stationCode || DEFAULT_STATION_CODE).trim();
        const cacheId = await computeCacheId('hkdf-v2', station, pass);

        if (hkdfRootKeyCache.has(cacheId)) {
            return hkdfRootKeyCache.get(cacheId);
        }

        const webCrypto = getWebCrypto();
        const encoder = new TextEncoder();
        const keyMaterial = await webCrypto.subtle.importKey(
            'raw',
            encoder.encode(pass),
            { name: 'PBKDF2' },
            false,
            ['deriveBits']
        );

        const rootBits = await webCrypto.subtle.deriveBits(
            {
                name: 'PBKDF2',
                salt: encoder.encode(`ZK-HKDF-ROOT-V2-${station}`),
                iterations: PBKDF2_ITERATIONS,
                hash: 'SHA-256'
            },
            keyMaterial,
            256
        );

        const rawBytes = new Uint8Array(rootBits);
        let hkdfKey;
        try {
            hkdfKey = await webCrypto.subtle.importKey(
                'raw',
                rawBytes,
                { name: 'HKDF' },
                false,
                ['deriveKey']
            );
        } finally {
            rawBytes.fill(0); // ล้าง raw key material ออกจาก buffer ทันที
        }

        hkdfRootKeyCache.set(cacheId, hkdfKey);
        return hkdfKey;
    }

    async function deriveFieldAesKey(masterPassphrase, stationCode, recordSaltBytes) {
        const station = (stationCode || DEFAULT_STATION_CODE).trim();
        const webCrypto = getWebCrypto();
        const encoder = new TextEncoder();
        const hkdfKey = await deriveMasterHkdfKey(masterPassphrase, station);
        return webCrypto.subtle.deriveKey(
            {
                name: 'HKDF',
                hash: 'SHA-256',
                salt: recordSaltBytes,
                info: encoder.encode(`ZK-FIELD-AES-GCM-V2:${station}`)
            },
            hkdfKey,
            { name: 'AES-GCM', length: 256 },
            false,
            ['encrypt', 'decrypt']
        );
    }

    /**
     * สร้างลายนิ้วมือของกุญแจ (Key Fingerprint) ขนาด 12 ตัวอักษร เพื่อใช้ตรวจสอบว่ากุญแจตรงกันหรือไม่
     * โดยไม่เปิดเผยรหัสผ่านหลัก (Zero-Knowledge Fingerprint)
     */
    async function getKeyFingerprint(masterPassphrase, stationCode) {
        const pass = String(masterPassphrase || getSavedMasterKey() || '').trim();
        if (!pass) return 'fp_unset';
        const station = (stationCode || DEFAULT_STATION_CODE).trim();
        const hashHex = await sha256Hex(`ZK-FINGERPRINT-V1:${station}:${pass}`);
        return 'fp_' + hashHex.slice(0, 12);
    }

    /**
     * ดึง Station Master Key จากหน่วยความจำ (RAM-only) เท่านั้น
     * ไม่อ่านจาก localStorage / sessionStorage เพื่อป้องกันการรั่วไหลของคีย์ Plaintext
     */
    function getSavedMasterKey() {
        return _inMemoryMasterKey || '';
    }

    function hasConfiguredMasterKey() {
        return Boolean(_inMemoryMasterKey);
    }

    /**
     * ตรวจสอบว่าเป็นรหัสผ่านเริ่มต้นเก่าที่ไม่ปลอดภัยหรือไม่ ผ่าน One-Way SHA-256 Hash
     */
    async function isLegacyDefaultKey(passphrase) {
        const p = String(passphrase !== undefined ? passphrase : getSavedMasterKey()).trim();
        if (!p) return false;
        try {
            const digest = await sha256Hex(`ZK-BLOCKLIST-V1:${p}`);
            return LEGACY_KEY_HASH_BLOCKLIST.has(digest);
        } catch (_) {
            return false;
        }
    }

    function setSavedMasterKey(newPassphrase) {
        if (!newPassphrase || !String(newPassphrase).trim()) return;
        const clean = String(newPassphrase).trim();
        legacyV1KeyCache.clear();
        hkdfRootKeyCache.clear();
        _inMemoryMasterKey = clean;
        // บังคับล้าง Browser Storage เสมอ ไม่เก็บคีย์ Plaintext ลงดิสก์หรือ sessionStorage
        purgeLegacyBrowserStorageKeys();
    }

    function clearSavedMasterKey() {
        legacyV1KeyCache.clear();
        hkdfRootKeyCache.clear();
        _inMemoryMasterKey = '';
        purgeLegacyBrowserStorageKeys();
    }

    /**
     * เข้ารหัสข้อความด้วย AES-256-GCM + Per-Record Random Salt 128-bit (HKDF-SHA256)
     * คืนค่ารูปแบบ: zk:v1:s:<salt_base64>:<iv_base64>:<ciphertext_and_tag_base64>
     * (เข้ากันได้กับเงื่อนไขฐานข้อมูล LIKE 'zk:v1:%' และสุ่ม Salt ใหม่ทุกฟิลด์)
     */
    async function encryptField(plainText, masterPassphrase, stationCode) {
        if (plainText === null || plainText === undefined || plainText === '') {
            return '';
        }
        const str = typeof plainText === 'string' ? plainText : JSON.stringify(plainText);
        if (str.startsWith(ZK_PREFIX) || str.startsWith(ZK_V2_PREFIX)) {
            return str; // เข้ารหัสไว้แล้ว
        }

        const webCrypto = getWebCrypto();
        const recordSalt = webCrypto.getRandomValues(new Uint8Array(16)); // 128-bit Random Salt ต่อข้อมูล
        const iv = webCrypto.getRandomValues(new Uint8Array(12));         // 96-bit IV มาตรฐาน NIST สำหรับ AES-GCM
        const fieldKey = await deriveFieldAesKey(masterPassphrase, stationCode, recordSalt);

        const encoder = new TextEncoder();
        const encodedData = encoder.encode(str);

        const cipherBuffer = await webCrypto.subtle.encrypt(
            { name: 'AES-GCM', iv: iv, tagLength: 128 },
            fieldKey,
            encodedData
        );

        const saltB64 = bytesToBase64(recordSalt);
        const ivB64 = bytesToBase64(iv);
        const cipherB64 = bytesToBase64(new Uint8Array(cipherBuffer));
        return `${ZK_SALTED_PREFIX}${saltB64}:${ivB64}:${cipherB64}`;
    }

    /**
     * ถอดรหัสข้อความรองรับทั้ง:
     *  - รูปแบบใหม่ (Random Salt): zk:v1:s:<salt_b64>:<iv_b64>:<cipher_b64> และ zk:v2:<salt_b64>:<iv_b64>:<cipher_b64>
     *  - รูปแบบเดิม (Legacy v1):  zk:v1:<iv_b64>:<cipher_b64>
     */
    async function decryptField(zkPayload, masterPassphrase, stationCode) {
        if (!zkPayload || typeof zkPayload !== 'string') {
            return '';
        }
        if (!zkPayload.startsWith(ZK_PREFIX) && !zkPayload.startsWith(ZK_V2_PREFIX)) {
            return zkPayload;
        }

        const webCrypto = getWebCrypto();
        const decoder = new TextDecoder();

        // รูปแบบใหม่แบบสุ่ม Salt ต่อรายการ
        if (zkPayload.startsWith(ZK_SALTED_PREFIX) || zkPayload.startsWith(ZK_V2_PREFIX)) {
            const raw = zkPayload.startsWith(ZK_SALTED_PREFIX)
                ? zkPayload.slice(ZK_SALTED_PREFIX.length)
                : zkPayload.slice(ZK_V2_PREFIX.length);
            const parts = raw.split(':');
            if (parts.length !== 3) {
                throw new Error('รูปแบบข้อมูล Ciphertext (Salted) ไม่ถูกต้อง');
            }
            const recordSalt = base64ToBytes(parts[0]);
            const iv = base64ToBytes(parts[1]);
            const cipherBytes = base64ToBytes(parts[2]);
            const fieldKey = await deriveFieldAesKey(masterPassphrase, stationCode, recordSalt);

            const decryptedBuffer = await webCrypto.subtle.decrypt(
                { name: 'AES-GCM', iv: iv, tagLength: 128 },
                fieldKey,
                cipherBytes
            );
            return decoder.decode(decryptedBuffer);
        }

        // รูปแบบเดิม zk:v1:<iv_b64>:<cipher_b64> (Backward compatibility สำหรับข้อมูลเก่าบน Cloud)
        const raw = zkPayload.slice(ZK_PREFIX.length);
        const parts = raw.split(':');
        if (parts.length !== 2) {
            throw new Error('รูปแบบข้อมูล Ciphertext ไม่ถูกต้อง');
        }

        const iv = base64ToBytes(parts[0]);
        const cipherBytes = base64ToBytes(parts[1]);
        const key = await deriveStationKey(masterPassphrase, stationCode);

        const decryptedBuffer = await webCrypto.subtle.decrypt(
            { name: 'AES-GCM', iv: iv, tagLength: 128 },
            key,
            cipherBytes
        );

        return decoder.decode(decryptedBuffer);
    }

    /**
     * เข้ารหัสข้อมูลส่วนบุคคลสำคัญ (PII) ของผู้เสียหาย/ผู้ต้องหา สำหรับบันทึกขึ้นตาราง public.subjects บน Supabase
     * บังคับเข้ารหัส: เลขบัตรประชาชน 13 หลัก, ที่อยู่, เบอร์โทรศัพท์, เลขบัญชีธนาคาร, ชื่อ-นามสกุล
     */
    async function encryptSubjectForSupabase(subjectInput, masterPassphrase, stationCode) {
        const station = stationCode || DEFAULT_STATION_CODE;
        const fp = await getKeyFingerprint(masterPassphrase, station);

        const fullName = subjectInput.fullName || `${subjectInput.prefix || ''}${subjectInput.firstName || ''} ${subjectInput.lastName || ''}`.trim() || 'ไม่ระบุชื่อ';
        const nationalId = String(subjectInput.idCard || subjectInput.nationalId || '').replace(/[^0-9]/g, '');
        const address = subjectInput.addressFull || `${subjectInput.address || ''} ต.${subjectInput.tam || ''} อ.${subjectInput.amp || ''} จ.${subjectInput.prov || ''} ${subjectInput.zip || ''}`.trim();
        const phone = String(subjectInput.phone || '').trim();
        const bankAccount = String(subjectInput.bankAccount || subjectInput.bank || '').trim();

        const extraObj = {
            age: subjectInput.age || null,
            birthDate: subjectInput.birthDate || null,
            gender: subjectInput.gender || null,
            nationality: subjectInput.nationality || 'ไทย',
            occupation: subjectInput.occupation || null,
            charges: subjectInput.charges || [],
            plea: subjectInput.plea || null
        };

        return {
            case_id: subjectInput.caseId || null,
            station_code: station,
            subject_role: subjectInput.role || 'suspect',
            display_alias: subjectInput.displayAlias || `${subjectInput.role === 'victim' ? 'ผู้เสียหาย' : 'ผู้ต้องหา'} (เข้ารหัส Zero-Knowledge)`,
            full_name_enc: await encryptField(fullName, masterPassphrase, station),
            national_id_enc: nationalId ? await encryptField(nationalId, masterPassphrase, station) : null,
            address_enc: address ? await encryptField(address, masterPassphrase, station) : null,
            phone_enc: phone ? await encryptField(phone, masterPassphrase, station) : null,
            bank_account_enc: bankAccount ? await encryptField(bankAccount, masterPassphrase, station) : null,
            extra_pii_enc: await encryptField(JSON.stringify(extraObj), masterPassphrase, station),
            encryption_algo: 'AES-256-GCM-HKDF-WebCrypto',
            key_fingerprint: fp,
            created_by: subjectInput.createdBy || 'POLICE-OFFICER'
        };
    }

    /**
     * ถอดรหัสข้อมูลผู้เสียหาย/ผู้ต้องหาที่ดึงมาจากตาราง public.subjects บน Supabase
     */
    async function decryptSubjectFromSupabase(row, masterPassphrase, stationCode) {
        if (!row) return null;
        let extra = {};
        try {
            if (row.extra_pii_enc) {
                const extraStr = await decryptField(row.extra_pii_enc, masterPassphrase, stationCode);
                extra = JSON.parse(extraStr);
            }
        } catch (_) {}

        return {
            id: row.id,
            caseId: row.case_id,
            stationCode: row.station_code,
            role: row.subject_role,
            displayAlias: row.display_alias,
            fullName: row.full_name_enc ? await decryptField(row.full_name_enc, masterPassphrase, stationCode) : '',
            idCard: row.national_id_enc ? await decryptField(row.national_id_enc, masterPassphrase, stationCode) : '',
            address: row.address_enc ? await decryptField(row.address_enc, masterPassphrase, stationCode) : '',
            phone: row.phone_enc ? await decryptField(row.phone_enc, masterPassphrase, stationCode) : '',
            bankAccount: row.bank_account_enc ? await decryptField(row.bank_account_enc, masterPassphrase, stationCode) : '',
            extra,
            keyFingerprint: row.key_fingerprint,
            createdAt: row.created_at
        };
    }

    /**
     * เข้ารหัสข้อมูลคดีสำหรับตาราง public.cases บน Supabase
     */
    async function encryptCaseForSupabase(caseInput, masterPassphrase, stationCode) {
        const station = stationCode || DEFAULT_STATION_CODE;
        const fp = await getKeyFingerprint(masterPassphrase, station);

        const summaryText = caseInput.narrative || caseInput.summary || caseInput.mainCharge || '';
        const metaObj = {
            unit: caseInput.unit || 'สภ.บางพลี ภ.จว.สมุทรปราการ ภ.๑',
            recordLocation: caseInput.recordLocation || '',
            date: caseInput.date || '',
            time: caseInput.time || '',
            coords: caseInput.coords || '',
            warrantNo: caseInput.warrantNo || '',
            warrantCourt: caseInput.warrantCourt || '',
            investigatorName: caseInput.investigatorName || '',
            detectiveName: caseInput.detectiveName || '',
            evidences: caseInput.evidences || [],
            officers: caseInput.officers || []
        };
        if (caseInput.legalActions && typeof caseInput.legalActions === 'object') metaObj.legalActions = caseInput.legalActions;
        if (Array.isArray(caseInput.urgency)) metaObj.urgency = caseInput.urgency;
        if (caseInput.victimDraft) metaObj.victimDraft = caseInput.victimDraft;
        if (Array.isArray(caseInput.interrogationStatements)) metaObj.interrogationStatements = caseInput.interrogationStatements;
        if (caseInput.statementVariables) metaObj.statementVariables = caseInput.statementVariables;
        if (caseInput.propertyDamaged) metaObj.propertyDamaged = caseInput.propertyDamaged;
        if (caseInput.propertyRecovered) metaObj.propertyRecovered = caseInput.propertyRecovered;
        if (caseInput.propertyUnrecovered) metaObj.propertyUnrecovered = caseInput.propertyUnrecovered;

        const payload = {
            id: String(caseInput.id || caseInput.caseNo || `CASE-${Date.now()}`),
            case_no: String(caseInput.caseNo || caseInput.id || `ตช-0016.36-${Date.now()}`),
            station_code: station,
            case_type: caseInput.caseType || caseInput.type || 'คดีอาชญากรรมทางเทคโนโลยี',
            fraud_category: caseInput.fraudCategory || caseInput.mainCharge || 'ฉ้อโกงออนไลน์',
            status: caseInput.status || 'กำลังสืบสวน/จับกุม',
            damage_amount: Number(caseInput.damageAmount || 0),
            investigator_name: caseInput.investigatorName || (caseInput.officers && caseInput.officers[0]?.name) || 'เจ้าหน้าที่สืบสวน สภ.บางพลี',
            investigator_badge: caseInput.investigatorBadge || '20001',
            detective_name: caseInput.detectiveName || null,
            summary_enc: summaryText ? await encryptField(summaryText, masterPassphrase, station) : null,
            metadata_enc: await encryptField(JSON.stringify(metaObj), masterPassphrase, station),
            encryption_algo: 'AES-256-GCM-HKDF-WebCrypto',
            key_fingerprint: fp,
            created_by: caseInput.createdBy || 'POLICE-OFFICER'
        };
        if (caseInput.victimName !== undefined) payload.victim_name = caseInput.victimName;
        if (caseInput.victimPhone !== undefined) payload.victim_phone = caseInput.victimPhone;
        if (caseInput.incidentDate !== undefined) payload.incident_date = caseInput.incidentDate;
        if (caseInput.muleAccounts !== undefined) payload.mule_accounts = caseInput.muleAccounts;
        return payload;
    }

    return {
        DEFAULT_STATION_CODE,
        ZK_PREFIX,
        ZK_SALTED_PREFIX,
        ZK_V2_PREFIX,
        deriveStationKey,
        getKeyFingerprint,
        getSavedMasterKey,
        hasConfiguredMasterKey,
        isLegacyDefaultKey,
        setSavedMasterKey,
        clearSavedMasterKey,
        encryptField,
        decryptField,
        encryptSubjectForSupabase,
        decryptSubjectFromSupabase,
        encryptCaseForSupabase
    };
});
