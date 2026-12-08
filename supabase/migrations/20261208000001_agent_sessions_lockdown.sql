-- ============================================================
-- Security 26 (8.12.2026) — step 2/2: LOCKDOWN.
-- DO NOT RUN until the new index.html (agent session token) and the new
-- ai-proxy / crm-webhook-out are live and an agent login + sign + AI
-- question were verified. Running it earlier breaks the old page.
-- Rollback: supabase/rollback/20261208000001_agent_sessions_lockdown_down.sql
-- ============================================================

-- ── 1. Log tables: only managers read; agents write only via RPCs ──
drop policy if exists "login_history: read all" on public.login_history;
drop policy if exists "login_history: insert all" on public.login_history;
create policy "login_history: managers read" on public.login_history
  for select using (public.is_manager());

drop policy if exists "ai_usage: read all" on public.ai_usage;
drop policy if exists "ai_usage: insert all" on public.ai_usage;
drop policy if exists "ai_usage: update all" on public.ai_usage;
create policy "ai_usage: managers read" on public.ai_usage
  for select using (public.is_manager());

drop policy if exists "crm_webhook_log: read all" on public.crm_webhook_log;
drop policy if exists "crm_webhook_log: insert all" on public.crm_webhook_log;
create policy "crm_webhook_log: managers read" on public.crm_webhook_log
  for select using (public.is_manager());
-- sendCRMAssignedWebhook (manager screen) still logs from the page.
create policy "crm_webhook_log: managers insert" on public.crm_webhook_log
  for insert with check (public.is_manager());

revoke all on public.login_history, public.ai_usage, public.crm_webhook_log from anon;

-- ── 2. completions: no anon read/write; managers keep everything ──
-- briefings: anon may read every column except completions.
revoke select, update on public.briefings from anon;
grant select (id, title, content, questions, "targetDepts", "publishedAt", "weekDate",
              deadline, featured, refresh_requested, reverse_mode, is_active, manager_email)
  on public.briefings to anon;

revoke select, update on public.briefing_docs from anon;
grant select (id, title, dept, content, questions, manager_email, published_at, is_active)
  on public.briefing_docs to anon;

-- The "agents update (sign/complete)" policies were using(true); managers
-- (the only remaining direct writers) get an explicit policy instead.
drop policy if exists "briefings: agents update (sign/complete)" on public.briefings;
drop policy if exists "briefings: managers update" on public.briefings;
create policy "briefings: managers update" on public.briefings
  for update using (public.is_manager()) with check (public.is_manager());

drop policy if exists "briefing_docs: agents update (sign/complete)" on public.briefing_docs;
drop policy if exists "briefing_docs: managers update" on public.briefing_docs;
create policy "briefing_docs: managers update" on public.briefing_docs
  for update using (public.is_manager()) with check (public.is_manager());

-- ── 3. PIN columns unreadable by anyone but the database itself ──
-- anon already has a column list without pin; re-state it (pin_hash is new).
revoke select on public.agents from anon;
grant select (id, name, depts, has_pin, last_login, active, phone, is_active)
  on public.agents to anon;
-- authenticated had table-wide SELECT (incl. pin) — now everything except pin/pin_hash.
revoke select on public.agents from authenticated;
grant select (id, name, depts, has_pin, last_login, active, phone, id_number, is_active)
  on public.agents to authenticated;

-- ── 4. Legacy entry points that took a bare agent id ──
drop function if exists public.verify_agent_pin(bigint, text);   -- boolean PIN oracle
drop function if exists public.mark_agent_login(bigint, text);   -- anyone could stamp any agent
