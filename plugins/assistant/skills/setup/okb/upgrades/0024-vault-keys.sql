-- 0024-vault-keys
-- base: c6bfcf7
-- redeploy: login-open
-- A shared login's password is locked in the person's browser, on the Login card, before OKB keeps it, so OKB holds it
-- only locked. Each person who opens logins has a key pair: OKB keeps its public key, and its private key locked under
-- the person's vault passphrase and Secret Key, which OKB never sees. Each login's password, previous password and notes
-- are locked under the login's own item key, and the item key is locked once for each person who opens the login, to
-- their public key. The business has one recovery key pair: every person's private key is also locked to its public key,
-- and its private key to each administrator who holds it, so an administrator restores a person who forgot their
-- passphrase. A person newly able to open a login waits until someone who opens it shares it with them. A person no
-- longer able to open a login loses their copy, and the login is marked to have its password changed. A person also
-- keeps logins of their own in a private scope they own, which they alone add, change and remove, and which no
-- administrator opens by office. Big Puffin's staff, and every agent and application actor, hold no vault key, no copy
-- and no copy of the recovery key.
--
-- The functions take and give only locked data, and no token reaches them through the Data API: the login-open hosted
-- function runs okb_private.vault_for as service_role, once Big Puffin's connector's signature over the call holds, for
-- the Login card alone. While exactly one administrator holds the recovery key, OKB keeps one open task in
-- Administration, assigned to them, to give it to a second; when none is left, an administrator makes a new one.
-- Deploy login-open again with this upgrade. The same text is in setup.sql. Safe to run twice. Run as the postgres login.

set role okb_owner;
-- Each person's key pair. public_key is SPKI, in base64url. locked_private_key is the private key, locked under the
-- person's unlock key, and recovery_copy the same private key locked to the recovery key, both as the card writes them.
-- recovery_copy is null once the business made a new recovery key, until the person's card locks a copy to it.
create table if not exists okb_private.vault_key (
 actor_id uuid primary key references okb.actor(actor_id),
 public_key text not null check (length(public_key) between 40 and 400 and public_key ~ '^[A-Za-z0-9_-]+$'),
 locked_private_key text not null check (length(locked_private_key) between 40 and 2000),
 salt text not null check (length(salt) between 16 and 64),
 recovery_copy text check (length(recovery_copy) between 40 and 2000),
 made_at timestamptz not null default clock_timestamp(),
 changed_at timestamptz not null default clock_timestamp()
);
alter table okb_private.vault_key enable row level security;
revoke all on okb_private.vault_key from public, anon, authenticated, service_role;

-- The business's one recovery key pair, and its private key locked to each administrator who holds it. holder_task_id
-- is the open task "Give the recovery key to a second administrator", while there is one, and holder_task_for the
-- administrator it is assigned to.
create table if not exists okb_private.vault_recovery (
 only_one boolean primary key default true check (only_one),
 public_key text not null check (length(public_key) between 40 and 400 and public_key ~ '^[A-Za-z0-9_-]+$'),
 made_by uuid not null references okb.actor(actor_id),
 made_at timestamptz not null default clock_timestamp(),
 holder_task_id uuid,
 holder_task_for uuid references okb.actor(actor_id)
);
create index if not exists vault_recovery_made_by_idx on okb_private.vault_recovery(made_by);
create index if not exists vault_recovery_task_for_idx on okb_private.vault_recovery(holder_task_for);
alter table okb_private.vault_recovery enable row level security;
revoke all on okb_private.vault_recovery from public, anon, authenticated, service_role;
create table if not exists okb_private.vault_recovery_share (
 actor_id uuid primary key references okb.actor(actor_id),
 shared_key text not null check (length(shared_key) between 40 and 2000),
 shared_by uuid not null references okb.actor(actor_id),
 shared_at timestamptz not null default clock_timestamp()
);
create index if not exists vault_recovery_share_by_idx on okb_private.vault_recovery_share(shared_by);
alter table okb_private.vault_recovery_share enable row level security;
revoke all on okb_private.vault_recovery_share from public, anon, authenticated, service_role;

-- A person who forgot their passphrase asks to be restored. Their card makes a stand-in key pair, locked under the new
-- passphrase and Secret Key. An administrator's card unlocks the person's private key with the recovery key and locks
-- it to the stand-in's public key, as shared_key. The person's card then locks their private key again, and the row goes.
create table if not exists okb_private.vault_restore (
 actor_id uuid primary key references okb.actor(actor_id),
 public_key text not null check (length(public_key) between 40 and 400 and public_key ~ '^[A-Za-z0-9_-]+$'),
 locked_private_key text not null check (length(locked_private_key) between 40 and 2000),
 salt text not null check (length(salt) between 16 and 64),
 asked_at timestamptz not null default clock_timestamp(),
 shared_key text check (length(shared_key) between 40 and 2000),
 given_by uuid references okb.actor(actor_id),
 given_at timestamptz
);
create index if not exists vault_restore_given_by_idx on okb_private.vault_restore(given_by);
alter table okb_private.vault_restore enable row level security;
revoke all on okb_private.vault_restore from public, anon, authenticated, service_role;

-- A login's locked fields, and whether its password should be changed since someone lost access to it. A login moved
-- to the card's locking has locked_fields and no secret_id.
alter table okb_private.shared_login alter column secret_id drop not null;
alter table okb_private.shared_login add column if not exists locked_fields text check (length(locked_fields)<=20000);
alter table okb_private.shared_login add column if not exists change_asked_at timestamptz;

-- A login's item key, locked to one person's public key.
create table if not exists okb_private.login_share (
 login_id uuid not null references okb_private.shared_login(login_id) on delete cascade,
 actor_id uuid not null references okb.actor(actor_id),
 shared_key text not null check (length(shared_key) between 40 and 2000),
 shared_by uuid not null references okb.actor(actor_id),
 shared_at timestamptz not null default clock_timestamp(),
 primary key (login_id, actor_id)
);
create index if not exists login_share_actor_idx on okb_private.login_share(actor_id);
create index if not exists login_share_by_idx on okb_private.login_share(shared_by);
alter table okb_private.login_share enable row level security;
revoke all on okb_private.login_share from public, anon, authenticated, service_role;

-- A vault event has no login: service is 'Vault' and username names the person.
alter table okb_private.shared_login_event alter column login_id drop not null;
alter table okb_private.shared_login_event alter column scope_id drop not null;
alter table okb_private.shared_login_event drop constraint if exists shared_login_event_event_check;
alter table okb_private.shared_login_event add constraint shared_login_event_event_check check (event in
 ('login_added','login_changed','login_removed','login_opened','login_shared','login_unshared',
  'vault_made','vault_changed','vault_removed','vault_restore_asked','vault_restore_given','vault_restored','vault_restore_cancelled',
  'vault_recovery_shared','vault_recovery_removed','vault_recovery_made'));

