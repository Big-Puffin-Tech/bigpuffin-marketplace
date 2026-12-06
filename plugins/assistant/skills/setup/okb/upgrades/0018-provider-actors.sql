-- 0018-provider-actors
-- base: 6e73230
-- redeploy: login-open
-- Big Puffin's staff carry a lasting mark, okb.actor's provider, which okb_private.mark_provider alone sets, when an
-- actor is given a grant from the bigpuffin access template, and which nothing clears. The upgrade marks each actor named
-- "<name> (Big Puffin)", each with a grant from the bigpuffin template, and each with a grant that adds files to the
-- plugins or guides scope, as the grants from the template upgrade 0009 renamed to bigpuffin do. okb_private.opens_logins refuses a marked actor, and, as a
-- second check, one named "<name> (Big Puffin)". A person's sign-in alone no longer opens a shared login's password:
-- okb.okb_open_login refuses, naming the Login card, and okb_private.open_login_for gives the password to service_role
-- alone, which the login-open hosted function uses once it has checked the person's sign-in and Big Puffin's connector's
-- signature. Deploy login-open before applying this upgrade, or the Login card opens no login. The same text is in
-- setup.sql. Safe to run twice. Run as the postgres login.

-- ===================================================================
-- 8af. Big Puffin's staff marked, and shared logins opened through login-open. Upgrade 0018-provider-actors.
-- ===================================================================
-- Whether the actor is Big Puffin's staff: set by okb_private.mark_provider alone, when a grant makes them so, and never
-- cleared.
alter table okb.actor add column if not exists provider boolean not null default false;

set role okb_owner;
revoke update (provider) on okb.actor from public, anon, authenticated, service_role, okb_identity, okb_writer, okb_reader;
create or replace function okb_private.guard_actor_change()
returns trigger language plpgsql set search_path=pg_catalog as $$
begin
 perform okb_private.lock_writes();
 -- okb_private.mark_provider marks an actor as Big Puffin's staff, and changes nothing else.
 if tg_op='UPDATE' and current_user='okb_owner' and new.provider and not old.provider
  and current_setting('okb.marking_provider',true)=new.actor_id::text
  and (to_jsonb(new)-'provider')=(to_jsonb(old)-'provider') then
  return new;
 end if;
 if not pg_has_role(session_user,'okb_owner','MEMBER') or okb_private.request_auth_uid() is not null then
  raise exception 'Actor changes require the administrator login without an Auth identity' using errcode='42501';
 end if;
 if tg_op='DELETE' then raise exception 'Retire actors; do not delete them' using errcode='23514'; end if;
 if tg_op='INSERT' and new.provider then
  raise exception 'An actor is marked as Big Puffin''s staff only by a grant that makes them so' using errcode='23514';
 end if;
 -- Every change names its approving administrator, except the very first administrator.
 if nullif(current_setting('okb.provisioning_actor',true),'') is null then
  if tg_op<>'INSERT' or exists(select 1 from okb.actor) then
   raise exception 'Actor changes must name the approving administrator' using errcode='42501';
  end if;
  if new.actor_kind<>'human' or new.authority_class<>'administrator' or new.accountable_human_id<>new.actor_id or not new.enabled then
   raise exception 'The first actor must be an enabled human administrator, accountable to themselves' using errcode='23514';
  end if;
 else
  perform okb_private.acting_actor();
 end if;
 if tg_op='UPDATE' then
  if new.actor_id<>old.actor_id or new.actor_kind<>old.actor_kind or new.accountable_human_id<>old.accountable_human_id then
   raise exception 'Actor identity and accountability are fixed' using errcode='23514';
  end if;
  if old.auth_user_id is not null and new.auth_user_id is distinct from old.auth_user_id then
   raise exception 'Auth user link is immutable once set' using errcode='23514';
  end if;
  if new.provider is distinct from old.provider then
   raise exception 'An actor''s mark as Big Puffin''s staff is set only by a grant that makes them so, and never cleared' using errcode='23514';
  end if;
 end if;
 return new;
end $$;

-- Whether a grant shows its holder was Big Puffin's staff before the mark: a standing grant from the bigpuffin access
-- template, or one that adds files to the plugins or guides scope, as every grant from the template upgrade 0009 renamed
-- to bigpuffin did. mark_provider_actors reads it, once, as the upgrade runs. A grant given since marks its holder only
-- when it comes from the bigpuffin template, so an administrator who lets their own staff add plugin files marks nobody.
create or replace function okb_private.provider_grant(z okb.authorisation) returns boolean
language sql stable security definer set search_path=pg_catalog as $$
 select z.mode='standing_permission' and (z.reason='The bigpuffin access template.'
  or ('create'=any(z.allowed_actions) and exists(select 1 from okb.scope s where s.scope_id=z.scope_id and s.code in ('plugins','guides'))))
