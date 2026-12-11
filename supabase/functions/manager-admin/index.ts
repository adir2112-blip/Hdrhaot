// Supabase Edge Function — manager-admin
// ניהול חשבונות מנהלים עבור מערכת ההדרכות (11.12.2026).
// שלוש פעולות: create | delete | reset-mfa.
// מאובטח: הקורא חייב להיות הבעלים (SUPER_ADMIN) ומאומת ב-aal2 (אחרי קוד 2FA).
// משתמש ב-service-role (עוקף RLS) ליצירת/מחיקת חשבון Auth ולמחיקת factors.
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2.120.0';

const OWNER_EMAIL = 'adir2112@gmail.com'; // תואם SUPER_ADMIN_EMAIL ב-index.html

// aal מתוך ה-JWT: סיסמה לבד = aal1; אחרי קוד Authenticator = aal2.
function jwtAal(token: string): string {
  try { return JSON.parse(atob(token.split('.')[1].replace(/-/g, '+').replace(/_/g, '/'))).aal || 'aal1'; } catch { return 'aal1'; }
}

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS'
};
function jsonRes(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), { status, headers: { ...corsHeaders, 'Content-Type': 'application/json' } });
}

async function findUserByEmail(sbAdmin: any, email: string) {
  // listUsers מדפדף; מחפשים לפי אימייל (case-insensitive)
  const target = String(email).toLowerCase();
  for (let page = 1; page <= 20; page++) {
    const { data, error } = await sbAdmin.auth.admin.listUsers({ page, perPage: 200 });
    if (error) throw error;
    const u = (data?.users || []).find((x: any) => (x.email || '').toLowerCase() === target);
    if (u) return u;
    if (!data?.users || data.users.length < 200) break;
  }
  return null;
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: corsHeaders });
  try {
    const SUPABASE_URL = Deno.env.get('SUPABASE_URL')!;
    const SERVICE_KEY = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!;
    const sbAdmin = createClient(SUPABASE_URL, SERVICE_KEY);

    // ─── אימות הקורא: בעלים + aal2 ───
    const authHeader = req.headers.get('Authorization') || '';
    const token = authHeader.replace(/^Bearer\s+/i, '');
    const { data: callerData, error: callerErr } = await sbAdmin.auth.getUser(token);
    const callerEmail = (callerData?.user?.email || '').toLowerCase();
    if (callerErr || !callerEmail) return jsonRes({ ok: false, error: 'נדרשת התחברות' }, 401);
    if (callerEmail !== OWNER_EMAIL.toLowerCase()) return jsonRes({ ok: false, error: 'פעולה זו זמינה לבעלים בלבד' }, 403);
    if (jwtAal(token) !== 'aal2') return jsonRes({ ok: false, error: 'נדרש אימות דו-שלבי (2FA)' }, 401);

    const body = await req.json().catch(() => ({}));
    const action = String(body.action || '');
    const email = String(body.email || '').trim().toLowerCase();

    // ═══════════════ RESET MFA ═══════════════
    if (action === 'reset-mfa') {
      if (!email) return jsonRes({ ok: false, error: 'חסר אימייל' }, 400);
      if (email === OWNER_EMAIL.toLowerCase()) return jsonRes({ ok: false, error: 'אי אפשר לאפס 2FA של הבעלים מכאן' }, 400);
      const stub = await findUserByEmail(sbAdmin, email);
      if (!stub) return jsonRes({ ok: false, error: 'משתמש לא נמצא' }, 404);
      const { data: ud, error: gErr } = await sbAdmin.auth.admin.getUserById(stub.id);
      if (gErr) { console.error('getUser', gErr); return jsonRes({ ok: false, error: 'שגיאת שרת' }, 500); }
      const factors = (ud?.user?.factors || []).filter((f: any) => f.factor_type === 'totp');
      for (const f of factors) await sbAdmin.auth.admin.mfa.deleteFactor({ id: f.id, userId: stub.id });
      await sbAdmin.from('manager_admin_audit').insert({ action: 'reset_mfa', target_email: email, performed_by: callerEmail });
      return jsonRes({ ok: true, removed: factors.length });
    }

    // ═══════════════ CREATE MANAGER ═══════════════
    if (action === 'create') {
      const password = String(body.password || '');
      const name = (body.name != null ? String(body.name).trim() : '') || null;
      const depts = Array.isArray(body.depts) ? body.depts.filter((d: any) => typeof d === 'string') : null;
      if (!email) return jsonRes({ ok: false, error: 'חסר אימייל' }, 400);
      if (!/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(email)) return jsonRes({ ok: false, error: 'אימייל לא תקין' }, 400);
      if (email === OWNER_EMAIL.toLowerCase()) return jsonRes({ ok: false, error: 'הבעלים כבר קיים' }, 400);

      // אם כבר קיים חשבון Auth לאימייל — רק נרשום אותו כמנהל, בלי לגעת בסיסמה הקיימת.
      // חשבון חדש — נוצר עם סיסמה זמנית (לפחות 8 תווים).
      const existing = await findUserByEmail(sbAdmin, email);
      let userId: string | undefined;
      let registeredExisting = false;
      if (existing) {
        userId = existing.id;
        registeredExisting = true;
      } else {
        if (password.length < 8) return jsonRes({ ok: false, error: 'סיסמה חייבת לפחות 8 תווים' }, 400);
        const { data: created, error: cErr } = await sbAdmin.auth.admin.createUser({ email, password, email_confirm: true });
        if (cErr) { console.error('createUser', cErr); return jsonRes({ ok: false, error: 'שגיאה ביצירת החשבון: ' + (cErr.message || '') }, 500); }
        userId = created?.user?.id;
      }

      const { error: mErr } = await sbAdmin.from('managers').upsert({ email, name, active: true, created_by: callerEmail }, { onConflict: 'email' });
      if (mErr) console.error('managers insert', mErr);
      if (depts && depts.length) {
        await sbAdmin.from('manager_depts').upsert({ email, depts, updated_at: new Date().toISOString(), updated_by: callerEmail }, { onConflict: 'email' }).then((r: any) => { if (r.error) console.error('manager_depts', r.error); });
      }
      await sbAdmin.from('manager_admin_audit').insert({ action: registeredExisting ? 'register_existing' : 'create', target_email: email, performed_by: callerEmail });
      return jsonRes({ ok: true, userId, registeredExisting });
    }

    // ═══════════════ DELETE MANAGER ═══════════════
    if (action === 'delete') {
      if (!email) return jsonRes({ ok: false, error: 'חסר אימייל' }, 400);
      if (email === OWNER_EMAIL.toLowerCase()) return jsonRes({ ok: false, error: 'אי אפשר למחוק את הבעלים' }, 400);
      const stub = await findUserByEmail(sbAdmin, email);
      // גם אם חשבון ה-Auth לא נמצא — ננקה את הרשומות בטבלאות
      if (stub) {
        const { error: dErr } = await sbAdmin.auth.admin.deleteUser(stub.id);
        if (dErr) { console.error('deleteUser', dErr); return jsonRes({ ok: false, error: 'שגיאה במחיקת החשבון' }, 500); }
      }
      await sbAdmin.from('managers').delete().eq('email', email);
      await sbAdmin.from('manager_depts').delete().eq('email', email);
      await sbAdmin.from('manager_admin_audit').insert({ action: 'delete', target_email: email, performed_by: callerEmail });
      return jsonRes({ ok: true, authDeleted: !!stub });
    }

    // ═══════════════ LIST (last_sign_in_at לכל מנהל) ═══════════════
    if (action === 'list') {
      const map: Record<string, { last_sign_in_at: string | null; created_at: string | null }> = {};
      for (let page = 1; page <= 20; page++) {
        const { data, error } = await sbAdmin.auth.admin.listUsers({ page, perPage: 200 });
        if (error) break;
        for (const u of (data?.users || [])) {
          map[(u.email || '').toLowerCase()] = { last_sign_in_at: u.last_sign_in_at || null, created_at: u.created_at || null };
        }
        if (!data?.users || data.users.length < 200) break;
      }
      return jsonRes({ ok: true, users: map });
    }

    return jsonRes({ ok: false, error: 'פעולה לא מוכרת' }, 400);
  } catch (err) {
    console.error('manager-admin', err);
    return jsonRes({ ok: false, error: 'שגיאת שרת' }, 500);
  }
});
