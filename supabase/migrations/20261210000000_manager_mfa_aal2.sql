-- אכיפת אימות דו-שלבי (MFA/TOTP) למנהלים ברמת מסד הנתונים (10.12.2026)
--
-- הבעיה: מנהל מתחבר עם אימייל+סיסמה בלבד (aal1). מי שגונב סיסמה של מנהל יכול
-- לפנות ישירות ל-API ולקבל גישת מנהל מלאה, בלי שלב שני.
--
-- הפתרון: מדיניות RESTRICTIVE על כל טבלה (נוספת ב-AND על המדיניות הקיימת, לא
-- מחליפה אותה): משתמש *מאומת* (מנהל) עובר רק אם ה-session שלו ב-aal2 — כלומר
-- אחרי שהקיש קוד Authenticator. הנציגים הם anon (לא authenticated) ולכן אינם
-- מושפעים כלל — זרימת הנציגים נשארת כפי שהיא.
--
-- חריג יחיד: טבלת manager_depts — המנהל קורא ממנה את הרשאות המחלקות של עצמו
-- בזמן ההתחברות (loadMgrScope). מתירים לו לקרוא את השורה של עצמו גם ב-aal1,
-- כדי שמסך הכניסה / טעינת ההרשאות לא תישבר לפני השלמת ה-MFA. כל השאר ב-aal2.
--
-- ההרשמה ל-Authenticator עצמה (auth.mfa.enroll/challenge/verify) עוברת ב-Supabase
-- Auth ולא מושפעת מ-RLS. anon ו-service_role (edge functions / cron) לא מושפעים.
--
-- דרישה מקדימה: TOTP MFA מופעל בהגדרות ה-Auth של הפרויקט, וכל המנהלים כבר
-- נרשמו ל-Authenticator דרך הדף — אחרת מנהל לא-רשום יינעל בחוץ. להחיל רק אחרי
-- שצד הדפדפן (מסך ה-QR/קוד) חי ובדוק.

create or replace function public.mfa_ok()
returns boolean
language sql
stable
set search_path = ''
as $$
  select coalesce(auth.jwt() ->> 'aal', 'aal1') = 'aal2'
$$;

grant execute on function public.mfa_ok() to authenticated, anon;

-- כל הטבלאות ב-public עם RLS פעיל, חוץ מ-manager_depts
do $$
declare t record;
begin
  for t in
    select c.relname
    from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'public' and c.relkind = 'r' and c.relrowsecurity
      and c.relname <> 'manager_depts'
  loop
    execute format('drop policy if exists mfa_required on public.%I', t.relname);
    execute format(
      'create policy mfa_required on public.%I as restrictive for all to authenticated
         using (public.mfa_ok()) with check (public.mfa_ok())', t.relname);
  end loop;
end $$;

-- manager_depts: קריאת השורה של עצמי מותרת גם ב-aal1; כל השאר רק ב-aal2
drop policy if exists mfa_required_select on public.manager_depts;
drop policy if exists mfa_required_insert on public.manager_depts;
drop policy if exists mfa_required_update on public.manager_depts;
drop policy if exists mfa_required_delete on public.manager_depts;

create policy mfa_required_select on public.manager_depts as restrictive for select to authenticated
  using (public.mfa_ok() or lower(email) = lower(coalesce(auth.jwt() ->> 'email', '')));
create policy mfa_required_insert on public.manager_depts as restrictive for insert to authenticated
  with check (public.mfa_ok());
create policy mfa_required_update on public.manager_depts as restrictive for update to authenticated
  using (public.mfa_ok()) with check (public.mfa_ok());
create policy mfa_required_delete on public.manager_depts as restrictive for delete to authenticated
  using (public.mfa_ok());

-- ====================================================================
-- ביטול מהיר (אם משהו נשבר) — הרץ את הבלוק הזה:
--   do $$ declare t record; begin
--     for t in select tablename from pg_policies where schemaname='public' and policyname='mfa_required' loop
--       execute format('drop policy mfa_required on public.%I', t.tablename); end loop; end $$;
--   drop policy if exists mfa_required_select on public.manager_depts;
--   drop policy if exists mfa_required_insert on public.manager_depts;
--   drop policy if exists mfa_required_update on public.manager_depts;
--   drop policy if exists mfa_required_delete on public.manager_depts;
-- ====================================================================