grant select, insert, update, delete on okb_private.vault_key, okb_private.vault_recovery, okb_private.vault_recovery_share,
 okb_private.vault_restore, okb_private.login_share to okb_writer;
reset role;

drop policy if exists vault_key_writer_all on okb_private.vault_key;
create policy vault_key_writer_all on okb_private.vault_key for all to okb_writer using (true) with check (true);
drop policy if exists vault_recovery_writer_all on okb_private.vault_recovery;
create policy vault_recovery_writer_all on okb_private.vault_recovery for all to okb_writer using (true) with check (true);
drop policy if exists vault_recovery_share_writer_all on okb_private.vault_recovery_share;
create policy vault_recovery_share_writer_all on okb_private.vault_recovery_share for all to okb_writer using (true) with check (true);
drop policy if exists vault_restore_writer_all on okb_private.vault_restore;
create policy vault_restore_writer_all on okb_private.vault_restore for all to okb_writer using (true) with check (true);
drop policy if exists login_share_writer_all on okb_private.login_share;
create policy login_share_writer_all on okb_private.login_share for all to okb_writer using (true) with check (true);
-- A vault event has no scope: the audit log gives it to an administrator, as okb_get_audit gives every login event.
drop policy if exists shared_login_event_reader_read on okb_private.shared_login_event;
create policy shared_login_event_reader_read on okb_private.shared_login_event for select to okb_reader
 using (okb_private.opens_logins(scope_id) or (scope_id is null and (okb_private.current_actor()).authority_class='administrator'));

-- A shared login as OKB gives it, without its password, now saying whether it is locked on the card, whether its
-- password should be changed, and whether it is kept in a private scope.
grant create on schema okb_private to okb_reader;
set role okb_reader;
create or replace function okb_private.login_json(l okb_private.shared_login) returns jsonb
language sql stable set search_path=pg_catalog as $$
 select jsonb_build_object('login_id',l.login_id,'scope_id',l.scope_id,'scope_name',okb_private.scope_name(l.scope_id),
  'service',l.service,'web_address',l.web_address,'username',l.username,
  'notes',case when l.locked_fields is null then l.notes end,
  'password_changed_at',l.password_changed_at,'has_previous',l.previous_secret_id is not null or l.previous_changed_at is not null,
  'locked',l.locked_fields is not null,'change_asked_at',l.change_asked_at,
  'private',coalesce((select x.is_private from okb.scope x where x.scope_id=l.scope_id),false),
  'changed_at',l.changed_at,'changed_by_name',okb_private.actor_name(l.changed_by))
$$;
reset role;
revoke create on schema okb_private from okb_reader;

-- The bodies. A refusal names no value given.
grant create on schema okb_private to okb_writer;
set role okb_writer;

-- Whether an actor is Big Puffin's staff, or not a person, and so holds no vault key, no copy and no recovery copy.
create or replace function okb_private.vault_barred(p_actor uuid) returns boolean
language sql stable security definer set search_path=pg_catalog as $$
 select not exists(select 1 from okb.actor a where a.actor_id=p_actor and a.actor_kind='human' and not a.provider
  and a.display_name !~ '\(Big Puffin\)\s*$')
$$;

-- Whether an actor is an enabled administrator who may hold the recovery key: a person of the business's own staff.
create or replace function okb_private.vault_administrator(p_actor uuid) returns boolean
language sql stable security definer set search_path=pg_catalog as $$
 select exists(select 1 from okb.actor a join okb.actor h on h.actor_id=a.accountable_human_id
  where a.actor_id=p_actor and a.enabled and h.enabled and a.authority_class='administrator')
  and not okb_private.vault_barred(p_actor)
$$;

-- Whether the signed-in person adds, changes and removes the logins of a scope: an administrator, in a scope that is
-- not private; the owner, in their own private scope that isn't a sessions scope. Big Puffin's staff keep none.
create or replace function okb_private.keeps_logins_in(p_scope uuid) returns boolean
language sql stable security definer set search_path=pg_catalog as $$
 select exists(select 1 from okb.scope s, lateral (select okb_private.current_actor() a) x
  where s.scope_id=p_scope and s.enabled and not okb_private.vault_barred((x.a).actor_id)
   and case when s.is_private then s.owner_actor_id=(x.a).actor_id and not starts_with(s.code,'sessions_')
    else (x.a).authority_class='administrator' end)
$$;

-- Removes a login, for an administrator in a scope that is not private, or the owner of its private scope, with its
-- passwords and every copy of its key.
create or replace function okb_private.remove_login(p_login uuid) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare a okb.actor; l okb_private.shared_login;
begin
 perform okb_private.lock_writes(); a:=okb_private.current_actor();
 select * into l from okb_private.shared_login where login_id=p_login;
 if l.login_id is null then raise exception 'No shared login has that login_id' using errcode='22023'; end if;
 if not okb_private.keeps_logins_in(l.scope_id) then
  raise exception 'Only a person who is an administrator, or the owner of the private scope it is in, removes a shared login' using errcode='42501'; end if;
 delete from okb_private.shared_login where login_id=p_login;
 if l.secret_id is not null then perform okb_private.login_secret_drop(l.secret_id); end if;
 if l.previous_secret_id is not null then perform okb_private.login_secret_drop(l.previous_secret_id); end if;
 insert into okb_private.shared_login_event(actor_id,login_id,scope_id,event,service,username)
 values(a.actor_id,l.login_id,l.scope_id,'login_removed',l.service,l.username);
 return jsonb_build_object('removed',true,'login_id',l.login_id,'service',l.service,'username',l.username);
end $$;

-- The signed-in person, refused unless one of the business's own people.
create or replace function okb_private.vault_person() returns okb.actor
language plpgsql stable security definer set search_path=pg_catalog as $$
declare a okb.actor;
begin
 a:=okb_private.current_actor();
 if a.actor_id is null or okb_private.vault_barred(a.actor_id) then
  raise exception 'Only a person of the business''s own staff opens the password vault, on the Login card' using errcode='42501'; end if;
 return a;
end $$;

create or replace function okb_private.vault_event(p_actor uuid, p_event text, p_person uuid) returns void
language sql volatile security definer set search_path=pg_catalog as $$
 insert into okb_private.shared_login_event(actor_id,login_id,scope_id,event,service,username)
 values(p_actor,null,null,p_event,'Vault',coalesce(okb_private.actor_name(p_person),'someone'))
