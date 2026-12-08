-- ============================================================
-- Security 26 (8.12.2026) — step 1/2: ADDITIVE ONLY.
-- Safe to run before the new index.html is live: nothing is revoked here,
-- the current site keeps working exactly as before.
-- Step 2/2 (20261208000001_agent_sessions_lockdown.sql) runs only AFTER the
-- new index.html + edge functions are live and verified.
--
-- What this adds:
--   1. agents.pin_hash (bcrypt via pgcrypto), backfilled from the plain PIN
--      and kept in sync by a trigger. Verification now uses ONLY pin_hash.
--      The plain `pin` column stays until the owner confirms (see
--      supabase/manual/drop_plain_pin.sql) — step 2 makes it unreadable.
--   2. Agent sessions: verify_agent_pin_v2 returns a random token on success
--      (stored only as sha256, valid 12h). Every agent write/read of private
--      data goes through SECURITY DEFINER RPCs that take that token and only
--      touch the calling agent's own entry.
--   3. Lockout DoS fix: a browser that already logged in as an agent
--      ("trusted device", random id kept in localStorage) is NOT blocked by
--      the shared 3-strikes lock someone else triggered. It has its own
--      5-strikes budget, after which it loses trust and falls back to the
--      shared lock. Unknown devices keep the old 3 tries / 15 min per agent.
-- ============================================================

create extension if not exists pgcrypto with schema extensions;

-- ── 1. PIN hash ─────────────────────────────────────────────
alter table public.agents add column if not exists pin_hash text;

create or replace function public.agents_hash_pin()
returns trigger
language plpgsql
security definer
set search_path = public, extensions
as $$
begin
  if new.pin is null or new.pin = '' then
    new.pin_hash := null;
  elsif tg_op = 'INSERT' or new.pin is distinct from old.pin or old.pin_hash is null then
    new.pin_hash := extensions.crypt(new.pin, extensions.gen_salt('bf'));
  else
    new.pin_hash := old.pin_hash;  -- pin_hash is never written directly
  end if;
  return new;
end;
$$;
revoke all on function public.agents_hash_pin() from public, anon, authenticated;

drop trigger if exists agents_hash_pin on public.agents;
create trigger agents_hash_pin
  before insert or update of pin, pin_hash on public.agents
  for each row execute function public.agents_hash_pin();

-- Backfill (does not touch `pin`, so the unlock trigger does not fire).
update public.agents
   set pin_hash = extensions.crypt(pin, extensions.gen_salt('bf'))
 where pin is not null and pin <> '' and pin_hash is null;

-- ── 2. Sessions + trusted devices (no policies: definer functions only) ──
create table if not exists public.agent_sessions (
  token_hash text primary key,
  agent_id   bigint not null references public.agents(id) on delete cascade,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null
);
create index if not exists agent_sessions_agent_idx on public.agent_sessions(agent_id);
alter table public.agent_sessions enable row level security;
revoke all on public.agent_sessions from anon, authenticated;

create table if not exists public.agent_trusted_devices (
  agent_id     bigint not null references public.agents(id) on delete cascade,
  device_hash  text not null,
  failed_count int not null default 0,
  last_seen    timestamptz not null default now(),
  primary key (agent_id, device_hash)
);
alter table public.agent_trusted_devices enable row level security;
revoke all on public.agent_trusted_devices from anon, authenticated;

create or replace function public._agent_issue_session(p_agent_id bigint)
returns text
language plpgsql
volatile
security definer
set search_path = public, extensions
as $$
declare
  v_token text := encode(extensions.gen_random_bytes(32), 'hex');
begin
  delete from public.agent_sessions where expires_at < now();
  insert into public.agent_sessions(token_hash, agent_id, expires_at)
  values (encode(extensions.digest(v_token, 'sha256'), 'hex'), p_agent_id, now() + interval '12 hours');
  return v_token;
end;
$$;
revoke all on function public._agent_issue_session(bigint) from public, anon, authenticated;

