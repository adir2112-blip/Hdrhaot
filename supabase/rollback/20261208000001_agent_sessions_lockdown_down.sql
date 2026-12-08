-- Rollback of 20261208000001_agent_sessions_lockdown.sql — restores the
-- grants/policies exactly as they were on 8.12.2026 (verified from the live
-- catalog). After this the OLD index.html works again.

-- 1. log tables
drop policy if exists "login_history: managers read" on public.login_history;
create policy "login_history: read all" on public.login_history for select using (true);
create policy "login_history: insert all" on public.login_history for insert with check (true);

drop policy if exists "ai_usage: managers read" on public.ai_usage;
create policy "ai_usage: read all" on public.ai_usage for select using (true);
create policy "ai_usage: insert all" on public.ai_usage for insert with check (true);
create policy "ai_usage: update all" on public.ai_usage for update using (true) with check (true);

drop policy if exists "crm_webhook_log: managers read" on public.crm_webhook_log;
drop policy if exists "crm_webhook_log: managers insert" on public.crm_webhook_log;
create policy "crm_webhook_log: read all" on public.crm_webhook_log for select using (true);
create policy "crm_webhook_log: insert all" on public.crm_webhook_log for insert with check (true);

grant all on public.login_history, public.ai_usage, public.crm_webhook_log to anon;

-- 2. completions
grant select on public.briefings to anon;
grant select on public.briefing_docs to anon;
grant update (completions) on public.briefings to anon;
grant update (completions) on public.briefing_docs to anon;

drop policy if exists "briefings: managers update" on public.briefings;
create policy "briefings: agents update (sign/complete)" on public.briefings
  for update using (true) with check (true);
drop policy if exists "briefing_docs: managers update" on public.briefing_docs;
create policy "briefing_docs: agents update (sign/complete)" on public.briefing_docs
  for update using (true) with check (true);

-- 3. agents columns (anon column list unchanged; authenticated back to table-wide)
grant select on public.agents to authenticated;

-- 4. legacy functions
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
grant execute on function public.verify_agent_pin(bigint, text) to anon, authenticated;

create or replace function public.mark_agent_login(p_agent_id bigint, p_login_ts text)
returns void
language sql
security definer
set search_path = public
as $$
  update public.agents set last_login = p_login_ts
   where id = p_agent_id
     and p_login_ts ~ '^[0-9]{1,2}/[0-9]{1,2}/[0-9]{4} [0-9]{2}:[0-9]{2}$';
$$;
grant execute on function public.mark_agent_login(bigint, text) to anon, authenticated;
