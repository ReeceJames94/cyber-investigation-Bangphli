-- =========================================================================================
-- 🔒 CYBER INVESTIGATION BANGPHLI - PRODUCTION RLS HARDENING SCRIPT (SUPABASE AUTH REQUIRED)
-- ⚠️ ขั้นตอนก่อนรันสคริปต์นี้บน Supabase จริง:
--    1. รันไฟล์ supabase_victim_rpc.sql เวอร์ชันล่าสุดก่อน (เพื่อติดตั้ง RPC verify_victim_case / submit_victim_case / reset_victim_case)
--    2. สร้างบัญชีเจ้าหน้าที่ตำรวจใน Supabase Authentication -> Users (ใช้ Email รูปแบบ <username>@bangphli.police.local)
--       หรือแจ้งเจ้าหน้าที่ให้เข้าสู่ระบบผ่าน Supabase Auth เพื่อรับ JWT Token (auth.uid())
--    3. เมื่อรันสคริปต์นี้แล้ว ผู้ที่ไม่ได้ล็อกอิน (anon) จะไม่สามารถ Select / Edit / Delete ตารางใดๆ โดยตรงได้อีกต่อไป
--       - ผู้เสียหาย (/victim-form) จะยังใช้งานได้ตามปกติผ่าน SECURITY DEFINER RPC เท่านั้น (ตรวจสอบ Case ID + เบอร์โทร)
--       - เจ้าหน้าที่ที่เข้าสู่ระบบผ่าน Supabase Auth (authenticated) จะมี auth.uid() และเข้าถึงข้อมูลคดีได้ตามปกติ
-- =========================================================================================

-- 1. ถอนสิทธิ์โดยตรง (Table-Level Privileges) จาก anon บนตารางข้อมูลลับทั้งหมด
REVOKE ALL PRIVILEGES ON TABLE public.users FROM anon;
REVOKE ALL PRIVILEGES ON TABLE public.cases FROM anon;
REVOKE ALL PRIVILEGES ON TABLE public.subjects FROM anon;
REVOKE ALL PRIVILEGES ON TABLE public.cyber_details FROM anon;
REVOKE ALL PRIVILEGES ON TABLE public.audit_logs FROM anon;
REVOKE ALL PRIVILEGES ON TABLE public.newpolice_user_requests FROM anon;
REVOKE INSERT, UPDATE, DELETE ON TABLE public.inquiry_templates FROM anon;

-- ให้สิทธิ์เฉพาะ authenticated (เจ้าหน้าที่ที่ล็อกอิน Supabase Auth แล้ว)
GRANT USAGE ON SCHEMA public TO anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.cases TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.subjects TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.cyber_details TO authenticated;
-- ล็อกระดับคอลัมน์สำหรับ public.users: ห้ามแม้แต่ authenticated อ่าน password_hash และ salt ผ่าน PostgREST โดยตรง
ALTER TABLE public.users ADD COLUMN IF NOT EXISTS position TEXT;
ALTER TABLE public.users ADD COLUMN IF NOT EXISTS department TEXT DEFAULT 'ฝ่ายสืบสวน';
ALTER TABLE public.users ADD COLUMN IF NOT EXISTS status TEXT DEFAULT 'active';
REVOKE ALL PRIVILEGES ON TABLE public.users FROM authenticated;
GRANT SELECT (id, username, full_name, rank, badge_no, position, department, role, status, created_at) ON TABLE public.users TO authenticated;
GRANT INSERT, UPDATE, DELETE ON TABLE public.users TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.inquiry_templates TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.newpolice_user_requests TO authenticated;
GRANT SELECT, INSERT ON TABLE public.audit_logs TO authenticated;
GRANT SELECT ON TABLE public.inquiry_templates TO anon;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO authenticated;

-- 2. ลบ Policy เดิมที่เปิดให้ anon บนทุกตาราง แล้วสร้าง Policy ใหม่สำหรับ authenticated เท่านั้น