-- Token -> agent id (null when missing/expired). Edge functions (service
-- role) call this to authenticate agents.
create or replace function public.agent_session_agent_id(p_token text)
returns bigint
language sql
stable
security definer
set search_path = public, extensions
as $$
  select s.agent_id
    from public.agent_sessions s
   where p_token is not null and length(p_token) = 64
     and s.token_hash = encode(extensions.digest(p_token, 'sha256'), 'hex')
     and s.expires_at > now();
$$;
revoke all on function public.agent_session_agent_id(text) from public, anon, authenticated;
grant execute on function public.agent_session_agent_id(text) to service_role;

create or replace function public._agent_require(p_token text)
returns bigint
language plpgsql
stable
security definer
set search_path = public
as $$
declare v_id bigint;
begin
  v_id := public.agent_session_agent_id(p_token);
  if v_id is null then
    raise exception 'agent_session_invalid' using errcode = '28000';
  end if;
  return v_id;
end;
$$;
revoke all on function public._agent_require(text) from public, anon, authenticated;

-- ── 3. PIN verification (hash + session + device-aware lockout) ──
drop function if exists public.verify_agent_pin_v2(bigint, text);
create function public.verify_agent_pin_v2(p_agent_id bigint, p_pin text, p_device text default null)
returns jsonb
language plpgsql
volatile
security definer
set search_path = public, extensions
as $$
declare
  c_max_attempts constant int := 3;
  c_lock constant interval := interval '15 minutes';
  c_device_max constant int := 5;
  v_hash text;
  v_ok boolean;
  v_row public.agent_pin_attempts;
  v_dev_hash text;
  v_dev_fail int;
  v_trusted boolean := false;
begin
  select pin_hash into v_hash from public.agents where id = p_agent_id;
  if not found or v_hash is null then
    return jsonb_build_object('ok', false);
  end if;

  v_ok := p_pin is not null and p_pin <> '' and extensions.crypt(p_pin, v_hash) = v_hash;

  if p_device is not null and length(p_device) between 32 and 128 then
    v_dev_hash := encode(extensions.digest(p_device, 'sha256'), 'hex');
    select failed_count into v_dev_fail
      from public.agent_trusted_devices
     where agent_id = p_agent_id and device_hash = v_dev_hash
       and last_seen > now() - interval '90 days'
       for update;
    v_trusted := found;
  end if;

  -- Trusted device: not subject to the shared lock (that is the DoS fix).
  if v_trusted then
    if v_ok then
      update public.agent_trusted_devices set failed_count = 0, last_seen = now()
       where agent_id = p_agent_id and device_hash = v_dev_hash;
      update public.agent_pin_attempts set failed_count = 0, locked_until = null
       where agent_id = p_agent_id;
      return jsonb_build_object('ok', true, 'token', public._agent_issue_session(p_agent_id));
    end if;
    if v_dev_fail + 1 < c_device_max then
      update public.agent_trusted_devices set failed_count = v_dev_fail + 1
       where agent_id = p_agent_id and device_hash = v_dev_hash;
      return jsonb_build_object('ok', false, 'attempts_left', c_device_max - (v_dev_fail + 1));
    end if;
    -- Too many misses from this device: it loses trust and this miss is
    -- counted against the shared lock below like any unknown device.
    delete from public.agent_trusted_devices where agent_id = p_agent_id and device_hash = v_dev_hash;
  end if;

  insert into public.agent_pin_attempts(agent_id) values (p_agent_id)
    on conflict (agent_id) do nothing;
  select * into v_row from public.agent_pin_attempts where agent_id = p_agent_id for update;

  if v_row.locked_until is not null and v_row.locked_until > now() then
    return jsonb_build_object('ok', false, 'locked', true,
      'seconds_left', ceil(extract(epoch from v_row.locked_until - now()))::int);
  end if;

  if v_ok then
    update public.agent_pin_attempts set failed_count = 0, locked_until = null
     where agent_id = p_agent_id;
    if v_dev_hash is not null then
      insert into public.agent_trusted_devices(agent_id, device_hash) values (p_agent_id, v_dev_hash)
        on conflict (agent_id, device_hash) do update set failed_count = 0, last_seen = now();
    end if;
    return jsonb_build_object('ok', true, 'token', public._agent_issue_session(p_agent_id));
  end if;

  if v_row.locked_until is not null then v_row.failed_count := 0; end if;

  if v_row.failed_count + 1 >= c_max_attempts then
    update public.agent_pin_attempts
       set failed_count = 0, locked_until = now() + c_lock, last_failed_at = now()
     where agent_id = p_agent_id;
    return jsonb_build_object('ok', false, 'locked', true,
      'seconds_left', extract(epoch from c_lock)::int);
  end if;

  update public.agent_pin_attempts
     set failed_count = v_row.failed_count + 1, locked_until = null, last_failed_at = now()
   where agent_id = p_agent_id;
  return jsonb_build_object('ok', false,
    'attempts_left', c_max_attempts - (v_row.failed_count + 1));