$$;

-- Marks the actor as Big Puffin's staff, in the actor's history as a change approved by p_by, or by the actor when p_by
-- is null. Gives whether it marked them, false when they were marked already.
create or replace function okb_private.mark_provider(p_actor uuid, p_by uuid) returns boolean
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare was_marking text:=current_setting('okb.marking_provider',true); was_by text:=current_setting('okb.provisioning_actor',true); n integer;
begin
 perform set_config('okb.marking_provider',p_actor::text,true);
 perform set_config('okb.provisioning_actor',coalesce(p_by,p_actor)::text,true);
 update okb.actor set provider=true where actor_id=p_actor and not provider;
 get diagnostics n=row_count;
 perform set_config('okb.marking_provider',coalesce(was_marking,''),true);
 perform set_config('okb.provisioning_actor',coalesce(was_by,''),true);
 return n>0;
end $$;

-- Each standing grant from the bigpuffin access template marks its holder as Big Puffin's staff, approved by its issuer.
create or replace function okb_private.mark_provider_grant() returns trigger
language plpgsql security definer set search_path=pg_catalog as $$
begin
 if new.mode='standing_permission' and new.reason='The bigpuffin access template.' then
  perform okb_private.mark_provider(new.executor_actor_id,new.issued_by_actor_id);
 end if;
 return null;
end $$;

-- Marks each actor not yet marked who is Big Puffin's staff: one named "<name> (Big Puffin)", and one with a grant
-- provider_grant gives. A grant's reason alone, which an administrator types, marks nobody unless it is the bigpuffin
-- template's. Each mark is approved by the issuer of the actor's earliest such grant, or by the actor. Gives how many it
-- marked.
create or replace function okb_private.mark_provider_actors() returns integer
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare r record; n integer:=0;
begin
 for r in
  with staff_grant as (
   select z.executor_actor_id,z.issued_by_actor_id,z.issued_at,z.authorisation_id from okb.authorisation z
   where okb_private.provider_grant(z))
  select a.actor_id,(select g.issued_by_actor_id from staff_grant g where g.executor_actor_id=a.actor_id
    order by g.issued_at,g.authorisation_id limit 1) by_actor
  from okb.actor a
  where not a.provider and (a.display_name ~ '\(Big Puffin\)\s*$' or exists(select 1 from staff_grant g where g.executor_actor_id=a.actor_id))
  order by a.actor_id
 loop
  if okb_private.mark_provider(r.actor_id,r.by_actor) then n:=n+1; end if;
 end loop;
 return n;
end $$;
revoke all on function okb_private.provider_grant(okb.authorisation), okb_private.mark_provider(uuid,uuid), okb_private.mark_provider_grant(),
 okb_private.mark_provider_actors() from public, anon, authenticated, service_role;
drop trigger if exists authorisation_provider on okb.authorisation;
create trigger authorisation_provider after insert on okb.authorisation
 for each row execute function okb_private.mark_provider_grant();

-- Each request Big Puffin's connector signed to open a shared login, by the person's actor and the time it was signed,
-- so login-open opens a login once for each. A row is deleted an hour on, as login-open refuses a request signed more
-- than 60 seconds before it reaches it.
create table if not exists okb_private.opening_request (
 actor_id uuid not null references okb.actor(actor_id),
 signed_at timestamptz not null,
 used_at timestamptz not null default clock_timestamp(),
 primary key (actor_id, signed_at)
);
create index if not exists opening_request_signed_idx on okb_private.opening_request(signed_at);
alter table okb_private.opening_request enable row level security;
revoke all on okb_private.opening_request from public, anon, authenticated, service_role;
grant select, insert, delete on okb_private.opening_request to okb_writer;
drop policy if exists opening_request_writer_all on okb_private.opening_request;
create policy opening_request_writer_all on okb_private.opening_request for all to okb_writer using (true) with check (true);
reset role;