-- 2.0 ฟังก์ชันช่วยตรวจสอบสิทธิ์ Admin และความเป็นเจ้าของแถว (SECURITY DEFINER + search_path = public)
CREATE OR REPLACE FUNCTION public.is_station_admin()
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT COALESCE(
        (auth.jwt() -> 'app_metadata' ->> 'role') = 'admin'
        OR EXISTS (
            SELECT 1
            FROM public.users u
            WHERE lower(coalesce(u.status, 'active')) = 'active'
              AND u.role = 'admin'
              AND (
                  u.id = auth.uid()
                  OR lower(trim(u.username)) = lower(trim(coalesce(auth.jwt() ->> 'email', '')))
                  OR lower(trim(u.username)) = lower(trim(split_part(coalesce(auth.jwt() ->> 'email', ''), '@', 1)))
              )
        ),
        FALSE
    );
$$;

CREATE OR REPLACE FUNCTION public.is_own_user_row(target_id UUID, target_username TEXT)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT auth.uid() IS NOT NULL AND (
        target_id = auth.uid()
        OR lower(trim(coalesce(target_username, ''))) = lower(trim(coalesce(auth.jwt() ->> 'email', '')))
        OR lower(trim(coalesce(target_username, ''))) = lower(trim(split_part(coalesce(auth.jwt() ->> 'email', ''), '@', 1)))
    );
$$;

-- Trigger ป้องกันผู้ใช้ทั่วไปเลื่อนสิทธิ์ role/status ของตนเองผ่าน API โดยตรง
CREATE OR REPLACE FUNCTION public.prevent_self_privilege_escalation()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF auth.uid() IS NOT NULL AND NOT public.is_station_admin() THEN
        IF NEW.role IS DISTINCT FROM OLD.role OR NEW.status IS DISTINCT FROM OLD.status THEN
            RAISE EXCEPTION 'Forbidden: Only station administrators can modify user role or status';
        END IF;
    END IF;
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_prevent_self_privilege_escalation ON public.users;
CREATE TRIGGER trg_prevent_self_privilege_escalation
    BEFORE UPDATE ON public.users
    FOR EACH ROW
    EXECUTE FUNCTION public.prevent_self_privilege_escalation();

GRANT EXECUTE ON FUNCTION public.is_station_admin() TO authenticated;
GRANT EXECUTE ON FUNCTION public.is_own_user_row(UUID, TEXT) TO authenticated;

-- 2.1 public.users (เจ้าหน้าที่ตำรวจ - ห้าม anon อ่านเด็ดขาด, จำกัดการแก้ไขเฉพาะ Admin หรือเจ้าของบัญชี, ลบได้เฉพาะ Admin)
-- ⚠️ แนะนำเพิ่มเติมใน Supabase Dashboard -> Authentication -> Sign In / Providers:
--    ปิด "Allow new users to sign up" (ให้สร้างบัญชีผ่าน Admin / Invite User เท่านั้น) เพื่อป้องกันบุคคลภายนอกสมัครบัญชีเอง
ALTER TABLE public.users ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "users_select_all" ON public.users;
DROP POLICY IF EXISTS "users_insert_all" ON public.users;
DROP POLICY IF EXISTS "users_update_all" ON public.users;
DROP POLICY IF EXISTS "users_delete_all" ON public.users;
DROP POLICY IF EXISTS "users_auth_select" ON public.users;
DROP POLICY IF EXISTS "users_auth_insert" ON public.users;
DROP POLICY IF EXISTS "users_auth_update" ON public.users;
DROP POLICY IF EXISTS "users_auth_delete" ON public.users;

CREATE POLICY "users_auth_select" ON public.users FOR SELECT TO authenticated USING (auth.uid() IS NOT NULL);
CREATE POLICY "users_auth_insert" ON public.users FOR INSERT TO authenticated WITH CHECK (
    auth.uid() IS NOT NULL
    AND length(trim(username)) > 0
    AND (
        public.is_station_admin()
        OR (public.is_own_user_row(id, username) AND role <> 'admin')
    )
);
CREATE POLICY "users_auth_update" ON public.users FOR UPDATE TO authenticated
    USING (public.is_station_admin() OR public.is_own_user_row(id, username))
    WITH CHECK (public.is_station_admin() OR (public.is_own_user_row(id, username) AND role <> 'admin'));
CREATE POLICY "users_auth_delete" ON public.users FOR DELETE TO authenticated
    USING (public.is_station_admin());

