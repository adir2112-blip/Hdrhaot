-- Rollback of 20261208000000_agent_sessions_additive.sql. Run the lockdown
-- rollback first if step 2 was applied. The plain `pin` column was never
-- touched, so nothing is lost.

do $$
declare f text;
begin
  foreach f in array array[
    'public.set_agent_pin(bigint, text)',
    'public.agent_sign_briefing_doc(text, bigint, jsonb)',
    'public.agent_save_completion(text, bigint, text, jsonb)',
    'public.agent_briefing_docs(text)',
    'public.agent_briefings(text)',
    'public._agent_view_completions(jsonb, bigint)',
    'public.agent_log_ai_usage(text, text, text)',
    'public.agent_record_activity(text)',
    'public.agent_mark_login(text, text)',
    'public._agent_first_dept(bigint)',
    'public._jsonb_unwrap(jsonb)',
    'public._safe_jsonb(text)',
    'public.agent_start_session_nopin(bigint)',
    'public._agent_require(text)',
    'public.agent_session_agent_id(text)',
    'public._agent_issue_session(bigint)'
  ] loop
    execute format('drop function if exists %s', f);
  end loop;
end $$;

-- Original 2-argument verify_agent_pin_v2 (plain-PIN compare) from 20261011000002.
drop function if exists public.verify_agent_pin_v2(bigint, text, text);
create function public.verify_agent_pin_v2(p_agent_id bigint, p_pin text)
returns jsonb
language plpgsql
volatile
security definer
set search_path = public
as $$
declare
  c_max_attempts constant int := 3;
  c_lock constant interval := interval '15 minutes';
  v_pin text;
  v_row public.agent_pin_attempts;
begin
  select pin into v_pin from public.agents where id = p_agent_id;
  if not found or v_pin is null or v_pin = '' then
    return jsonb_build_object('ok', false);
  end if;
  insert into public.agent_pin_attempts(agent_id) values (p_agent_id)
    on conflict (agent_id) do nothing;
  select * into v_row from public.agent_pin_attempts where agent_id = p_agent_id for update;
  if v_row.locked_until is not null and v_row.locked_until > now() then
    return jsonb_build_object('ok', false, 'locked', true,
      'seconds_left', ceil(extract(epoch from v_row.locked_until - now()))::int);
  end if;
  if v_pin = p_pin then
    update public.agent_pin_attempts set failed_count = 0, locked_until = null where agent_id = p_agent_id;
    return jsonb_build_object('ok', true);
  end if;
  if v_row.locked_until is not null then v_row.failed_count := 0; end if;
  if v_row.failed_count + 1 >= c_max_attempts then
    update public.agent_pin_attempts
       set failed_count = 0, locked_until = now() + c_lock, last_failed_at = now()
     where agent_id = p_agent_id;
    return jsonb_build_object('ok', false, 'locked', true, 'seconds_left', extract(epoch from c_lock)::int);
  end if;
  update public.agent_pin_attempts
     set failed_count = v_row.failed_count + 1, locked_until = null, last_failed_at = now()
   where agent_id = p_agent_id;
  return jsonb_build_object('ok', false, 'attempts_left', c_max_attempts - (v_row.failed_count + 1));
end;
$$;
revoke all on function public.verify_agent_pin_v2(bigint, text) from public;
grant execute on function public.verify_agent_pin_v2(bigint, text) to anon, authenticated;

create or replace function public.verify_agent_pin(p_agent_id bigint, p_pin text)
returns boolean
language plpgsql
volatile
security definer
set search_path = public
as $$
begin
  return coalesce((public.verify_agent_pin_v2(p_agent_id, p_pin) ->> 'ok')::boolean, false);
end;
$$;

create or replace function public.agent_pin_changed_unlock()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  delete from public.agent_pin_attempts where agent_id = new.id;
  return null;
end;
$$;

drop table if exists public.agent_trusted_devices;
drop table if exists public.agent_sessions;

drop trigger if exists agents_hash_pin on public.agents;
drop function if exists public.agents_hash_pin();
alter table public.agents drop column if exists pin_hash;