$$;

-- The number of enabled administrators of the business's own staff who hold a copy of the recovery key.
create or replace function okb_private.vault_recovery_holders() returns integer
language sql stable security definer set search_path=pg_catalog as $$
 select count(*)::int from okb_private.vault_recovery_share s where okb_private.vault_administrator(s.actor_id)
$$;

-- Takes away each copy held by someone who no longer opens its login's scope, and marks those logins to have their
-- passwords changed. Takes away the recovery key's copy of each actor who is no longer an enabled administrator of the
-- business's own staff, and every key, copy and restore request of Big Puffin's staff or an actor that is not a person.
create or replace function okb_private.vault_tidy() returns void
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare r record;
begin
 for r in delete from okb_private.login_share s using okb_private.shared_login l
  where l.login_id=s.login_id and not okb_private.opens_logins_for(s.actor_id,l.scope_id)
  returning l.login_id,l.scope_id,l.service,l.username,s.actor_id loop
  update okb_private.shared_login set change_asked_at=coalesce(change_asked_at,clock_timestamp()) where login_id=r.login_id;
  insert into okb_private.shared_login_event(actor_id,login_id,scope_id,event,service,username,fields)
  values(r.actor_id,r.login_id,r.scope_id,'login_unshared',r.service,r.username,'{}');
 end loop;
 for r in delete from okb_private.vault_recovery_share s where not okb_private.vault_administrator(s.actor_id) returning s.actor_id loop
  perform okb_private.vault_event(r.actor_id,'vault_recovery_removed',r.actor_id);
 end loop;
 delete from okb_private.vault_restore x where okb_private.vault_barred(x.actor_id);
 for r in delete from okb_private.vault_key k where okb_private.vault_barred(k.actor_id) returning k.actor_id loop
  perform okb_private.vault_event(r.actor_id,'vault_removed',r.actor_id);
 end loop;
end $$;

-- What the person's card needs to unlock the vault and keep it in order. recovery_holders is how many enabled
-- administrators of the business's own staff hold the recovery key. An administrator also gets the restore requests,
-- the administrators waiting for the recovery key, the people whose key has no copy for the recovery key, and the
-- logins still in Supabase's Vault, which their card moves.
create or replace function okb_private.vault_get() returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare a okb.actor; admin boolean; k okb_private.vault_key; rc okb_private.vault_recovery; rs okb_private.vault_restore;
 out jsonb;
begin
 a:=okb_private.vault_person();
 perform okb_private.vault_tidy();
 admin:=okb_private.vault_administrator(a.actor_id);
 select * into k from okb_private.vault_key where actor_id=a.actor_id;
 select * into rc from okb_private.vault_recovery;
 select * into rs from okb_private.vault_restore where actor_id=a.actor_id;
 out:=jsonb_build_object(
  'administrator',admin,'actor_id',a.actor_id,
  'recovery_holders',okb_private.vault_recovery_holders(),
  'vaults',(select count(*)::int from okb_private.vault_key),
  'key',case when k.actor_id is not null then jsonb_build_object('public_key',k.public_key,'locked_private_key',k.locked_private_key,'salt',k.salt,
   'recovery_copy_missing',k.recovery_copy is null) end,
  'recovery',case when rc.public_key is not null then jsonb_build_object('public_key',rc.public_key,'made_at',rc.made_at,
   'shared_key',case when admin then (select x.shared_key from okb_private.vault_recovery_share x where x.actor_id=a.actor_id) end) end,
  'restore',case when rs.actor_id is not null then jsonb_build_object('public_key',rs.public_key,'locked_private_key',rs.locked_private_key,
   'salt',rs.salt,'shared_key',rs.shared_key,'asked_at',rs.asked_at) end,
  'waiting',coalesce((select jsonb_agg(jsonb_build_object('login_id',l.login_id,'service',l.service,'username',l.username,
    'actor_id',vk.actor_id,'name',okb_private.actor_name(vk.actor_id),'public_key',vk.public_key,'my_shared_key',mine.shared_key)
    order by lower(l.service),vk.actor_id)
   from okb_private.shared_login l
   join okb_private.login_share mine on mine.login_id=l.login_id and mine.actor_id=a.actor_id
   cross join okb_private.vault_key vk
   where vk.actor_id<>a.actor_id and okb_private.opens_logins_for(vk.actor_id,l.scope_id)
    and not exists(select 1 from okb_private.login_share s where s.login_id=l.login_id and s.actor_id=vk.actor_id)),'[]'::jsonb));
 if admin then
  out:=out||jsonb_build_object(
   'restore_requests',coalesce((select jsonb_agg(jsonb_build_object('actor_id',r.actor_id,'name',okb_private.actor_name(r.actor_id),
     'public_key',r.public_key,'recovery_copy',vk.recovery_copy,'asked_at',r.asked_at) order by r.asked_at)
    from okb_private.vault_restore r join okb_private.vault_key vk on vk.actor_id=r.actor_id
    where r.shared_key is null and r.actor_id<>a.actor_id and vk.recovery_copy is not null),'[]'::jsonb),
   'recovery_waiting',coalesce((select jsonb_agg(jsonb_build_object('actor_id',vk.actor_id,'name',okb_private.actor_name(vk.actor_id),
     'public_key',vk.public_key) order by vk.actor_id)
    from okb_private.vault_key vk
    where okb_private.vault_administrator(vk.actor_id)
     and not exists(select 1 from okb_private.vault_recovery_share s where s.actor_id=vk.actor_id)),'[]'::jsonb),
   'unrecoverable',coalesce((select jsonb_agg(jsonb_build_object('actor_id',vk.actor_id,'name',okb_private.actor_name(vk.actor_id))
     order by okb_private.actor_name(vk.actor_id))
    from okb_private.vault_key vk where vk.recovery_copy is null),'[]'::jsonb),
   'to_move',coalesce((select jsonb_agg(jsonb_build_object('login_id',l.login_id,'scope_id',l.scope_id,'service',l.service,'username',l.username)
     order by lower(l.service),lower(l.username))
    from okb_private.shared_login l where l.locked_fields is null and okb_private.keeps_logins_in(l.scope_id)
     and okb_private.opens_logins_for(a.actor_id,l.scope_id)),'[]'::jsonb));
 else
  -- A person moves the logins still in Supabase's Vault of the private scopes they own.
  out:=out||jsonb_build_object('to_move',coalesce((select jsonb_agg(jsonb_build_object('login_id',l.login_id,'scope_id',l.scope_id,
     'service',l.service,'username',l.username) order by lower(l.service),lower(l.username))
    from okb_private.shared_login l where l.locked_fields is null and okb_private.keeps_logins_in(l.scope_id)
     and okb_private.opens_logins_for(a.actor_id,l.scope_id)),'[]'::jsonb));
 end if;
 return out;