-- 2.2 public.cases (สารบบคดีหลัก)
ALTER TABLE public.cases ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "cases_select_bangphli" ON public.cases;
DROP POLICY IF EXISTS "cases_insert_bangphli" ON public.cases;
DROP POLICY IF EXISTS "cases_update_bangphli" ON public.cases;
DROP POLICY IF EXISTS "cases_delete_bangphli" ON public.cases;
DROP POLICY IF EXISTS "cases_auth_select" ON public.cases;
DROP POLICY IF EXISTS "cases_auth_insert" ON public.cases;
DROP POLICY IF EXISTS "cases_auth_update" ON public.cases;
DROP POLICY IF EXISTS "cases_auth_delete" ON public.cases;

CREATE POLICY "cases_auth_select" ON public.cases FOR SELECT TO authenticated USING (auth.uid() IS NOT NULL AND station_code = 'POLICE-STN-BANGPHLI-001');
CREATE POLICY "cases_auth_insert" ON public.cases FOR INSERT TO authenticated WITH CHECK (auth.uid() IS NOT NULL AND station_code = 'POLICE-STN-BANGPHLI-001');
CREATE POLICY "cases_auth_update" ON public.cases FOR UPDATE TO authenticated USING (auth.uid() IS NOT NULL AND station_code = 'POLICE-STN-BANGPHLI-001') WITH CHECK (station_code = 'POLICE-STN-BANGPHLI-001');
CREATE POLICY "cases_auth_delete" ON public.cases FOR DELETE TO authenticated USING (auth.uid() IS NOT NULL AND station_code = 'POLICE-STN-BANGPHLI-001');

-- 2.3 public.cyber_details (รายละเอียดคดีและข้อมูลผู้เสียหาย)
ALTER TABLE public.cyber_details ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "cyber_details_select_read_only" ON public.cyber_details;
DROP POLICY IF EXISTS "cyber_details_insert_officer" ON public.cyber_details;
DROP POLICY IF EXISTS "cyber_details_update_officer" ON public.cyber_details;
DROP POLICY IF EXISTS "cyber_details_delete_officer" ON public.cyber_details;
DROP POLICY IF EXISTS "cyber_details_auth_select" ON public.cyber_details;
DROP POLICY IF EXISTS "cyber_details_auth_insert" ON public.cyber_details;
DROP POLICY IF EXISTS "cyber_details_auth_update" ON public.cyber_details;
DROP POLICY IF EXISTS "cyber_details_auth_delete" ON public.cyber_details;

CREATE POLICY "cyber_details_auth_select" ON public.cyber_details FOR SELECT TO authenticated USING (auth.uid() IS NOT NULL AND station_code = 'POLICE-STN-BANGPHLI-001');
CREATE POLICY "cyber_details_auth_insert" ON public.cyber_details FOR INSERT TO authenticated WITH CHECK (auth.uid() IS NOT NULL AND station_code = 'POLICE-STN-BANGPHLI-001' AND length(trim(case_no)) > 0);
CREATE POLICY "cyber_details_auth_update" ON public.cyber_details FOR UPDATE TO authenticated USING (auth.uid() IS NOT NULL AND station_code = 'POLICE-STN-BANGPHLI-001') WITH CHECK (station_code = 'POLICE-STN-BANGPHLI-001');
CREATE POLICY "cyber_details_auth_delete" ON public.cyber_details FOR DELETE TO authenticated USING (auth.uid() IS NOT NULL AND station_code = 'POLICE-STN-BANGPHLI-001');

-- 2.4 public.subjects (ข้อมูลส่วนบุคคลเข้ารหัส AES-256-GCM)
ALTER TABLE public.subjects ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "subjects_select_bangphli" ON public.subjects;
DROP POLICY IF EXISTS "subjects_insert_bangphli_zk" ON public.subjects;
DROP POLICY IF EXISTS "subjects_update_bangphli_zk" ON public.subjects;
DROP POLICY IF EXISTS "subjects_delete_bangphli" ON public.subjects;
DROP POLICY IF EXISTS "subjects_auth_select" ON public.subjects;
DROP POLICY IF EXISTS "subjects_auth_insert_zk" ON public.subjects;
DROP POLICY IF EXISTS "subjects_auth_update_zk" ON public.subjects;
DROP POLICY IF EXISTS "subjects_auth_delete" ON public.subjects;

