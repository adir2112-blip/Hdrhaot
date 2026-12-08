-- MANUAL — run only after the owner confirms (and after both 20261208
-- migrations are live): removes the plaintext PIN column for good.
-- Before: take a backup of agents (id, pin) somewhere safe if wanted.
-- The page never reads/writes `pin` any more (set_agent_pin RPC + pin_hash).

begin;

-- has_pin was generated from pin; regenerate it from pin_hash.
alter table public.agents drop column has_pin;
alter table public.agents add column has_pin boolean generated always as (pin_hash is not null) stored;
grant select (has_pin) on public.agents to anon, authenticated;

drop trigger if exists agents_pin_changed_unlock on public.agents;
drop trigger if exists agents_hash_pin on public.agents;
drop function if exists public.agents_hash_pin();

create or replace function public.set_agent_pin(p_agent_id bigint, p_pin text)
returns void
language plpgsql
volatile
security definer
set search_path = public, extensions
as $$
begin
  if not public.is_manager() then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if p_pin is not null and p_pin <> '' and p_pin !~ '^[0-9]{4}$' then
    raise exception 'PIN must be 4 digits';
  end if;
  update public.agents
     set pin_hash = case when coalesce(p_pin, '') = '' then null
                         else extensions.crypt(p_pin, extensions.gen_salt('bf')) end
   where id = p_agent_id;
  delete from public.agent_pin_attempts where agent_id = p_agent_id;
  delete from public.agent_trusted_devices where agent_id = p_agent_id;
  delete from public.agent_sessions where agent_id = p_agent_id;
end;
$$;

alter table public.agents drop column pin;

commit;