end $$;

-- Saves the person's key pair the first time, or locks their private key again under a new passphrase or Secret Key,
-- or, once the business made a new recovery key, adds the copy of their private key for it. The first administrator to
-- save one also makes the business's recovery key: p_recovery_public_key, and p_recovery_share, its private key locked
-- to their own public key.
create or replace function okb_private.vault_save(p_public_key text, p_locked_private_key text, p_salt text,
 p_recovery_copy text, p_recovery_public_key text, p_recovery_share text) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare a okb.actor; k okb_private.vault_key; rc okb_private.vault_recovery;
begin
 perform okb_private.lock_writes(); a:=okb_private.vault_person();
 perform pg_advisory_xact_lock(hashtext('okb vault recovery'));
 select * into k from okb_private.vault_key where actor_id=a.actor_id for update;
 if k.actor_id is not null then
  if p_public_key is distinct from k.public_key then
   raise exception 'Your vault already has a key. Unlock it, or ask an administrator to restore it' using errcode='22023'; end if;
  if p_locked_private_key is null and p_salt is null then
   if p_recovery_copy is null or k.recovery_copy is not null then
    raise exception 'Your vault''s copy for the recovery key is kept already' using errcode='22023'; end if;
   update okb_private.vault_key set recovery_copy=p_recovery_copy,changed_at=clock_timestamp() where actor_id=a.actor_id;
   perform okb_private.vault_event(a.actor_id,'vault_changed',a.actor_id);
   return jsonb_build_object('saved','recovery_copy');
  end if;
  if p_locked_private_key is null or p_salt is null then
   raise exception 'A vault key is locked again with its salt' using errcode='22023'; end if;
  update okb_private.vault_key set locked_private_key=p_locked_private_key,salt=p_salt,
   recovery_copy=coalesce(recovery_copy,p_recovery_copy),changed_at=clock_timestamp()
   where actor_id=a.actor_id;
  perform okb_private.vault_event(a.actor_id,'vault_changed',a.actor_id);
  return jsonb_build_object('saved','changed');
 end if;
 select * into rc from okb_private.vault_recovery;
 if rc.public_key is null then
  if not okb_private.vault_administrator(a.actor_id) then
   raise exception 'An administrator opens the Login card first, to set up the vault''s recovery key' using errcode='55000'; end if;
  if p_recovery_public_key is null or p_recovery_share is null then
   raise exception 'The first vault key comes with the business''s recovery key' using errcode='22023'; end if;
  insert into okb_private.vault_recovery(public_key,made_by) values(p_recovery_public_key,a.actor_id);
  insert into okb_private.vault_recovery_share(actor_id,shared_key,shared_by) values(a.actor_id,p_recovery_share,a.actor_id);
 elsif p_recovery_public_key is not null and p_recovery_public_key<>rc.public_key then
  raise exception 'The business already has a recovery key. Open the Login card again' using errcode='22023';
 end if;
 if p_recovery_copy is null then raise exception 'A vault key comes with its copy for the recovery key' using errcode='22023'; end if;
 insert into okb_private.vault_key(actor_id,public_key,locked_private_key,salt,recovery_copy)
 values(a.actor_id,p_public_key,p_locked_private_key,p_salt,p_recovery_copy);
 perform okb_private.vault_event(a.actor_id,'vault_made',a.actor_id);
 return jsonb_build_object('saved','made');
end $$;

-- An administrator who holds the recovery key gives it to another administrator.
create or replace function okb_private.vault_recovery_give(p_actor uuid, p_shared_key text) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare a okb.actor;
begin
 perform okb_private.lock_writes(); a:=okb_private.vault_person();
 perform okb_private.vault_tidy();
 if not okb_private.vault_administrator(a.actor_id) or not exists(select 1 from okb_private.vault_recovery_share where actor_id=a.actor_id) then
  raise exception 'Only an administrator who holds the recovery key gives it' using errcode='42501'; end if;
 if not okb_private.vault_administrator(p_actor) or not exists(select 1 from okb_private.vault_key k where k.actor_id=p_actor) then
  raise exception 'The recovery key goes only to an administrator with a vault key' using errcode='22023'; end if;
 insert into okb_private.vault_recovery_share(actor_id,shared_key,shared_by) values(p_actor,p_shared_key,a.actor_id)
 on conflict (actor_id) do nothing;
 perform okb_private.vault_event(a.actor_id,'vault_recovery_shared',p_actor);
 return jsonb_build_object('given',true,'recovery_holders',okb_private.vault_recovery_holders());
end $$;

-- An administrator makes a new recovery key, once no administrator holds the old one. Every other person's copy for
-- the old key goes: each person's card locks a copy for the new one at their next unlock.
create or replace function okb_private.vault_recovery_new(p_public_key text, p_recovery_share text, p_recovery_copy text) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare a okb.actor;
begin
 perform okb_private.lock_writes(); a:=okb_private.vault_person();
 perform pg_advisory_xact_lock(hashtext('okb vault recovery'));
 perform okb_private.vault_tidy();
 if not okb_private.vault_administrator(a.actor_id) then
  raise exception 'Only an administrator makes a new recovery key' using errcode='42501'; end if;
 if not exists(select 1 from okb_private.vault_key where actor_id=a.actor_id) then
  raise exception 'Set up your own vault before you make a new recovery key' using errcode='55000'; end if;
 if not exists(select 1 from okb_private.vault_recovery) then
  raise exception 'The business has no recovery key yet: setting up your vault makes it' using errcode='55000'; end if;
 if okb_private.vault_recovery_holders()>0 then
  raise exception 'An administrator still holds the recovery key, so no new one is made. Ask them to give it to you' using errcode='55000'; end if;
 if p_public_key is null or p_recovery_share is null or p_recovery_copy is null then
  raise exception 'A new recovery key comes with your copy of it and your key''s copy for it' using errcode='22023'; end if;
 delete from okb_private.vault_recovery_share;
 update okb_private.vault_recovery set public_key=p_public_key,made_by=a.actor_id,made_at=clock_timestamp();
 update okb_private.vault_key set recovery_copy=case when actor_id=a.actor_id then p_recovery_copy end,
  changed_at=case when actor_id=a.actor_id then clock_timestamp() else changed_at end;
 insert into okb_private.vault_recovery_share(actor_id,shared_key,shared_by) values(a.actor_id,p_recovery_share,a.actor_id);
 perform okb_private.vault_event(a.actor_id,'vault_recovery_made',a.actor_id);
 return jsonb_build_object('made',true,'recovery_holders',okb_private.vault_recovery_holders());
