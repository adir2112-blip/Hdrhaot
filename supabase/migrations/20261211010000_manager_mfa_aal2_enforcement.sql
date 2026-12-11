-- אכיפת אימות דו-שלבי (MFA/TOTP) למנהלים ברמת מסד הנתונים (11.12.2026)
-- הוחל ידנית על פרויקט "תדריכים" (hbjtpjdthvjikfxsufdo) דרך ה-SQL editor.
--
-- הבעיה: מנהל מתחבר עם אימייל+סיסמה בלבד (aal1). מי שגונב סיסמה של מנהל, או פונה
-- ישירות ל-REST API עם סשן-סיסמה, יכול לקבל גישת מנהל מלאה בלי שלב שני.
--
-- הפתרון: מדיניות RESTRICTIVE בשם aal2_required על כל טבלה שמנהלים (authenticated)
-- ניגשים אליה. היא נוספת ב-AND על המדיניות הקיימת (לא מחליפה אותה): משתמש מאומת
-- עובר רק אם ה-session שלו ב-aal2 — כלומר אחרי שהקיש קוד Authenticator.
--
--   * נציגים הם anon (לא authenticated) — ה-policy מוגדר TO authenticated בלבד,
--     ולכן הם אינם מושפעים כלל. זרימת הנציגים (token בזיכרון → agent_* RPCs) נשארת.
--   * service_role (Edge Functions כמו manager-admin, cron) עוקף RLS לגמרי.
--   * ההרשמה ל-Authenticator (auth.mfa.enroll/challenge/verify) עוברת ב-Supabase Auth
--     ולא מושפעת מ-RLS.
--   * manager_depts נכלל גם הוא: loadMgrScope() רצה בתוך unlockAll(), אחרי
--     requireManagerMfa() — כלומר ב-aal2 — ולכן טעינת ההרשאות לא נשברת.
--
-- דרישה מקדימה: TOTP מופעל ב-Auth, וכל המנהלים כבר נרשמו ל-Authenticator דרך הדף
-- (אחרת מנהל לא-רשום יסיים בדיקת QR בכניסה הבאה — הדף מטפל בהרשמה). להחיל רק אחרי
-- שצד הדפדפן (מסך ה-QR/קוד) חי ובדוק — כפי שנעשה.
--
-- אומת בסימולציה: בטבלה עם 24 שורות, authenticated+aal2 קורא 24, authenticated+aal1
-- קורא 0, anon לא מושפע (שגיאת GRANT קיימת מראש / קריאה דרך RPC).

do $$
declare t text;
begin
  for t in
    select distinct c.relname
    from pg_class c
    join pg_policies p on p.schemaname = 'public' and p.tablename = c.relname
    where c.relnamespace = 'public'::regnamespace and c.relkind = 'r'
      and (p.roles && array['authenticated','public']::name[])
  loop
    execute format('drop policy if exists aal2_required on public.%I', t);
    execute format(
      'create policy aal2_required on public.%I as restrictive for all to authenticated '
      || 'using ((auth.jwt()->>''aal'') = ''aal2'') with check ((auth.jwt()->>''aal'') = ''aal2'')', t);
  end loop;
end $$;

-- ====================================================================
-- ביטול מהיר (אם משהו נשבר) — הרץ את הבלוק הזה:
--   do $$ declare t text; begin
--     for t in select distinct tablename from pg_policies
--              where schemaname='public' and policyname='aal2_required'
--     loop execute format('drop policy if exists aal2_required on public.%I', t); end loop;
--   end $$;
-- ====================================================================