-- Whether the actor opens the logins of a scope: one of the business's own staff, with a grant there that holds read, for
-- every record of its kinds, not one record or the holder's own. An agent or application actor opens none, and nor does
-- Big Puffin's staff: an actor marked provider, and, as a second check, one named "<name> (Big Puffin)", as setup and
-- okb-invite name them.
grant create on schema okb_private to okb_identity;
set role okb_identity;
create or replace function okb_private.opens_logins_for(p_actor uuid, p_scope uuid) returns boolean
language sql stable security definer set search_path=pg_catalog as $$
 select exists(select 1 from okb.actor a
  where a.actor_id=p_actor and a.actor_kind='human' and not a.provider and a.display_name !~ '\(Big Puffin\)\s*$')
  and exists(select 1 from okb_private.read_grants(p_actor) g
  where g.scope_id=p_scope and not g.own_records and g.record_id is null)
$$;
reset role;
revoke create on schema okb_private from okb_identity;

-- Whether the signed-in actor opens the logins of a scope, as opens_logins_for says.
grant create on schema okb_private to okb_reader;
set role okb_reader;
create or replace function okb_private.opens_logins(p_scope uuid) returns boolean
language sql stable security definer set search_path=pg_catalog as $$
 select okb_private.opens_logins_for((okb_private.current_actor()).actor_id,p_scope)
$$;
reset role;
revoke create on schema okb_private from okb_reader;

-- The login named by its id, or by its service where one login the actor opens has it.
grant create on schema okb_private to okb_writer;
grant create on schema okb to okb_writer;
set role okb_writer;
create or replace function okb_private.login_named_for(p_actor uuid, p_login text) returns okb_private.shared_login
language plpgsql stable security definer set search_path=pg_catalog as $$
declare l okb_private.shared_login; n int;
begin
 if btrim(coalesce(p_login,'')) ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
  select * into l from okb_private.shared_login x where x.login_id=btrim(p_login)::uuid and okb_private.opens_logins_for(p_actor,x.scope_id);
  return l;
 end if;
 select count(*) into n from okb_private.shared_login x where lower(btrim(x.service))=lower(btrim(p_login)) and okb_private.opens_logins_for(p_actor,x.scope_id);
 if n>1 then raise exception 'More than one shared login has that service. Name it by its login_id, from okb_find_logins' using errcode='22023'; end if;
 select * into l from okb_private.shared_login x where lower(btrim(x.service))=lower(btrim(p_login)) and okb_private.opens_logins_for(p_actor,x.scope_id);
 return l;
end $$;

-- A shared login, with its password and previous password, for the actor, given to service_role alone: the login-open
-- hosted function calls it once it has checked the person's sign-in and Big Puffin's connector's signature over the
-- actor, the login and p_signed_at, the time the connector signed the request. A time already used for the actor is
-- refused, so each signed request opens a login once. The audit log gives the opening as login_opened, without the
-- password.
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
 insert into okb_private.shared_login_event(actor_id,login_id,scope_id,event,service,username)
 values(p_actor,l.login_id,l.scope_id,'login_opened',l.service,l.username);
 return okb_private.login_json(l)||jsonb_build_object('password',okb_private.login_secret_read(l.secret_id),
  'previous_password',case when l.previous_secret_id is not null then okb_private.login_secret_read(l.previous_secret_id) end,
  'previous_changed_at',l.previous_changed_at);
end $$;

-- A person's own sign-in opens no shared login: their call, or an agent's with their sign-in, is refused and logged.
-- The Login card opens one, through login-open.
create or replace function okb.okb_open_login(p_login text) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
begin
 return okb_private.log_refusal('okb_open_login','A shared login''s password opens on the Login card alone. Show the Login card with Big Puffin''s connector''s show_logins',null,null,null);
end $$;
reset role;
revoke create on schema okb from okb_writer;
revoke create on schema okb_private from okb_writer;
drop function if exists okb_private.open_login(text);
drop function if exists okb_private.login_named(text);
revoke all on function okb_private.opens_logins_for(uuid,uuid), okb_private.login_named_for(uuid,text),
 okb_private.open_login_for(uuid,text,timestamptz) from public, anon, authenticated;
grant execute on function okb_private.opens_logins_for(uuid,uuid) to okb_writer, okb_reader;
grant execute on function okb_private.login_named_for(uuid,text) to okb_writer;
grant usage on schema okb_private to service_role;
grant execute on function okb_private.open_login_for(uuid,text,timestamptz) to service_role;
notify pgrst, 'reload schema';

-- Big Puffin's staff as they were before the mark.
select okb_private.mark_provider_actors();

insert into okb_private.schema_upgrade(id) values ('0018-provider-actors') on conflict (id) do nothing;