end $$;

-- A person who forgot their passphrase asks to be restored, with a stand-in key pair locked under the new one.
create or replace function okb_private.vault_restore_ask(p_public_key text, p_locked_private_key text, p_salt text) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare a okb.actor;
begin
 perform okb_private.lock_writes(); a:=okb_private.vault_person();
 if not exists(select 1 from okb_private.vault_key where actor_id=a.actor_id) then
  raise exception 'Your vault has no key yet, so there is nothing to restore' using errcode='22023'; end if;
 if exists(select 1 from okb_private.vault_key where actor_id=a.actor_id and recovery_copy is null) then
  raise exception 'Your vault has no copy for the business''s new recovery key, so no administrator can restore it' using errcode='55000'; end if;
 insert into okb_private.vault_restore(actor_id,public_key,locked_private_key,salt) values(a.actor_id,p_public_key,p_locked_private_key,p_salt)
 on conflict (actor_id) do update set public_key=excluded.public_key,locked_private_key=excluded.locked_private_key,salt=excluded.salt,
  asked_at=clock_timestamp(),shared_key=null,given_by=null,given_at=null;
 perform okb_private.vault_event(a.actor_id,'vault_restore_asked',a.actor_id);
 return jsonb_build_object('asked',true);
end $$;

-- An administrator gives a person who asked their private key, locked to the stand-in's public key.
create or replace function okb_private.vault_restore_give(p_actor uuid, p_shared_key text) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare a okb.actor;
begin
 perform okb_private.lock_writes(); a:=okb_private.vault_person();
 if not okb_private.vault_administrator(a.actor_id) or not exists(select 1 from okb_private.vault_recovery_share where actor_id=a.actor_id) then
  raise exception 'Only an administrator who holds the recovery key restores a vault' using errcode='42501'; end if;
 if p_actor=a.actor_id then raise exception 'Another administrator restores your vault' using errcode='42501'; end if;
 update okb_private.vault_restore set shared_key=p_shared_key,given_by=a.actor_id,given_at=clock_timestamp()
  where actor_id=p_actor and shared_key is null;
 if not found then raise exception 'That person hasn''t asked for their vault to be restored' using errcode='22023'; end if;
 perform okb_private.vault_event(a.actor_id,'vault_restore_given',p_actor);
 return jsonb_build_object('given',true);
end $$;

-- The person's card locks their restored private key under the new passphrase and Secret Key.
create or replace function okb_private.vault_restore_finish(p_locked_private_key text, p_salt text) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare a okb.actor;
begin
 perform okb_private.lock_writes(); a:=okb_private.vault_person();
 delete from okb_private.vault_restore where actor_id=a.actor_id and shared_key is not null;
 if not found then raise exception 'No administrator has restored your vault yet' using errcode='55000'; end if;
 update okb_private.vault_key set locked_private_key=p_locked_private_key,salt=p_salt,changed_at=clock_timestamp() where actor_id=a.actor_id;
 perform okb_private.vault_event(a.actor_id,'vault_restored',a.actor_id);
 return jsonb_build_object('restored',true);
end $$;

-- A person who asked to be restored cancels the request, which removes it with its stand-in key.
create or replace function okb_private.vault_restore_cancel() returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare a okb.actor;
begin
 perform okb_private.lock_writes(); a:=okb_private.vault_person();
 delete from okb_private.vault_restore where actor_id=a.actor_id;
 if not found then return jsonb_build_object('cancelled',false); end if;
 perform okb_private.vault_event(a.actor_id,'vault_restore_cancelled',a.actor_id);
 return jsonb_build_object('cancelled',true);
end $$;

-- Everyone who opens a scope's logins, as people, with their public key, or null for one who hasn't made a key yet.
create or replace function okb_private.vault_openers(p_scope uuid) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare a okb.actor;
begin
 a:=okb_private.vault_person();
 if not okb_private.opens_logins_for(a.actor_id,p_scope) and not okb_private.keeps_logins_in(p_scope) then
  raise exception 'That scope''s logins aren''t ones you open' using errcode='42501'; end if;
 return jsonb_build_object('people',coalesce((select jsonb_agg(jsonb_build_object('actor_id',x.actor_id,'name',x.display_name,'public_key',k.public_key) order by x.display_name)
  from okb.actor x left join okb_private.vault_key k on k.actor_id=x.actor_id
  where x.actor_kind='human' and x.enabled and okb_private.opens_logins_for(x.actor_id,p_scope)),'[]'::jsonb));
end $$;

-- A login's locked fields and the person's own locked copy of its item key, logged as an opening.
create or replace function okb_private.login_locked_get(p_login text) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare a okb.actor; l okb_private.shared_login; s text;
begin
 a:=okb_private.vault_person();
 perform okb_private.vault_tidy();
 l:=okb_private.login_named_for(a.actor_id,p_login);
 if l.login_id is null then raise exception 'No shared login by that name or id is one you may open' using errcode='42501'; end if;
 if l.locked_fields is null then raise exception 'That login hasn''t moved to the vault yet. An administrator moves it by unlocking their vault' using errcode='55000'; end if;
 select shared_key into s from okb_private.login_share where login_id=l.login_id and actor_id=a.actor_id;
 if s is null then raise exception 'That login hasn''t been shared with your vault yet. It is shared when someone who opens it next opens the Login card' using errcode='55000'; end if;
 insert into okb_private.shared_login_event(actor_id,login_id,scope_id,event,service,username)
 values(a.actor_id,l.login_id,l.scope_id,'login_opened',l.service,l.username);
 return okb_private.login_json(l)||jsonb_build_object('locked_fields',l.locked_fields,'shared_key',s,'previous_changed_at',l.previous_changed_at);
end $$;

-- Adds or changes a login with its fields locked. p_shares maps each actor id to their locked copy of the item key: on a
-- new login, whose id p_new_id the card chose, so the locked fields are bound to it, it holds the keeper's own copy, and
-- on a change it replaces every copy, for a new item key. p_fields names the locked fields changed, for the audit log.
-- p_retire_vault deletes the login's passwords from Supabase's Vault, once the card has moved them.
create or replace function okb_private.login_locked_save(p_login uuid, p_new_id uuid, p_scope text, p_service text, p_web_address text,
 p_username text, p_locked_fields text, p_shares jsonb, p_fields text[], p_retire_vault boolean) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog set "TimeZone" to 'UTC' as $$
declare a okb.actor; l okb_private.shared_login; was okb_private.shared_login; sid uuid; s text:=lower(btrim(coalesce(p_scope,'')));
 fields text[]:='{}'; e record; new_key boolean:=p_shares is not null and jsonb_typeof(p_shares)='object';