-- อัปเดต CHECK constraints ของตาราง subjects ให้รองรับทั้ง zk:v1:% (รวม zk:v1:s: แบบ Random Salt) และ zk:v2:%
ALTER TABLE public.subjects DROP CONSTRAINT IF EXISTS chk_zk_national_id;
ALTER TABLE public.subjects DROP CONSTRAINT IF EXISTS chk_zk_address;
ALTER TABLE public.subjects DROP CONSTRAINT IF EXISTS chk_zk_phone;
ALTER TABLE public.subjects DROP CONSTRAINT IF EXISTS chk_zk_bank_account;
ALTER TABLE public.subjects ADD CONSTRAINT chk_zk_national_id CHECK (national_id_enc IS NULL OR national_id_enc = '' OR national_id_enc LIKE 'zk:v1:%' OR national_id_enc LIKE 'zk:v2:%');
ALTER TABLE public.subjects ADD CONSTRAINT chk_zk_address CHECK (address_enc IS NULL OR address_enc = '' OR address_enc LIKE 'zk:v1:%' OR address_enc LIKE 'zk:v2:%');
ALTER TABLE public.subjects ADD CONSTRAINT chk_zk_phone CHECK (phone_enc IS NULL OR phone_enc = '' OR phone_enc LIKE 'zk:v1:%' OR phone_enc LIKE 'zk:v2:%');
ALTER TABLE public.subjects ADD CONSTRAINT chk_zk_bank_account CHECK (bank_account_enc IS NULL OR bank_account_enc = '' OR bank_account_enc LIKE 'zk:v1:%' OR bank_account_enc LIKE 'zk:v2:%');

CREATE POLICY "subjects_auth_select" ON public.subjects FOR SELECT TO authenticated USING (auth.uid() IS NOT NULL AND station_code = 'POLICE-STN-BANGPHLI-001');
CREATE POLICY "subjects_auth_insert_zk" ON public.subjects FOR INSERT TO authenticated WITH CHECK (
    auth.uid() IS NOT NULL
    AND station_code = 'POLICE-STN-BANGPHLI-001'
    AND (full_name_enc LIKE 'zk:v1:%' OR full_name_enc LIKE 'zk:v2:%')
    AND (national_id_enc IS NULL OR national_id_enc = '' OR national_id_enc LIKE 'zk:v1:%' OR national_id_enc LIKE 'zk:v2:%')
    AND (address_enc IS NULL OR address_enc = '' OR address_enc LIKE 'zk:v1:%' OR address_enc LIKE 'zk:v2:%')
    AND (phone_enc IS NULL OR phone_enc = '' OR phone_enc LIKE 'zk:v1:%' OR phone_enc LIKE 'zk:v2:%')
    AND (bank_account_enc IS NULL OR bank_account_enc = '' OR bank_account_enc LIKE 'zk:v1:%' OR bank_account_enc LIKE 'zk:v2:%')
);
CREATE POLICY "subjects_auth_update_zk" ON public.subjects FOR UPDATE TO authenticated USING (auth.uid() IS NOT NULL AND station_code = 'POLICE-STN-BANGPHLI-001') WITH CHECK (
    station_code = 'POLICE-STN-BANGPHLI-001'
    AND (full_name_enc LIKE 'zk:v1:%' OR full_name_enc LIKE 'zk:v2:%')
);
CREATE POLICY "subjects_auth_delete" ON public.subjects FOR DELETE TO authenticated USING (auth.uid() IS NOT NULL AND station_code = 'POLICE-STN-BANGPHLI-001');

-- 2.5 public.audit_logs (บันทึกการตรวจสอบย้อนหลัง - INSERT ONLY สำหรับ authenticated)
ALTER TABLE public.audit_logs ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "audit_logs_select_bangphli" ON public.audit_logs;
DROP POLICY IF EXISTS "audit_logs_insert_only_bangphli" ON public.audit_logs;
DROP POLICY IF EXISTS "audit_logs_auth_select" ON public.audit_logs;
DROP POLICY IF EXISTS "audit_logs_auth_insert" ON public.audit_logs;

CREATE POLICY "audit_logs_auth_select" ON public.audit_logs FOR SELECT TO authenticated USING (auth.uid() IS NOT NULL AND station_code = 'POLICE-STN-BANGPHLI-001');
CREATE POLICY "audit_logs_auth_insert" ON public.audit_logs FOR INSERT TO authenticated WITH CHECK (auth.uid() IS NOT NULL AND station_code = 'POLICE-STN-BANGPHLI-001' AND length(trim(actor_badge)) > 0);