end;
$$;
revoke all on function public.verify_agent_pin_v2(bigint, text, text) from public;
grant execute on function public.verify_agent_pin_v2(bigint, text, text) to anon, authenticated;

-- Legacy boolean entry point (old cached pages) — same checks; dropped in step 2.
create or replace function public.verify_agent_pin(p_agent_id bigint, p_pin text)
returns boolean
language plpgsql
volatile
security definer
set search_path = public
as $$
begin
  return coalesce((public.verify_agent_pin_v2(p_agent_id, p_pin, null) ->> 'ok')::boolean, false);
end;
$$;

-- Agents without a PIN (today: 1) never had any check; they get a session
-- the same way, but only while they really have no PIN.
create or replace function public.agent_start_session_nopin(p_agent_id bigint)
returns jsonb
language plpgsql
volatile
security definer
set search_path = public
as $$
begin
  if exists (select 1 from public.agents where id = p_agent_id and pin_hash is null) then
    return jsonb_build_object('ok', true, 'token', public._agent_issue_session(p_agent_id));
  end if;
  return jsonb_build_object('ok', false);
end;
$$;
revoke all on function public.agent_start_session_nopin(bigint) from public;
grant execute on function public.agent_start_session_nopin(bigint) to anon, authenticated;

-- A manager changing a PIN unlocks the agent and signs out every session /
-- trusted device of that agent.
create or replace function public.agent_pin_changed_unlock()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  delete from public.agent_pin_attempts where agent_id = new.id;
  delete from public.agent_trusted_devices where agent_id = new.id;
  delete from public.agent_sessions where agent_id = new.id;
  return null;
end;
$$;
revoke all on function public.agent_pin_changed_unlock() from public, anon, authenticated;

-- ── 4. Agent RPCs (token → own data only) ───────────────────

create or replace function public._safe_jsonb(p text)
returns jsonb
language plpgsql
immutable
as $$
begin
  if p is null or btrim(p) = '' then return '{}'::jsonb; end if;
  return p::jsonb;
exception when others then
  return '{}'::jsonb;
end;
$$;
revoke all on function public._safe_jsonb(text) from public, anon, authenticated;