begin
 perform okb_private.lock_writes(); a:=okb_private.vault_person();
 if p_shares is not null and (jsonb_typeof(p_shares)<>'object' or not p_shares ? a.actor_id::text) then
  raise exception 'A new item key comes with your own copy' using errcode='22023'; end if;
 if s<>'' then
  if s ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
   select scope_id into sid from okb.scope where scope_id=s::uuid and enabled;
  else
   select min(scope_id::text)::uuid into sid from okb.scope where (code=s or lower(btrim(display_name))=s) and enabled having count(*)=1;
  end if;
  if sid is null or not okb_private.keeps_logins_in(sid) then
   raise exception 'That scope is not one you keep shared logins in: an administrator keeps them in a scope that is not private, and each person in their own private scope' using errcode='42501'; end if;
 end if;
 if p_login is null then
  if sid is null or btrim(coalesce(p_service,''))='' or btrim(coalesce(p_username,''))='' or p_locked_fields is null or not new_key then
   raise exception 'A new shared login needs its scope, service, username, locked fields and your copy of its key' using errcode='22023'; end if;
  if p_new_id is null then raise exception 'A new shared login comes with the id the card chose for it' using errcode='22023'; end if;
  insert into okb_private.shared_login(login_id,scope_id,service,web_address,username,notes,secret_id,locked_fields,added_by,changed_by)
  values(p_new_id,sid,btrim(p_service),nullif(btrim(p_web_address),''),btrim(p_username),null,null,p_locked_fields,a.actor_id,a.actor_id)
  returning * into l;
  fields:=array['password'];
  insert into okb_private.shared_login_event(actor_id,login_id,scope_id,event,service,username)
  values(a.actor_id,l.login_id,l.scope_id,'login_added',l.service,l.username);
 else
  select * into was from okb_private.shared_login where login_id=p_login for update;
  if not found then raise exception 'No shared login has that login_id' using errcode='22023'; end if;
  if not okb_private.keeps_logins_in(was.scope_id) then
   raise exception 'Only an administrator, or the owner of the private scope it is in, changes a shared login' using errcode='42501'; end if;
  if was.locked_fields is not null and not new_key and not exists(select 1 from okb_private.login_share where login_id=p_login and actor_id=a.actor_id) then
   raise exception 'That login hasn''t been shared with your vault yet' using errcode='55000'; end if;
  if was.locked_fields is null and (p_locked_fields is null or not new_key) then
   raise exception 'A login moves to the vault with its locked fields and a new key' using errcode='22023'; end if;
  if new_key and p_locked_fields is null then
   raise exception 'A new key comes with the login''s fields locked under it' using errcode='22023'; end if;
  l:=was;
  if sid is not null then l.scope_id:=sid; end if;
  if p_service is not null then
   if btrim(p_service)='' then raise exception 'A shared login keeps a service' using errcode='22023'; end if;
   l.service:=btrim(p_service); end if;
  if p_username is not null then
   if btrim(p_username)='' then raise exception 'A shared login keeps a username' using errcode='22023'; end if;
   l.username:=btrim(p_username); end if;
  if p_web_address is not null then l.web_address:=nullif(btrim(p_web_address),''); end if;
  if p_locked_fields is not null then l.locked_fields:=p_locked_fields; l.notes:=null; end if;
  fields:=array_remove(array[
   case when l.scope_id is distinct from was.scope_id then 'scope' end,
   case when l.service is distinct from was.service then 'service' end,
   case when l.web_address is distinct from was.web_address then 'web_address' end,
   case when l.username is distinct from was.username then 'username' end],null)
   ||coalesce((select array_agg(distinct f) from unnest(p_fields) f where f in ('password','notes')),'{}');
  -- OKB can't read the locked fields, so the card names which changed; a change of them, or of the copies of the key,
  -- that names none is logged all the same.
  if p_locked_fields is distinct from was.locked_fields and p_locked_fields is not null and not (fields && array['password','notes']) then
   fields:=fields||'locked_fields'::text; end if;
  if new_key and cardinality(fields)=0 then fields:=array['key']; end if;
  if 'password'=any(fields) then
   l.previous_changed_at:=was.password_changed_at; l.password_changed_at:=clock_timestamp(); l.change_asked_at:=null; end if;
  l.changed_at:=clock_timestamp(); l.changed_by:=a.actor_id;
  update okb_private.shared_login x set scope_id=l.scope_id,service=l.service,web_address=l.web_address,username=l.username,
   notes=l.notes,locked_fields=l.locked_fields,password_changed_at=l.password_changed_at,previous_changed_at=l.previous_changed_at,
   change_asked_at=l.change_asked_at,changed_at=l.changed_at,changed_by=l.changed_by
  where x.login_id=l.login_id returning * into l;
  if cardinality(fields)>0 then
   insert into okb_private.shared_login_event(actor_id,login_id,scope_id,event,service,username,fields)
   values(a.actor_id,l.login_id,l.scope_id,'login_changed',l.service,l.username,fields);
  end if;
 end if;
 if new_key then
  delete from okb_private.login_share where login_id=l.login_id;
  for e in select key, value from jsonb_each_text(p_shares) loop
   if e.key !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
    or not exists(select 1 from okb_private.vault_key where actor_id=e.key::uuid) or not okb_private.opens_logins_for(e.key::uuid,l.scope_id) then
    raise exception 'A copy of the key goes only to someone who opens the login and has a vault key' using errcode='22023'; end if;
   insert into okb_private.login_share(login_id,actor_id,shared_key,shared_by) values(l.login_id,e.key::uuid,e.value,a.actor_id);
  end loop;
 end if;
 if coalesce(p_retire_vault,false) and (l.secret_id is not null or l.previous_secret_id is not null) then
  update okb_private.shared_login set secret_id=null,previous_secret_id=null where login_id=l.login_id;
  if l.secret_id is not null then perform okb_private.login_secret_drop(l.secret_id); end if;
  if l.previous_secret_id is not null then perform okb_private.login_secret_drop(l.previous_secret_id); end if;
  select * into l from okb_private.shared_login where login_id=l.login_id;
 end if;
 return jsonb_build_object('saved',case when p_login is null then 'added' when cardinality(fields)=0 and not new_key then 'unchanged' else 'changed' end,
  'fields',to_jsonb(fields),'login',okb_private.login_json(l));
end $$;

