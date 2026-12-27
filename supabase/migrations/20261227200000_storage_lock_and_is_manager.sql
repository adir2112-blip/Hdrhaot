-- 27.12.2026 security pass (owner request).
-- 1) Storage: knowledge-files had one policy "allow_all_storage" FOR ALL TO public, so anyone with the
--    public anon key could upload, overwrite or delete knowledge-base files without logging in.
--    Only managers upload (KB editor: richImageUpload / richFileUpload / drag&drop / externalizeInlineImages).
--    Reads stay open: the bucket is public and articles embed public URLs.
-- 2) is_manager() was a hard-coded e-mail list that drifted from the managers table (managed in the app via
--    manager-admin): it still listed people without an account and missed a current manager. It now reads the
--    managers table, plus the owner account.

drop policy if exists allow_all_storage on storage.objects;

create policy kb_files_read on storage.objects
  for select to public
  using (bucket_id = 'knowledge-files');

create policy kb_files_insert on storage.objects
  for insert to authenticated
  with check (bucket_id = 'knowledge-files' and public.is_manager() and (auth.jwt() ->> 'aal') = 'aal2');

create policy kb_files_update on storage.objects
  for update to authenticated
  using (bucket_id = 'knowledge-files' and public.is_manager() and (auth.jwt() ->> 'aal') = 'aal2')
  with check (bucket_id = 'knowledge-files' and public.is_manager() and (auth.jwt() ->> 'aal') = 'aal2');

create policy kb_files_delete on storage.objects
  for delete to authenticated
  using (bucket_id = 'knowledge-files' and public.is_manager() and (auth.jwt() ->> 'aal') = 'aal2');

create or replace function public.is_manager()
 returns boolean
 language sql
 stable security definer
 set search_path to 'public'
as $function$
  select coalesce(auth.jwt() ->> 'email', '') <> ''
     and (
       lower(auth.jwt() ->> 'email') = 'adir2112@gmail.com'
       or exists (select 1 from public.managers m where lower(m.email) = lower(auth.jwt() ->> 'email') and coalesce(m.active, true))
     );
$function$;

-- Rollback:
-- drop policy kb_files_read on storage.objects; drop policy kb_files_insert on storage.objects;
-- drop policy kb_files_update on storage.objects; drop policy kb_files_delete on storage.objects;
-- create policy allow_all_storage on storage.objects for all to public using (bucket_id='knowledge-files') with check (bucket_id='knowledge-files');
-- (old is_manager list is in 20260725000000_rls_hardening_phase1.sql + later edits)
