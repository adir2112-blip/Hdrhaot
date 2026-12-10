-- ════════════════════════════════════════════════════════════════════
-- managers registry (11.12.2026)
-- מעביר את רשימת המנהלים ממקובעת-בקוד (MANAGER_EMAILS ב-index.html) לטבלה,
-- כדי שהוספה/מחיקה דרך פאנל "ניהול › מנהלים" יהיו דינמיות.
-- הבעלים (adir2112@gmail.com) אינו נשמר כאן — הוא קבוע ומוגן בקוד (SUPER_ADMIN_EMAIL).
-- כתיבה נעשית אך ורק דרך Edge Function manager-admin (service-role) — אין policy
-- לכתיבה מהדפדפן. קריאה מותרת למשתמשים מחוברים (לצורך בדיקות הרשאה isManager()).
-- ════════════════════════════════════════════════════════════════════

create table if not exists public.managers (
  email       text primary key,
  name        text,
  active      boolean not null default true,
  created_at  timestamptz not null default now(),
  created_by  text
);

alter table public.managers enable row level security;

-- קריאה: כל משתמש מחובר (מנהל) — הרשימה אינה סודית, ומשמשת לבדיקות הרשאה בטעינה.
-- נכתב כ-PERMISSIVE ללא דרישת aal כדי שבדיקות ההרשאה יעבדו כבר ב-aal1 (לפני 2FA),
-- בדיוק כמו החריגה של manager_depts.
drop policy if exists managers_read on public.managers;
create policy managers_read on public.managers
  for select to authenticated
  using (true);

-- אין policy ל-insert/update/delete: כל שינוי עובר דרך ה-Edge Function (service-role,
-- עוקף RLS) שמאמת שהקורא הוא הבעלים + aal2.

-- ─── seed: 8 המנהלים הקיימים (מתוך MANAGER_EMAILS) ───
insert into public.managers (email, name, created_by) values
  ('tala@targetcall.co.il',     null, 'seed'),
  ('thielac@targetcall.co.il',  null, 'seed'),
  ('levanad@m4l.co.il',         null, 'seed'),
  ('hodayam@targetcall.co.il',  null, 'seed'),
  ('eliyab@targetcall.co.il',   null, 'seed'),
  ('bekib@targetcall.co.il',    null, 'seed'),
  ('adic@m4l.co.il',            null, 'seed'),
  ('revitali342@gmail.com',     null, 'seed')
on conflict (email) do nothing;

-- ─── audit log לפעולות ניהול מנהלים (יצירה/מחיקה/איפוס 2FA) ───
create table if not exists public.manager_admin_audit (
  id           bigint generated always as identity primary key,
  action       text not null,            -- create | delete | reset_mfa
  target_email text not null,
  performed_by text not null,
  created_at   timestamptz not null default now()
);
alter table public.manager_admin_audit enable row level security;
-- קריאה לבעלים בלבד נעשית דרך edge/service; אין policy מהדפדפן.

-- ════════════════════════════════════════════════════════════════════
-- ROLLBACK (להרצה ידנית אם צריך לחזור אחורה):
--   drop table if exists public.manager_admin_audit;
--   drop table if exists public.managers;
-- והחזרת const MANAGER_EMAILS המקובע ב-index.html (ה-fallback ממילא נשאר בקוד).
-- ════════════════════════════════════════════════════════════════════