-- Shares logins the person opens with others waiting for them: each item a login id, an actor id and their copy.
create or replace function okb_private.login_share_save(p_shares jsonb) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare a okb.actor; e jsonb; l okb_private.shared_login; n int:=0; who uuid;
begin
 perform okb_private.lock_writes(); a:=okb_private.vault_person();
 if jsonb_typeof(p_shares)<>'array' then raise exception 'Shares are a list' using errcode='22023'; end if;
 for e in select value from jsonb_array_elements(p_shares) loop
  who:=(e->>'actor_id')::uuid;
  select * into l from okb_private.shared_login where login_id=(e->>'login_id')::uuid;
  if l.login_id is null or not exists(select 1 from okb_private.login_share where login_id=l.login_id and actor_id=a.actor_id)
   or not okb_private.opens_logins_for(a.actor_id,l.scope_id) then
   raise exception 'You share only a login shared with your own vault' using errcode='42501'; end if;
  if not exists(select 1 from okb_private.vault_key where actor_id=who) or not okb_private.opens_logins_for(who,l.scope_id) then
   raise exception 'A login is shared only with someone who opens it and has a vault key' using errcode='22023'; end if;
  insert into okb_private.login_share(login_id,actor_id,shared_key,shared_by) values(l.login_id,who,e->>'shared_key',a.actor_id)
  on conflict (login_id,actor_id) do nothing;
  if found then
   n:=n+1;
   insert into okb_private.shared_login_event(actor_id,login_id,scope_id,event,service,username,fields)
   values(a.actor_id,l.login_id,l.scope_id,'login_shared',l.service,okb_private.actor_name(who),'{}');
  end if;
 end loop;
 return jsonb_build_object('shared',n);
end $$;

-- Takes away the person's own copy of a login's key when their card can't open it, so they wait for it again and the
-- next person who opens the login shares it afresh.
create or replace function okb_private.login_share_drop(p_login uuid) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare a okb.actor; l okb_private.shared_login;
begin
 perform okb_private.lock_writes(); a:=okb_private.vault_person();
 delete from okb_private.login_share s where s.login_id=p_login and s.actor_id=a.actor_id;
 if not found then return jsonb_build_object('dropped',false); end if;
 select * into l from okb_private.shared_login where login_id=p_login;
 insert into okb_private.shared_login_event(actor_id,login_id,scope_id,event,service,username,fields)
 values(a.actor_id,l.login_id,l.scope_id,'login_unshared',l.service,l.username,array['copy_unopened']);
 return jsonb_build_object('dropped',true);
end $$;

-- One vault call from the Login card, as p_actor, for service_role alone: the login-open hosted function calls it once
-- it has checked the person's sign-in and Big Puffin's connector's signature over the actor, the action, the arguments
-- and p_signed_at, with the person's own sign-in still set for the call. A time already used for the actor is refused,
-- so each signed call runs once. A permission refusal is logged, and given as {"refused": true, "problem": ...}.
create or replace function okb_private.vault_for(p_actor uuid, p_action text, p_args jsonb, p_signed_at timestamptz) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare m text; c text; g jsonb:=coalesce(p_args,'{}'::jsonb); n int; a okb.actor;
begin
 if p_actor is null or p_signed_at is null or p_action is null then
  raise exception 'Name the actor, the action and the time the call was signed' using errcode='22023'; end if;
 if jsonb_typeof(g)<>'object' or length(g::text)>200000 then
  raise exception 'A vault call''s arguments are one object of at most 200,000 characters' using errcode='22023'; end if;
 a:=okb_private.current_actor();
 if a.actor_id is distinct from p_actor then
  raise exception 'This vault call was signed for another person. Show the Login card' using errcode='42501'; end if;
 delete from okb_private.opening_request where signed_at<clock_timestamp()-interval '1 hour';
 insert into okb_private.opening_request(actor_id,signed_at) values(p_actor,p_signed_at) on conflict do nothing;
 get diagnostics n=row_count;
 if n=0 then raise exception 'This vault call was used already. Try again on the Login card' using errcode='42501'; end if;
 begin
  return case p_action
   when 'get' then okb_private.vault_get()
   when 'save' then okb_private.vault_save(g->>'public_key',g->>'locked_private_key',g->>'salt',g->>'recovery_copy',
    g->>'recovery_public_key',g->>'recovery_share')
   when 'recovery_give' then okb_private.vault_recovery_give((g->>'actor_id')::uuid,g->>'shared_key')
   when 'recovery_new' then okb_private.vault_recovery_new(g->>'public_key',g->>'recovery_share',g->>'recovery_copy')
   when 'restore_ask' then okb_private.vault_restore_ask(g->>'public_key',g->>'locked_private_key',g->>'salt')
   when 'restore_give' then okb_private.vault_restore_give((g->>'actor_id')::uuid,g->>'shared_key')
   when 'restore_finish' then okb_private.vault_restore_finish(g->>'locked_private_key',g->>'salt')
   when 'restore_cancel' then okb_private.vault_restore_cancel()
   when 'openers' then okb_private.vault_openers((g->>'scope_id')::uuid)
   when 'open' then okb_private.login_locked_get(g->>'login')
   when 'save_login' then okb_private.login_locked_save((g->>'login_id')::uuid,(g->>'new_login_id')::uuid,g->>'scope',g->>'service',g->>'web_address',
    g->>'username',g->>'locked_fields',g->'shares',
    (select array_agg(x) from jsonb_array_elements_text(case when jsonb_typeof(g->'fields')='array' then g->'fields' else '[]'::jsonb end) x),
    (g->>'retire_vault')::boolean)
   when 'share' then okb_private.login_share_save(g->'shares')
   when 'drop_mine' then okb_private.login_share_drop((g->>'login_id')::uuid)
  end;
 exception
  when insufficient_privilege then
   get stacked diagnostics m=message_text, c=pg_exception_context;
   if split_part(c,E'\n',1) not like '%at RAISE' then raise; end if;
   return okb_private.log_refusal('vault_'||p_action,m,null,null,null);
  when unique_violation then
   raise exception 'A shared login already has that service and username' using errcode='23505';
  when check_violation then
   raise exception 'A shared login''s service holds up to 200 characters, its username up to 320, and its web address starts http:// or https://' using errcode='23514';
  when invalid_text_representation then
   raise exception 'A vault call names each login and person by its id' using errcode='22023';
 end;
