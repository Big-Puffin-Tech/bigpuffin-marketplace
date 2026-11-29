-- 0019-maintenance-access
-- base: 5d1cb98
-- Big Puffin's maintenance access: okb_maintenance_access gives the sealed refresh token of Big Puffin's maintenance app,
-- which the website setup keeps in okb_private.connector_secret as connector supabase, account maintenance, and
-- okb_maintenance_access_save keeps a new one, each to an administrator or one of Big Puffin's staff alone. Big Puffin's
-- connector opens it to deploy the hosted functions again and read the project's health. The same text is in setup.sql.
-- Safe to run twice. Run as the postgres login.

-- ===================================================================
-- 8ag. Big Puffin's maintenance access, kept sealed. Upgrade 0019-maintenance-access.
-- ===================================================================
-- Big Puffin's website setup asks the owner to approve Big Puffin's maintenance app in their Supabase account, which can
-- deploy the hosted functions and read the project's health, and nothing else. Its refresh token is kept as the account
-- maintenance of the connector supabase in okb_private.connector_secret, sealed by Big Puffin's connector, which alone can
-- open it. Supabase may give a new refresh token each time the connector renews its access, so the connector keeps the new
-- one as the person who asked for the redeploy: an administrator, or one of Big Puffin's staff, marked provider. No one
-- else reads it through these functions or keeps one.
grant create on schema okb to okb_reader;
set role okb_reader;
-- The sealed maintenance access, for the connector to open for one redeploy or health check, or null when none is kept.
create or replace function okb.okb_maintenance_access() returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare a okb.actor;
begin
 a:=okb_private.read_actor();
 if a.actor_kind<>'human' or not (a.authority_class='administrator' or a.provider) then
  raise exception 'Only an administrator or Big Puffin''s staff uses Big Puffin''s maintenance access' using errcode='42501'; end if;
 return (select jsonb_build_object('ciphertext',s.ciphertext,'nonce',s.nonce,'set_at',s.set_at)
  from okb_private.connector_secret s where s.connector='supabase' and s.account='maintenance');
end $$;
reset role;
revoke create on schema okb from okb_reader;
revoke all on function okb.okb_maintenance_access() from public, anon;
grant execute on function okb.okb_maintenance_access() to authenticated;

grant create on schema okb to okb_writer;
set role okb_writer;
-- Keeps the sealed maintenance access, replacing the one held.
create or replace function okb.okb_maintenance_access_save(p_ciphertext text, p_nonce text) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare a okb.actor; at timestamptz;
begin
 a:=okb_private.current_actor();
 if a.actor_kind<>'human' or not (a.authority_class='administrator' or a.provider) then
  raise exception 'Only an administrator or Big Puffin''s staff keeps Big Puffin''s maintenance access' using errcode='42501'; end if;
 insert into okb_private.connector_secret(connector,account,ciphertext,nonce,set_by)
 values('supabase','maintenance',p_ciphertext,p_nonce,a.actor_id)
 on conflict (connector,account) do update set ciphertext=excluded.ciphertext, nonce=excluded.nonce, set_by=excluded.set_by, set_at=clock_timestamp()
 returning set_at into at;
 return jsonb_build_object('connector','supabase','account','maintenance','set_at',at);
exception when check_violation then
 raise exception 'The maintenance access is the Worker''s sealed text' using errcode='23514';
end $$;
reset role;
revoke create on schema okb from okb_writer;
revoke all on function okb.okb_maintenance_access_save(text,text) from public, anon;
grant execute on function okb.okb_maintenance_access_save(text,text) to authenticated;
notify pgrst, 'reload schema';

insert into okb_private.schema_upgrade(id) values ('0019-maintenance-access') on conflict (id) do nothing;