-- 2.6 public.newpolice_user_requests
ALTER TABLE public.newpolice_user_requests ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "newpolice_requests_select_bangphli" ON public.newpolice_user_requests;
DROP POLICY IF EXISTS "newpolice_requests_insert_bangphli" ON public.newpolice_user_requests;
DROP POLICY IF EXISTS "newpolice_requests_update_bangphli" ON public.newpolice_user_requests;
DROP POLICY IF EXISTS "newpolice_requests_auth_select" ON public.newpolice_user_requests;
DROP POLICY IF EXISTS "newpolice_requests_auth_insert" ON public.newpolice_user_requests;
DROP POLICY IF EXISTS "newpolice_requests_auth_update" ON public.newpolice_user_requests;

CREATE POLICY "newpolice_requests_auth_select" ON public.newpolice_user_requests FOR SELECT TO authenticated USING (auth.uid() IS NOT NULL AND station_code = 'POLICE-STN-BANGPHLI-001');
CREATE POLICY "newpolice_requests_auth_insert" ON public.newpolice_user_requests FOR INSERT TO authenticated WITH CHECK (auth.uid() IS NOT NULL AND station_code = 'POLICE-STN-BANGPHLI-001');
CREATE POLICY "newpolice_requests_auth_update" ON public.newpolice_user_requests FOR UPDATE TO authenticated USING (auth.uid() IS NOT NULL AND station_code = 'POLICE-STN-BANGPHLI-001') WITH CHECK (station_code = 'POLICE-STN-BANGPHLI-001');

-- 2.7 public.inquiry_templates (อ่านสาธารณะสำหรับฟอร์มผู้เสียหาย / แก้ไขเฉพาะ authenticated)
ALTER TABLE public.inquiry_templates ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "inquiry_templates_select_all" ON public.inquiry_templates;
DROP POLICY IF EXISTS "inquiry_templates_write_auth" ON public.inquiry_templates;
DROP POLICY IF EXISTS "inquiry_templates_update_auth" ON public.inquiry_templates;
DROP POLICY IF EXISTS "inquiry_templates_delete_auth" ON public.inquiry_templates;
CREATE POLICY "inquiry_templates_select_all" ON public.inquiry_templates FOR SELECT TO anon, authenticated USING (true);
CREATE POLICY "inquiry_templates_write_auth" ON public.inquiry_templates FOR INSERT TO authenticated WITH CHECK (auth.uid() IS NOT NULL);
CREATE POLICY "inquiry_templates_update_auth" ON public.inquiry_templates FOR UPDATE TO authenticated USING (auth.uid() IS NOT NULL) WITH CHECK (auth.uid() IS NOT NULL);
CREATE POLICY "inquiry_templates_delete_auth" ON public.inquiry_templates FOR DELETE TO authenticated USING (auth.uid() IS NOT NULL);

-- 3. อนุญาต anon เฉพาะ SECURITY DEFINER RPCs สำหรับผู้เสียหาย, Login Challenge, และการดึงข้อมูลของโครงการ newpolice (ผ่าน Approved Clearance Token เท่านั้น)
GRANT EXECUTE ON FUNCTION public.verify_victim_case(TEXT, TEXT) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.submit_victim_case(TEXT, TEXT, JSONB, JSONB, JSONB, TEXT) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.reset_victim_case(TEXT, TEXT) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_officer_login_challenge(TEXT) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.verify_officer_login(TEXT, TEXT) TO anon, authenticated;

-- 4. ตรวจสอบให้ตาราง newpolice_user_requests มีคอลัมน์ครบถ้วน (ห้าม Hardcode access_token จริงลงในไฟล์ SQL/Git)
--    หมายเหตุ: Token ที่อนุมัติไว้แล้วในฐานข้อมูลจะยังคงใช้งานได้ตามปกติ และแอดมินสามารถอนุมัติหรือหมุนเวียน (Rotate)
--    Token ใหม่ได้จากหน้าผู้ดูแลระบบ Cyber Invest Portal หรือผ่าน Supabase SQL Editor โดยตรงโดยไม่บันทึกลง Git
ALTER TABLE public.newpolice_user_requests
    ADD COLUMN IF NOT EXISTS request_code TEXT,
    ADD COLUMN IF NOT EXISTS badge_no TEXT,
    ADD COLUMN IF NOT EXISTS rank_name TEXT,
    ADD COLUMN IF NOT EXISTS position TEXT,
    ADD COLUMN IF NOT EXISTS agency TEXT,
    ADD COLUMN IF NOT EXISTS phone TEXT,
    ADD COLUMN IF NOT EXISTS purpose TEXT,
    ADD COLUMN IF NOT EXISTS access_token TEXT,
    ADD COLUMN IF NOT EXISTS ip_address TEXT DEFAULT '10.220.14.88',
    ADD COLUMN IF NOT EXISTS requested_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    ADD COLUMN IF NOT EXISTS reviewed_by TEXT,
    ADD COLUMN IF NOT EXISTS reviewed_by_name TEXT,
    ADD COLUMN IF NOT EXISTS reviewed_at TIMESTAMPTZ,
    ADD COLUMN IF NOT EXISTS notes TEXT;