end $$;
reset role;
revoke create on schema okb_private from okb_writer;
revoke all on function okb_private.vault_barred(uuid), okb_private.vault_administrator(uuid), okb_private.keeps_logins_in(uuid),
 okb_private.vault_person(), okb_private.vault_event(uuid,text,uuid), okb_private.vault_recovery_holders(), okb_private.vault_tidy(),
 okb_private.vault_get(), okb_private.vault_save(text,text,text,text,text,text), okb_private.vault_recovery_give(uuid,text),
 okb_private.vault_recovery_new(text,text,text), okb_private.vault_restore_ask(text,text,text), okb_private.vault_restore_give(uuid,text),
 okb_private.vault_restore_finish(text,text), okb_private.vault_restore_cancel(), okb_private.vault_openers(uuid),
 okb_private.login_locked_get(text), okb_private.login_locked_save(uuid,uuid,text,text,text,text,text,jsonb,text[],boolean),
 okb_private.login_share_save(jsonb), okb_private.login_share_drop(uuid), okb_private.vault_for(uuid,text,jsonb,timestamptz)
 from public, anon, authenticated, service_role;
grant execute on function okb_private.keeps_logins_in(uuid), okb_private.vault_barred(uuid) to okb_reader;
grant execute on function okb_private.vault_for(uuid,text,jsonb,timestamptz) to service_role;

-- The open task while one administrator alone holds the recovery key: "Give the recovery key to a second
-- administrator", in Administration, assigned to that administrator and saved as them. It is closed, as them, once a
-- second holds it, or none does. Run by the postgres login: login-open calls it after each vault call, and so does
-- anyone checking. Gives what it did: raised, closed or nothing.
create or replace function okb_private.vault_holder_task() returns jsonb
language plpgsql volatile set search_path=pg_catalog as $$
declare rc okb_private.vault_recovery; holders int; holder okb.actor; open boolean; saved jsonb; claims text:=current_setting('request.jwt.claims',true);
 who okb.actor; did text:='nothing';
begin
 select * into rc from okb_private.vault_recovery for update;
 if rc.public_key is null then return jsonb_build_object('task',did); end if;
 holders:=okb_private.vault_recovery_holders();
 open:=rc.holder_task_id is not null and exists(select 1 from (select v.payload from okb.record_version v where v.record_id=rc.holder_task_id
   order by v.change_no desc limit 1) v where coalesce(v.payload->>'state','') not in ('completed','cancelled'));
 if holders=1 and (not open or rc.holder_task_for is distinct from (select s.actor_id from okb_private.vault_recovery_share s
   where okb_private.vault_administrator(s.actor_id) limit 1)) then
  select a.* into holder from okb_private.vault_recovery_share s join okb.actor a on a.actor_id=s.actor_id
   where okb_private.vault_administrator(s.actor_id) limit 1;
  if open then
   -- The task was for an administrator who no longer holds the key alone: theirs is closed first, as them.
   select * into who from okb.actor where actor_id=rc.holder_task_for;
   perform set_config('request.jwt.claims',jsonb_build_object('sub',who.auth_user_id,'role','authenticated')::text,true);
   execute 'set local role authenticated';
   begin perform okb.okb_set_state(rc.holder_task_id::text,'cancelled','Another administrator now holds the recovery key alone, so this task is closed.');
   exception when others then null; end;
   execute 'reset role';
  end if;
  perform set_config('request.jwt.claims',jsonb_build_object('sub',holder.auth_user_id,'role','authenticated')::text,true);
  execute 'set local role authenticated';
  begin
   saved:=okb.okb_add_record('administration','activity','Give the recovery key to a second administrator',
    'You are the only administrator who holds the password vault''s recovery key.',
    jsonb_build_object('activity_kind','task','assignee_actor_id',holder.actor_id,
     'description','You alone hold the recovery key of the business''s password vault. If you lose your vault passphrase or Secret Key, '
      ||'nobody can restore a vault any more. Ask another administrator to set up their vault on the Login card, then press Give by their name on yours.',
     'completion_requirements','A second administrator holds the recovery key, as the Login card shows.'));
  exception when others then saved:=jsonb_build_object('refused',true,'problem',sqlerrm);
  end;
  execute 'reset role';
  perform set_config('request.jwt.claims',coalesce(claims,''),true);
  if saved->>'record_id' is not null then
   update okb_private.vault_recovery set holder_task_id=(saved->>'record_id')::uuid,holder_task_for=holder.actor_id;
   did:='raised';
  end if;
 elsif holders<>1 and open then
  select * into who from okb.actor where actor_id=rc.holder_task_for;
  perform set_config('request.jwt.claims',jsonb_build_object('sub',who.auth_user_id,'role','authenticated')::text,true);
  execute 'set local role authenticated';
  begin
   saved:=okb.okb_set_state(rc.holder_task_id::text,'cancelled',
    case when holders>1 then 'A second administrator now holds the recovery key, so this task is closed.'
     else 'No administrator holds the recovery key now, so this task is closed: an administrator makes a new one on the Login card.' end);
  exception when others then saved:=jsonb_build_object('refused',true,'problem',sqlerrm);
  end;
  execute 'reset role';
  perform set_config('request.jwt.claims',coalesce(claims,''),true);
  update okb_private.vault_recovery set holder_task_id=null,holder_task_for=null;
  did:='closed';
 end if;
 return jsonb_build_object('task',did,'recovery_holders',holders);
end $$;
revoke all on function okb_private.vault_holder_task() from public, anon, authenticated, service_role;

-- The logins the person opens, without passwords, each saying whether the person keeps it, and the scopes the person
-- keeps logins in, their own private scope first.
grant create on schema okb to okb_reader;
set role okb_reader;
create or replace function okb.okb_find_logins(p_search text default null) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare a okb.actor;
begin
 a:=okb_private.read_actor();
 return jsonb_build_object('administrator',a.actor_kind='human' and a.authority_class='administrator' and not okb_private.vault_barred(a.actor_id),'logins',coalesce((
  select jsonb_agg(okb_private.login_json(l)||jsonb_build_object('keeps',okb_private.keeps_logins_in(l.scope_id)) order by lower(l.service),lower(l.username))
  from okb_private.shared_login l
  where okb_private.opens_logins(l.scope_id)
   and (nullif(btrim(p_search),'') is null or strpos(lower(concat_ws(' ',l.service,l.username,l.web_address)),lower(btrim(p_search)))>0)),'[]'::jsonb),
  'scopes',coalesce((select jsonb_agg(jsonb_build_object('scope_id',x.scope_id,'name',x.display_name,'private',x.is_private)
    order by x.is_private desc,lower(x.display_name))
   from okb.scope x where okb_private.keeps_logins_in(x.scope_id)),'[]'::jsonb));
end $$;
reset role;
revoke create on schema okb from okb_reader;
revoke all on function okb.okb_find_logins(text) from public, anon;
grant execute on function okb.okb_find_logins(text) to authenticated;

notify pgrst, 'reload schema';

insert into okb_private.schema_upgrade(id) values ('0024-vault-keys') on conflict (id) do nothing;
