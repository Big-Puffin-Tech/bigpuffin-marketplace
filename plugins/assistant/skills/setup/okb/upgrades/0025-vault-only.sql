-- 0025-vault-only
-- base: 78002ca
-- redeploy: login-open
-- No new password goes into Supabase's Vault: okb_save_login refuses every call, since the Login card locks each
-- password before OKB keeps it. open_login_for refuses a login that is locked, so login-open opens only a login kept in
-- Supabase's Vault before upgrade 0024, which an administrator's card, or a private scope's owner's, moves into the
-- locked form when they next unlock. Once moved, nothing is left in Supabase's Vault for it to open.
-- The same text is in setup.sql. Safe to run twice. Run as the postgres login.

grant create on schema okb_private to okb_writer;
set role okb_writer;
create or replace function okb_private.save_login(p_login uuid, p_scope text, p_service text, p_web_address text,
 p_username text, p_notes text, p_password text) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
begin
 raise exception 'A shared login''s password is saved on the Login card, which locks it before OKB keeps it. Show the Login card with Big Puffin''s connector''s show_logins' using errcode='42501';
end $$;

create or replace function okb_private.open_login_for(p_actor uuid, p_login text, p_signed_at timestamptz) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare l okb_private.shared_login; n int;
begin
 if p_actor is null or p_signed_at is null then raise exception 'Name the actor and the time the request was signed' using errcode='22023'; end if;
 delete from okb_private.opening_request where signed_at<clock_timestamp()-interval '1 hour';
 insert into okb_private.opening_request(actor_id,signed_at) values(p_actor,p_signed_at) on conflict do nothing;
 get diagnostics n=row_count;
 if n=0 then raise exception 'This request to open a login was used already. Open the login on the Login card again' using errcode='42501'; end if;
 l:=okb_private.login_named_for(p_actor,p_login);
 if l.login_id is null then raise exception 'No shared login by that name or id is one you may open' using errcode='42501'; end if;
 if l.locked_fields is not null or l.secret_id is null then
  raise exception 'That login is locked in the password vault: unlock the vault on the Login card to open it' using errcode='42501'; end if;
 insert into okb_private.shared_login_event(actor_id,login_id,scope_id,event,service,username)
 values(p_actor,l.login_id,l.scope_id,'login_opened',l.service,l.username);
 return okb_private.login_json(l)||jsonb_build_object('password',okb_private.login_secret_read(l.secret_id),
  'previous_password',case when l.previous_secret_id is not null then okb_private.login_secret_read(l.previous_secret_id) end,
  'previous_changed_at',l.previous_changed_at,'notes',l.notes);
end $$;
reset role;
revoke create on schema okb_private from okb_writer;
revoke all on function okb_private.save_login(uuid,text,text,text,text,text,text), okb_private.open_login_for(uuid,text,timestamptz)
 from public, anon, authenticated;
grant execute on function okb_private.open_login_for(uuid,text,timestamptz) to service_role;

notify pgrst, 'reload schema';

insert into okb_private.schema_upgrade(id) values ('0025-vault-only') on conflict (id) do nothing;