CREATE UNIQUE INDEX IF NOT EXISTS idx_newpolice_user_requests_request_code
    ON public.newpolice_user_requests (request_code);

-- 5. SECURITY DEFINER RPC สำหรับโครงการ newpolice ดึงข้อมูลคดีปัจจุบันอย่างปลอดภัย (ตรวจ Approved Clearance Token เสมอ)
CREATE OR REPLACE FUNCTION public.get_newpolice_cases(p_access_token TEXT DEFAULT '')
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_clean_token TEXT;
    v_is_allowed BOOLEAN := FALSE;
    v_cd JSONB;
    v_cases JSONB;
BEGIN
    v_clean_token := TRIM(COALESCE(p_access_token, ''));

    -- อนุญาตเมื่อล็อกอิน Supabase Auth แล้ว หรือมี Clearance Token ความยาว >= 16 ตัวอักษรที่ได้รับอนุมัติ (status = 'approved')
    IF auth.uid() IS NOT NULL THEN
        v_is_allowed := TRUE;
    ELSIF length(v_clean_token) >= 16 THEN
        SELECT EXISTS (
            SELECT 1
            FROM public.newpolice_user_requests
            WHERE access_token = v_clean_token
              AND status = 'approved'
              AND station_code = 'POLICE-STN-BANGPHLI-001'
        ) INTO v_is_allowed;
    END IF;

    IF NOT v_is_allowed THEN
        RETURN jsonb_build_object(
            'success', false,
            'error_code', 'UNAUTHORIZED',
            'error', 'ต้องใช้ Clearance Token ของโครงการ newpolice ที่ได้รับอนุมัติจากแอดมิน สภ.บางพลี ก่อนดึงข้อมูลคดี'
        );
    END IF;

    SELECT COALESCE(jsonb_agg(row_to_json(t)::jsonb ORDER BY t.updated_at ASC), '[]'::jsonb)
    INTO v_cd
    FROM public.cyber_details t
    WHERE t.station_code = 'POLICE-STN-BANGPHLI-001';

    SELECT COALESCE(jsonb_agg(row_to_json(c)::jsonb ORDER BY c.updated_at ASC), '[]'::jsonb)
    INTO v_cases
    FROM public.cases c
    WHERE c.station_code = 'POLICE-STN-BANGPHLI-001';

    RETURN jsonb_build_object(
        'success', true,
        'cyber_details', v_cd,
        'cases', v_cases
    );
END;
$$;