-- briefing_docs.completions / questions are stored by the page as a JSON
-- *string* inside jsonb (JSON.stringify). Read both shapes.
create or replace function public._jsonb_unwrap(p jsonb)
returns jsonb
language sql
immutable
as $$
  select case when p is null then null
              when jsonb_typeof(p) = 'string' then public._safe_jsonb(p #>> '{}')
              else p end;
$$;
revoke all on function public._jsonb_unwrap(jsonb) from public, anon, authenticated;

create or replace function public._agent_first_dept(p_agent_id bigint)
returns text
language plpgsql
stable
security definer
set search_path = public
as $$
declare v text; v_j jsonb;
begin
  select depts into v from public.agents where id = p_agent_id;
  begin
    v_j := v::jsonb;
    if jsonb_typeof(v_j) = 'array' then return coalesce(nullif(v_j ->> 0, ''), 'כללי'); end if;
    if jsonb_typeof(v_j) = 'string' then return coalesce(nullif(v_j #>> '{}', ''), 'כללי'); end if;
  exception when others then
    return coalesce(nullif(v, ''), 'כללי');
  end;
  return 'כללי';
end;
$$;
revoke all on function public._agent_first_dept(bigint) from public, anon, authenticated;

-- Stamp own last_login (same format check as mark_agent_login).
create or replace function public.agent_mark_login(p_token text, p_login_ts text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare v_id bigint := public._agent_require(p_token);
begin
  update public.agents set last_login = p_login_ts
   where id = v_id
     and p_login_ts ~ '^[0-9]{1,2}/[0-9]{1,2}/[0-9]{4} [0-9]{2}:[0-9]{2}$';
end;
$$;

-- One login_history row per agent per (UTC) day — same rule the page used.
create or replace function public.agent_record_activity(p_token text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id bigint := public._agent_require(p_token);
  v_day timestamptz := (now() at time zone 'UTC')::date::timestamp at time zone 'UTC';
begin
  if exists (select 1 from public.login_history where agent_id = v_id and login_at >= v_day) then
    return;
  end if;
  insert into public.login_history(agent_id, agent_name, dept, login_at)
  select a.id, a.name, public._agent_first_dept(a.id), now() from public.agents a where a.id = v_id;
end;
$$;

-- AI question log (was a direct anon insert).
create or replace function public.agent_log_ai_usage(p_token text, p_question text, p_answer text)
returns bigint
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id bigint := public._agent_require(p_token);
  v_row bigint;
begin
  insert into public.ai_usage(agent_id, agent_name, dept, question, answer)
  select a.id, a.name, public._agent_first_dept(a.id),
         left(coalesce(p_question, ''), 300), left(coalesce(p_answer, ''), 1000)
    from public.agents a where a.id = v_id
  returning id into v_row;
  return v_row;
end;
$$;

-- Completions as an agent may see them: own entry (+ own _hist_), and for
-- everybody else only the score (the page ranks agents by average score).
create or replace function public._agent_view_completions(p_comp jsonb, p_agent_id bigint)
returns jsonb
language sql
immutable
as $$
  select coalesce(jsonb_object_agg(e.key,
           case when e.key in (p_agent_id::text, '_hist_' || p_agent_id::text) then e.value
                else jsonb_strip_nulls(jsonb_build_object('score', e.value -> 'score')) end), '{}'::jsonb)
    from jsonb_each(case when jsonb_typeof(p_comp) = 'object' then p_comp else '{}'::jsonb end) e
   where e.key in (p_agent_id::text, '_hist_' || p_agent_id::text)
      or (left(e.key, 1) <> '_' and jsonb_typeof(e.value) = 'object');
$$;
revoke all on function public._agent_view_completions(jsonb, bigint) from public, anon, authenticated;

-- מבחנים (briefings) for the agent page: every column, completions filtered.
create or replace function public.agent_briefings(p_token text)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare v_id bigint := public._agent_require(p_token);
begin
  return (
    select coalesce(jsonb_agg((to_jsonb(b) - 'completions')
             || jsonb_build_object('completions',
                  public._agent_view_completions(public._safe_jsonb(b.completions), v_id))
             order by b.id), '[]'::jsonb)
      from public.briefings b
  );
end;
$$;

-- תדריכים (briefing_docs) for the agent page: active docs, own completion only.
create or replace function public.agent_briefing_docs(p_token text)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare v_id bigint := public._agent_require(p_token);
begin
  return (
    select coalesce(jsonb_agg((to_jsonb(d) - 'completions')
             || jsonb_build_object('completions',
                  case when jsonb_typeof(c.comp) = 'object' and c.comp ? v_id::text
                       then jsonb_build_object(v_id::text, c.comp -> v_id::text)
                       else '{}'::jsonb end)
             order by d.id), '[]'::jsonb)
      from public.briefing_docs d
      cross join lateral (select public._jsonb_unwrap(d.completions) as comp) c
     where d.is_active is true
  );
end;
$$;

-- Write the agent's own entry in briefings.completions (row-locked, so two
-- agents finishing at once can no longer overwrite each other).
--   p_kind 'quiz'     : {score, ts, answers}  → replaces the entry, history kept
--   p_kind 'reverse'  : {reverse_score, reverse_summary, reverse_correct, reverse_missing, reverse_text}
--   p_kind 'feedback' : {feedback} (only if the agent already has an entry)
-- Returns the agent's entry as stored.
create or replace function public.agent_save_completion(p_token text, p_briefing_id bigint, p_kind text, p_data jsonb)
returns jsonb
language plpgsql
volatile
security definer
set search_path = public
as $$
declare
  v_id bigint := public._agent_require(p_token);
  v_key text := v_id::text;
  v_name text;
  v_raw text;
  v_comp jsonb;
  v_prev jsonb;
  v_hist jsonb;
  v_entry jsonb;
  v_score int;
begin
  if p_data is null or jsonb_typeof(p_data) <> 'object' then
    raise exception 'bad_data';
  end if;
  select name into v_name from public.agents where id = v_id;
  select completions into v_raw from public.briefings where id = p_briefing_id for update;
  if not found then raise exception 'briefing_not_found'; end if;
  v_comp := public._safe_jsonb(v_raw);
  if jsonb_typeof(v_comp) <> 'object' then v_comp := '{}'::jsonb; end if;
  v_prev := v_comp -> v_key;

  if p_kind = 'quiz' then
    v_score := greatest(0, least(100, round(coalesce((p_data ->> 'score')::numeric, 0))))::int;
    v_hist := coalesce(v_comp #> array['_hist_' || v_key, 'history'], '[]'::jsonb);
    if jsonb_typeof(v_hist) <> 'array' then v_hist := '[]'::jsonb; end if;
    if v_prev is not null and v_prev ? 'score' then
      v_hist := v_hist || jsonb_build_array(jsonb_build_object('score', v_prev -> 'score', 'ts', v_prev -> 'ts'));
    end if;
    v_entry := jsonb_build_object(
      'score', v_score,
      'ts', left(coalesce(p_data ->> 'ts', ''), 40),
      'name', v_name,
      'answers', case when jsonb_typeof(p_data -> 'answers') = 'array' then p_data -> 'answers' else '[]'::jsonb end,
      'history', v_hist);
    v_comp := (v_comp - ('_hist_' || v_key)) || jsonb_build_object(v_key, v_entry);

  elsif p_kind = 'reverse' then
    v_entry := coalesce(v_prev, jsonb_build_object('name', v_name, 'score', 0, 'ts', ''));
    v_entry := v_entry || jsonb_build_object(
      'reverse_score', greatest(0, least(100, round(coalesce((p_data ->> 'reverse_score')::numeric, 0))))::int,
      'reverse_summary', left(coalesce(p_data ->> 'reverse_summary', ''), 2000),
      'reverse_correct', case when jsonb_typeof(p_data -> 'reverse_correct') = 'array' then p_data -> 'reverse_correct' else '[]'::jsonb end,
      'reverse_missing', case when jsonb_typeof(p_data -> 'reverse_missing') = 'array' then p_data -> 'reverse_missing' else '[]'::jsonb end,
      'reverse_text', left(coalesce(p_data ->> 'reverse_text', ''), 10000));
    v_comp := v_comp || jsonb_build_object(v_key, v_entry);

  elsif p_kind = 'feedback' then
    if v_prev is null then return null; end if;
    v_entry := v_prev || jsonb_build_object('feedback', left(coalesce(p_data ->> 'feedback', ''), 2000));
    v_comp := v_comp || jsonb_build_object(v_key, v_entry);

  else
    raise exception 'bad_kind';
  end if;

  update public.briefings set completions = v_comp::text where id = p_briefing_id;
  return v_entry;
end;
$$;

-- Sign a תדריך (briefing_docs). The score is computed here from the stored
-- questions, not taken from the page. p_answers = array of chosen option
-- indexes, in question order. Returns {score, signed_at}.
create or replace function public.agent_sign_briefing_doc(p_token text, p_doc_id bigint, p_answers jsonb)
returns jsonb
language plpgsql
volatile
security definer
set search_path = public
as $$
declare
  v_id bigint := public._agent_require(p_token);
  v_name text;
  v_q jsonb;
  v_comp jsonb;
  v_was_string boolean;
  v_n int;
  v_correct int := 0;
  v_score int;
  v_rec jsonb := '[]'::jsonb;
  v_signed text := to_char(now() at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"');
  i int;
begin
  select name into v_name from public.agents where id = v_id;
  select questions, completions into v_q, v_comp
    from public.briefing_docs where id = p_doc_id and is_active is true for update;
  if not found then raise exception 'briefing_not_found'; end if;
  v_was_string := v_comp is null or jsonb_typeof(v_comp) = 'string';
  v_q := public._jsonb_unwrap(v_q);
  v_comp := public._jsonb_unwrap(v_comp);
  if v_q is null or jsonb_typeof(v_q) <> 'array' then v_q := '[]'::jsonb; end if;
  if v_comp is null or jsonb_typeof(v_comp) <> 'object' then v_comp := '{}'::jsonb; end if;
  if p_answers is null or jsonb_typeof(p_answers) <> 'array' then p_answers := '[]'::jsonb; end if;

  v_n := jsonb_array_length(v_q);
  for i in 0 .. v_n - 1 loop
    if (p_answers -> i) = (v_q -> i -> 'correct') then v_correct := v_correct + 1; end if;
    v_rec := v_rec || jsonb_build_array(jsonb_build_object(
      'q', v_q -> i -> 'q', 'options', v_q -> i -> 'options',
      'correct', v_q -> i -> 'correct', 'chosen', coalesce(p_answers -> i, 'null'::jsonb)));
  end loop;
  v_score := case when v_n > 0 then round(v_correct * 100.0 / v_n)::int else 0 end;

  v_comp := v_comp || jsonb_build_object(v_id::text, jsonb_build_object(
    'name', v_name, 'score', v_score, 'signed_at', v_signed, 'answers', v_rec));
  -- Keep the stored shape the page and manager screens already expect.
  update public.briefing_docs
     set completions = case when v_was_string then to_jsonb(v_comp::text) else v_comp end
   where id = p_doc_id;
  return jsonb_build_object('score', v_score, 'signed_at', v_signed);
end;
$$;

-- Grants: agent RPCs are callable by the page (anon) and by managers who
-- open the agent screen while signed in (authenticated). They are useless
-- without a valid token.
do $$
declare f text;
begin
  foreach f in array array[
    'public.agent_mark_login(text, text)',
    'public.agent_record_activity(text)',
    'public.agent_log_ai_usage(text, text, text)',
    'public.agent_briefings(text)',
    'public.agent_briefing_docs(text)',
    'public.agent_save_completion(text, bigint, text, jsonb)',
    'public.agent_sign_briefing_doc(text, bigint, jsonb)'
  ] loop
    execute format('revoke all on function %s from public', f);
    execute format('grant execute on function %s to anon, authenticated', f);
  end loop;
end $$;

-- ── 5. Managers set / clear a PIN without ever reading it ───
-- The page used to read agents.pin to show it in the edit dialog; step 2
-- makes that column unreadable. p_pin null/'' = remove the PIN.
create or replace function public.set_agent_pin(p_agent_id bigint, p_pin text)
returns void
language plpgsql
volatile
security definer
set search_path = public
as $$
begin
  if not public.is_manager() then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if p_pin is not null and p_pin <> '' and p_pin !~ '^[0-9]{4}$' then
    raise exception 'PIN must be 4 digits';
  end if;
  update public.agents set pin = nullif(p_pin, '') where id = p_agent_id;
end;
$$;
revoke all on function public.set_agent_pin(bigint, text) from public, anon;
grant execute on function public.set_agent_pin(bigint, text) to authenticated;
