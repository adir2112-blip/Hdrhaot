-- נעילת-זמן יומית לנציגים (11.12.2026)
-- הוחל ידנית על פרויקט "תדריכים" (hbjtpjdthvjikfxsufdo) דרך ה-SQL editor,
-- ואומת בסימולציה (ראה בתחתית) לפני ואחרי.
--
-- המטרה: להשבית את כניסת הנציגים מחוץ לשעות הפעילות שנקבעו, ברמת מסד הנתונים
-- (לא רק בדפדפן), כך שאי אפשר לעקוף דרך ה-REST API.
--
-- לוח הזמנים (שעון ישראל, מודע לשעון קיץ):
--   * ראשון–חמישי: נעול 00:00–07:30, פתוח 07:30 עד חצות.
--   * שישי: פתוח עד 14:00, אחר כך נעול.
--   * שבת: נעול כל היום.
--   * נפתח מחדש ראשון 07:30.
--
-- מי מושפע:
--   * נציגים בלבד (anon, שעובדים דרך token בזיכרון → פונקציות agent_* ב-SECURITY
--     DEFINER). המנהלים (authenticated) אינם עוברים בנתיב הזה ולכן פטורים לחלוטין.
--   * service_role (Edge Functions, cron) עוקף את הפונקציות האלו ואינו מושפע.
--
-- היכן נאכף — שתי נקודות חנק בלבד:
--   1. _agent_require(p_token)      — כל קריאה/כתיבה שוטפת של נציג עוברת דרכה
--      → חסימה מיידית לכל מי שבאמצע עבודה.
--   2. _agent_issue_session(agent)  — שתי דרכי ההתחברות (verify_agent_pin_v2 עם קוד,
--      agent_start_session_nopin בלי) מנפיקות טוקן דרכה → חסימת כניסה חדשה.
--
-- שתיהן מעלות שגיאה 'agent_locked_hours' (errcode 28000), שנבדלת מ-
-- 'agent_session_invalid'. הדפדפן (index.html) מזהה אותה ומציג מסך נעילה עם שעות
-- הפעילות, במקום "פג תוקף התחברות".

-- 1) פונקציית לוח הזמנים
create or replace function public._agent_is_locked_now()
returns boolean
language sql
stable
security definer
set search_path to 'public'
as $$
  select case extract(dow from (now() at time zone 'Asia/Jerusalem'))::int
    when 6 then true                                                         -- שבת: נעול כל היום
    when 5 then (now() at time zone 'Asia/Jerusalem')::time >= time '14:00'  -- שישי: נעול מ-14:00
    else (now() at time zone 'Asia/Jerusalem')::time < time '07:30'          -- ראשון–חמישי: נעול לפני 07:30
  end;
$$;

-- 2) שומר בנקודת החנק של הקריאות/כתיבות השוטפות (שאר הגוף זהה למקור)
create or replace function public._agent_require(p_token text)
returns bigint
language plpgsql
stable
security definer
set search_path to 'public'
as $function$
declare v_id bigint;
begin
  if public._agent_is_locked_now() then
    raise exception 'agent_locked_hours' using errcode = '28000';
  end if;
  v_id := public.agent_session_agent_id(p_token);
  if v_id is null then
    raise exception 'agent_session_invalid' using errcode = '28000';
  end if;
  return v_id;
end;
$function$;

-- 3) שומר בנקודת החנק של ההתחברות (שאר הגוף זהה למקור)
create or replace function public._agent_issue_session(p_agent_id bigint)
returns text
language plpgsql
security definer
set search_path to 'public', 'extensions'
as $function$
declare v_token text := encode(extensions.gen_random_bytes(32), 'hex');
begin
  if public._agent_is_locked_now() then
    raise exception 'agent_locked_hours' using errcode = '28000';
  end if;
  delete from public.agent_sessions where expires_at < now();
  insert into public.agent_sessions(token_hash, agent_id, expires_at)
    values (encode(extensions.digest(v_token, 'sha256'), 'hex'), p_agent_id, now() + interval '12 hours');
  return v_token;
end;
$function$;

-- אומת:
--   * לוגיקת לוח הזמנים נבדקה על 12 מקרי-קצה (כולל 07:29/07:30 ו-13:59/14:00) — כולם עברו.
--   * בזמן נעילה: _agent_require(token) מעלה 'agent_locked_hours' לפני בדיקת הטוקן.
--   * בשעות פתוחות (בסימולציה בטרנזקציה מתגלגלת): הנפקת טוקן + אימות החזירו את
--     אותו agent_id (round-trip ok=true).
--
-- גלגול לאחור (rollback) — החזרת שתי הפונקציות לגוף המקורי (בלי השומר) ומחיקת
-- פונקציית לוח הזמנים:
--
-- create or replace function public._agent_require(p_token text)
-- returns bigint language plpgsql stable security definer set search_path to 'public'
-- as $function$
-- declare v_id bigint;
-- begin
--   v_id := public.agent_session_agent_id(p_token);
--   if v_id is null then raise exception 'agent_session_invalid' using errcode = '28000'; end if;
--   return v_id;
-- end; $function$;
--
-- create or replace function public._agent_issue_session(p_agent_id bigint)
-- returns text language plpgsql security definer set search_path to 'public', 'extensions'
-- as $function$
-- declare v_token text := encode(extensions.gen_random_bytes(32), 'hex');
-- begin
--   delete from public.agent_sessions where expires_at < now();
--   insert into public.agent_sessions(token_hash, agent_id, expires_at)
--     values (encode(extensions.digest(v_token, 'sha256'), 'hex'), p_agent_id, now() + interval '12 hours');
--   return v_token;
-- end; $function$;
--
-- drop function if exists public._agent_is_locked_now();