-- 5b. ตรวจสอบสถานะ Clearance ของโครงการ newpolice อย่างปลอดภัย:
--     - ห้ามคืนค่า access_token ให้ผู้ที่ไม่ได้เป็น Admin (ป้องกันการขโมย Token จาก anon)
--     - สำหรับ anon ห้ามค้นหาด้วย p_badge_no 5 หลักเพียงอย่างเดียว ต้องระบุ p_access_token หรือ p_request_code ที่ถูกต้องเท่านั้น
CREATE OR REPLACE FUNCTION public.check_newpolice_clearance(
    p_request_code TEXT DEFAULT '',
    p_badge_no TEXT DEFAULT '',
    p_access_token TEXT DEFAULT ''
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_clean_token TEXT := TRIM(COALESCE(p_access_token, ''));
    v_clean_code TEXT := TRIM(COALESCE(p_request_code, ''));
    v_clean_badge TEXT := TRIM(COALESCE(p_badge_no, ''));
    v_is_admin BOOLEAN := FALSE;
    v_row RECORD;
BEGIN
    IF auth.uid() IS NOT NULL THEN
        v_is_admin := public.is_station_admin();
    END IF;

    IF v_is_admin OR auth.uid() IS NOT NULL THEN
        SELECT id, request_code, badge_no, rank_name, position, agency, purpose, status,
               CASE WHEN v_is_admin THEN access_token ELSE NULL END AS access_token,
               (access_token IS NOT NULL AND length(trim(access_token)) >= 16) AS has_token,
               reviewed_by_name, reviewed_at, requested_at
        INTO v_row
        FROM public.newpolice_user_requests
        WHERE station_code = 'POLICE-STN-BANGPHLI-001'
          AND (
              (length(v_clean_token) >= 16 AND access_token = v_clean_token)
              OR (length(v_clean_code) >= 8 AND request_code = v_clean_code)
              OR (v_clean_badge <> '' AND badge_no = v_clean_badge)
          )
        ORDER BY requested_at DESC
        LIMIT 1;
    ELSE
        -- ผู้ใช้ทั่วไป (anon / เครื่อง client newpolice): ต้องยืนยันด้วย access_token หรือ request_code เท่านั้น และห้ามส่งออก access_token กลับไป
        IF length(v_clean_token) < 16 AND length(v_clean_code) < 12 THEN
            RETURN jsonb_build_object('success', false, 'found', false);
        END IF;

        SELECT id, request_code, badge_no, rank_name, position, agency, purpose, status,
               NULL::TEXT AS access_token,
               (access_token IS NOT NULL AND length(trim(access_token)) >= 16) AS has_token,
               reviewed_by_name, reviewed_at, requested_at
        INTO v_row
        FROM public.newpolice_user_requests
        WHERE station_code = 'POLICE-STN-BANGPHLI-001'
          AND (
              (length(v_clean_token) >= 16 AND access_token = v_clean_token)
              OR (length(v_clean_code) >= 12 AND request_code = v_clean_code)
          )
        ORDER BY requested_at DESC
        LIMIT 1;
    END IF;

    IF NOT FOUND THEN
        RETURN jsonb_build_object('success', false, 'found', false);
    END IF;

    RETURN jsonb_build_object(
        'success', true,
        'found', true,
        'request', row_to_json(v_row)::jsonb
    );
END;
$$;

CREATE OR REPLACE FUNCTION public.submit_newpolice_request(
    p_request_code TEXT,
    p_badge_no TEXT,
    p_rank_name TEXT,
    p_position TEXT DEFAULT 'รอง สว.(สอบสวน) สภ.บางพลี',
    p_agency TEXT DEFAULT 'โครงการ newpolice',
    p_phone TEXT DEFAULT '',
    p_purpose TEXT DEFAULT 'เชื่อมโยงข้อมูลคดีไซเบอร์ สภ.บางพลี'
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_code TEXT;
    v_badge TEXT := TRIM(COALESCE(p_badge_no, ''));
    v_rank TEXT := TRIM(COALESCE(p_rank_name, ''));
BEGIN
    IF v_badge = '' OR v_rank = '' THEN
        RETURN jsonb_build_object('success', false, 'error', 'กรุณาระบุรหัสประจำตัวและยศ-ชื่อให้ครบถ้วน');
    END IF;

    v_code := COALESCE(NULLIF(TRIM(p_request_code), ''), 'REQ-NP-' || upper(substr(md5(gen_random_uuid()::text), 1, 12)));
    INSERT INTO public.newpolice_user_requests (
        request_code, badge_no, rank_name, position, agency, phone, purpose, status, station_code
    )
    VALUES (
        v_code,
        v_badge,
        v_rank,
        TRIM(COALESCE(p_position, 'รอง สว.(สอบสวน) สภ.บางพลี')),
        TRIM(COALESCE(p_agency, 'โครงการ newpolice')),
        TRIM(COALESCE(p_phone, '')),
        TRIM(COALESCE(p_purpose, 'เชื่อมโยงข้อมูลคดีไซเบอร์ สภ.บางพลี')),
        'pending',
        'POLICE-STN-BANGPHLI-001'
    )
    ON CONFLICT (request_code) DO NOTHING;

    RETURN jsonb_build_object('success', true, 'request_code', v_code, 'status', 'pending');
END;
$$;

GRANT EXECUTE ON FUNCTION public.get_newpolice_cases(TEXT) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.check_newpolice_clearance(TEXT, TEXT, TEXT) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.submit_newpolice_request(TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT) TO anon, authenticated;

NOTIFY pgrst, 'reload schema';
