-- OKB: new-project setup.
-- Builds the OKB schema on a NEW, EMPTY Supabase project, in its final state.
-- Run once, top to bottom, in the SQL Editor as the project's postgres login
-- (or through apply_migration). It has no BEGIN/COMMIT: sent as one request, it runs as
-- one implicit transaction, so a failure leaves nothing behind. Uses SET ROLE, not SET LOCAL.
-- It carries no data. Create the first administrator and scope afterwards with bootstrap.sql.

-- ===================================================================
-- 1. Internal roles (NOLOGIN). The postgres login is a member of all four.
-- ===================================================================
create role okb_owner nologin nosuperuser nocreatedb nocreaterole noreplication nobypassrls;
create role okb_identity nologin nosuperuser nocreatedb nocreaterole noreplication nobypassrls;
create role okb_writer nologin nosuperuser nocreatedb nocreaterole noreplication nobypassrls;
create role okb_reader nologin nosuperuser nocreatedb nocreaterole noreplication nobypassrls;
-- Membership lets postgres assign ownership, administer, and pass the administrator-login checks.
grant okb_owner, okb_identity, okb_writer, okb_reader to postgres with inherit true, set true;

-- ===================================================================
-- 2. Schemas
-- ===================================================================
create schema okb authorization okb_owner;
create schema okb_private authorization okb_owner;
revoke all on schema okb, okb_private from public;
grant usage on schema okb to okb_identity, okb_writer, okb_reader;
grant usage on schema okb_private to okb_identity, okb_writer, okb_reader;
-- Global, not IN SCHEMA: a per-schema revoke cannot remove PostgreSQL's global default grant to
-- PUBLIC. postgres keeps its defaults; its one function here is revoked explicitly.
alter default privileges for role okb_owner, okb_identity, okb_writer, okb_reader
 revoke execute on functions from public;

-- ===================================================================
-- 3. Tables, constraints and indexes (owned by okb_owner)
-- ===================================================================
set role okb_owner;

create table okb.actor (
 actor_id uuid primary key default gen_random_uuid(),
 display_name text not null check (length(btrim(display_name)) between 1 and 200),
 actor_kind text not null check (actor_kind in ('human','agent','application')),
 accountable_human_id uuid not null references okb.actor(actor_id) deferrable initially deferred,
 authority_class text not null check (authority_class in ('administrator','restricted')),
 requires_human_approval boolean not null default false,
 enabled boolean not null default false,
 check (actor_kind <> 'human' or accountable_human_id = actor_id),
 check (authority_class <> 'administrator' or not requires_human_approval),
 -- An application never administers, approves or waits for approval.
 check (actor_kind <> 'application' or (authority_class = 'restricted' and not requires_human_approval))
);
create index actor_accountable_idx on okb.actor(accountable_human_id);

reset role;
-- Added as postgres: okb_owner has no REFERENCES privilege on auth.users,
-- and postgres cannot grant it one (Supabase protects the auth schema).
alter table okb.actor add column auth_user_id uuid unique references auth.users(id);
-- Whether the actor is Big Puffin's staff: set by okb_private.mark_provider alone, when a grant makes them so, and never
-- cleared. Upgrade 0018-provider-actors.
alter table okb.actor add column if not exists provider boolean not null default false;
set role okb_owner;

create table okb.scope (
 scope_id uuid primary key default gen_random_uuid(),
 code text not null unique check(code ~ '^[a-z][a-z0-9_]{0,62}$'),
 display_name text not null check(length(btrim(display_name)) between 1 and 200),
 description text not null check(length(btrim(description)) between 1 and 4000),
 enabled boolean not null default true,
 created_by uuid not null references okb.actor(actor_id),
 created_at timestamptz not null default clock_timestamp(),
 -- Why the scope was added, for a scope added with okb_add_scope; null for the scopes setup makes.
 created_reason text check (created_reason is null or length(btrim(created_reason)) between 1 and 4000)
);
create index scope_creator_idx on okb.scope(created_by);

create table okb.record (
 record_id uuid primary key,
 kind text not null check (kind in ('activity','decision','model','evidence')),
 created_by uuid not null references okb.actor(actor_id),
 created_at timestamptz not null default clock_timestamp(),
 scope_id uuid not null references okb.scope(scope_id),
 deleted_at timestamptz
);
create index record_creator_idx on okb.record(created_by);
create index record_scope_kind_idx on okb.record(scope_id,kind,record_id);

create table okb.authorisation (
 authorisation_id uuid primary key default gen_random_uuid(),
 executor_actor_id uuid not null references okb.actor(actor_id),
 accountable_human_id uuid not null references okb.actor(actor_id),
 issued_by_actor_id uuid not null references okb.actor(actor_id),
 revoked_by_actor_id uuid references okb.actor(actor_id),
 mode text not null check (mode in ('standing_permission','explicit_approval')),
 issuance_request_id uuid not null,
 issuance_hash text not null check (issuance_hash ~ '^[0-9a-f]{64}$'),
 record_kinds text[] not null check (cardinality(record_kinds)>0 and record_kinds <@ array['activity','decision','model','evidence']::text[] and array_position(record_kinds,null) is null),
 record_id uuid references okb.record(record_id),
 allowed_actions text[] not null check (cardinality(allowed_actions)>0 and allowed_actions <@ array['read','create','edit','start','hold','complete','reopen','cancel','decide','delete']::text[] and array_position(allowed_actions,null) is null),
 request_id uuid,
 own_records boolean not null default false,
 request_payload jsonb,
 request_hash text check (request_hash ~ '^[0-9a-f]{64}$'),
 issued_at timestamptz not null default clock_timestamp(),
 expires_at timestamptz,
 revoked_at timestamptz,
 consumed_version_id uuid unique,
 consumed_deletion_id uuid unique,
 reason text not null check (length(btrim(reason)) between 1 and 4000),
 revocation_reason text,
 scope_id uuid not null references okb.scope(scope_id),
 unique (issued_by_actor_id, issuance_request_id),
 unique (authorisation_id, executor_actor_id, accountable_human_id, mode),
 check (expires_at is null or expires_at > issued_at),
 check ((revoked_at is null and revoked_by_actor_id is null and revocation_reason is null) or
        (revoked_at is not null and revoked_by_actor_id is not null and revocation_reason is not null and length(btrim(revocation_reason)) between 1 and 4000)),
 check ((mode = 'standing_permission' and request_id is null and request_payload is null and request_hash is null and consumed_version_id is null and consumed_deletion_id is null) or
        (mode = 'explicit_approval' and request_id is not null and request_payload is not null and jsonb_typeof(request_payload)='object' and request_hash is not null and expires_at is not null)),
 check (consumed_version_id is null or consumed_deletion_id is null),
 check (request_payload is null or octet_length(request_payload::text) <= 262144),
 constraint authorisation_own_records_check check (not own_records or (record_id is null and mode='standing_permission' and 'read'=any(allowed_actions) and not 'delete'=any(allowed_actions)))
);
create index authorisation_executor_idx on okb.authorisation(executor_actor_id, accountable_human_id);
create index authorisation_human_idx on okb.authorisation(accountable_human_id);
create index authorisation_issuer_idx on okb.authorisation(issued_by_actor_id);
create index authorisation_revoker_idx on okb.authorisation(revoked_by_actor_id);
create index authorisation_record_idx on okb.authorisation(record_id);
create index authorisation_live_idx on okb.authorisation(executor_actor_id, expires_at) where revoked_at is null;
create index authorisation_consumed_pair_idx on okb.authorisation(consumed_version_id,authorisation_id);
create index authorisation_scope_idx on okb.authorisation(scope_id);
create index authorisation_executor_scope_idx on okb.authorisation(executor_actor_id,scope_id,mode) where revoked_at is null;

create sequence okb.change_no_seq as bigint;
create table okb.record_version (
 version_id uuid primary key default gen_random_uuid(),
 record_id uuid not null references okb.record(record_id),
 version_number integer not null check (version_number > 0),
 previous_version_id uuid,
 change_no bigint not null unique check (change_no > 0),
 request_id uuid not null unique,
 request_hash text not null check (request_hash ~ '^[0-9a-f]{64}$'),
 recorded_at timestamptz not null default clock_timestamp(),
 executor_actor_id uuid not null references okb.actor(actor_id),
 accountable_human_id uuid not null references okb.actor(actor_id),
 authority_mode text not null check (authority_mode in ('standing_permission','explicit_approval')),
 authorisation_id uuid not null,
 title text not null check (length(btrim(title)) between 1 and 500),
 change_reason text not null check (length(btrim(change_reason)) between 1 and 4000),
 payload_version integer not null default 1 check (payload_version = 1),
 payload jsonb not null check (jsonb_typeof(payload)='object' and octet_length(payload::text)<=262144),
 unique (record_id,version_number),
 unique (version_id,record_id),
 unique (version_id,authorisation_id),
 foreign key (previous_version_id,record_id) references okb.record_version(version_id,record_id),
 -- A version keeps the id of the grant it was saved under, without a link to it, so a scope's
 -- grants can go with the scope once its records have moved out.
 check ((version_number=1 and previous_version_id is null) or (version_number>1 and previous_version_id is not null))
);
alter table okb.authorisation add constraint authorisation_consumed_fk
 foreign key (consumed_version_id,authorisation_id) references okb.record_version(version_id,authorisation_id)
 deferrable initially deferred;
create unique index version_approval_once_idx on okb.record_version(authorisation_id) where authority_mode='explicit_approval';
create index version_authorisation_idx on okb.record_version(authorisation_id,executor_actor_id,accountable_human_id,authority_mode);
create index version_record_cutoff_idx on okb.record_version(record_id,change_no desc);
create index version_previous_idx on okb.record_version(previous_version_id,record_id);
create index version_executor_idx on okb.record_version(executor_actor_id);
create index version_human_idx on okb.record_version(accountable_human_id);

create table okb.version_link (
 link_id uuid primary key default gen_random_uuid(),
 source_version_id uuid not null references okb.record_version(version_id),
 target_version_id uuid not null references okb.record_version(version_id),
 relation text not null check (relation in ('supports','describes','parent','depends_on')),
 locator text check (length(locator)<=2000),
 note text check (length(note)<=4000),
 check (source_version_id <> target_version_id),
 unique nulls not distinct (source_version_id,target_version_id,relation,locator)
);
create index link_target_idx on okb.version_link(target_version_id);
create unique index link_one_parent_idx on okb.version_link(source_version_id) where relation='parent';

-- One row per deleted record, written only by the deletion. It keeps who, when, why and under
-- which approval, and a SHA-256 of the content removed, never the content.
create table okb.record_deletion (
 deletion_id uuid primary key default gen_random_uuid(),
 request_id uuid not null unique,
 record_id uuid not null unique references okb.record(record_id),
 kind text not null,
 scope_id uuid not null references okb.scope(scope_id),
 executor_actor_id uuid not null references okb.actor(actor_id),
 accountable_human_id uuid not null references okb.actor(actor_id),
 authorisation_id uuid not null references okb.authorisation(authorisation_id),
 reason text not null check (length(btrim(reason)) between 1 and 4000),
 deleted_at timestamptz not null default clock_timestamp(),
 versions_emptied integer not null check (versions_emptied > 0),
 links_emptied integer not null check (links_emptied >= 0),
 approvals_emptied integer not null check (approvals_emptied >= 0),
 content_sha256 text not null check (content_sha256 ~ '^[0-9a-f]{64}$')
);
create index record_deletion_scope_idx on okb.record_deletion(scope_id);
create index record_deletion_executor_idx on okb.record_deletion(executor_actor_id);
create index record_deletion_human_idx on okb.record_deletion(accountable_human_id);
create index record_deletion_authorisation_idx on okb.record_deletion(authorisation_id);
alter table okb.authorisation add constraint authorisation_consumed_deletion_fk
 foreign key (consumed_deletion_id) references okb.record_deletion(deletion_id) deferrable initially deferred;

-- The upgrades this build already contains, and each upgrade applied later. See the setup
-- skill's Upgrades section.
create table okb_private.schema_upgrade (
 id text primary key check (id ~ '^[0-9]{4}-[a-z0-9-]+$'),
 applied_at timestamptz not null default clock_timestamp(),
 applied_by_login name not null default session_user
);
revoke all on okb_private.schema_upgrade from public;

-- Append-only actor history, written only by the actor trigger. changed_by_actor_id is the
-- administrator who approved the change; for the very first administrator, themselves.
create table okb.actor_change (
 change_id bigint generated always as identity primary key,
 actor_id uuid not null references okb.actor(actor_id),
 field text not null,
 old_value jsonb,
 new_value jsonb,
 changed_at timestamptz not null default clock_timestamp(),
 changed_by_login name not null default session_user,
 changed_by_actor_id uuid not null references okb.actor(actor_id)
);
create index actor_change_actor_time_idx on okb.actor_change(actor_id,changed_at);
create index actor_change_changed_by_idx on okb.actor_change(changed_by_actor_id);

alter table okb.actor enable row level security;
alter table okb.scope enable row level security;
alter table okb.record enable row level security;
alter table okb.authorisation enable row level security;
alter table okb.record_version enable row level security;
alter table okb.version_link enable row level security;
alter table okb.actor_change enable row level security;
alter table okb.record_deletion enable row level security;

-- Table privileges for the internal roles only. No client role receives any.
revoke all on all tables in schema okb from public;
revoke all on all sequences in schema okb from public;
grant select on okb.actor, okb.authorisation, okb.record, okb.record_version, okb.version_link, okb.scope, okb.record_deletion to okb_identity;
grant select on okb.actor, okb.record, okb.authorisation, okb.record_version, okb.version_link, okb.scope, okb.record_deletion to okb_writer, okb_reader;
grant insert on okb.record, okb.record_version, okb.version_link, okb.authorisation to okb_writer;
grant update (revoked_at,revoked_by_actor_id,revocation_reason,consumed_version_id,consumed_deletion_id) on okb.authorisation to okb_writer;
grant usage on sequence okb.change_no_seq to okb_writer;

-- Function-creating roles need CREATE only while this script runs; revoked in section 5.
grant create on schema okb_private to okb_identity, okb_writer, okb_reader;
grant create on schema okb to okb_writer, okb_reader;
reset role;

-- ===================================================================
-- 4. Functions, each created by its owning role
-- ===================================================================

-- 4a. Owned by the postgres (management) login.
-- Supabase does not let postgres grant the auth schema to other roles.
-- This private wrapper returns only auth.uid(), with no access to Auth rows.
create function okb_private.request_auth_uid()
returns uuid language sql stable security definer set search_path=pg_catalog
as $$ select auth.uid() $$;

revoke all on function okb_private.request_auth_uid() from public, anon, authenticated;
grant execute on function okb_private.request_auth_uid() to okb_owner, okb_identity, okb_writer, okb_reader;

-- 4b. Owned by okb_identity: identity, authority and scope checks.
set role okb_identity;

CREATE OR REPLACE FUNCTION okb_private.authority_live(p_id uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
 select exists(select 1 from okb.authorisation z
 join okb.actor e on e.actor_id=z.executor_actor_id
 join okb.actor h on h.actor_id=z.accountable_human_id
 join okb.actor i on i.actor_id=z.issued_by_actor_id
 join okb.actor ih on ih.actor_id=i.accountable_human_id
 where exists(select 1 from okb.scope s where s.scope_id=z.scope_id and s.enabled) and z.authorisation_id=p_id and z.revoked_at is null and (z.expires_at is null or z.expires_at>clock_timestamp())
 and e.enabled and h.enabled and i.enabled and ih.enabled and h.actor_kind='human' and ih.actor_kind='human'
 and e.accountable_human_id=h.actor_id and i.authority_class='administrator')
$function$
;

-- Whether a record is the actor's own: its creator is the actor, or an actor answerable to the same
-- person.
create function okb_private.is_own_record(p_actor uuid, p_record uuid) returns boolean
language sql stable security definer set search_path=pg_catalog as $$
 select exists(select 1 from okb.record r join okb.actor c on c.actor_id=r.created_by
  join okb.actor x on x.actor_id=p_actor where r.record_id=p_record and c.accountable_human_id=x.accountable_human_id)
$$;

CREATE OR REPLACE FUNCTION okb_private.scope_read_for(p_actor uuid, p_scope uuid, p_kind text, p_record uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
 select exists(select 1 from okb.actor a join okb.actor h on h.actor_id=a.accountable_human_id
 join okb.scope s on s.scope_id=p_scope
 where a.actor_id=p_actor and a.enabled and h.enabled and h.actor_kind='human' and (
 (a.authority_class='administrator')
 or (s.enabled and exists(select 1 from okb.authorisation z where z.executor_actor_id=a.actor_id
  and z.scope_id=s.scope_id and z.mode='standing_permission' and 'read'=any(z.allowed_actions)
  and (p_kind is null or p_kind=any(z.record_kinds))
  and (z.record_id is null or (p_record is not null and z.record_id=p_record))
  and (not z.own_records or (p_record is not null and okb_private.is_own_record(a.actor_id,p_record)))
  and okb_private.authority_live(z.authorisation_id)))))
$function$
;

CREATE OR REPLACE FUNCTION okb_private.current_actor()
 RETURNS okb.actor
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a okb.actor;
begin
 select x.* into a from okb.actor x join okb.actor h on h.actor_id=x.accountable_human_id
 where x.auth_user_id=okb_private.request_auth_uid() and x.enabled and h.enabled and h.actor_kind='human';
 if not found then raise exception 'No enabled OKB actor for this Auth user' using errcode='42501'; end if;
 return a;
end $function$
;

create or replace function okb_private.can_read_record(p_id uuid) returns boolean
language plpgsql stable security definer set search_path=pg_catalog as $$
declare a okb.actor; r okb.record;
begin
 a:=okb_private.current_actor();
 select * into r from okb.record where record_id=p_id;
 if not found then return false; end if;
 return okb_private.scope_read_for(a.actor_id,r.scope_id,r.kind,r.record_id);
end $$;

-- Whether the current actor can read the scope as a whole. A grant limited to the actor's own
-- records does not make the scope readable as a whole.
create function okb_private.can_read_scope(p_scope uuid) returns boolean
language plpgsql stable security definer set search_path=pg_catalog as $$
declare a okb.actor;
begin
 a:=okb_private.current_actor();
 if a.authority_class='administrator' then return exists(select 1 from okb.scope where scope_id=p_scope); end if;
 return exists(select 1 from okb.authorisation z where z.executor_actor_id=a.actor_id and z.scope_id=p_scope
 and z.mode='standing_permission' and 'read'=any(z.allowed_actions) and not z.own_records and okb_private.authority_live(z.authorisation_id));
end $$;

-- Whether the current actor can see that the scope exists: any live read grant, limited or not.
create function okb_private.can_see_scope(p_scope uuid) returns boolean
language plpgsql stable security definer set search_path=pg_catalog as $$
declare a okb.actor;
begin
 a:=okb_private.current_actor();
 if a.authority_class='administrator' then return exists(select 1 from okb.scope where scope_id=p_scope); end if;
 return exists(select 1 from okb.authorisation z where z.executor_actor_id=a.actor_id and z.scope_id=p_scope
 and z.mode='standing_permission' and 'read'=any(z.allowed_actions) and okb_private.authority_live(z.authorisation_id));
end $$;

-- Whether the actor may create a record of the kind in the scope: whoever can read it, or a holder
-- of a live grant with create limited to the actor's own records.
create function okb_private.scope_insert_for(p_actor uuid, p_scope uuid, p_kind text) returns boolean
language sql stable security definer set search_path=pg_catalog as $$
 select okb_private.scope_read_for(p_actor,p_scope,p_kind,null)
 or exists(select 1 from okb.actor a join okb.actor h on h.actor_id=a.accountable_human_id
  join okb.scope s on s.scope_id=p_scope and s.enabled
  join okb.authorisation z on z.executor_actor_id=a.actor_id and z.scope_id=s.scope_id
  where a.actor_id=p_actor and a.enabled and h.enabled and h.actor_kind='human'
   and z.mode='standing_permission' and z.own_records and 'create'=any(z.allowed_actions) and p_kind=any(z.record_kinds)
   and okb_private.authority_live(z.authorisation_id))
$$;

create or replace function okb_private.assert_request_scope(p jsonb,p_actor uuid) returns void
language plpgsql stable security definer set search_path=pg_catalog as $$
declare r okb.record; t record; l jsonb; sid uuid:=(p->>'scope_id')::uuid;
begin
 if not exists(select 1 from okb.scope where scope_id=sid and enabled) then
  raise exception 'Scope or record unavailable' using errcode='42501';
 end if;
 select * into r from okb.record where record_id=(p->>'record_id')::uuid;
 if found then
  if r.scope_id<>sid or r.kind<>p->>'kind' or not okb_private.scope_read_for(p_actor,sid,r.kind,r.record_id) then
   raise exception 'Scope or record unavailable' using errcode='42501';
  end if;
  if r.deleted_at is not null then raise exception 'The record was deleted' using errcode='23514'; end if;
 elsif not okb_private.scope_insert_for(p_actor,sid,p->>'kind') then
  raise exception 'Scope or record unavailable' using errcode='42501';
 end if;
 for l in select value from jsonb_array_elements(p->'links') loop
  select v.record_id,target_record.scope_id,target_record.kind,target_record.deleted_at into t from okb.record_version v join okb.record target_record using(record_id)
  where v.version_id=(l->>'target_version_id')::uuid;
  if not found or t.deleted_at is not null then raise exception 'Link target unavailable' using errcode='42501'; end if;
  if t.scope_id<>sid or not okb_private.scope_read_for(p_actor,sid,t.kind,t.record_id) then
   raise exception 'Link target unavailable' using errcode='42501';
  end if;
 end loop;
end $$;

create function okb_private.can_insert_record(p_scope uuid,p_kind text) returns boolean
language sql stable security definer set search_path=pg_catalog as $$
 select exists(select 1 from okb.scope where scope_id=p_scope and enabled)
 and okb_private.scope_insert_for((okb_private.current_actor()).actor_id,p_scope,p_kind)
$$;

create function okb_private.can_insert_version(p_record uuid,p_authorisation uuid) returns boolean
language sql stable security definer set search_path=pg_catalog as $$
 select exists(select 1 from okb.record r join okb.authorisation z on z.scope_id=r.scope_id
 where r.record_id=p_record and z.authorisation_id=p_authorisation
 and z.executor_actor_id=(okb_private.current_actor()).actor_id
 and okb_private.authority_live(z.authorisation_id) and okb_private.can_read_record(r.record_id))
$$;

create function okb_private.can_link(p_source uuid,p_target uuid) returns boolean
language sql stable security definer set search_path=pg_catalog as $$
 select exists(select 1 from okb.record_version sv join okb.record sr on sr.record_id=sv.record_id
 join okb.record_version tv on tv.version_id=p_target join okb.record tr on tr.record_id=tv.record_id
 where sv.version_id=p_source and sr.scope_id=tr.scope_id
 and okb_private.can_read_record(sr.record_id) and okb_private.can_read_record(tr.record_id))
$$;

create function okb_private.guard_actor_reference() returns trigger
language plpgsql security definer set search_path=pg_catalog as $$
begin
 if not exists(select 1 from okb.actor where actor_id=new.accountable_human_id and actor_kind='human') then
  raise exception 'Accountable actor must be human' using errcode='23514';
 end if;
 return new;
end $$;

create function okb_private.acting_actor()
returns okb.actor language plpgsql stable security definer set search_path=pg_catalog as $$
declare a okb.actor; named text;
begin
 named:=nullif(current_setting('okb.provisioning_actor',true),'');
 if named is not null and okb_private.request_auth_uid() is null
    and pg_has_role(session_user,'okb_owner','MEMBER') then
  select x.* into a from okb.actor x join okb.actor h on h.actor_id=x.accountable_human_id
  where x.actor_id=named::uuid and x.enabled and x.authority_class='administrator' and h.enabled and h.actor_kind='human';
  if not found then raise exception 'Enabled administrator approver required' using errcode='42501'; end if;
  return a;
 end if;
 return okb_private.current_actor();
end $$;

-- An actor's name, by id: the reads name an actor's accountable person with it.
create function okb_private.actor_name(p_actor uuid) returns text
language sql stable security definer set search_path=pg_catalog as $$
 select display_name from okb.actor where actor_id=p_actor
$$;

-- The record a deletion in this transaction is emptying; set only by okb_private.erase_record.
create function okb_private.deleting_record() returns uuid
language sql stable set search_path=pg_catalog as $$
 select nullif(current_setting('okb.deleting_record',true),'')::uuid
$$;

-- Whether an approval request carries a record's content: a save of the record itself, or a save
-- whose links point at one of its versions. A deletion request carries none.
create function okb_private.carries_record(p jsonb, p_record uuid) returns boolean
language sql stable security definer set search_path=pg_catalog as $$
 select p->>'operation' is null and (p->>'record_id'=p_record::text
  or exists(select 1 from jsonb_array_elements(case when jsonb_typeof(p->'links')='array' then p->'links' else '[]'::jsonb end) l
   join okb.record_version v on v.version_id::text=l->>'target_version_id' where v.record_id=p_record))
$$;

-- An approval request with a record's content removed: all of it, for a save of the record
-- itself; otherwise the note and locator of each link to one of its versions.
create function okb_private.erased_request(p jsonb, p_record uuid) returns jsonb
language sql stable security definer set search_path=pg_catalog as $$
 select case when p->>'record_id'=p_record::text then '{}'::jsonb
  else jsonb_set(p,'{links}',coalesce((select jsonb_agg(
    case when exists(select 1 from okb.record_version v where v.version_id::text=x.l->>'target_version_id' and v.record_id=p_record)
     then x.l||(case when x.l->>'note' is not null then '{"note":"Deleted"}'::jsonb else '{}'::jsonb end)
         ||(case when x.l->>'locator' is not null then '{"locator":"Deleted"}'::jsonb else '{}'::jsonb end)
     else x.l end order by x.n)
   from jsonb_array_elements(p->'links') with ordinality as x(l,n)),'[]'::jsonb)) end
$$;

-- What deleting a record would empty, and the records whose latest version links to it. Seen
-- whole, whatever the caller may read, so an approval and its deletion compare the same list.
create function okb_private.deletion_facts(p_record uuid) returns jsonb
language sql stable security definer set search_path=pg_catalog as $$
 with mine as (select version_id from okb.record_version where record_id=p_record),
 latest as (select distinct on (record_id) record_id,version_id from okb.record_version where record_id<>p_record order by record_id,change_no desc)
 select jsonb_build_object(
  'versions',(select count(*) from mine),
  'links',(select count(*) from okb.version_link l where l.source_version_id in (select version_id from mine) or l.target_version_id in (select version_id from mine)),
  'approvals',(select count(*) from okb.authorisation z where z.mode='explicit_approval' and okb_private.carries_record(z.request_payload,p_record)),
  'dependents',coalesce((select jsonb_agg(d.record_id order by d.record_id) from (select distinct q.record_id from latest q
    join okb.version_link l on l.source_version_id=q.version_id where l.target_version_id in (select version_id from mine)) d),'[]'::jsonb))
$$;

-- An activity state by its current name: versions saved by an older build carry planned,
-- active and on_hold, which are pending, in_progress and paused.
create function okb_private.activity_state(p_state text) returns text
language sql immutable set search_path=pg_catalog as $$
 select case p_state when 'planned' then 'pending' when 'active' then 'in_progress' when 'on_hold' then 'paused' else p_state end
$$;

-- The records the current actor may read, each checked once, as can_read_record checks it.
create or replace function okb_private.readable_records() returns setof uuid
language sql stable security definer set search_path=pg_catalog as $$
 select r.record_id from okb.record r, lateral (select (okb_private.current_actor()).actor_id) a
 where okb_private.scope_read_for(a.actor_id,r.scope_id,r.kind,r.record_id)
$$;

-- Whether p_record is reached from p_targets along each record's latest links of p_relation.
create or replace function okb_private.activity_loop(p_record uuid, p_relation text, p_targets uuid[]) returns boolean
language sql stable security definer set search_path=pg_catalog as $$
 with recursive walk(record_id) as (
  select unnest(p_targets)
  union
  select t.record_id from walk w
   cross join lateral (select v.version_id from okb.record_version v where v.record_id=w.record_id order by v.change_no desc limit 1) lv
   join okb.version_link l on l.source_version_id=lv.version_id and l.relation=p_relation
   join okb.record_version t on t.version_id=l.target_version_id
   where w.record_id<>p_record)
 select exists(select 1 from walk where record_id=p_record)
$$;

-- The finish order breaks an activity save p would leave, both ways: the activity finishing before a
-- child, or a deliverable it waits on, and its parent, or an activity waiting on it as a deliverable,
-- finishing before it. A finish is the forecast finish, or the baseline finish where the forecast is
-- null. A cancelled activity, and one with no finish, is left out. The save's own links name its
-- parent and deliverables; each other record is read at its latest version.
create or replace function okb_private.finish_order_problems(p jsonb) returns text[]
language sql stable security definer set search_path=pg_catalog set "TimeZone" to 'UTC' as $$
 with me as (
  select (p->>'record_id')::uuid rid, p->>'title' title, p->'payload' payload,
   coalesce(p->'payload'->>'forecast_finish_at',p->'payload'->>'baseline_finish_at')::timestamptz fin
  where p->>'kind'='activity' and okb_private.activity_state(p->'payload'->>'state')<>'cancelled'
   and coalesce(p->'payload'->>'forecast_finish_at',p->'payload'->>'baseline_finish_at') is not null
 ), other as (
  -- Each other activity's latest version, with the relation that joins it to this one: child, parent,
  -- deliverable (this one waits on it) or waiter (it waits on this one, a deliverable).
  select 'child' way, cv.* from me join okb.record_version tv on tv.record_id=me.rid
   join okb.version_link l on l.target_version_id=tv.version_id and l.relation='parent'
   join okb.record_version cv on cv.version_id=l.source_version_id
  union all
  select 'waiter', cv.* from me join okb.record_version tv on tv.record_id=me.rid
   join okb.version_link l on l.target_version_id=tv.version_id and l.relation='depends_on'
   join okb.record_version cv on cv.version_id=l.source_version_id
   where me.payload->>'task_type'='deliverable'
  union all
  select case z->>'relation' when 'parent' then 'parent' else 'deliverable' end, lv.*
   from me cross join jsonb_array_elements(p->'links') z
   join okb.record_version t on t.version_id=(z->>'target_version_id')::uuid
   cross join lateral (select v.* from okb.record_version v where v.record_id=t.record_id order by v.change_no desc limit 1) lv
   where z->>'relation' in ('parent','depends_on')
 ), live as (
  select distinct o.way, o.record_id, o.title, o.payload,
   coalesce(o.payload->>'forecast_finish_at',o.payload->>'baseline_finish_at')::timestamptz fin,
   exists(select 1 from okb.version_link ol where ol.source_version_id=o.version_id and ol.relation='parent') has_parent
  from other o join okb.record r on r.record_id=o.record_id
  where r.kind='activity' and r.deleted_at is null and o.record_id<>(p->>'record_id')::uuid
   and not exists(select 1 from okb.record_version n where n.record_id=o.record_id and n.change_no>o.change_no)
   and okb_private.activity_state(o.payload->>'state')<>'cancelled'
   and coalesce(o.payload->>'forecast_finish_at',o.payload->>'baseline_finish_at') is not null
   and (o.way<>'deliverable' or o.payload->>'task_type'='deliverable')
 ), pair as (
  -- The earlier activity, and the later one it contains or waits on.
  select case when l.way in ('child','deliverable') then m.title else l.title end early_title,
   case when l.way in ('child','deliverable') then m.fin else l.fin end early_fin,
   case when l.way in ('child','deliverable') then l.payload else m.payload end late_payload,
   case when l.way in ('child','deliverable') then l.title else m.title end late_title,
   case when l.way in ('child','deliverable') then l.fin else m.fin end late_fin,
   l.way in ('deliverable','waiter') waits,
   case when l.way='child' then exists(select 1 from jsonb_array_elements(p->'links') z where z->>'relation'='parent') else l.has_parent end early_has_parent
  from me m cross join live l
 )
 -- A plan under a plan with no parent is a sprint; one deeper is a plan. A time carries its year
 -- when the other falls in another year.
 select coalesce(array_agg(format('%s finishes %s, before its %s %s, which finishes %s',early_title,
   to_char(early_fin at time zone 'Europe/London',f),
   case when waits then 'deliverable' when late_payload->>'task_type' in ('deliverable','blocker') then late_payload->>'task_type'
    when late_payload->>'activity_kind'='plan' then case when early_has_parent then 'plan' else 'sprint' end else 'task' end,
   coalesce(nullif(btrim(late_payload->>'index'),''),late_title),
   to_char(late_fin at time zone 'Europe/London',f)) order by early_title,late_fin,late_title),'{}')
 from pair cross join lateral (select case when extract(year from early_fin at time zone 'Europe/London')<>extract(year from late_fin at time zone 'Europe/London')
   then 'FMDD Mon YYYY HH24:MI' else 'FMDD Mon HH24:MI' end f) fmt
 where early_fin<late_fin
$$;


-- The versions saved from p_from until p_to whose record the current actor may read, with each
-- record's kind and scope.
create or replace function okb_private.audit_versions(p_from timestamptz, p_to timestamptz)
returns table(recorded_at timestamptz, version_id uuid, record_id uuid, title text, change_reason text, executor_actor_id uuid,
 version_number integer, authorisation_id uuid, accountable_human_id uuid, kind text, scope_id uuid)
language sql stable security definer set search_path=pg_catalog as $$
 select v.recorded_at,v.version_id,v.record_id,v.title,v.change_reason,v.executor_actor_id,v.version_number,v.authorisation_id,v.accountable_human_id,r.kind,r.scope_id
 from okb.record_version v join okb.record r on r.record_id=v.record_id
 where v.recorded_at>=p_from and v.recorded_at<p_to and r.record_id in (select okb_private.readable_records())
$$;
revoke all on function okb_private.readable_records(), okb_private.activity_loop(uuid,text,uuid[]),
 okb_private.finish_order_problems(jsonb), okb_private.audit_versions(timestamptz,timestamptz) from public, anon, authenticated;
grant execute on function okb_private.readable_records(), okb_private.audit_versions(timestamptz,timestamptz) to okb_owner, okb_reader;
grant execute on function okb_private.activity_loop(uuid,text,uuid[]), okb_private.finish_order_problems(jsonb) to okb_owner, okb_writer;

grant execute on function okb_private.current_actor(), okb_private.authority_live(uuid),
 okb_private.can_read_record(uuid), okb_private.guard_actor_reference(),
 okb_private.scope_read_for(uuid,uuid,text,uuid), okb_private.assert_request_scope(jsonb,uuid),
 okb_private.can_read_scope(uuid), okb_private.can_insert_record(uuid,text),
 okb_private.can_see_scope(uuid), okb_private.is_own_record(uuid,uuid), okb_private.scope_insert_for(uuid,uuid,text),
 okb_private.can_insert_version(uuid,uuid), okb_private.can_link(uuid,uuid),
 okb_private.deleting_record(), okb_private.deletion_facts(uuid), okb_private.actor_name(uuid),
 okb_private.carries_record(jsonb,uuid), okb_private.erased_request(jsonb,uuid),
 okb_private.activity_state(text)
 to okb_owner, okb_writer, okb_reader;
revoke all on function okb_private.acting_actor() from public, anon, authenticated;
grant execute on function okb_private.acting_actor() to okb_owner, okb_writer, okb_reader;
reset role;

-- 4c. Owned by okb_owner: the write check, row holds and trigger guards.
set role okb_owner;

-- Every write runs at READ COMMITTED. Writes run side by side.
create function okb_private.lock_writes() returns void
language plpgsql volatile set search_path=pg_catalog as $$
begin
 if current_setting('transaction_isolation')<>'read committed' then
  raise exception 'OKB writes require READ COMMITTED' using errcode='25001';
 end if;
end $$;

grant execute on function okb_private.lock_writes() to okb_writer;

-- Holds the records p_records, in record id order, until the transaction ends: shared for a save,
-- which several saves hold at once, or exclusive for a deletion or a move.
create function okb_private.hold_records(p_records uuid[], p_exclusive boolean) returns void
language plpgsql volatile security definer set search_path=pg_catalog as $$
begin
 if p_exclusive then
  perform 1 from okb.record where record_id=any(p_records) order by record_id for update;
 else
  perform 1 from okb.record where record_id=any(p_records) order by record_id for share;
 end if;
end $$;

-- Holds an exact approval until the transaction ends, so it is used once. A standing grant is not held.
create function okb_private.hold_approval(p_authorisation_id uuid) returns void
language plpgsql volatile security definer set search_path=pg_catalog as $$
begin
 perform 1 from okb.authorisation where authorisation_id=p_authorisation_id and mode='explicit_approval' for update;
end $$;

revoke all on function okb_private.hold_records(uuid[],boolean), okb_private.hold_approval(uuid) from public, anon, authenticated;
grant execute on function okb_private.hold_records(uuid[],boolean), okb_private.hold_approval(uuid) to okb_writer;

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

create function okb_private.guard_version() returns trigger
language plpgsql set search_path=pg_catalog as $$
begin
 -- A deletion empties its record's versions and marks the record deleted; nothing else changes.
 if tg_op='UPDATE' and current_user='okb_owner' and new.record_id=okb_private.deleting_record() then
  if tg_table_name='record' and to_jsonb(old)->>'deleted_at' is null and to_jsonb(new)->>'deleted_at' is not null
   and (to_jsonb(new)-'deleted_at')=(to_jsonb(old)-'deleted_at') then return new; end if;
  if tg_table_name='record_version' and (to_jsonb(new)-array['title','change_reason','payload'])=(to_jsonb(old)-array['title','change_reason','payload'])
   and to_jsonb(new)->>'title'='Deleted' and to_jsonb(new)->>'change_reason'='Deleted' and to_jsonb(new)->'payload'='{}'::jsonb then return new; end if;
 end if;
 -- A move changes only its records' scope.
 if tg_op='UPDATE' and current_user='okb_owner' and tg_table_name='record' and new.record_id=any(okb_private.moving_records())
  and (to_jsonb(new)-'scope_id')=(to_jsonb(old)-'scope_id') then return new; end if;
 if tg_op<>'INSERT' then raise exception 'Saved versions and record identities are immutable' using errcode='23514'; end if;
 if current_user<>'okb_writer' then raise exception 'Use okb_save_version' using errcode='42501'; end if;
 if tg_table_name='record_version' and exists(select 1 from okb.record where record_id=new.record_id and deleted_at is not null) then
  raise exception 'The record was deleted' using errcode='23514';
 end if;
 return new;
end $$;

create function okb_private.guard_version_link() returns trigger
language plpgsql set search_path=pg_catalog as $$
begin
 -- A deletion empties the text of every link from or to its record's versions.
 if tg_op='UPDATE' and current_user='okb_owner' and okb_private.deleting_record() is not null
  and exists(select 1 from okb.record_version v where v.record_id=okb_private.deleting_record() and v.version_id in (old.source_version_id,old.target_version_id))
  and (to_jsonb(new)-array['locator','note'])=(to_jsonb(old)-array['locator','note'])
  and new.locator is not distinct from (case when old.locator is null then null else 'Deleted '||old.link_id end)
  and new.note is not distinct from (case when old.note is null then null else 'Deleted' end) then
  return new;
 end if;
 if tg_op<>'INSERT' then raise exception 'Saved links are immutable' using errcode='23514'; end if;
 if current_user<>'okb_writer' or new.source_version_id::text is distinct from current_setting('okb.saving_version',true) then
  raise exception 'Links must be inserted by the save creating their source version' using errcode='42501';
 end if;
 return new;
end $$;

CREATE OR REPLACE FUNCTION okb_private.guard_authorisation()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog'
AS $function$
declare a okb.actor;
begin
 -- Deleting an empty scope deletes its grants and approvals, only from okb_private.delete_scope.
 if tg_op='DELETE' and current_user='okb_owner' and old.scope_id=okb_private.deleting_scope() then return old; end if;
 -- A deletion empties the approval requests that carried its record's content.
 if tg_op='UPDATE' and current_user='okb_owner' and okb_private.deleting_record() is not null then
  if old.mode='explicit_approval' and okb_private.carries_record(old.request_payload,okb_private.deleting_record())
   and (to_jsonb(new)-array['request_payload','reason'])=(to_jsonb(old)-array['request_payload','reason'])
   and new.request_payload=okb_private.erased_request(old.request_payload,okb_private.deleting_record())
   and new.reason=(case when old.request_payload->>'record_id'=okb_private.deleting_record()::text then 'Deleted' else old.reason end) then
   return new;
  end if;
  raise exception 'A deletion empties only the approvals that carry its record' using errcode='42501';
 end if;
 if current_user<>'okb_writer' then raise exception 'Use authority functions' using errcode='42501'; end if;
 a:=okb_private.acting_actor();
 if tg_op='DELETE' then raise exception 'Authorisations are retained' using errcode='23514'; end if;
 if tg_op='INSERT' then
  if a.authority_class<>'administrator' or new.issued_by_actor_id<>a.actor_id then raise exception 'Administrator issuer required' using errcode='42501'; end if;
  if not exists(select 1 from okb.actor e join okb.actor h on h.actor_id=e.accountable_human_id
   where e.actor_id=new.executor_actor_id and h.actor_id=new.accountable_human_id and h.actor_kind='human' and e.enabled and h.enabled) then
   raise exception 'Invalid executor or accountable human' using errcode='23514';
  end if;
  if new.expires_at is null and new.mode='explicit_approval' then
   raise exception 'Exact approval requires expiry' using errcode='23514';
  end if;
  return new;
 end if;
 if (to_jsonb(new)-array['revoked_at','revoked_by_actor_id','revocation_reason','consumed_version_id','consumed_deletion_id'])
   is distinct from (to_jsonb(old)-array['revoked_at','revoked_by_actor_id','revocation_reason','consumed_version_id','consumed_deletion_id']) then
  raise exception 'Authority scope is immutable; revoke and issue another grant' using errcode='23514';
 end if;
 if row(new.revoked_at,new.revoked_by_actor_id,new.revocation_reason) is distinct from row(old.revoked_at,old.revoked_by_actor_id,old.revocation_reason) then
  if a.authority_class<>'administrator' or old.revoked_at is not null or new.revoked_at is null or new.revoked_by_actor_id<>a.actor_id then
   raise exception 'Invalid revocation' using errcode='42501';
  end if;
 end if;
 if new.consumed_version_id is distinct from old.consumed_version_id then
  if old.consumed_version_id is not null or new.consumed_version_id is null or old.mode<>'explicit_approval'
    or new.executor_actor_id<>a.actor_id or not okb_private.authority_live(new.authorisation_id)
    or not exists(select 1 from okb.record_version where version_id=new.consumed_version_id and authorisation_id=new.authorisation_id and executor_actor_id=a.actor_id) then
   raise exception 'Invalid approval consumption' using errcode='42501';
  end if;
 end if;
 if new.consumed_deletion_id is distinct from old.consumed_deletion_id then
  if old.consumed_deletion_id is not null or old.consumed_version_id is not null or new.consumed_deletion_id is null or old.mode<>'explicit_approval'
    or new.executor_actor_id<>a.actor_id or not okb_private.authority_live(new.authorisation_id)
    or not exists(select 1 from okb.record_deletion where deletion_id=new.consumed_deletion_id and authorisation_id=new.authorisation_id and executor_actor_id=a.actor_id) then
   raise exception 'Invalid approval consumption' using errcode='42501';
  end if;
 end if;
 return new;
end $function$
;

create function okb_private.guard_scope() returns trigger language plpgsql set search_path=pg_catalog as $$
begin
 perform okb_private.lock_writes();
 if tg_op='DELETE' then
  if current_user='okb_owner' and old.scope_id=okb_private.deleting_scope() then return old; end if;
  raise exception 'Disable scopes; delete only an empty one, with okb_delete_scope' using errcode='23514';
 end if;
 if tg_op='UPDATE' and row(new.scope_id,new.code,new.created_by,new.created_at,new.created_reason) is distinct from row(old.scope_id,old.code,old.created_by,old.created_at,old.created_reason) then
  raise exception 'Scope identity is fixed' using errcode='23514';
 end if;
 return new;
end $$;

create function okb_private.log_actor_change()
returns trigger language plpgsql security definer set search_path=pg_catalog as $$
declare prior jsonb; approver uuid;
begin
 -- The guard has already refused a change with no approver, other than the first administrator.
 approver := coalesce(nullif(current_setting('okb.provisioning_actor',true),'')::uuid, new.actor_id);
 prior := case when tg_op='INSERT' then '{}'::jsonb else to_jsonb(old) end;
 insert into okb.actor_change(actor_id,field,old_value,new_value,changed_by_actor_id)
 select new.actor_id,v.key,prior->v.key,v.value,approver from jsonb_each(to_jsonb(new)) v
 where tg_op='INSERT' or (prior->v.key) is distinct from v.value;
 return new;
end $$;

create function okb_private.guard_actor_change_log()
returns trigger language plpgsql set search_path=pg_catalog as $$
begin
 if tg_op<>'INSERT' then raise exception 'Actor change history is append-only' using errcode='23514'; end if;
 if current_user<>'okb_owner' or pg_trigger_depth()<2 then
  raise exception 'Actor change history is written only by the actor trigger' using errcode='42501';
 end if;
 return new;
end $$;

revoke all on function okb_private.log_actor_change(), okb_private.guard_actor_change_log() from public, anon, authenticated;

-- After any actor update, at least one approver must remain: an enabled administrator whose
-- accountable person is an enabled human. Otherwise no change could ever be approved again.
create function okb_private.guard_approver_remains()
returns trigger language plpgsql set search_path=pg_catalog as $$
begin
 if not exists(select 1 from okb.actor x join okb.actor h on h.actor_id=x.accountable_human_id
   where x.enabled and x.authority_class='administrator' and h.enabled and h.actor_kind='human') then
  raise exception 'At least one enabled administrator must remain' using errcode='23514';
 end if;
 return null;
end $$;
revoke all on function okb_private.guard_approver_remains() from public, anon, authenticated;

-- Actor provisioning, for the administrator login only. Each change is attributed to its approver.
create function okb_private.provision_first_administrator(p_auth_user_id uuid, p_display_name text)
returns uuid language plpgsql security definer set search_path=pg_catalog as $$
declare id uuid:=gen_random_uuid();
begin
 if okb_private.request_auth_uid() is not null or not pg_has_role(session_user,'okb_owner','MEMBER') then
  raise exception 'Provisioning requires the administrator login without an Auth identity' using errcode='42501';
 end if;
 if p_auth_user_id is null then raise exception 'Auth user id required' using errcode='22023'; end if;
 perform set_config('okb.provisioning_actor','',true);
 insert into okb.actor(actor_id,auth_user_id,display_name,actor_kind,accountable_human_id,authority_class,requires_human_approval,enabled)
 values(id,p_auth_user_id,p_display_name,'human',id,'administrator',false,true);
 return id;
end $$;

create function okb_private.provision_actor(p_approver_actor_id uuid, p_auth_user_id uuid, p_display_name text,
 p_actor_kind text, p_accountable_human_id uuid, p_authority_class text, p_requires_human_approval boolean)
returns uuid language plpgsql security definer set search_path=pg_catalog as $$
declare id uuid:=gen_random_uuid(); previous_actor text;
begin
 if okb_private.request_auth_uid() is not null or not pg_has_role(session_user,'okb_owner','MEMBER') then
  raise exception 'Provisioning requires the administrator login without an Auth identity' using errcode='42501';
 end if;
 if p_approver_actor_id is null then raise exception 'Administrator approver required' using errcode='22023'; end if;
 if p_auth_user_id is null then raise exception 'Auth user id required' using errcode='22023'; end if;
 previous_actor:=current_setting('okb.provisioning_actor',true);
 perform set_config('okb.provisioning_actor',p_approver_actor_id::text,true);
 -- A person is accountable to themselves.
 insert into okb.actor(actor_id,auth_user_id,display_name,actor_kind,accountable_human_id,authority_class,requires_human_approval,enabled)
 values(id,p_auth_user_id,p_display_name,p_actor_kind,case when p_actor_kind='human' then id else p_accountable_human_id end,
  p_authority_class,coalesce(p_requires_human_approval,false),true);
 perform set_config('okb.provisioning_actor',coalesce(previous_actor,''),true);
 return id;
exception when others then
 perform set_config('okb.provisioning_actor',coalesce(previous_actor,''),true);
 raise;
end $$;

create function okb_private.provision_actor_enabled(p_approver_actor_id uuid, p_actor_id uuid, p_enabled boolean)
returns void language plpgsql security definer set search_path=pg_catalog as $$
declare previous_actor text;
begin
 if okb_private.request_auth_uid() is not null or not pg_has_role(session_user,'okb_owner','MEMBER') then
  raise exception 'Provisioning requires the administrator login without an Auth identity' using errcode='42501';
 end if;
 if p_approver_actor_id is null then raise exception 'Administrator approver required' using errcode='22023'; end if;
 previous_actor:=current_setting('okb.provisioning_actor',true);
 perform set_config('okb.provisioning_actor',p_approver_actor_id::text,true);
 update okb.actor set enabled=p_enabled where actor_id=p_actor_id;
 if not found then raise exception 'Actor unavailable' using errcode='22023'; end if;
 perform set_config('okb.provisioning_actor',coalesce(previous_actor,''),true);
exception when others then
 perform set_config('okb.provisioning_actor',coalesce(previous_actor,''),true);
 raise;
end $$;

revoke all on function okb_private.provision_first_administrator(uuid,text),
 okb_private.provision_actor(uuid,uuid,text,text,uuid,text,boolean),
 okb_private.provision_actor_enabled(uuid,uuid,boolean) from public, anon, authenticated;
grant execute on function okb_private.provision_first_administrator(uuid,text),
 okb_private.provision_actor(uuid,uuid,text,text,uuid,text,boolean),
 okb_private.provision_actor_enabled(uuid,uuid,boolean) to okb_owner;
-- The deletion log takes a row only from erase_record, for the record it is emptying.
create function okb_private.guard_record_deletion() returns trigger
language plpgsql set search_path=pg_catalog as $$
begin
 if tg_op='INSERT' and current_user='okb_owner' then
  if new.record_id=okb_private.deleting_record() then return new; end if;
 end if;
 raise exception 'Record deletions are append-only; use okb_delete_record' using errcode='23514';
end $$;

-- Empties a record's content: each version's title, reason and payload, the text of each link
-- from or to it, and what each approval request carried of it, then logs the deletion with a
-- SHA-256 of what was removed. okb_delete_record calls it after every check.
create function okb_private.erase_record(p_request jsonb, p_authorisation uuid, p_executor uuid, p_human uuid)
returns okb.record_deletion
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare rid uuid:=(p_request->>'record_id')::uuid; r okb.record; d okb.record_deletion; fp text; nv integer; nl integer; na integer;
begin
 select * into r from okb.record where record_id=rid for update;
 if not found or r.deleted_at is not null then raise exception 'The record was deleted' using errcode='23514'; end if;
 perform set_config('okb.deleting_record',rid::text,true);
 select encode(sha256(convert_to(jsonb_build_object('format',1,'record',rid,
  'versions',coalesce((select jsonb_agg(jsonb_build_object('version_id',v.version_id,'title',v.title,'change_reason',v.change_reason,'payload',v.payload) order by v.version_number)
    from okb.record_version v where v.record_id=rid),'[]'::jsonb),
  'links',coalesce((select jsonb_agg(jsonb_build_object('link_id',l.link_id,'locator',l.locator,'note',l.note) order by l.link_id)
    from okb.version_link l where exists(select 1 from okb.record_version v where v.record_id=rid and v.version_id in (l.source_version_id,l.target_version_id))),'[]'::jsonb),
  'approvals',coalesce((select jsonb_agg(jsonb_build_object('authorisation_id',z.authorisation_id,'request_payload',z.request_payload,'reason',z.reason) order by z.authorisation_id)
    from okb.authorisation z where z.mode='explicit_approval' and okb_private.carries_record(z.request_payload,rid)),'[]'::jsonb))::text,'UTF8')),'hex')
 into fp;
 update okb.record_version set title='Deleted',change_reason='Deleted',payload='{}'::jsonb where record_id=rid;
 get diagnostics nv=row_count;
 update okb.version_link l set locator=case when l.locator is null then null else 'Deleted '||l.link_id end,
  note=case when l.note is null then null else 'Deleted' end
 where exists(select 1 from okb.record_version v where v.record_id=rid and v.version_id in (l.source_version_id,l.target_version_id));
 get diagnostics nl=row_count;
 update okb.authorisation set request_payload=okb_private.erased_request(request_payload,rid),
  reason=(case when request_payload->>'record_id'=rid::text then 'Deleted' else reason end)
 where mode='explicit_approval' and okb_private.carries_record(request_payload,rid);
 get diagnostics na=row_count;
 update okb.record set deleted_at=clock_timestamp() where record_id=rid;
 insert into okb.record_deletion(request_id,record_id,kind,scope_id,executor_actor_id,accountable_human_id,authorisation_id,reason,
  versions_emptied,links_emptied,approvals_emptied,content_sha256)
 values((p_request->>'request_id')::uuid,rid,r.kind,r.scope_id,p_executor,p_human,p_authorisation,p_request->>'reason',nv,nl,na,fp) returning * into d;
 perform set_config('okb.deleting_record','',true);
 return d;
end $$;
revoke all on function okb_private.erase_record(jsonb,uuid,uuid,uuid) from public, anon, authenticated;
grant execute on function okb_private.erase_record(jsonb,uuid,uuid,uuid) to okb_writer;

reset role;

-- 4d. Owned by okb_writer: request validation, public write functions, provisioning.
set role okb_writer;

create function okb_private.require_object(p jsonb,required text[],optional text[] default array[]::text[]) returns void
language plpgsql immutable set search_path=pg_catalog as $$
begin
 if jsonb_typeof(p) is distinct from 'object' then raise exception 'Expected JSON object' using errcode='22023'; end if;
 if not p ?& required or exists(select 1 from jsonb_object_keys(p) k where not k=any(required||optional)) then
  raise exception 'Missing or unknown JSON fields' using errcode='22023';
 end if;
end $$;
create function okb_private.require_text(p jsonb,k text,nullable boolean default false,max_length integer default 4000,nonblank boolean default false) returns void
language plpgsql immutable set search_path=pg_catalog as $$
begin
 if nullable and p->k='null'::jsonb then return; end if;
 if jsonb_typeof(p->k) is distinct from 'string' or length(p->>k)>max_length or (nonblank and length(btrim(p->>k))=0) then
  raise exception 'Invalid text field: %',k using errcode='22023';
 end if;
end $$;
create function okb_private.require_array(p jsonb,k text,max_items integer) returns void
language plpgsql immutable set search_path=pg_catalog as $$
begin
 if jsonb_typeof(p->k) is distinct from 'array' then raise exception 'Expected array: %',k using errcode='22023'; end if;
 if jsonb_array_length(p->k)>max_items then raise exception 'Too many items: %',k using errcode='22023'; end if;
end $$;
create function okb_private.iso_time(p jsonb,k text) returns timestamptz
language plpgsql stable set search_path=pg_catalog set timezone='UTC' set datestyle='ISO,YMD' as $$
declare t timestamptz;
begin
 if p->k='null'::jsonb then return null; end if;
 perform okb_private.require_text(p,k,false,40,true);
 if (p->>k) !~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,6})?(Z|[+-]\d{2}:\d{2})$' then
  raise exception 'Timestamp must be ISO 8601 with timezone: %',k using errcode='22023';
 end if;
 t:=(p->>k)::timestamptz;
 if not isfinite(t) then raise exception 'Finite timestamp required' using errcode='22023'; end if;
 return t;
end $$;
-- A link or plain words, in the field p_field. A link starts https://, in any case, and has no ? part and
-- no name or password before its host. A value starting with another scheme and :// is refused. Plain
-- words, such as a name with a time or a file's name, start with neither / nor \ and hold no .. path
-- segment.
create function okb_private.validate_reference(p_field text, p text) returns void
language plpgsql immutable set search_path=pg_catalog as $$
declare host text;
begin
 if p is null then return; end if;
 if length(p) not between 1 and 2000 or p ~ '[[:cntrl:]]' then
  raise exception '%: a reference is one line of 1 to 2000 characters',p_field using errcode='22023';
 end if;
 if p ~* '^https://' then
  if position('?' in p)>0 then raise exception '%: a link has no ? part',p_field using errcode='22023'; end if;
  host:=substring(p from '^[Hh][Tt][Tt][Pp][Ss]://([^/#]*)');
  if position('@' in host)>0 then raise exception '%: a link has no name or password before its host',p_field using errcode='22023'; end if;
  if host !~ '^[A-Za-z0-9.-]+(:443)?$' then
   raise exception '%: a link''s host is letters, digits, dots and hyphens, with port 443 at most',p_field using errcode='22023';
  end if;
 elsif p ~ '^[A-Za-z][A-Za-z0-9+.-]*://' then
  raise exception '%: a link starts https://',p_field using errcode='22023';
 elsif p ~ '^[/\\]' then
  raise exception '%: plain words start with neither / nor \',p_field using errcode='22023';
 elsif p ~ '(^|[/\\])\.\.([/\\]|$)' then
  raise exception '%: plain words hold no .. path segment',p_field using errcode='22023';
 end if;
end $$;
-- The check with no field's name, for a caller that names none.
create or replace function okb_private.validate_reference(p text) returns void
language sql immutable set search_path=pg_catalog as $$
 select okb_private.validate_reference('reference',p)
$$;
create function okb_private.canonical_request_hash(p jsonb,executor_id uuid,human_id uuid) returns text
language sql immutable set search_path=pg_catalog as $$
 select encode(sha256(convert_to(jsonb_build_object('format',1,'request',p,'executor',executor_id,'human',human_id)::text,'UTF8')),'hex')
$$;

CREATE OR REPLACE FUNCTION okb_private.validate_shape(p jsonb)
 RETURNS void
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'pg_catalog'
 SET "TimeZone" TO 'UTC'
 SET "DateStyle" TO 'ISO,YMD'
AS $function$
declare b jsonb; x jsonb; k text; g jsonb; dt date;
begin
 perform okb_private.require_object(p,array['request_id','record_id','scope_id','kind','expected_previous_version_id','title','payload','links','reason']);
 if octet_length(p::text)>262144 then raise exception 'Save request exceeds 256 KiB' using errcode='22023'; end if;
 foreach k in array array['request_id','record_id','scope_id'] loop
  perform okb_private.require_text(p,k,false,36,true); perform (p->>k)::uuid;
 end loop;
 perform okb_private.require_text(p,'expected_previous_version_id',true,36,true);
 if p->>'expected_previous_version_id' is not null then perform (p->>'expected_previous_version_id')::uuid; end if;
 perform okb_private.require_text(p,'title',false,500,true);
 perform okb_private.require_text(p,'reason',false,4000,true);
 perform okb_private.require_text(p,'kind',false,20,true);
 perform okb_private.require_array(p,'links',200);
 for x in select value from jsonb_array_elements(p->'links') loop
  perform okb_private.require_object(x,array['target_version_id','relation'],array['locator','note']);
  perform okb_private.require_text(x,'target_version_id',false,36,true); perform (x->>'target_version_id')::uuid;
  if coalesce(x->>'relation','') not in ('supports','describes','parent','depends_on') then raise exception 'Invalid link relation' using errcode='22023'; end if;
  if x ? 'locator' then perform okb_private.require_text(x,'locator',true,2000); end if;
  if x ? 'note' then perform okb_private.require_text(x,'note',true,4000); end if;
 end loop;
 b:=p->'payload';
 case p->>'kind'
 when 'activity' then
  perform okb_private.require_object(b,array['activity_kind','description','completion_requirements','state','baseline_start_at','baseline_finish_at','forecast_start_at','forecast_finish_at','blockers','external_references','completion_note'],array['owner_actor_id','owner_label','index','task_type','assignee_actor_id']);
  if coalesce(b->>'activity_kind','') not in ('plan','task') then raise exception 'Invalid activity kind or state' using errcode='22023'; end if;
  if b ? 'assignee_actor_id' and b->'assignee_actor_id'<>'null'::jsonb then
   if b->>'activity_kind'<>'task' then raise exception 'Only a task has an assignee' using errcode='22023'; end if;
   perform okb_private.require_text(b,'assignee_actor_id',false,36,true); perform (b->>'assignee_actor_id')::uuid;
  end if;
  if b ? 'owner_actor_id' and b->'owner_actor_id'<>'null'::jsonb then
   perform okb_private.require_text(b,'owner_actor_id',false,36,true); perform (b->>'owner_actor_id')::uuid;
  end if;
  if b ? 'index' then
   perform okb_private.require_text(b,'index',false,20,true);
   if (b->>'index') ~ '[[:cntrl:]]' then raise exception 'An activity index is one line' using errcode='22023'; end if;
  end if;
  if b ? 'task_type' then
   if b->>'activity_kind'<>'task' then raise exception 'Only a task has a task type' using errcode='22023'; end if;
   if coalesce(b->>'task_type','') not in ('work','deliverable','blocker') then raise exception 'Task types are work, deliverable and blocker' using errcode='22023'; end if;
  end if;
  if coalesce(b->>'state','') not in ('pending','in_progress','paused','completed','cancelled') then
   raise exception 'Activity states are pending, in_progress, paused, completed and cancelled' using errcode='22023';
  end if;
  foreach k in array array['description','completion_requirements','completion_note'] loop perform okb_private.require_text(b,k); end loop;
  if b ? 'owner_label' then perform okb_private.require_text(b,'owner_label',true,200); end if;
  foreach k in array array['baseline_start_at','baseline_finish_at','forecast_start_at','forecast_finish_at'] loop perform okb_private.iso_time(b,k); end loop;
  if okb_private.iso_time(b,'baseline_start_at')>okb_private.iso_time(b,'baseline_finish_at') or
     okb_private.iso_time(b,'forecast_start_at')>okb_private.iso_time(b,'forecast_finish_at') then
   raise exception 'Start must not follow finish' using errcode='22023';
  end if;
  perform okb_private.require_array(b,'blockers',20);
  for x in select value from jsonb_array_elements(b->'blockers') loop
   perform okb_private.require_object(x,array['blocker_id','description']);
   perform okb_private.require_text(x,'blocker_id',false,36,true); perform (x->>'blocker_id')::uuid;
   perform okb_private.require_text(x,'description',false,4000,true);
  end loop;
  if exists(select 1 from jsonb_array_elements(b->'blockers') v group by v->>'blocker_id' having count(*)>1) then raise exception 'Duplicate blocker ID' using errcode='22023'; end if;
  perform okb_private.require_array(b,'external_references',10);
  for x in select value from jsonb_array_elements(b->'external_references') loop
   perform okb_private.require_object(x,array['label','reference']);
   perform okb_private.require_text(x,'label',false,200,true);
   perform okb_private.require_text(x,'reference',false,2000,true);
   perform okb_private.validate_reference('external_references.reference',x->>'reference');
  end loop;
 when 'decision' then
  perform okb_private.require_object(b,array['question','alternatives','decision','rationale','decided_on']);
  foreach k in array array['question','decision','rationale'] loop perform okb_private.require_text(b,k); end loop;
  perform okb_private.require_array(b,'alternatives',10);
  for x in select value from jsonb_array_elements(b->'alternatives') loop
   if jsonb_typeof(x)<>'string' or length(x#>>'{}')>1000 then raise exception 'Invalid alternative' using errcode='22023'; end if;
  end loop;
  if b->'decided_on'<>'null'::jsonb then
   perform okb_private.require_text(b,'decided_on',false,10,true);
   if (b->>'decided_on') !~ '^\d{4}-\d{2}-\d{2}$' then raise exception 'Invalid decision date' using errcode='22023'; end if;
   dt:=(b->>'decided_on')::date;
  end if;
  if b->>'decision'='' and b->'decided_on'<>'null'::jsonb then raise exception 'Undecided question cannot have decision date' using errcode='22023'; end if;
 when 'evidence' then
  perform okb_private.require_object(b,array['summary','source_reference','source_date','standing','limitations'],array['file_sha256']);
  foreach k in array array['summary','limitations'] loop perform okb_private.require_text(b,k); end loop;
  perform okb_private.require_text(b,'source_reference',true,2000);
  perform okb_private.validate_reference('source_reference',b->>'source_reference');
  if b->'source_date'<>'null'::jsonb then
   perform okb_private.require_text(b,'source_date',false,10,true);
   if (b->>'source_date') !~ '^\d{4}-\d{2}-\d{2}$' then raise exception 'Invalid source date' using errcode='22023'; end if;
   dt:=(b->>'source_date')::date;
  end if;
  if coalesce(b->>'standing','') not in ('stated','observed','unverified') then raise exception 'Invalid evidence standing' using errcode='22023'; end if;
  if b ? 'file_sha256' and (jsonb_typeof(b->'file_sha256') is distinct from 'string' or (b->>'file_sha256') !~ '^[0-9a-f]{64}$') then raise exception 'Invalid file checksum' using errcode='22023'; end if;
 when 'model' then
  perform okb_private.require_object(b,array['model_kind','source_version','source_status','description','graph']);
  if coalesce(b->>'model_kind','') not in ('observed_current','proposed_target') then raise exception 'Invalid model kind' using errcode='22023'; end if;
  foreach k in array array['source_version','source_status','description'] loop perform okb_private.require_text(b,k); end loop;
  g:=b->'graph';
  perform okb_private.require_object(g,array['format_version','nodes','edges']);
  if g->'format_version' is distinct from '1'::jsonb then raise exception 'Unsupported graph format' using errcode='22023'; end if;
  perform okb_private.require_array(g,'nodes',1000); perform okb_private.require_array(g,'edges',5000);
  for x in select value from jsonb_array_elements(g->'nodes') loop
   perform okb_private.require_object(x,array['id','type','label','attributes']);
   perform okb_private.require_text(x,'id',false,100,true); perform okb_private.require_text(x,'type',false,100,true);
   perform okb_private.require_text(x,'label',false,500);
   if jsonb_typeof(x->'attributes') is distinct from 'object' then raise exception 'Node attributes must be an object' using errcode='22023'; end if;
  end loop;
  if exists(select 1 from jsonb_array_elements(g->'nodes') n group by n->>'id' having count(*)>1) then raise exception 'Duplicate graph node ID' using errcode='22023'; end if;
  for x in select value from jsonb_array_elements(g->'edges') loop
   perform okb_private.require_object(x,array['id','source','target','type','attributes']);
   foreach k in array array['id','source','target','type'] loop perform okb_private.require_text(x,k,false,100,true); end loop;
   if jsonb_typeof(x->'attributes') is distinct from 'object' then raise exception 'Edge attributes must be an object' using errcode='22023'; end if;
   if not exists(select 1 from jsonb_array_elements(g->'nodes') n where n->>'id'=x->>'source') or
      not exists(select 1 from jsonb_array_elements(g->'nodes') n where n->>'id'=x->>'target') then raise exception 'Missing graph endpoint' using errcode='22023'; end if;
  end loop;
  if exists(select 1 from jsonb_array_elements(g->'edges') e group by e->>'id' having count(*)>1) then raise exception 'Duplicate graph edge ID' using errcode='22023'; end if;
 else raise exception 'Unknown record kind' using errcode='22023';
 end case;
end $function$
;

CREATE OR REPLACE FUNCTION okb_private.validate_version(p jsonb)
 RETURNS text[]
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog'
AS $function$
declare oldv okb.record_version; b jsonb:=p->'payload'; link_item jsonb; target_row record; rid uuid:=(p->>'record_id')::uuid;
 actions text[]; oldstate text; newstate text; k text; added uuid[]; problems text[];
begin
 perform okb_private.validate_shape(p);
 perform okb_private.assert_request_scope(p,(okb_private.current_actor()).actor_id);
 select * into oldv from okb.record_version where record_id=rid order by change_no desc limit 1;
 if oldv.version_id is distinct from (p->>'expected_previous_version_id')::uuid then raise exception 'Previous version is stale' using errcode='40001'; end if;
 if oldv.version_id is null then
  if exists(select 1 from okb.record where record_id=rid) then raise exception 'Record has no saved version' using errcode='23514'; end if;
  actions:=array['create'];
 else
  if (select kind from okb.record where record_id=rid)<>p->>'kind' then raise exception 'Record kind is fixed' using errcode='23514'; end if;
  actions:=array['edit'];
 end if;
 if p->>'kind'='activity' then
  newstate:=b->>'state'; oldstate:=okb_private.activity_state(oldv.payload->>'state');
  if oldv.version_id is null and newstate<>'pending' then raise exception 'New activity starts pending' using errcode='23514'; end if;
  if oldv.version_id is not null then
   -- The baseline may change, in any state, and the version's reason says why.
   if b->>'activity_kind'<>oldv.payload->>'activity_kind' then raise exception 'Activity kind is fixed' using errcode='23514'; end if;
   if oldstate<>newstate then
    if not ((oldstate='pending' and newstate in ('in_progress','cancelled')) or (oldstate='in_progress' and newstate in ('paused','completed','cancelled')) or
      (oldstate='paused' and newstate in ('in_progress','cancelled')) or (oldstate='completed' and newstate='in_progress')) then
     raise exception 'Invalid activity state transition' using errcode='23514';
    end if;
    actions:=actions||case when newstate='in_progress' and oldstate='completed' then 'reopen' when newstate='in_progress' then 'start'
      when newstate='paused' then 'hold' when newstate='completed' then 'complete' else 'cancel' end;
   end if;
   if oldstate='completed' and b->'completion_requirements' is distinct from oldv.payload->'completion_requirements' and newstate<>'in_progress' then
    raise exception 'Changed completion requirements must reopen the activity' using errcode='23514';
   end if;
  end if;
  -- A new assignee is an enabled person who can read activities in the scope.
  if b->>'assignee_actor_id' is not null and b->'assignee_actor_id' is distinct from oldv.payload->'assignee_actor_id' and (
    not exists(select 1 from okb.actor x where x.actor_id=(b->>'assignee_actor_id')::uuid and x.actor_kind='human' and x.enabled)
    or not okb_private.scope_read_for((b->>'assignee_actor_id')::uuid,(p->>'scope_id')::uuid,'activity',rid)) then
   raise exception 'Assignee is not a person who can read this scope' using errcode='23514';
  end if;
  -- Every activity's owner is an enabled person who can read activities in the scope.
  if not okb_private.owner_ok((b->>'owner_actor_id')::uuid,(p->>'scope_id')::uuid,rid) then
   raise exception 'Owner is not a person who can read this scope' using errcode='23514';
  end if;
  if exists(select 1 from jsonb_array_elements(b->'blockers') n join okb.record_version v on v.record_id=rid
    cross join lateral jsonb_array_elements(v.payload->'blockers') prev
    where n->>'blocker_id'=prev->>'blocker_id' and n->>'description'<>prev->>'description') then
   raise exception 'Blocker IDs cannot be reused for different descriptions' using errcode='23514';
  end if;
  -- Supporting evidence: a supports link from this version to evidence, or from evidence to a version
  -- of this record that differs from this one only in its state.
  if newstate='completed' and (length(btrim(b->>'completion_requirements'))=0 or length(btrim(b->>'completion_note'))=0 or jsonb_array_length(b->'blockers')<>0 or
    (not exists(select 1 from jsonb_array_elements(p->'links') z join okb.record_version v on v.version_id=(z->>'target_version_id')::uuid
      join okb.record r on r.record_id=v.record_id where z->>'relation'='supports' and r.kind='evidence')
     and not exists(select 1 from okb_private.evidence_through_state(rid,p->>'title',okb_private.with_owner_label(p)->'payload',null)))) then
   raise exception 'Completion requires requirements, note, no blockers and supporting evidence' using errcode='23514';
  end if;
 elsif p->>'kind'='decision' then
  if (oldv.version_id is null and b->>'decision'<>'') or (oldv.version_id is not null and b->'decision' is distinct from oldv.payload->'decision') then actions:=actions||'decide'::text; end if;
 end if;
 for link_item in select value from jsonb_array_elements(p->'links') loop
  select v.*,r.kind,r.scope_id into target_row from okb.record_version v join okb.record r using(record_id) where v.version_id=(link_item->>'target_version_id')::uuid;
  if not found or target_row.scope_id<>(p->>'scope_id')::uuid or not okb_private.can_read_record(target_row.record_id) then raise exception 'Link target unavailable' using errcode='42501'; end if;
  if link_item->>'relation' in ('parent','depends_on') then
   if p->>'kind'<>'activity' or target_row.kind<>'activity' or target_row.record_id=rid then raise exception 'Invalid activity link' using errcode='23514'; end if;
   if link_item->>'relation'='parent' and target_row.payload->>'activity_kind'<>'plan' then raise exception 'Parent must be a plan' using errcode='23514'; end if;
  end if;
 end loop;
 if (select count(*) from jsonb_array_elements(p->'links') z where z->>'relation'='parent')>1 then raise exception 'Only one parent is allowed' using errcode='23514'; end if;
 -- A link that adds a target record can close a loop: walk from each added target.
 foreach k in array array['depends_on','parent'] loop
  added:=array(select distinct t.record_id from jsonb_array_elements(p->'links') z join okb.record_version t on t.version_id=(z->>'target_version_id')::uuid
   where z->>'relation'=k and t.record_id not in (select pt.record_id from okb.version_link pl join okb.record_version pt on pt.version_id=pl.target_version_id
    where pl.source_version_id=oldv.version_id and pl.relation=k));
  if cardinality(added)>0 then
   -- Saves that add a parent or a dependency wait for each other, so two of them never close a loop together.
   perform pg_advisory_xact_lock(19483,31002);
   if okb_private.activity_loop(rid,k,added) then raise exception 'Circular activity relationship' using errcode='23514'; end if;
  end if;
 end loop;
 -- No activity finishes before what it contains or waits on.
 if p->>'kind'='activity' then
  -- Only a save that changes a finish, a task type, a parent or a dependency can break the order.
  -- Those saves wait for each other, so two of them never break it together.
  if oldv.version_id is null or coalesce(b->>'forecast_finish_at',b->>'baseline_finish_at')::timestamptz
    is distinct from coalesce(oldv.payload->>'forecast_finish_at',oldv.payload->>'baseline_finish_at')::timestamptz
   or b->>'task_type' is distinct from oldv.payload->>'task_type'
   or array(select z->>'relation'||' '||t.record_id from jsonb_array_elements(p->'links') z join okb.record_version t on t.version_id=(z->>'target_version_id')::uuid
     where z->>'relation' in ('parent','depends_on') order by 1)
    is distinct from array(select pl.relation||' '||pt.record_id from okb.version_link pl join okb.record_version pt on pt.version_id=pl.target_version_id
     where pl.source_version_id=oldv.version_id and pl.relation in ('parent','depends_on') order by 1) then
   perform pg_advisory_xact_lock(19483,31003);
   problems:=okb_private.finish_order_problems(p);
   if cardinality(problems)>0 then
    raise exception 'This finish cannot be saved: %.',array_to_string(problems,'; ') using errcode='23514';
   end if;
  end if;
 end if;
 return actions;
end $function$
;

-- A deletion request: the record, its scope and kind, the reason, and the records whose latest
-- version links to it, exactly as deletion_facts lists them now. Returns the action it needs.
create function okb_private.validate_deletion(p jsonb) returns text[]
language plpgsql stable set search_path=pg_catalog as $$
declare k text; r okb.record;
begin
 perform okb_private.require_object(p,array['operation','request_id','record_id','scope_id','kind','reason','dependents']);
 if p->>'operation' is distinct from 'delete' then raise exception 'A deletion request has operation delete' using errcode='22023'; end if;
 foreach k in array array['request_id','record_id','scope_id'] loop
  perform okb_private.require_text(p,k,false,36,true); perform (p->>k)::uuid;
 end loop;
 perform okb_private.require_text(p,'kind',false,20,true);
 perform okb_private.require_text(p,'reason',false,4000,true);
 perform okb_private.require_array(p,'dependents',10000);
 select * into r from okb.record where record_id=(p->>'record_id')::uuid;
 if not found or r.scope_id<>(p->>'scope_id')::uuid or r.kind<>p->>'kind' then raise exception 'Scope or record unavailable' using errcode='42501'; end if;
 if r.deleted_at is not null then raise exception 'The record was deleted' using errcode='23514'; end if;
 if p->'dependents' is distinct from okb_private.deletion_facts(r.record_id)->'dependents' then
  raise exception 'The records that link to this record have changed; preview the deletion again' using errcode='23514';
 end if;
 return array['delete'];
end $$;

CREATE OR REPLACE FUNCTION okb_private.assert_authority(p jsonb, p_authorisation uuid, p_actions text[])
 RETURNS okb.authorisation
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog'
AS $function$
declare a okb.actor; z okb.authorisation;
begin
 a:=okb_private.current_actor();
 perform okb_private.assert_request_scope(p,a.actor_id);
 select * into z from okb.authorisation where authorisation_id=p_authorisation;
 if not found or z.executor_actor_id<>a.actor_id or z.accountable_human_id<>a.accountable_human_id
 or not okb_private.authority_live(z.authorisation_id) then raise exception 'Authority unavailable' using errcode='42501'; end if;
 if z.scope_id is distinct from (p->>'scope_id')::uuid or not (p->>'kind'=any(z.record_kinds)) or (z.record_id is not null and z.record_id<>(p->>'record_id')::uuid)
 or not p_actions <@ z.allowed_actions then raise exception 'Action outside authority scope' using errcode='42501'; end if;
 if z.own_records and exists(select 1 from okb.record where record_id=(p->>'record_id')::uuid)
 and not okb_private.is_own_record(a.actor_id,(p->>'record_id')::uuid) then raise exception 'Action outside authority scope' using errcode='42501'; end if;
 if a.requires_human_approval and (z.mode<>'explicit_approval' or not exists(select 1 from okb.actor where actor_id=z.issued_by_actor_id and actor_kind='human')) then
  raise exception 'Exact human-issued approval required' using errcode='42501';
 end if;
 if z.mode='explicit_approval' and (z.consumed_version_id is not null or z.consumed_deletion_id is not null or z.request_id<>(p->>'request_id')::uuid or z.request_payload<>p
  or z.request_hash<>okb_private.canonical_request_hash(p,a.actor_id,a.accountable_human_id)) then
  raise exception 'Approval already used or does not match exact request' using errcode='42501';
 end if;
 return z;
end $function$
;

-- Retained 7-argument form: refuses unscoped grants with a clear message (22023).
create or replace function okb.okb_grant_permission(p_issuance_request_id uuid,p_executor_id uuid,p_record_kinds text[],p_record_id uuid,p_actions text[],p_expires_at timestamptz,p_reason text) returns jsonb
language plpgsql security definer set search_path=pg_catalog as $$
begin raise exception 'scope_id is required; use the scoped grant function' using errcode='22023'; end $$;

CREATE OR REPLACE FUNCTION okb.okb_grant_permission(p_issuance_request_id uuid, p_executor_id uuid, p_scope_id uuid, p_record_kinds text[], p_record_id uuid, p_actions text[], p_expires_at timestamp with time zone, p_reason text, p_own_records boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
 SET "TimeZone" TO 'UTC'
AS $function$
declare a okb.actor; e okb.actor; z okb.authorisation; h text; req jsonb;
begin
 perform okb_private.lock_writes(); a:=okb_private.current_actor();
 if a.authority_class<>'administrator' then raise exception 'Administrator authority required' using errcode='42501'; end if;
 select * into e from okb.actor where actor_id=p_executor_id and enabled;
 if not found then raise exception 'Executor unavailable' using errcode='22023'; end if;
 if p_scope_id is null or not exists(select 1 from okb.scope where scope_id=p_scope_id and enabled) then raise exception 'Scope unavailable' using errcode='22023'; end if;
 req:=jsonb_build_object('scope_id',p_scope_id,'operation','grant','executor',p_executor_id,'kinds',p_record_kinds,'record',p_record_id,'actions',p_actions,'expiry',p_expires_at,'reason',p_reason)
  ||case when coalesce(p_own_records,false) then jsonb_build_object('own_records',true) else '{}'::jsonb end;
 h:=okb_private.canonical_request_hash(req,a.actor_id,e.accountable_human_id);
 select * into z from okb.authorisation where issued_by_actor_id=a.actor_id and issuance_request_id=p_issuance_request_id;
 if found then
  if z.issuance_hash<>h then raise exception 'Issuance retry differs' using errcode='22023'; end if;
  return to_jsonb(z);
 end if;
 if p_expires_at is not null and (not isfinite(p_expires_at) or p_expires_at<=clock_timestamp()) then raise exception 'Expiry must be in the future' using errcode='22023'; end if;
 if p_record_id is not null and not exists(select 1 from okb.record where record_id=p_record_id and scope_id=p_scope_id and kind=any(p_record_kinds)) then
  raise exception 'Record scope does not match kinds' using errcode='22023';
 end if;
 if coalesce(p_own_records,false) then
  if p_record_id is not null then raise exception 'A grant limited to own records covers no single record' using errcode='22023'; end if;
  if p_actions is null or 'delete'=any(p_actions) then raise exception 'A grant limited to own records does not carry delete' using errcode='22023'; end if;
  if not 'read'=any(p_actions) then raise exception 'A grant limited to own records carries read' using errcode='22023'; end if;
 end if;
 insert into okb.authorisation(scope_id,executor_actor_id,accountable_human_id,issued_by_actor_id,mode,issuance_request_id,issuance_hash,record_kinds,record_id,allowed_actions,own_records,expires_at,reason)
 values(p_scope_id,e.actor_id,e.accountable_human_id,a.actor_id,'standing_permission',p_issuance_request_id,h,p_record_kinds,p_record_id,p_actions,coalesce(p_own_records,false),p_expires_at,p_reason) returning * into z;
 return to_jsonb(z);
end $function$
;

CREATE OR REPLACE FUNCTION okb.okb_approve_change(p_issuance_request_id uuid, p_executor_id uuid, p_request jsonb, p_expires_at timestamp with time zone, p_reason text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
 SET "TimeZone" TO 'UTC'
AS $function$
declare a okb.actor; e okb.actor; z okb.authorisation; ih text; rh text; actions text[]; existing_id uuid;
begin
 perform okb_private.lock_writes(); a:=okb_private.current_actor();
 if a.authority_class<>'administrator' then raise exception 'Administrator authority required' using errcode='42501'; end if;
 if p_request ? 'operation' then
  if a.actor_kind<>'human' then raise exception 'Record deletion needs a human administrator''s approval' using errcode='42501'; end if;
 else
  perform okb_private.validate_shape(p_request);
 end if;
 select * into e from okb.actor where actor_id=p_executor_id and enabled;
 if not found then raise exception 'Executor unavailable' using errcode='22023'; end if;
 if e.requires_human_approval and a.actor_kind<>'human' then raise exception 'Executor requires human-issued approval' using errcode='42501'; end if;
 perform okb_private.assert_request_scope(p_request,e.actor_id);
 rh:=okb_private.canonical_request_hash(p_request,e.actor_id,e.accountable_human_id);
 ih:=okb_private.canonical_request_hash(jsonb_build_object('operation','approve','request',p_request,'executor',p_executor_id,'expiry',p_expires_at,'reason',p_reason),a.actor_id,e.accountable_human_id);
 select * into z from okb.authorisation where issued_by_actor_id=a.actor_id and issuance_request_id=p_issuance_request_id;
 if found then
  if z.issuance_hash<>ih then raise exception 'Issuance retry differs' using errcode='22023'; end if;
  return to_jsonb(z);
 end if;
 if p_expires_at is null or not isfinite(p_expires_at) or p_expires_at<=clock_timestamp() then raise exception 'Exact approval needs future expiry' using errcode='22023'; end if;
 actions:=case when p_request ? 'operation' then okb_private.validate_deletion(p_request) else okb_private.validate_version(p_request) end;
 select record_id into existing_id from okb.record where record_id=(p_request->>'record_id')::uuid;
 insert into okb.authorisation(scope_id,executor_actor_id,accountable_human_id,issued_by_actor_id,mode,issuance_request_id,issuance_hash,record_kinds,record_id,allowed_actions,request_id,request_payload,request_hash,expires_at,reason)
 values((p_request->>'scope_id')::uuid,e.actor_id,e.accountable_human_id,a.actor_id,'explicit_approval',p_issuance_request_id,ih,array[p_request->>'kind'],existing_id,actions,
  (p_request->>'request_id')::uuid,p_request,rh,p_expires_at,p_reason) returning * into z;
 return to_jsonb(z);
end $function$
;

create function okb.okb_revoke_authorisation(p_authorisation_id uuid,p_reason text) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare a okb.actor; z okb.authorisation;
begin
 perform okb_private.lock_writes(); a:=okb_private.current_actor();
 if a.authority_class<>'administrator' then raise exception 'Administrator authority required' using errcode='42501'; end if;
 if p_reason is null or length(btrim(p_reason)) not between 1 and 4000 then raise exception 'Revocation reason required' using errcode='22023'; end if;
 select * into z from okb.authorisation where authorisation_id=p_authorisation_id;
 if not found then raise exception 'Authorisation unavailable' using errcode='22023'; end if;
 if z.revoked_at is not null then return to_jsonb(z); end if;
 update okb.authorisation set revoked_at=clock_timestamp(),revoked_by_actor_id=a.actor_id,revocation_reason=p_reason
 where authorisation_id=p_authorisation_id returning * into z;
 return to_jsonb(z);
end $$;

CREATE OR REPLACE FUNCTION okb.okb_save_version(p_request jsonb, p_authorisation_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
 SET "TimeZone" TO 'UTC'
AS $function$
declare a okb.actor; z okb.authorisation; v okb.record_version; oldv okb.record_version;
 h text; actions text[]; aid uuid:=p_authorisation_id; l jsonb; rid uuid; vnum integer; vid uuid; t timestamptz; w jsonb:='[]'::jsonb; k text;
begin
 perform okb_private.lock_writes(); a:=okb_private.current_actor();
 perform okb_private.validate_shape(p_request);
 rid:=(p_request->>'record_id')::uuid;
 -- The record and each record it links to stay as they are until the save ends: a deletion or a
 -- move waits. Other saves go on.
 perform okb_private.hold_records(rid||array(select tv.record_id from okb.record_version tv
  where tv.version_id in (select (lnk->>'target_version_id')::uuid from jsonb_array_elements(p_request->'links') lnk)),false);
 perform okb_private.assert_request_scope(p_request,a.actor_id);
 h:=okb_private.canonical_request_hash(p_request,a.actor_id,a.accountable_human_id);
 select * into v from okb.record_version where request_id=(p_request->>'request_id')::uuid;
 if found then
  if v.executor_actor_id<>a.actor_id or v.request_hash<>h or not okb_private.can_read_record(v.record_id) then
   raise exception 'Save retry unavailable or different' using errcode='42501';
  end if;
  return to_jsonb(v)||jsonb_build_object('scope_id',(p_request->>'scope_id')::uuid,'warnings',w);
 end if;
 actions:=okb_private.validate_version(p_request);
 if aid is null then
  if a.actor_kind<>'human' or a.authority_class<>'administrator' then raise exception 'Supply the id of a grant or approval that covers this change' using errcode='42501'; end if;
  aid:=(okb.okb_approve_change((p_request->>'request_id')::uuid,a.actor_id,p_request,clock_timestamp()+interval '5 minutes',p_request->>'reason')->>'authorisation_id')::uuid;
 end if;
 perform okb_private.hold_approval(aid);
 z:=okb_private.assert_authority(p_request,aid,actions);
 select * into oldv from okb.record_version where record_id=rid order by change_no desc limit 1;
 t:=clock_timestamp(); vid:=gen_random_uuid(); vnum:=coalesce(oldv.version_number,0)+1;
 begin
  if oldv.version_id is null then
   insert into okb.record(record_id,kind,scope_id,created_by,created_at) values(rid,p_request->>'kind',(p_request->>'scope_id')::uuid,a.actor_id,t);
  end if;
  insert into okb.record_version(version_id,record_id,version_number,previous_version_id,change_no,request_id,request_hash,recorded_at,
   executor_actor_id,accountable_human_id,authority_mode,authorisation_id,title,change_reason,payload)
  values(vid,rid,vnum,oldv.version_id,nextval('okb.change_no_seq'::regclass),(p_request->>'request_id')::uuid,h,t,
   a.actor_id,a.accountable_human_id,z.mode,z.authorisation_id,p_request->>'title',p_request->>'reason',okb_private.with_owner_label(p_request)->'payload') returning * into v;
 exception when unique_violation then
  -- Another save of the same record, or of the same request, finished first.
  get stacked diagnostics k=constraint_name;
  if k in ('record_pkey','record_version_record_id_version_number_key','record_version_request_id_key') then
   raise exception 'This record was changed by another save. Read it again, then save again.' using errcode='40001';
  end if;
  raise;
 end;
 perform set_config('okb.saving_version',vid::text,true);
 for l in select value from jsonb_array_elements(p_request->'links') loop
  insert into okb.version_link(source_version_id,target_version_id,relation,locator,note)
   values(vid,(l->>'target_version_id')::uuid,l->>'relation',l->>'locator',l->>'note');
 end loop;
 perform set_config('okb.saving_version','',true);
 if z.mode='explicit_approval' then
  update okb.authorisation set consumed_version_id=vid where authorisation_id=z.authorisation_id;
 end if;
 return to_jsonb(v)||jsonb_build_object('scope_id',(p_request->>'scope_id')::uuid,'warnings',w);
end $function$
;

-- Deletes a record's content under an exact approval from a human administrator, used once.
-- The actor needs a live grant with delete for the record's kind, unless an administrator.
create function okb.okb_delete_record(p_request jsonb, p_authorisation_id uuid default null)
returns jsonb language plpgsql security definer set search_path=pg_catalog set "TimeZone" to 'UTC' as $$
declare a okb.actor; z okb.authorisation; d okb.record_deletion; actions text[];
begin
 perform okb_private.lock_writes(); a:=okb_private.current_actor();
 if jsonb_typeof(p_request) is distinct from 'object' or p_request->>'operation' is distinct from 'delete' then
  raise exception 'A deletion request has operation delete' using errcode='22023';
 end if;
 select * into d from okb.record_deletion where request_id=(p_request->>'request_id')::uuid;
 if found then
  if d.executor_actor_id<>a.actor_id or d.record_id::text is distinct from p_request->>'record_id' then
   raise exception 'Deletion retry unavailable or different' using errcode='42501';
  end if;
  return to_jsonb(d);
 end if;
 -- The record waits for the saves under way on it and on records linking to it, and holds off new ones.
 perform okb_private.hold_records(array[(p_request->>'record_id')::uuid],true);
 perform okb_private.assert_request_scope(p_request,a.actor_id);
 actions:=okb_private.validate_deletion(p_request);
 if p_authorisation_id is null then raise exception 'Record deletion needs an approval' using errcode='42501'; end if;
 perform okb_private.hold_approval(p_authorisation_id);
 z:=okb_private.assert_authority(p_request,p_authorisation_id,actions);
 if z.mode<>'explicit_approval' or not exists(select 1 from okb.actor where actor_id=z.issued_by_actor_id and actor_kind='human' and authority_class='administrator') then
  raise exception 'Record deletion needs a human administrator''s approval' using errcode='42501';
 end if;
 if a.authority_class<>'administrator' and not exists(select 1 from okb.authorisation g where g.executor_actor_id=a.actor_id
   and g.scope_id=(p_request->>'scope_id')::uuid and g.mode='standing_permission' and 'delete'=any(g.allowed_actions)
   and p_request->>'kind'=any(g.record_kinds) and (g.record_id is null or g.record_id=(p_request->>'record_id')::uuid)
   and okb_private.authority_live(g.authorisation_id)) then
  raise exception 'Action outside authority scope' using errcode='42501';
 end if;
 d:=okb_private.erase_record(p_request,z.authorisation_id,a.actor_id,a.accountable_human_id);
 update okb.authorisation set consumed_deletion_id=d.deletion_id where authorisation_id=z.authorisation_id;
 return to_jsonb(d);
end $$;

-- Administrator provisioning, run in the SQL Editor by the postgres login only.
CREATE OR REPLACE FUNCTION okb_private.provision_grant(p_approver_actor_id uuid, p_issuance_request_id uuid, p_executor_id uuid, p_scope_id uuid, p_record_kinds text[], p_record_id uuid, p_actions text[], p_expires_at timestamp with time zone, p_reason text, p_own_records boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
 SET "TimeZone" TO 'UTC'
AS $function$
declare previous_actor text; a okb.actor; e okb.actor; z okb.authorisation; h text; req jsonb;
begin
 if okb_private.request_auth_uid() is not null or not pg_has_role(session_user,'okb_owner','MEMBER') then
  raise exception 'Provisioning requires the administrator login without an Auth identity' using errcode='42501';
 end if;
 if p_approver_actor_id is null then raise exception 'Administrator approver required' using errcode='22023'; end if;
 previous_actor:=current_setting('okb.provisioning_actor',true);
 perform set_config('okb.provisioning_actor',p_approver_actor_id::text,true);
 perform okb_private.lock_writes(); a:=okb_private.acting_actor();
 if a.authority_class<>'administrator' then raise exception 'Administrator authority required' using errcode='42501'; end if;
 select * into e from okb.actor where actor_id=p_executor_id and enabled;
 if not found then raise exception 'Executor unavailable' using errcode='22023'; end if;
 if p_scope_id is null or not exists(select 1 from okb.scope where scope_id=p_scope_id and enabled) then raise exception 'Scope unavailable' using errcode='22023'; end if;
 req:=jsonb_build_object('scope_id',p_scope_id,'operation','grant','executor',p_executor_id,'kinds',p_record_kinds,'record',p_record_id,'actions',p_actions,'expiry',p_expires_at,'reason',p_reason)
  ||case when coalesce(p_own_records,false) then jsonb_build_object('own_records',true) else '{}'::jsonb end;
 h:=okb_private.canonical_request_hash(req,a.actor_id,e.accountable_human_id);
 select * into z from okb.authorisation where issued_by_actor_id=a.actor_id and issuance_request_id=p_issuance_request_id;
 if found then
  if z.issuance_hash<>h then raise exception 'Issuance retry differs' using errcode='22023'; end if;
  perform set_config('okb.provisioning_actor',coalesce(previous_actor,''),true); return to_jsonb(z);
 end if;
 if p_expires_at is not null and (not isfinite(p_expires_at) or p_expires_at<=clock_timestamp()) then raise exception 'Expiry must be in the future' using errcode='22023'; end if;
 if p_record_id is not null and not exists(select 1 from okb.record where record_id=p_record_id and scope_id=p_scope_id and kind=any(p_record_kinds)) then
  raise exception 'Record scope does not match kinds' using errcode='22023';
 end if;
 if coalesce(p_own_records,false) then
  if p_record_id is not null then raise exception 'A grant limited to own records covers no single record' using errcode='22023'; end if;
  if p_actions is null or 'delete'=any(p_actions) then raise exception 'A grant limited to own records does not carry delete' using errcode='22023'; end if;
  if not 'read'=any(p_actions) then raise exception 'A grant limited to own records carries read' using errcode='22023'; end if;
 end if;
 insert into okb.authorisation(scope_id,executor_actor_id,accountable_human_id,issued_by_actor_id,mode,issuance_request_id,issuance_hash,record_kinds,record_id,allowed_actions,own_records,expires_at,reason)
 values(p_scope_id,e.actor_id,e.accountable_human_id,a.actor_id,'standing_permission',p_issuance_request_id,h,p_record_kinds,p_record_id,p_actions,coalesce(p_own_records,false),p_expires_at,p_reason) returning * into z;
 perform set_config('okb.provisioning_actor',coalesce(previous_actor,''),true); return to_jsonb(z);
exception when others then
 perform set_config('okb.provisioning_actor',coalesce(previous_actor,''),true);
 raise;
end $function$
;

CREATE OR REPLACE FUNCTION okb_private.provision_revocation(p_approver_actor_id uuid, p_authorisation_id uuid, p_reason text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare previous_actor text; a okb.actor; z okb.authorisation;
begin
 if okb_private.request_auth_uid() is not null or not pg_has_role(session_user,'okb_owner','MEMBER') then
  raise exception 'Provisioning requires the administrator login without an Auth identity' using errcode='42501';
 end if;
 if p_approver_actor_id is null then raise exception 'Administrator approver required' using errcode='22023'; end if;
 previous_actor:=current_setting('okb.provisioning_actor',true);
 perform set_config('okb.provisioning_actor',p_approver_actor_id::text,true);
 perform okb_private.lock_writes(); a:=okb_private.acting_actor();
 if a.authority_class<>'administrator' then raise exception 'Administrator authority required' using errcode='42501'; end if;
 if p_reason is null or length(btrim(p_reason)) not between 1 and 4000 then raise exception 'Revocation reason required' using errcode='22023'; end if;
 select * into z from okb.authorisation where authorisation_id=p_authorisation_id;
 if not found then raise exception 'Authorisation unavailable' using errcode='22023'; end if;
 if z.revoked_at is not null then perform set_config('okb.provisioning_actor',coalesce(previous_actor,''),true); return to_jsonb(z); end if;
 update okb.authorisation set revoked_at=clock_timestamp(),revoked_by_actor_id=a.actor_id,revocation_reason=p_reason
 where authorisation_id=p_authorisation_id returning * into z;
 perform set_config('okb.provisioning_actor',coalesce(previous_actor,''),true); return to_jsonb(z);
exception when others then
 perform set_config('okb.provisioning_actor',coalesce(previous_actor,''),true);
 raise;
end $function$
;

revoke all on function okb_private.provision_grant(uuid,uuid,uuid,uuid,text[],uuid,text[],timestamptz,text,boolean),
 okb_private.provision_revocation(uuid,uuid,text) from public, anon, authenticated;
grant execute on function okb_private.provision_grant(uuid,uuid,uuid,uuid,text[],uuid,text[],timestamptz,text,boolean),
 okb_private.provision_revocation(uuid,uuid,text) to okb_owner;
reset role;

-- 4e. Owned by okb_reader: permission-filtered reads.
set role okb_reader;

create function okb_private.read_actor() returns okb.actor
language plpgsql stable set search_path=pg_catalog as $$
begin
 if current_setting('transaction_isolation')<>'read committed' then raise exception 'OKB reads require READ COMMITTED for current permissions' using errcode='25001'; end if;
 return okb_private.current_actor();
end $$;
grant execute on function okb_private.read_actor() to okb_identity;
create function okb_private.read_cutoff(p_cutoff bigint) returns bigint
language plpgsql stable set search_path=pg_catalog as $$
declare m bigint;
begin
 perform okb_private.read_actor();
 select coalesce(max(change_no),0) into m from okb.record_version;
 if p_cutoff is not null and (p_cutoff<0 or p_cutoff>m) then raise exception 'Cutoff outside accessible history' using errcode='22023'; end if;
 return coalesce(p_cutoff,m);
end $$;

CREATE OR REPLACE FUNCTION okb.okb_get_record(p_record_id uuid, p_cutoff bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare c bigint; v okb.record_version;
begin
 c:=okb_private.read_cutoff(p_cutoff);
 if exists(select 1 from okb.record where record_id=p_record_id and deleted_at is not null) then
  return jsonb_build_object('cutoff',c,'deleted',(select to_jsonb(x) from okb.record_deletion x where x.record_id=p_record_id));
 end if;
 select * into v from okb.record_version where record_id=p_record_id and change_no<=c order by change_no desc limit 1;
 if not found then return null; end if;
 return jsonb_build_object('cutoff',c,'version',to_jsonb(v)||jsonb_build_object('scope_id',(select scope_id from okb.record where record_id=v.record_id)),'links',coalesce((select jsonb_agg(to_jsonb(l) order by l.link_id) from okb.version_link l where source_version_id=v.version_id),'[]'::jsonb));
end $function$
;

create function okb.okb_get_authorisations(p_executor_id uuid default null,p_cursor uuid default null,p_limit integer default 100) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare a okb.actor; result jsonb;
begin
 a:=okb_private.read_actor();
 if p_limit is null or p_limit not between 1 and 100 then raise exception 'Limit must be 1 through 100' using errcode='22023'; end if;
 if a.authority_class<>'administrator' and p_executor_id is not null and p_executor_id<>a.actor_id then return jsonb_build_object('items','[]'::jsonb,'next_cursor',null); end if;
 with page as (select * from okb.authorisation where (p_executor_id is null or executor_actor_id=p_executor_id)
  and (p_cursor is null or authorisation_id>p_cursor) order by authorisation_id limit p_limit)
 select jsonb_build_object('items',coalesce(jsonb_agg(to_jsonb(page) order by authorisation_id),'[]'::jsonb),
  'next_cursor',case when count(*)=p_limit then (array_agg(authorisation_id order by authorisation_id desc))[1] end) into result from page;
 return result;
end $$;

CREATE OR REPLACE FUNCTION okb.okb_get_history(p_record_id uuid, p_cutoff bigint DEFAULT NULL::bigint, p_cursor bigint DEFAULT 0, p_limit integer DEFAULT 100)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare c bigint; result jsonb;
begin
 c:=okb_private.read_cutoff(p_cutoff);
 if p_limit is null or p_limit not between 1 and 100 or p_cursor is null or p_cursor<0 or p_cursor>c then raise exception 'Invalid history page' using errcode='22023'; end if;
 with page as (select v.* from okb.record_version v where v.record_id=p_record_id and v.change_no<=c and v.change_no>p_cursor order by v.change_no limit p_limit),
 changes as (select v.change_no,to_jsonb(v)||jsonb_build_object('scope_id',(select scope_id from okb.record where record_id=v.record_id),'changed_fields',
  coalesce((select jsonb_agg(k order by k) from (select jsonb_object_keys(v.payload) k union select jsonb_object_keys(prev.payload) k) keys where v.payload->k is distinct from prev.payload->k),'[]'::jsonb)
   ||case when v.title is distinct from prev.title then '["title"]'::jsonb else '[]'::jsonb end
   ||case when
    coalesce((select jsonb_agg(to_jsonb(l)-array['link_id','source_version_id'] order by l.target_version_id,l.relation,l.locator,l.note) from okb.version_link l where l.source_version_id=v.version_id),'[]'::jsonb)
    is distinct from
    coalesce((select jsonb_agg(to_jsonb(l)-array['link_id','source_version_id'] order by l.target_version_id,l.relation,l.locator,l.note) from okb.version_link l where l.source_version_id=prev.version_id),'[]'::jsonb)
    then '["links"]'::jsonb else '[]'::jsonb end,
  'links',coalesce((select jsonb_agg(to_jsonb(l) order by l.link_id) from okb.version_link l where l.source_version_id=v.version_id),'[]'::jsonb)) item
 from page v left join okb.record_version prev on prev.version_id=v.previous_version_id)
 select jsonb_build_object('cutoff',c,'items',coalesce(jsonb_agg(item order by change_no),'[]'::jsonb),'next_cursor',case when count(*)=p_limit then max(change_no) end,
  'deleted',(select to_jsonb(x) from okb.record_deletion x join okb.record r using(record_id) where x.record_id=p_record_id)) into result from changes;
 return result;
end $function$
;

reset role;
set role okb_identity;
CREATE OR REPLACE FUNCTION okb_private.read_progress(p_cutoff bigint, p_observed_at timestamp with time zone, p_cursor uuid, p_limit integer, p_scope_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog'
 SET "TimeZone" TO 'UTC'
AS $function$
declare rr uuid[]; m bigint; c bigint; obs timestamptz:=coalesce(p_observed_at,clock_timestamp()); latest_time timestamptz; result jsonb;
begin
 perform okb_private.read_actor();
 rr:=array(select okb_private.readable_records());
 select coalesce(max(v.change_no),0) into m from okb.record_version v where v.record_id in (select unnest(rr));
 if p_cutoff is not null and (p_cutoff<0 or p_cutoff>m) then raise exception 'Cutoff outside accessible history' using errcode='22023'; end if;
 c:=coalesce(p_cutoff,m);
 if p_limit is null or p_limit not between 1 and 100 or not isfinite(obs) or obs>clock_timestamp() then raise exception 'Invalid progress page or observation time' using errcode='22023'; end if;
 select max(v.recorded_at) into latest_time from okb.record_version v join okb.record r using(record_id) where v.change_no<=c and (p_scope_id is null or r.scope_id=p_scope_id) and r.record_id in (select unnest(rr));
 if obs<latest_time then raise exception 'Observation time precedes selected content' using errcode='22023'; end if;
 with hist as (
  select v.*,r.scope_id,okb_private.activity_state(v.payload->>'state') state,
   lag(okb_private.activity_state(v.payload->>'state')) over(partition by v.record_id order by v.change_no) prior_state
  from okb.record_version v join okb.record r using(record_id) where r.kind='activity' and r.deleted_at is null and r.record_id in (select unnest(rr)) and v.change_no<=c and (p_scope_id is null or r.scope_id=p_scope_id)
 ), latest as (select distinct on(record_id) * from hist order by record_id,change_no desc),
 times as (select record_id,min(recorded_at) first_saved_at,min(recorded_at) filter(where state='in_progress' and prior_state is distinct from 'in_progress') started_at,
  max(recorded_at) filter(where state='completed' and prior_state is distinct from 'completed') finished_at from hist group by record_id),
 page as (select l.*,t.first_saved_at,t.started_at,case when l.state='completed' then t.finished_at else null end actual_finish
  from latest l join times t using(record_id) where p_cursor is null or l.record_id>p_cursor order by l.record_id limit p_limit),
 items as (select q.record_id,to_jsonb(q)||jsonb_build_object(
  'assignee_name',okb_private.actor_name((q.payload->>'assignee_actor_id')::uuid),
  'creator_actor_id',case when q.payload->>'activity_kind'='plan' then (select okb_private.actor_person(o.created_by) from okb.record o where o.record_id=q.record_id) end,
  'creator_name',case when q.payload->>'activity_kind'='plan' then (select okb_private.actor_name(okb_private.actor_person(o.created_by)) from okb.record o where o.record_id=q.record_id) end,
  'baseline_finish_variance_seconds',extract(epoch from (q.actual_finish-(q.payload->>'baseline_finish_at')::timestamptz)),
  'forecast_finish_variance_seconds',extract(epoch from (q.actual_finish-(q.payload->>'forecast_finish_at')::timestamptz)),
  'baseline_overdue_seconds',case when q.payload->>'state' not in ('completed','cancelled') and q.payload->>'baseline_finish_at' is not null then greatest(0,extract(epoch from(obs-(q.payload->>'baseline_finish_at')::timestamptz))) else null end,
  'forecast_overdue_seconds',case when q.payload->>'state' not in ('completed','cancelled') and q.payload->>'forecast_finish_at' is not null then greatest(0,extract(epoch from(obs-(q.payload->>'forecast_finish_at')::timestamptz))) else null end,
  'overdue_seconds',case when q.payload->>'state' not in ('completed','cancelled') and coalesce(q.payload->>'forecast_finish_at',q.payload->>'baseline_finish_at') is not null then greatest(0,extract(epoch from(obs-coalesce(q.payload->>'forecast_finish_at',q.payload->>'baseline_finish_at')::timestamptz))) else null end,
  'dependencies',coalesce((select jsonb_agg(jsonb_build_object('record_id',d.record_id,'referenced_version_id',vl.target_version_id,'current_version_id',d.version_id,'state',d.state,'unfinished',d.state<>'completed') order by d.record_id)
   from okb.version_link vl join okb.record_version referenced on referenced.version_id=vl.target_version_id
   join latest d on d.record_id=referenced.record_id where vl.source_version_id=q.version_id and vl.relation='depends_on'),'[]'::jsonb),
  'parent',(select jsonb_build_object('record_id',referenced.record_id,'referenced_version_id',vl.target_version_id)
   from okb.version_link vl join okb.record_version referenced on referenced.version_id=vl.target_version_id
   join latest pl on pl.record_id=referenced.record_id where vl.source_version_id=q.version_id and vl.relation='parent'),
  -- The activity's links to evidence, and the evidence linked to a version of the activity that
  -- differs from this one only in its state.
  'evidence',coalesce((select jsonb_agg(e.item order by e.record_id,e.referenced_version_id) from (
   select referenced.record_id,vl.target_version_id referenced_version_id,jsonb_build_object('record_id',referenced.record_id,'referenced_version_id',vl.target_version_id,
    'current_version_id',(select cv.version_id from okb.record_version cv where cv.record_id=referenced.record_id and cv.change_no<=c order by cv.change_no desc limit 1),
    'title',referenced.title,'standing',referenced.payload->>'standing','deleted',er.deleted_at is not null) item
   from okb.version_link vl join okb.record_version referenced on referenced.version_id=vl.target_version_id
   join okb.record er on er.record_id=referenced.record_id where vl.source_version_id=q.version_id and vl.relation='supports' and er.kind='evidence' and er.record_id in (select unnest(rr))
   union all
   select ev.record_id,ev.version_id,jsonb_build_object('record_id',ev.record_id,'referenced_version_id',ev.version_id,'current_version_id',ev.version_id,
    'title',ev.title,'standing',ev.payload->>'standing','deleted',false)
   from okb_private.evidence_through_state(q.record_id,q.title,q.payload,c) t join okb.record_version ev on ev.version_id=t.version_id
   where t.record_id in (select unnest(rr)) and not exists(select 1 from okb.version_link ol join okb.record_version ot on ot.version_id=ol.target_version_id
    where ol.source_version_id=q.version_id and ol.relation='supports' and ot.record_id=t.record_id)) e),'[]'::jsonb)) item from page q),
 counts as (select state,count(*) n from latest group by state)
 select jsonb_build_object('cutoff',c,'observed_at',obs,'counts',
  '{"pending":0,"in_progress":0,"paused":0,"completed":0,"cancelled":0}'::jsonb||coalesce((select jsonb_object_agg(state,n) from counts),'{}'::jsonb),
  'items',coalesce((select jsonb_agg(item order by record_id) from items),'[]'::jsonb),
  'next_cursor',case when (select count(*) from page)=p_limit then (select record_id from page order by record_id desc limit 1) end) into result;
 return result;
end $function$
;
revoke all on function okb_private.read_progress(bigint,timestamptz,uuid,integer,uuid) from public, anon, authenticated;
grant execute on function okb_private.read_progress(bigint,timestamptz,uuid,integer,uuid) to okb_owner, okb_reader;
reset role;
set role okb_reader;
CREATE OR REPLACE FUNCTION okb.okb_get_progress(p_cutoff bigint, p_observed_at timestamp with time zone, p_cursor uuid, p_limit integer, p_scope_id uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
 select okb_private.read_progress(p_cutoff,p_observed_at,p_cursor,p_limit,p_scope_id)
$function$
;

create or replace function okb.okb_get_progress(p_cutoff bigint default null,p_observed_at timestamptz default null,p_cursor uuid default null,p_limit integer default 100) returns jsonb
language sql stable security definer set search_path=pg_catalog as $$
 select okb.okb_get_progress(p_cutoff,p_observed_at,p_cursor,p_limit,null::uuid)
$$;

-- What deleting a record would empty, the records that link to it, and the request to approve,
-- with its reason left for the actor to give. Changes nothing.
create function okb.okb_preview_deletion(p_record_id uuid) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare r okb.record; f jsonb;
begin
 perform okb_private.read_actor();
 select * into r from okb.record where record_id=p_record_id;
 if not found then return null; end if;
 if r.deleted_at is not null then
  return jsonb_build_object('deleted',(select to_jsonb(x) from okb.record_deletion x where x.record_id=r.record_id));
 end if;
 f:=okb_private.deletion_facts(r.record_id);
 return jsonb_build_object('record_id',r.record_id,'scope_id',r.scope_id,'kind',r.kind,
  'title',(select v.title from okb.record_version v where v.record_id=r.record_id order by v.change_no desc limit 1),
  'versions',f->'versions','links',f->'links','approvals',f->'approvals','dependents',f->'dependents',
  'request',jsonb_build_object('operation','delete','request_id',gen_random_uuid(),'record_id',r.record_id,'scope_id',r.scope_id,
   'kind',r.kind,'reason',null,'dependents',f->'dependents'));
end $$;

-- The signed-in actor's own record: name, kind, authority, and the person accountable for them.
create function okb.okb_get_actor() returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare a okb.actor;
begin
 a:=okb_private.read_actor();
 return jsonb_build_object('actor_id',a.actor_id,'display_name',a.display_name,'actor_kind',a.actor_kind,
  'authority_class',a.authority_class,'requires_human_approval',a.requires_human_approval,
  'accountable_human_id',a.accountable_human_id,'accountable_human_name',okb_private.actor_name(a.accountable_human_id));
end $$;

create function okb.okb_get_scopes(p_cursor uuid default null,p_limit integer default 100) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare result jsonb;
begin
 perform okb_private.read_actor();
 if p_limit is null or p_limit not between 1 and 100 then raise exception 'Limit must be 1 through 100' using errcode='22023'; end if;
 with page as (select scope_id,code,display_name,description,enabled from okb.scope where p_cursor is null or scope_id>p_cursor order by scope_id limit p_limit)
 select jsonb_build_object('items',coalesce(jsonb_agg(to_jsonb(page) order by scope_id),'[]'::jsonb),
  'next_cursor',case when count(*)=p_limit then (array_agg(scope_id order by scope_id desc))[1] end) into result from page;
 return result;
end $$;

-- The records the actor may read, newest save first: each record's latest version at the cutoff,
-- with its kind, scope, title, and when and by whom it was saved. Filters by kind, by scope, and by
-- words that must all appear in the title, in any case. Deleted records are left out.
reset role;
set role okb_identity;
create or replace function okb_private.read_records(p_kind text,p_scope_id uuid,p_title text,
 p_cutoff bigint,p_cursor bigint,p_limit integer) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare rr uuid[]; m bigint; c bigint; words text[]; result jsonb;
begin
 perform okb_private.read_actor();
 rr:=array(select okb_private.readable_records());
 select coalesce(max(v.change_no),0) into m from okb.record_version v where v.record_id in (select unnest(rr));
 if p_cutoff is not null and (p_cutoff<0 or p_cutoff>m) then raise exception 'Cutoff outside accessible history' using errcode='22023'; end if;
 c:=coalesce(p_cutoff,m);
 if p_limit is null or p_limit not between 1 and 100 or (p_cursor is not null and p_cursor<1) then raise exception 'Invalid records page' using errcode='22023'; end if;
 if p_kind is not null and p_kind not in ('activity','decision','model','evidence') then raise exception 'Kind must be activity, decision, model or evidence' using errcode='22023'; end if;
 words:=array(select replace(replace(replace(w,'\','\\'),'%','\%'),'_','\_') from regexp_split_to_table(btrim(coalesce(p_title,'')),'\s+') w where w<>'');
 with latest as (select distinct on(v.record_id) v.record_id,v.version_id,v.version_number,v.change_no,v.title,v.recorded_at,v.executor_actor_id,r.kind,r.scope_id
  from okb.record_version v join okb.record r using(record_id)
  where r.deleted_at is null and r.record_id in (select unnest(rr)) and v.change_no<=c and (p_kind is null or r.kind=p_kind) and (p_scope_id is null or r.scope_id=p_scope_id)
  order by v.record_id,v.change_no desc),
 page as (select * from latest l where (p_cursor is null or l.change_no<p_cursor)
  and not exists(select 1 from unnest(words) w where l.title not ilike '%'||w||'%')
  order by l.change_no desc limit p_limit)
 select jsonb_build_object('cutoff',c,
  'items',coalesce(jsonb_agg(jsonb_build_object('record_id',record_id,'kind',kind,'scope_id',scope_id,'title',title,'version_id',version_id,
   'version_number',version_number,'change_no',change_no,'saved_at',recorded_at,'saved_by',okb_private.actor_name(executor_actor_id)) order by change_no desc),'[]'::jsonb),
  'next_cursor',case when count(*)=p_limit then min(change_no) end) into result from page;
 return result;
end $$;
revoke all on function okb_private.read_records(text,uuid,text,bigint,bigint,integer) from public, anon, authenticated;
grant execute on function okb_private.read_records(text,uuid,text,bigint,bigint,integer) to okb_owner, okb_reader;
reset role;
set role okb_reader;
create or replace function okb.okb_find_records(p_kind text default null,p_scope_id uuid default null,p_title text default null,
 p_cutoff bigint default null,p_cursor bigint default null,p_limit integer default 100) returns jsonb
language sql stable security definer set search_path=pg_catalog as $$
 select okb_private.read_records(p_kind,p_scope_id,p_title,p_cutoff,p_cursor,p_limit)
$$;

reset role;

-- ===================================================================
-- 5. Triggers and row-level security policies
-- ===================================================================
set role okb_owner;
revoke create on schema okb_private from okb_identity, okb_writer, okb_reader;
revoke create on schema okb from okb_writer, okb_reader;

create constraint trigger actor_human_reference after insert or update on okb.actor
 deferrable initially deferred for each row execute function okb_private.guard_actor_reference();
create trigger actor_change before insert or update or delete on okb.actor
 for each row execute function okb_private.guard_actor_change();
create trigger actor_change_audit after insert or update on okb.actor
 for each row execute function okb_private.log_actor_change();
create trigger actor_approver_remains after update on okb.actor
 for each statement execute function okb_private.guard_approver_remains();
create trigger actor_change_insert_guard before insert on okb.actor_change
 for each row execute function okb_private.guard_actor_change_log();
create trigger actor_change_immutable before update or delete or truncate on okb.actor_change
 for each statement execute function okb_private.guard_actor_change_log();
create trigger scope_guard before insert or update or delete on okb.scope
 for each row execute function okb_private.guard_scope();
create trigger record_immutable before insert or update or delete on okb.record
 for each row execute function okb_private.guard_version();
create trigger version_immutable before insert or update or delete on okb.record_version
 for each row execute function okb_private.guard_version();
create trigger link_immutable before insert or update or delete on okb.version_link
 for each row execute function okb_private.guard_version_link();
create trigger authorisation_guard before insert or update or delete on okb.authorisation
 for each row execute function okb_private.guard_authorisation();
create trigger record_deletion_guard before insert or update or delete on okb.record_deletion
 for each row execute function okb_private.guard_record_deletion();
create trigger record_deletion_immutable before truncate on okb.record_deletion
 for each statement execute function okb_private.guard_record_deletion();

create policy actor_identity_read on okb.actor for select to okb_identity using (true);
create policy actor_writer_read on okb.actor for select to okb_writer using (true);
create policy actor_reader_read on okb.actor for select to okb_reader
 using (actor_id=(select (okb_private.current_actor()).actor_id));

create policy scope_identity_read on okb.scope for select to okb_identity using (true);
create policy scope_writer_read on okb.scope for select to okb_writer using (true);
create policy scope_reader_read on okb.scope for select to okb_reader using (okb_private.can_see_scope(scope_id));

create policy record_identity_read on okb.record for select to okb_identity using (true);
create policy record_writer_read on okb.record for select to okb_writer using (okb_private.can_read_record(record_id));
create policy record_writer_insert on okb.record for insert to okb_writer
 with check (created_by=(select (okb_private.current_actor()).actor_id) and okb_private.can_insert_record(scope_id,kind));
create policy record_reader_read on okb.record for select to okb_reader using (okb_private.can_read_record(record_id));

create policy authorisation_identity_read on okb.authorisation for select to okb_identity using (true);
create policy authorisation_writer_read on okb.authorisation for select to okb_writer using (true);
create policy authorisation_writer_insert on okb.authorisation for insert to okb_writer
 with check (issued_by_actor_id=(select (okb_private.acting_actor()).actor_id));
create policy authorisation_writer_update on okb.authorisation for update to okb_writer using (true) with check (true);
create policy authorisation_reader_read on okb.authorisation for select to okb_reader
 using ((select (okb_private.acting_actor()).authority_class)='administrator'
 or executor_actor_id=(select (okb_private.acting_actor()).actor_id));

create policy version_identity_read on okb.record_version for select to okb_identity using (true);
create policy version_writer_read on okb.record_version for select to okb_writer using (okb_private.can_read_record(record_id));
create policy version_writer_insert on okb.record_version for insert to okb_writer
 with check (executor_actor_id=(select (okb_private.current_actor()).actor_id) and okb_private.can_insert_version(record_id,authorisation_id));
create policy version_reader_read on okb.record_version for select to okb_reader using (okb_private.can_read_record(record_id));

create policy link_identity_read on okb.version_link for select to okb_identity using (true);
create policy link_writer_read on okb.version_link for select to okb_writer using (okb_private.can_link(source_version_id,target_version_id));
create policy link_writer_insert on okb.version_link for insert to okb_writer with check (okb_private.can_link(source_version_id,target_version_id));
create policy link_reader_read on okb.version_link for select to okb_reader using (okb_private.can_link(source_version_id,target_version_id));

create policy deletion_identity_read on okb.record_deletion for select to okb_identity using (true);
create policy deletion_writer_read on okb.record_deletion for select to okb_writer using (true);
create policy deletion_reader_read on okb.record_deletion for select to okb_reader using (okb_private.can_read_record(record_id));

-- Explicit client denial; the table owner keeps administrative inspection. The reader's own policy
-- is actor_change_reader_read, in section 6.
create policy actor_change_client_denied on okb.actor_change for all to anon, authenticated using (false) with check (false);
reset role;

-- ===================================================================
-- 6. Client access: authenticated may use schema okb and execute okb_* only.
--    anon and PUBLIC get nothing. okb_private is never granted to clients.
-- ===================================================================
revoke execute on all functions in schema okb, okb_private from public, anon, authenticated;
revoke all on all tables in schema okb from public, anon, authenticated;
revoke all on all sequences in schema okb from public, anon, authenticated;
revoke all on schema okb_private from public, anon, authenticated;
grant usage on schema okb to authenticated;
do $$
declare f record;
begin
 for f in select p.oid::regprocedure as signature from pg_proc p join pg_namespace n on n.oid=p.pronamespace
 where n.nspname='okb' and p.proname like 'okb\_%' escape '\' loop
  execute format('revoke all on function %s from public,anon',f.signature);
  execute format('grant execute on function %s to authenticated',f.signature);
 end loop;
end $$;

-- Refresh the Data API schema cache. Expose schema okb (never okb_private)
-- under Data API settings in the dashboard; this script does not change that setting.
notify pgrst, 'reload schema';

-- ===================================================================
-- 7. Files: one private Storage bucket per scope, named after the scope's code.
--    In the scope, read permission lets an actor list and download its files, create lets
--    them upload, and read, create and edit together let them replace a file, because a
--    replace is an upload over the file it reads. Read with delete lets them delete any file
--    in the scope, because a delete finds the file it removes. A record's delete also needs a human administrator's approval, through okb_delete_record.
-- ===================================================================
-- The storage rules run as the signed-in actor, so their one check lives in a schema
-- of its own, which authenticated may use and the Data API never exposes. The check names
-- every bucket the actor may take an action in, and each rule asks it once per statement,
-- not once per file.
create schema okb_storage authorization okb_owner;
revoke all on schema okb_storage from public;
set role okb_owner;
grant create on schema okb_storage to okb_identity;
reset role;

set role okb_identity;
create function okb_storage.usable_buckets(p_action text) returns setof text
language sql stable security definer set search_path=pg_catalog as $$
 select s.code from okb.actor x
  join okb.actor h on h.actor_id=x.accountable_human_id
  join okb.scope s on s.enabled
  where x.auth_user_id=okb_private.request_auth_uid()
   and x.enabled and h.enabled and h.actor_kind='human'
   and (x.authority_class='administrator'
    or exists(select 1 from okb.authorisation z
     where z.executor_actor_id=x.actor_id and z.scope_id=s.scope_id and z.mode='standing_permission'
      and z.record_id is null and not z.own_records and p_action=any(z.allowed_actions)
      and okb_private.authority_live(z.authorisation_id)))
$$;
reset role;

set role okb_owner;
revoke create on schema okb_storage from okb_identity;
reset role;
revoke all on function okb_storage.usable_buckets(text) from public, anon;
grant usage on schema okb_storage to authenticated;
grant execute on function okb_storage.usable_buckets(text) to authenticated;

create policy "OKB: list and download with read permission" on storage.objects
 for select to authenticated using (bucket_id in (select okb_storage.usable_buckets('read')));
create policy "OKB: upload with create permission" on storage.objects
 for insert to authenticated with check (bucket_id in (select okb_storage.usable_buckets('create')));
create policy "OKB: replace with edit permission" on storage.objects
 for update to authenticated using (bucket_id in (select okb_storage.usable_buckets('edit')))
 with check (bucket_id in (select okb_storage.usable_buckets('edit')));
create policy "OKB: delete with delete permission" on storage.objects
 for delete to authenticated using (bucket_id in (select okb_storage.usable_buckets('delete')));

-- The plugins scope keeps each release of Big Puffin's own plugins, each scope whose code starts plugins_
-- keeps one workflow plugin's releases, and the guides scope keeps Big Puffin's guides. Their files change
-- only for an actor whose own live grant there carries the action: an administrator's authority alone reads
-- them and changes none. Of the access templates, only Big Puffin's grants create, edit and delete in plugins
-- and guides, and the administrator's business analyst gives Big Puffin's actor the same grant in each workflow plugin's scope.
set role okb_owner;
grant create on schema okb_storage to okb_identity;
reset role;
set role okb_identity;
create function okb_storage.granted_buckets(p_action text) returns setof text
language sql stable security definer set search_path=pg_catalog as $$
 select s.code from okb.actor x
  join okb.actor h on h.actor_id=x.accountable_human_id
  join okb.scope s on s.enabled
  where x.auth_user_id=okb_private.request_auth_uid()
   and x.enabled and h.enabled and h.actor_kind='human'
   and exists(select 1 from okb.authorisation z
     where z.executor_actor_id=x.actor_id and z.scope_id=s.scope_id and z.mode='standing_permission'
      and z.record_id is null and not z.own_records and p_action=any(z.allowed_actions)
      and okb_private.authority_live(z.authorisation_id))
$$;
reset role;
set role okb_owner;
revoke create on schema okb_storage from okb_identity;
reset role;
revoke all on function okb_storage.granted_buckets(text) from public, anon;
grant execute on function okb_storage.granted_buckets(text) to authenticated;
create policy "OKB: plugins files only with a plugins grant (upload)" on storage.objects as restrictive
 for insert to authenticated with check ((bucket_id not in ('plugins','guides') and not starts_with(bucket_id,'plugins_')) or bucket_id in (select okb_storage.granted_buckets('create')));
create policy "OKB: plugins files only with a plugins grant (replace)" on storage.objects as restrictive
 for update to authenticated using ((bucket_id not in ('plugins','guides') and not starts_with(bucket_id,'plugins_')) or bucket_id in (select okb_storage.granted_buckets('edit')))
 with check ((bucket_id not in ('plugins','guides') and not starts_with(bucket_id,'plugins_')) or bucket_id in (select okb_storage.granted_buckets('edit')));
create policy "OKB: plugins files only with a plugins grant (delete)" on storage.objects as restrictive
 for delete to authenticated using ((bucket_id not in ('plugins','guides') and not starts_with(bucket_id,'plugins_')) or bucket_id in (select okb_storage.granted_buckets('delete')));

-- A scope's private bucket is created with the scope, so no scope is ever without one.
-- The bucket must be the scope's own: an existing bucket of that name, private or not,
-- refuses the scope rather than becoming its bucket.
-- Owned by postgres, which may write storage.buckets; okb_owner may not.
create function okb_storage.create_scope_bucket() returns trigger
language plpgsql security definer set search_path=pg_catalog as $$
begin
 if exists(select 1 from storage.buckets where id=new.code or name=new.code) then
  raise exception 'A bucket named % already exists; a scope needs a private bucket of its own', new.code using errcode='23505';
 end if;
 insert into storage.buckets(id, name, public) values (new.code, new.code, false);
 return new;
end $$;
revoke all on function okb_storage.create_scope_bucket() from public, anon, authenticated;
create trigger scope_bucket after insert on okb.scope
 for each row execute function okb_storage.create_scope_bucket();

-- ===================================================================
-- 8. Audit log.
-- ===================================================================
-- Each upload, replacement, move and deletion of a file in a scope's bucket, and who made it.
-- Append-only, written only by the Storage trigger and by the listing of files already present.
set role okb_owner;
create table if not exists okb.file_event (
 event_id bigint generated always as identity primary key,
 at timestamptz not null default clock_timestamp(),
 event text not null check (event in ('uploaded','replaced','moved','deleted')),
 scope_id uuid not null,
 object_id uuid not null,
 name text not null,
 previous_name text,
 actor_id uuid references okb.actor(actor_id),
 auth_user_id uuid,
 login name not null default session_user,
 attributed_by text not null default 'none' check (attributed_by in ('sign_in','storage_owner','none'))
);
create index if not exists file_event_time_idx on okb.file_event(at desc);
create index if not exists file_event_scope_time_idx on okb.file_event(scope_id,at desc);
create index if not exists file_event_actor_idx on okb.file_event(actor_id);
alter table okb.file_event enable row level security;
revoke all on okb.file_event from public;
grant select on okb.file_event, okb.actor_change to okb_reader;

create or replace function okb_private.guard_file_event()
returns trigger language plpgsql set search_path=pg_catalog as $$
begin
 -- The one change allowed: an upgrade naming who made an event, while it sets okb.correcting_file_log.
 if tg_op='UPDATE' and current_setting('okb.correcting_file_log',true)='on'
   and (to_jsonb(new)-array['actor_id','auth_user_id','attributed_by'])=(to_jsonb(old)-array['actor_id','auth_user_id','attributed_by']) then
  return new;
 end if;
 raise exception 'The file log is append-only' using errcode='23514';
end $$;
revoke all on function okb_private.guard_file_event() from public, anon, authenticated;

-- Runs for every change to storage.objects, and logs those in a scope's bucket. The actor is the
-- OKB actor signed in to the request. Storage writes a file under its own login, with no sign-in,
-- so an upload, replacement or move is then attributed to the file's Storage owner, which Storage
-- sets from the person's sign-in. A deletion without a sign-in names nobody.
create or replace function okb_private.log_file_event()
returns trigger language plpgsql security definer set search_path=pg_catalog as $$
declare uid uuid:=okb_private.request_auth_uid(); how text:='sign_in'; who uuid; sc uuid; old_sc uuid;
begin
 if uid is null and tg_op<>'DELETE' then
  uid:=coalesce(new.owner,case when new.owner_id ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then new.owner_id::uuid end);
  how:='storage_owner';
 end if;
 if uid is null then how:='none'; end if;
 select actor_id into who from okb.actor where auth_user_id=uid;
 if tg_op in ('INSERT','UPDATE') then select scope_id into sc from okb.scope where code=new.bucket_id; end if;
 if tg_op in ('UPDATE','DELETE') then select scope_id into old_sc from okb.scope where code=old.bucket_id; end if;
 if tg_op='INSERT' and sc is not null then
  insert into okb.file_event(event,scope_id,object_id,name,actor_id,auth_user_id,attributed_by) values('uploaded',sc,new.id,new.name,who,uid,how);
 elsif tg_op='DELETE' and old_sc is not null then
  insert into okb.file_event(event,scope_id,object_id,name,actor_id,auth_user_id,attributed_by) values('deleted',old_sc,old.id,old.name,who,uid,how);
 elsif tg_op='UPDATE' and coalesce(sc,old_sc) is not null then
  if new.bucket_id is distinct from old.bucket_id or new.name is distinct from old.name then
   insert into okb.file_event(event,scope_id,object_id,name,previous_name,actor_id,auth_user_id,attributed_by)
   values('moved',coalesce(sc,old_sc),new.id,new.name,old.name,who,uid,how);
  end if;
  if sc is not null and old.metadata is not null and new.metadata->>'eTag' is distinct from old.metadata->>'eTag' then
   insert into okb.file_event(event,scope_id,object_id,name,actor_id,auth_user_id,attributed_by) values('replaced',sc,new.id,new.name,who,uid,how);
  end if;
 end if;
 return null;
end $$;
revoke all on function okb_private.log_file_event() from public, anon, authenticated;
reset role;

drop trigger if exists file_event_immutable on okb.file_event;
create trigger file_event_immutable before update or delete on okb.file_event
 for each row execute function okb_private.guard_file_event();
drop trigger if exists file_event_no_truncate on okb.file_event;
create trigger file_event_no_truncate before truncate on okb.file_event
 for each statement execute function okb_private.guard_file_event();
drop trigger if exists okb_file_event on storage.objects;
create trigger okb_file_event after insert or update or delete on storage.objects
 for each row execute function okb_private.log_file_event();

-- The files already in a scope's bucket, logged as uploaded by their Storage owner.
insert into okb.file_event(at,event,scope_id,object_id,name,actor_id,auth_user_id,attributed_by)
select o.created_at,'uploaded',s.scope_id,o.id,o.name,a.actor_id,u.uid,case when u.uid is null then 'none' else 'storage_owner' end
from storage.objects o join okb.scope s on s.code=o.bucket_id
cross join lateral (select coalesce(o.owner,case when o.owner_id ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then o.owner_id::uuid end) uid) u
left join okb.actor a on a.auth_user_id=u.uid
where o.archived_at is null and not exists(select 1 from okb.file_event f where f.object_id=o.id);

-- Who may read which events: an administrator every one, others their own actor's changes and
-- the file events in scopes where they hold read.
drop policy if exists actor_change_reader_read on okb.actor_change;
create policy actor_change_reader_read on okb.actor_change for select to okb_reader
 using ((select (okb_private.current_actor()).authority_class)='administrator'
 or actor_id=(select (okb_private.current_actor()).actor_id));
drop policy if exists file_event_reader_read on okb.file_event;
create policy file_event_reader_read on okb.file_event for select to okb_reader
 using (okb_private.scope_read_for((select (okb_private.current_actor()).actor_id),scope_id,null,null));

grant create on schema okb_private to okb_identity;
grant create on schema okb to okb_reader;

set role okb_identity;
-- A scope's name, by id: the audit log names the scope of a grant its reader may not open.
create or replace function okb_private.scope_name(p_scope uuid) returns text
language sql stable security definer set search_path=pg_catalog as $$
 select display_name from okb.scope where scope_id=p_scope
$$;
revoke all on function okb_private.scope_name(uuid) from public, anon, authenticated;
grant execute on function okb_private.scope_name(uuid) to okb_owner, okb_writer, okb_reader;
reset role;

set role okb_reader;
-- What happened from p_from until p_to, newest first, as far as the caller may read. Each item
-- names its time, event, scope, actor and subject, with the ids that lead to the full entry.
create or replace function okb.okb_get_audit(p_from timestamptz, p_to timestamptz, p_cursor text default null, p_limit integer default 100)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog as $$
declare a okb.actor; c_at bigint; c_key text; result jsonb;
begin
 a:=okb_private.read_actor();
 if p_limit is null or p_limit not between 1 and 100 then raise exception 'Limit must be 1 through 100' using errcode='22023'; end if;
 if p_from is null or p_to is null or p_from>=p_to then raise exception 'A period needs a start before its end' using errcode='22023'; end if;
 if p_cursor is not null then
  if p_cursor !~ '^[0-9]+/[a-z]:[0-9a-f-]+$' then raise exception 'Invalid audit cursor' using errcode='22023'; end if;
  c_at:=split_part(p_cursor,'/',1)::bigint; c_key:=split_part(p_cursor,'/',2);
 end if;
 with events as (
  select v.recorded_at at,'v:'||v.version_id::text k,'record_saved' event,r.scope_id,v.executor_actor_id actor_id,v.title subject,v.change_reason reason,
   jsonb_build_object('record_id',v.record_id,'kind',r.kind,'version_id',v.version_id,'version_number',v.version_number,
    'authorisation_id',v.authorisation_id,'accountable_human_id',v.accountable_human_id,'accountable_human_name',okb_private.actor_name(v.accountable_human_id)) details
  from okb_private.audit_versions(p_from,p_to) v cross join lateral (select v.kind,v.scope_id) r
  union all
  select d.deleted_at,'d:'||d.deletion_id::text,'record_deleted',d.scope_id,d.executor_actor_id,d.kind,d.reason,
   jsonb_build_object('record_id',d.record_id,'kind',d.kind,'deletion_id',d.deletion_id,'authorisation_id',d.authorisation_id,
    'accountable_human_id',d.accountable_human_id,'accountable_human_name',okb_private.actor_name(d.accountable_human_id),
    'approved_by_actor_id',z.issued_by_actor_id,'approved_by_name',okb_private.actor_name(z.issued_by_actor_id),'content_sha256',d.content_sha256)
  from okb.record_deletion d left join okb.authorisation z on z.authorisation_id=d.authorisation_id
  where d.deleted_at>=p_from and d.deleted_at<p_to
  union all
  select m.moved_at,'m:'||m.move_id::text,'record_moved',m.to_scope_id,m.executor_actor_id,
   coalesce(case when okb_private.can_read_record(m.record_id) then
    (select v.title from okb.record_version v where v.record_id=m.record_id order by v.change_no desc limit 1) end,m.kind),m.reason,
   jsonb_build_object('record_id',m.record_id,'kind',m.kind,'move_id',m.move_id,'request_id',m.request_id,
    'from_scope_id',m.from_scope_id,'from_scope_name',okb_private.scope_name(m.from_scope_id),
    'to_scope_id',m.to_scope_id,'to_scope_name',okb_private.scope_name(m.to_scope_id))
   ||case when a.authority_class='administrator' then jsonb_build_object('losing_access',m.losing_access,'gaining_access',m.gaining_access) else '{}'::jsonb end
  from okb.record_move m where m.moved_at>=p_from and m.moved_at<p_to
  union all
  select c.at,'c:'||lpad(c.event_id::text,19,'0'),'scope_renamed',c.scope_id,c.changed_by_actor_id,c.new_value,c.reason,
   jsonb_build_object('field',c.field,'old_value',c.old_value,'new_value',c.new_value)
  from okb.scope_change c where c.at>=p_from and c.at<p_to
  union all
  select s.created_at,'n:'||s.scope_id::text,'scope_created',s.scope_id,s.created_by,s.display_name,coalesce(s.created_reason,'Made at setup'),
   jsonb_build_object('code',s.code,'description',s.description)
  from okb.scope s where s.created_at>=p_from and s.created_at<p_to
  union all
  select x.at,'x:'||lpad(x.event_id::text,19,'0'),'scope_deleted',null::uuid,x.deleted_by_actor_id,x.display_name,x.reason,
   jsonb_build_object('deleted_scope_id',x.scope_id,'code',x.code,'description',x.description,'grants_removed',x.grants_removed)
  from okb.scope_deletion x where a.authority_class='administrator' and x.at>=p_from and x.at<p_to
  union all
  select z.issued_at,'g:'||z.authorisation_id::text,case when z.mode='explicit_approval' then 'approval_given' else 'grant_issued' end,z.scope_id,z.issued_by_actor_id,
   okb_private.actor_name(z.executor_actor_id),z.reason,
   jsonb_build_object('authorisation_id',z.authorisation_id,'executor_actor_id',z.executor_actor_id,'allowed_actions',z.allowed_actions,
    'record_kinds',z.record_kinds,'record_id',z.record_id,'own_records',z.own_records,'expires_at',z.expires_at)
  from okb.authorisation z where z.issued_at>=p_from and z.issued_at<p_to
  union all
  select z.revoked_at,'r:'||z.authorisation_id::text,'grant_revoked',z.scope_id,z.revoked_by_actor_id,
   okb_private.actor_name(z.executor_actor_id),z.revocation_reason,
   jsonb_build_object('authorisation_id',z.authorisation_id,'executor_actor_id',z.executor_actor_id,'allowed_actions',z.allowed_actions,'record_kinds',z.record_kinds)
  from okb.authorisation z where z.revoked_at>=p_from and z.revoked_at<p_to
  union all
  select c.changed_at,'a:'||c.change_id::text,case when c.old_value is null then 'actor_created' else 'actor_changed' end,null::uuid,c.changed_by_actor_id,
   okb_private.actor_name(c.actor_id),null::text,
   jsonb_build_object('changed_actor_id',c.actor_id)||case when c.old_value is null then '{}'::jsonb
    else jsonb_build_object('field',c.field,'old_value',c.old_value,'new_value',c.new_value) end
  from okb.actor_change c where c.changed_at>=p_from and c.changed_at<p_to and (c.old_value is not null or c.field='actor_id')
  union all
  select f.at,'f:'||lpad(f.event_id::text,19,'0'),'file_'||f.event,f.scope_id,f.actor_id,f.name,null::text,
   jsonb_build_object('object_id',f.object_id,'previous_name',f.previous_name,'attributed_by',f.attributed_by,'login',f.login)
  from okb.file_event f where f.at>=p_from and f.at<p_to
  union all
  select s.at,'s:'||lpad(s.event_id::text,19,'0'),s.event,null::uuid,s.actor_id,okb_private.actor_name(s.actor_id),null::text,
   jsonb_build_object('session_id',s.session_id,'auth_user_id',s.auth_user_id,'user_agent',s.user_agent,'ip',s.ip)
  from okb.sign_in_event s where s.at>=p_from and s.at<p_to),
 keyed as (select e.*,(extract(epoch from e.at)*1000000)::bigint micros from events e),
 page as (select * from keyed where p_cursor is null or (micros,k)<(c_at,c_key) order by micros desc,k desc limit p_limit)
 select jsonb_build_object(
  'items',coalesce(jsonb_agg(jsonb_build_object('at',p.at,'event',p.event,'scope_id',p.scope_id,'scope_name',okb_private.scope_name(p.scope_id),
    'actor_id',p.actor_id,'actor_name',okb_private.actor_name(p.actor_id),'subject',p.subject,'reason',p.reason)||p.details order by p.micros desc,p.k desc),'[]'::jsonb),
  'next_cursor',case when count(*)=p_limit then (array_agg(p.micros::text||'/'||p.k order by p.micros,p.k))[1] end) into result
 from page p;
 return result;
end $$;
reset role;

revoke create on schema okb_private from okb_identity;
revoke create on schema okb from okb_reader;
revoke all on function okb.okb_get_audit(timestamptz,timestamptz,text,integer) from public, anon;
grant execute on function okb.okb_get_audit(timestamptz,timestamptz,text,integer) to authenticated;
notify pgrst, 'reload schema';

-- ===================================================================
-- 8b. A plan's owner and a task's assignee.
-- ===================================================================
grant create on schema okb_private to okb_identity;
grant create on schema okb to okb_reader;

set role okb_identity;
-- The person who answers for an actor: the actor itself for a person, and its accountable
-- person for an agent or an application. A plan's owner is the person who answers for its creator.
create or replace function okb_private.actor_person(p_actor uuid) returns uuid
language sql stable security definer set search_path=pg_catalog as $$
 select accountable_human_id from okb.actor where actor_id=p_actor
$$;
-- The enabled people who can read activities in a scope, whose names hold every word given,
-- in any case. Used to find a task's assignee.
create or replace function okb_private.scope_people(p_scope uuid, p_name text) returns jsonb
language sql stable security definer set search_path=pg_catalog as $$
 select coalesce(jsonb_agg(jsonb_build_object('actor_id',a.actor_id,'display_name',a.display_name) order by a.display_name,a.actor_id),'[]'::jsonb)
 from okb.actor a where a.actor_kind='human' and a.enabled
  and okb_private.scope_read_for(a.actor_id,p_scope,'activity',null)
  and not exists(select 1 from regexp_split_to_table(btrim(coalesce(p_name,'')),'\s+') w where w<>'' and strpos(lower(a.display_name),lower(w))=0)
$$;
revoke all on function okb_private.actor_person(uuid), okb_private.scope_people(uuid,text) from public, anon, authenticated;
grant execute on function okb_private.actor_person(uuid), okb_private.scope_people(uuid,text) to okb_owner, okb_writer, okb_reader;
reset role;

set role okb_reader;
-- The people a task in a scope can be assigned to, for an actor who can read the scope. An actor
-- who cannot read it gets none.
create or replace function okb.okb_find_people(p_scope_id uuid, p_name text default null) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
begin
 perform okb_private.read_actor();
 if p_scope_id is null or not okb_private.can_read_scope(p_scope_id) then return jsonb_build_object('items','[]'::jsonb); end if;
 return jsonb_build_object('items',okb_private.scope_people(p_scope_id,p_name));
end $$;

-- The tasks assigned to the caller that they may read, at their latest version at the cutoff,
-- soonest finish first. Completed and cancelled tasks only when p_include_closed is true.
reset role;
set role okb_identity;
create or replace function okb_private.read_assigned(p_include_closed boolean, p_cutoff bigint,
 p_cursor integer, p_limit integer) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog set "TimeZone" to 'UTC' as $$
declare rr uuid[]; m bigint; c bigint; me uuid; obs timestamptz:=clock_timestamp(); result jsonb;
begin
 perform okb_private.read_actor();
 rr:=array(select okb_private.readable_records());
 select coalesce(max(v.change_no),0) into m from okb.record_version v where v.record_id in (select unnest(rr));
 if p_cutoff is not null and (p_cutoff<0 or p_cutoff>m) then raise exception 'Cutoff outside accessible history' using errcode='22023'; end if;
 c:=coalesce(p_cutoff,m);
 me:=(okb_private.read_actor()).actor_id;
 if p_limit is null or p_limit not between 1 and 100 or (p_cursor is not null and p_cursor<0) then raise exception 'Invalid assigned tasks page' using errcode='22023'; end if;
 with latest as (select distinct on(v.record_id) v.*,r.scope_id from okb.record_version v join okb.record r using(record_id)
  where r.kind='activity' and r.deleted_at is null and r.record_id in (select unnest(rr)) and v.change_no<=c order by v.record_id,v.change_no desc),
 mine as (select l.*,okb_private.activity_state(l.payload->>'state') state,
  coalesce(l.payload->>'forecast_finish_at',l.payload->>'baseline_finish_at')::timestamptz finish_at
  from latest l where l.payload->>'assignee_actor_id'=me::text
  and (coalesce(p_include_closed,false) or okb_private.activity_state(l.payload->>'state') not in ('completed','cancelled'))),
 page as (select * from mine order by finish_at nulls last,record_id offset coalesce(p_cursor,0) limit p_limit)
 select jsonb_build_object('cutoff',c,'observed_at',obs,
  'items',coalesce(jsonb_agg(jsonb_build_object('record_id',q.record_id,'scope_id',q.scope_id,'scope_name',okb_private.scope_name(q.scope_id),
   'title',q.title,'version_id',q.version_id,'version_number',q.version_number,'index',q.payload->>'index','state',q.state,
   'description',q.payload->>'description','completion_requirements',q.payload->>'completion_requirements',
   'baseline_finish_at',q.payload->>'baseline_finish_at','forecast_finish_at',q.payload->>'forecast_finish_at',
   'overdue_seconds',case when q.state not in ('completed','cancelled') and q.finish_at is not null then greatest(0,extract(epoch from(obs-q.finish_at))) end,
   'blockers',q.payload->'blockers',
   'parent',(select jsonb_build_object('record_id',pv.record_id,'title',pl.title) from okb.version_link vl
     join okb.record_version pv on pv.version_id=vl.target_version_id join latest pl on pl.record_id=pv.record_id
     where vl.source_version_id=q.version_id and vl.relation='parent'),
   'unfinished_dependencies',(select count(*) from okb.version_link vl join okb.record_version dv on dv.version_id=vl.target_version_id
     join latest d on d.record_id=dv.record_id where vl.source_version_id=q.version_id and vl.relation='depends_on'
     and okb_private.activity_state(d.payload->>'state')<>'completed'))
   order by q.finish_at nulls last,q.record_id),'[]'::jsonb),
  'next_cursor',case when count(*)=p_limit then coalesce(p_cursor,0)+p_limit end) into result from page q;
 return result;
end $$;
revoke all on function okb_private.read_assigned(boolean,bigint,integer,integer) from public, anon, authenticated;
grant execute on function okb_private.read_assigned(boolean,bigint,integer,integer) to okb_owner, okb_reader;
reset role;
set role okb_reader;
create or replace function okb.okb_get_assigned(p_include_closed boolean default false, p_cutoff bigint default null,
 p_cursor integer default null, p_limit integer default 100) returns jsonb
language sql stable security definer set search_path=pg_catalog as $$
 select okb_private.read_assigned(p_include_closed,p_cutoff,p_cursor,p_limit)
$$;
reset role;

revoke create on schema okb_private from okb_identity;
revoke create on schema okb from okb_reader;
revoke all on function okb.okb_find_people(uuid,text), okb.okb_get_assigned(boolean,bigint,integer,integer) from public, anon;
grant execute on function okb.okb_find_people(uuid,text), okb.okb_get_assigned(boolean,bigint,integer,integer) to authenticated;
notify pgrst, 'reload schema';

-- ===================================================================
-- 8c. Sign-ins.
-- ===================================================================
-- Each sign-in and sign-out, as Supabase Auth opens and ends a session. Append-only, written only
-- by the trigger on auth.sessions and by the listing of the sessions open when this section runs.
set role okb_owner;
create table if not exists okb.sign_in_event (
 event_id bigint generated always as identity primary key,
 at timestamptz not null default clock_timestamp(),
 event text not null check (event in ('signed_in','signed_out','session_expired')),
 session_id uuid not null,
 auth_user_id uuid not null,
 actor_id uuid references okb.actor(actor_id),
 user_agent text,
 ip text
);
create index if not exists sign_in_event_time_idx on okb.sign_in_event(at desc);
create index if not exists sign_in_event_actor_idx on okb.sign_in_event(actor_id);
alter table okb.sign_in_event enable row level security;
revoke all on okb.sign_in_event from public;
grant select on okb.sign_in_event to okb_reader;

create or replace function okb_private.guard_sign_in_event()
returns trigger language plpgsql set search_path=pg_catalog as $$
begin
 raise exception 'The sign-in log is append-only' using errcode='23514';
end $$;
revoke all on function okb_private.guard_sign_in_event() from public, anon, authenticated;

-- Runs for each session Supabase Auth opens or ends. A sign-in never fails on the log: an error
-- here is raised as a warning, and the session goes ahead unlogged.
create or replace function okb_private.log_sign_in_event()
returns trigger language plpgsql security definer set search_path=pg_catalog as $$
begin
 begin
  if tg_op='INSERT' then
   insert into okb.sign_in_event(at,event,session_id,auth_user_id,actor_id,user_agent,ip)
   values(coalesce(new.created_at,clock_timestamp()),'signed_in',new.id,new.user_id,
    (select actor_id from okb.actor where auth_user_id=new.user_id),new.user_agent,host(new.ip));
  else
   -- A session Supabase Auth removes after its expiry ended by itself, with no one signing out.
   insert into okb.sign_in_event(event,session_id,auth_user_id,actor_id,user_agent,ip)
   values(case when old.not_after is not null and old.not_after<=clock_timestamp() then 'session_expired' else 'signed_out' end,
    old.id,old.user_id,(select actor_id from okb.actor where auth_user_id=old.user_id),old.user_agent,host(old.ip));
  end if;
 exception when others then
  raise warning 'OKB could not log a sign-in: %',sqlerrm;
 end;
 return null;
end $$;
revoke all on function okb_private.log_sign_in_event() from public, anon, authenticated;
reset role;

drop trigger if exists sign_in_event_immutable on okb.sign_in_event;
create trigger sign_in_event_immutable before update or delete on okb.sign_in_event
 for each row execute function okb_private.guard_sign_in_event();
drop trigger if exists sign_in_event_no_truncate on okb.sign_in_event;
create trigger sign_in_event_no_truncate before truncate on okb.sign_in_event
 for each statement execute function okb_private.guard_sign_in_event();
-- postgres may create a trigger on auth.sessions, but only its owner may drop one.
do $$
begin
 if not exists(select 1 from pg_trigger where tgname='okb_sign_in_event' and tgrelid='auth.sessions'::regclass) then
  create trigger okb_sign_in_event after insert or delete on auth.sessions
   for each row execute function okb_private.log_sign_in_event();
 end if;
end $$;

-- Only an administrator reads the sign-in log.
drop policy if exists sign_in_event_reader_read on okb.sign_in_event;
create policy sign_in_event_reader_read on okb.sign_in_event for select to okb_reader
 using ((select (okb_private.current_actor()).authority_class)='administrator');

-- The sessions already open, logged as signed in when they opened.
insert into okb.sign_in_event(at,event,session_id,auth_user_id,actor_id,user_agent,ip)
select coalesce(s.created_at,clock_timestamp()),'signed_in',s.id,s.user_id,a.actor_id,s.user_agent,host(s.ip)
from auth.sessions s left join okb.actor a on a.auth_user_id=s.user_id
where not exists(select 1 from okb.sign_in_event e where e.session_id=s.id and e.event='signed_in');

-- Each actor with a login, with their sign-in, last activity and open sessions, latest activity
-- first. Owned by postgres, the one role that reads auth's tables; okb_get_sign_ins checks the caller.
create or replace function okb_private.sign_ins() returns jsonb
language sql stable security definer set search_path=pg_catalog as $$
 select coalesce(jsonb_agg(i order by (i->>'last_active_at')::timestamptz desc nulls last, i->>'actor_name'),'[]'::jsonb)
 from (
  select jsonb_build_object('actor_id',x.actor_id,'actor_name',x.display_name,'actor_kind',x.actor_kind,
   'authority_class',x.authority_class,'enabled',x.enabled,'email',u.email,'login_created_at',u.created_at,
   'last_sign_in_at',u.last_sign_in_at,
   'last_active_at',greatest((select max(greatest(s.refreshed_at at time zone 'UTC',s.updated_at)) from auth.sessions s where s.user_id=u.id),u.last_sign_in_at),
   'open_sessions',(select count(*) from auth.sessions s where s.user_id=u.id and (s.not_after is null or s.not_after>now())),
   'latest_session',(select jsonb_build_object('signed_in_at',s.created_at,'user_agent',s.user_agent,'ip',host(s.ip))
     from auth.sessions s where s.user_id=u.id
     order by greatest(s.refreshed_at at time zone 'UTC',s.updated_at,s.created_at) desc nulls last limit 1)) i
  from okb.actor x join auth.users u on u.id=x.auth_user_id) z
$$;
revoke all on function okb_private.sign_ins() from public, anon, authenticated;
grant execute on function okb_private.sign_ins() to okb_reader;

grant create on schema okb to okb_reader;
set role okb_reader;
-- Who has signed in to OKB and when, for an administrator.
create or replace function okb.okb_get_sign_ins() returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare a okb.actor;
begin
 a:=okb_private.read_actor();
 if a.authority_class is distinct from 'administrator' then raise exception 'Administrator required' using errcode='42501'; end if;
 return jsonb_build_object('items',okb_private.sign_ins());
end $$;
reset role;
revoke create on schema okb from okb_reader;
revoke all on function okb.okb_get_sign_ins() from public, anon;
grant execute on function okb.okb_get_sign_ins() to authenticated;
notify pgrst, 'reload schema';

-- ===================================================================
-- 8d. Task functions.
-- ===================================================================
-- A person names a scope by its id, code or name, and a record by its id or exact title. Each task
-- function fills in the rest of a save request and saves it with okb_save_version, or with
-- p_preview returns the request and grant it would save with. Each runs as the signed-in actor and
-- calls only OKB's own functions, so it reaches nothing a direct call to them does not. Its helpers
-- live in a schema of their own, which authenticated may use and the Data API never exposes.
create schema if not exists okb_task authorization okb_owner;
revoke all on schema okb_task from public;
grant usage on schema okb_task to authenticated, okb_reader;
set role okb_owner;
grant create on schema okb_task to okb_reader;
reset role;
grant create on schema okb to okb_reader;

set role okb_reader;
-- A version's links, each with its target's record and kind, and the title, index and id of the
-- target's latest version, as the caller may read them.
create or replace function okb_task.version_links(p_version_id uuid) returns jsonb
language sql stable security definer set search_path=pg_catalog as $$
 select coalesce(jsonb_agg(jsonb_build_object('link_id',l.link_id,'relation',l.relation,'target_version_id',l.target_version_id,
   'target_record_id',tv.record_id,'target_kind',r.kind,'target_title',lv.title,'target_index',lv.payload->>'index',
   'target_latest_version_id',lv.version_id,
   'target_deleted',r.deleted_at is not null,'locator',l.locator,'note',l.note) order by l.link_id),'[]'::jsonb)
 from okb.version_link l left join okb.record_version tv on tv.version_id=l.target_version_id
  left join okb.record r on r.record_id=tv.record_id
  left join lateral (select cv.version_id,cv.title,cv.payload from okb.record_version cv where cv.record_id=tv.record_id order by cv.change_no desc limit 1) lv on true
 where l.source_version_id=p_version_id
$$;
reset role;

-- A save request's shape checks, which a preview runs before it returns.
set role okb_owner;
grant create on schema okb_task to okb_writer;
reset role;
set role okb_writer;
create or replace function okb_task.check_shape(p_request jsonb) returns void
language sql stable security definer set search_path=pg_catalog as $$
 select okb_private.validate_shape(p_request)
$$;
reset role;
set role okb_owner;
revoke create on schema okb_task from okb_writer;
reset role;

set role okb_owner;
-- Every scope, from okb_get_scopes.
create or replace function okb_task.scopes() returns jsonb
language plpgsql stable set search_path=pg_catalog as $$
declare page jsonb; cur uuid; acc jsonb:='[]'::jsonb;
begin
 loop
  page:=okb.okb_get_scopes(cur,100);
  acc:=acc||(page->'items');
  cur:=(page->>'next_cursor')::uuid;
  exit when cur is null;
 end loop;
 return acc;
end $$;

-- The scope named by its id, then its code, then its name, in any case.
create or replace function okb_task.scope(p_scope text) returns jsonb
language plpgsql stable set search_path=pg_catalog as $$
declare all_scopes jsonb:=okb_task.scopes(); s text:=lower(btrim(coalesce(p_scope,''))); hits jsonb; k text;
begin
 foreach k in array array['scope_id','code','display_name'] loop
  select coalesce(jsonb_agg(x),'[]'::jsonb) into hits from jsonb_array_elements(all_scopes) x where lower(x->>k)=s;
  if jsonb_array_length(hits)=1 then return hits->0; end if;
  if jsonb_array_length(hits)>1 then
   raise exception 'More than one scope has the name "%": %',p_scope,(select string_agg(format('%s (code %s, id %s)',x->>'display_name',x->>'code',x->>'scope_id'),'; ') from jsonb_array_elements(hits) x)
    using errcode='22023';
  end if;
 end loop;
 raise exception 'Scope unavailable: no scope has the id, code or name "%"',p_scope using errcode='42501';
end $$;

create or replace function okb_task.scope_name(p_scope_id uuid) returns text
language sql stable set search_path=pg_catalog as $$
 select x->>'display_name' from jsonb_array_elements(okb_task.scopes()) x where x->>'scope_id'=p_scope_id::text
$$;

-- The record named by its id, or by its exact title in any case among the records the caller may read.
create or replace function okb_task.record_id(p_record text) returns uuid
language plpgsql stable set search_path=pg_catalog as $$
declare t text:=btrim(coalesce(p_record,'')); page jsonb; cut bigint; cur bigint; hits jsonb:='[]'::jsonb;
begin
 if t='' then raise exception 'Name a record by its id or its title' using errcode='22023'; end if;
 if t ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then return t::uuid; end if;
 loop
  page:=okb.okb_find_records(null,null,t,cut,cur,100);
  cut:=(page->>'cutoff')::bigint;
  hits:=hits||coalesce((select jsonb_agg(x) from jsonb_array_elements(page->'items') x where lower(btrim(x->>'title'))=lower(t)),'[]'::jsonb);
  cur:=(page->>'next_cursor')::bigint;
  exit when cur is null;
 end loop;
 if jsonb_array_length(hits)=1 then return (hits->0->>'record_id')::uuid; end if;
 if jsonb_array_length(hits)=0 then raise exception 'Record unavailable: no record you can read has the title "%"',t using errcode='42501'; end if;
 raise exception 'More than one record has the title "%": %',t,
  (select string_agg(format('%s (%s, saved %s, id %s)',x->>'title',okb_task.scope_name((x->>'scope_id')::uuid),x->>'saved_at',x->>'record_id'),'; ')
   from jsonb_array_elements(hits) x) using errcode='22023';
end $$;

-- A record's latest version and links, from okb_get_record.
create or replace function okb_task.latest(p_record_id uuid) returns jsonb
language plpgsql stable set search_path=pg_catalog as $$
declare r jsonb:=okb.okb_get_record(p_record_id);
begin
 if r is null then raise exception 'Record unavailable' using errcode='42501'; end if;
 if r ? 'deleted' then raise exception 'The record was deleted' using errcode='23514'; end if;
 return r;
end $$;

-- A record's kind, from the fields its payload holds.
create or replace function okb_task.kind(p_payload jsonb) returns text
language sql immutable set search_path=pg_catalog as $$
 select case when p_payload ? 'activity_kind' then 'activity' when p_payload ? 'question' then 'decision'
  when p_payload ? 'standing' then 'evidence' when p_payload ? 'model_kind' then 'model' end
$$;

-- A new record's fields, each at its empty value.
create or replace function okb_task.empty_payload(p_kind text) returns jsonb
language sql immutable set search_path=pg_catalog as $$
 select case p_kind
  when 'activity' then jsonb_build_object('activity_kind','task','state','pending','description','','owner_actor_id',null,'completion_requirements','',
   'completion_note','','baseline_start_at',null,'baseline_finish_at',null,'forecast_start_at',null,'forecast_finish_at',null,
   'blockers','[]'::jsonb,'external_references','[]'::jsonb)
  when 'decision' then jsonb_build_object('question','','alternatives','[]'::jsonb,'decision','','rationale','','decided_on',null)
  when 'evidence' then jsonb_build_object('summary','','source_reference',null,'source_date',null,'standing','','limitations','')
  when 'model' then jsonb_build_object('model_kind','','source_version','','source_status','','description','',
   'graph',jsonb_build_object('format_version',1,'nodes','[]'::jsonb,'edges','[]'::jsonb))
 end
$$;

-- A record's links as a save request carries them.
create or replace function okb_task.request_links(p_record jsonb) returns jsonb
language sql immutable set search_path=pg_catalog as $$
 select coalesce(jsonb_agg(jsonb_strip_nulls(jsonb_build_object('target_version_id',l->'target_version_id','relation',l->'relation',
  'locator',l->'locator','note',l->'note')) order by (l->>'link_id')::uuid),'[]'::jsonb)
 from jsonb_array_elements(coalesce(p_record->'links','[]'::jsonb)) l
$$;

-- The actions a change needs, as okb_save_version reckons them.
create or replace function okb_task.actions(p_kind text, p_old jsonb, p_new jsonb) returns text[]
language plpgsql immutable set search_path=pg_catalog as $$
declare a text[]; o text; n text;
begin
 if p_old is null then
  a:=array['create'];
  if p_kind='decision' and coalesce(p_new->>'decision','')<>'' then a:=a||'decide'::text; end if;
  return a;
 end if;
 a:=array['edit'];
 if p_kind='activity' then
  o:=case p_old->>'state' when 'planned' then 'pending' when 'active' then 'in_progress' when 'on_hold' then 'paused' else p_old->>'state' end;
  n:=p_new->>'state';
  if o<>n then
   a:=a||case when n='in_progress' and o='completed' then 'reopen' when n='in_progress' then 'start' when n='paused' then 'hold'
    when n='completed' then 'complete' else 'cancel' end;
  end if;
 elsif p_kind='decision' and p_new->'decision' is distinct from p_old->'decision' then
  a:=a||'decide'::text;
 end if;
 return a;
end $$;

-- The grant to save a request with: none for a person who is an administrator, or for an actor whose
-- every save needs an approval; otherwise the caller's live standing grant in the request's scope that
-- covers its kind, its record and every action, soonest expiry first.
create or replace function okb_task.grant_for(p_request jsonb, p_actions text[]) returns uuid
language plpgsql stable set search_path=pg_catalog as $$
declare me jsonb:=okb.okb_get_actor(); page jsonb; cur uuid; acc jsonb:='[]'::jsonb; g uuid;
begin
 if (me->>'actor_kind'='human' and me->>'authority_class'='administrator') or (me->>'requires_human_approval')::boolean then return null; end if;
 loop
  page:=okb.okb_get_authorisations((me->>'actor_id')::uuid,cur,100);
  acc:=acc||(page->'items');
  cur:=(page->>'next_cursor')::uuid;
  exit when cur is null;
 end loop;
 select (z->>'authorisation_id')::uuid into g from jsonb_array_elements(acc) z
 where z->>'mode'='standing_permission' and z->>'revoked_at' is null
  and (z->>'expires_at' is null or (z->>'expires_at')::timestamptz>clock_timestamp())
  and z->>'scope_id'=p_request->>'scope_id'
  and (z->'record_kinds') ? (p_request->>'kind')
  and (z->>'record_id' is null or z->>'record_id'=p_request->>'record_id')
  and (select coalesce(bool_and((z->'allowed_actions') ? x),true) from unnest(p_actions) x)
 order by (z->>'own_records')::boolean,(z->>'expires_at')::timestamptz nulls last,z->>'authorisation_id' limit 1;
 if g is null then
  raise exception 'No grant of yours covers % on % records in %. An administrator can grant it, or approve this exact change',
   array_to_string(p_actions,', '),p_request->>'kind',okb_task.scope_name((p_request->>'scope_id')::uuid) using errcode='42501';
 end if;
 return g;
end $$;

-- Saves a request with its grant, or returns both for p_preview.
create or replace function okb_task.save(p_request jsonb, p_actions text[], p_preview boolean) returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare g uuid:=okb_task.grant_for(p_request,p_actions);
begin
 if coalesce(p_preview,false) then
  perform okb_task.check_shape(p_request);
  return jsonb_build_object('preview',true,'request',p_request,'authorisation_id',g,'actions',to_jsonb(p_actions));
 end if;
 if (okb.okb_get_actor()->>'requires_human_approval')::boolean then
  raise exception 'Every save by this actor needs a person''s approval. Save the preview''s request with an approval, as the okb:records skill''s section 5 describes'
   using errcode='42501';
 end if;
 return okb.okb_save_version(p_request,g);
end $$;

-- A new version of a record: its latest payload with p_fields merged in, its title or p_title, and its
-- links or p_links.
create or replace function okb_task.change(p_record_id uuid, p_reason text, p_fields jsonb, p_title text, p_links jsonb, p_preview boolean) returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare r jsonb:=okb_task.latest(p_record_id); v jsonb:=r->'version'; k text:=okb_task.kind(v->'payload'); payload jsonb; req jsonb;
begin
 if jsonb_typeof(coalesce(p_fields,'{}'::jsonb))<>'object' then raise exception 'The fields are a JSON object' using errcode='22023'; end if;
 payload:=(v->'payload')||coalesce(p_fields,'{}'::jsonb);
 req:=jsonb_build_object('request_id',gen_random_uuid(),'record_id',v->'record_id','scope_id',v->'scope_id','kind',k,
  'expected_previous_version_id',v->'version_id','title',coalesce(p_title,v->>'title'),'reason',p_reason,'payload',payload,
  'links',coalesce(p_links,okb_task.request_links(r)));
 return okb_task.save(req,okb_task.actions(k,v->'payload',payload),p_preview);
end $$;

-- A new record in a scope, with an optional parent plan. A new activity's owner is the person who
-- answers for the caller, unless p_fields names one.
create or replace function okb_task.add(p_scope_id uuid, p_kind text, p_title text, p_reason text, p_fields jsonb, p_parent_id uuid, p_preview boolean) returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare payload jsonb; links jsonb:='[]'::jsonb; req jsonb;
begin
 if p_kind is null or p_kind not in ('activity','decision','evidence','model') then
  raise exception 'Kind must be activity, decision, model or evidence' using errcode='22023';
 end if;
 if jsonb_typeof(coalesce(p_fields,'{}'::jsonb))<>'object' then raise exception 'The fields are a JSON object' using errcode='22023'; end if;
 payload:=okb_task.empty_payload(p_kind)||coalesce(p_fields,'{}'::jsonb);
 if p_kind='activity' and coalesce(payload->'owner_actor_id','null'::jsonb)='null'::jsonb then
  payload:=payload||jsonb_build_object('owner_actor_id',okb.okb_get_actor()->'accountable_human_id');
 end if;
 if p_kind='activity' and payload->>'activity_kind'='task' and not payload ? 'task_type' then payload:=payload||'{"task_type":"work"}'; end if;
 if p_parent_id is not null then
  links:=jsonb_build_array(jsonb_build_object('target_version_id',okb_task.latest(p_parent_id)->'version'->'version_id','relation','parent'));
 end if;
 req:=jsonb_build_object('request_id',gen_random_uuid(),'record_id',gen_random_uuid(),'scope_id',p_scope_id,'kind',p_kind,
  'expected_previous_version_id',null,'title',p_title,'reason',p_reason,'payload',payload,'links',links);
 return okb_task.save(req,okb_task.actions(p_kind,null,payload),p_preview);
end $$;

-- The activities in a scope, from okb_get_progress.
create or replace function okb_task.activities(p_scope_id uuid) returns jsonb
language plpgsql stable set search_path=pg_catalog as $$
declare page jsonb; cut bigint; obs timestamptz; cur uuid; acc jsonb:='[]'::jsonb;
begin
 loop
  page:=okb.okb_get_progress(cut,obs,cur,100,p_scope_id);
  cut:=(page->>'cutoff')::bigint; obs:=(page->>'observed_at')::timestamptz;
  acc:=acc||(page->'items');
  cur:=(page->>'next_cursor')::uuid;
  exit when cur is null;
 end loop;
 return acc;
end $$;

-- A task's parent plan, and the indexes of the plan's activities.
create or replace function okb_task.task(p_record_id uuid) returns jsonb
language plpgsql stable set search_path=pg_catalog as $$
declare r jsonb:=okb_task.latest(p_record_id); v jsonb:=r->'version'; plan uuid; indexes jsonb;
begin
 if v->'payload'->>'activity_kind' is distinct from 'task' then raise exception 'Name a task' using errcode='22023'; end if;
 select (l->>'target_record_id')::uuid into plan from jsonb_array_elements(okb_task.version_links((v->>'version_id')::uuid)) l where l->>'relation'='parent';
 select coalesce(jsonb_agg(a->'payload'->'index'),'[]'::jsonb) into indexes from jsonb_array_elements(okb_task.activities((v->>'scope_id')::uuid)) a
  where a->'payload' ? 'index' and a->'parent'->>'record_id' is not distinct from plan::text;
 return jsonb_build_object('record',r,'plan_id',plan,'indexes',indexes);
end $$;

-- A record's links as a save request carries them, with a link of a relation to the target record's
-- latest version. It replaces the record's link of that relation to the same record, and a parent
-- replaces any other parent.
create or replace function okb_task.links_with(p_record jsonb, p_target_id uuid, p_relation text, p_note text, p_locator text) returns jsonb
language plpgsql stable set search_path=pg_catalog as $$
declare links jsonb;
begin
 select coalesce(jsonb_agg(jsonb_strip_nulls(jsonb_build_object('target_version_id',l->'target_version_id','relation',l->'relation','locator',l->'locator','note',l->'note'))
  order by (l->>'link_id')::uuid),'[]'::jsonb) into links
 from jsonb_array_elements(p_record->'links') l
 where not exists(select 1 from jsonb_array_elements(okb_task.version_links((p_record->'version'->>'version_id')::uuid)) m
  where m->>'link_id'=l->>'link_id' and m->>'relation'=p_relation and (m->>'target_record_id'=p_target_id::text or p_relation='parent'));
 return links||jsonb_build_array(jsonb_strip_nulls(jsonb_build_object('target_version_id',okb_task.latest(p_target_id)->'version'->'version_id',
  'relation',p_relation,'locator',p_locator,'note',p_note)));
end $$;
reset role;

set role okb_reader;
-- A record's latest version, its scope's name, and each link with its target's title and index.
create or replace function okb.okb_show_record(p_record text) returns jsonb
language plpgsql stable set search_path=pg_catalog as $$
declare r jsonb:=okb_task.latest(okb_task.record_id(p_record)); v jsonb:=r->'version';
begin
 return jsonb_build_object('record_id',v->'record_id','scope_id',v->'scope_id','scope_name',okb_task.scope_name((v->>'scope_id')::uuid),
  'kind',okb_task.kind(v->'payload'),'title',v->'title','version_id',v->'version_id','version_number',v->'version_number',
  'saved_at',v->'recorded_at','reason',v->'change_reason','payload',v->'payload',
  'links',(select coalesce(jsonb_agg(l-'link_id' order by (l->>'link_id')::uuid),'[]'::jsonb) from jsonb_array_elements(okb_task.version_links((v->>'version_id')::uuid)) l));
end $$;

-- A new record. Fields not given take their empty value; a new task's type is work.
create or replace function okb.okb_add_record(p_scope text, p_kind text, p_title text, p_reason text, p_fields jsonb default '{}',
 p_parent text default null, p_preview boolean default false) returns jsonb
language sql set search_path=pg_catalog as $$
 select okb_task.add((okb_task.scope(p_scope)->>'scope_id')::uuid,p_kind,p_title,p_reason,p_fields,
  case when p_parent is not null then okb_task.record_id(p_parent) end,p_preview)
$$;

-- A new version with the given fields changed, and the title when one is given.
create or replace function okb.okb_change_record(p_record text, p_reason text, p_fields jsonb default '{}', p_title text default null,
 p_preview boolean default false) returns jsonb
language sql set search_path=pg_catalog as $$
 select okb_task.change(okb_task.record_id(p_record),p_reason,p_fields,p_title,null,p_preview)
$$;

-- An activity's new state, with its completion note when one is given.
create or replace function okb.okb_set_state(p_record text, p_state text, p_reason text, p_note text default null,
 p_preview boolean default false) returns jsonb
language sql set search_path=pg_catalog as $$
 select okb_task.change(okb_task.record_id(p_record),p_reason,
  jsonb_build_object('state',p_state)||case when p_note is not null then jsonb_build_object('completion_note',p_note) else '{}'::jsonb end,null,null,p_preview)
$$;

-- A link to the target's latest version. It replaces a link of the same relation to the same record,
-- and a parent replaces any other parent.
create or replace function okb.okb_link(p_record text, p_target text, p_relation text, p_reason text, p_note text default null,
 p_locator text default null, p_preview boolean default false) returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare rid uuid:=okb_task.record_id(p_record);
begin
 return okb_task.change(rid,p_reason,'{}'::jsonb,null,
  okb_task.links_with(okb_task.latest(rid),okb_task.record_id(p_target),p_relation,p_note,p_locator),p_preview);
end $$;

-- A new version without the record's link of a relation to the target record.
create or replace function okb.okb_unlink(p_record text, p_target text, p_relation text, p_reason text,
 p_preview boolean default false) returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare rid uuid:=okb_task.record_id(p_record); tid uuid:=okb_task.record_id(p_target); r jsonb:=okb_task.latest(rid);
 gone jsonb; links jsonb;
begin
 select coalesce(jsonb_agg(m->'link_id'),'[]'::jsonb) into gone from jsonb_array_elements(okb_task.version_links((r->'version'->>'version_id')::uuid)) m
 where m->>'relation'=p_relation and m->>'target_record_id'=tid::text;
 if jsonb_array_length(gone)=0 then raise exception 'The record has no % link to that record',p_relation using errcode='22023'; end if;
 select coalesce(jsonb_agg(jsonb_strip_nulls(jsonb_build_object('target_version_id',l->'target_version_id','relation',l->'relation','locator',l->'locator','note',l->'note'))
  order by (l->>'link_id')::uuid),'[]'::jsonb) into links
 from jsonb_array_elements(r->'links') l where not gone @> jsonb_build_array(l->'link_id');
 return okb_task.change(rid,p_reason,'{}'::jsonb,null,links,p_preview);
end $$;

-- A task's assignee, found by words of their name among the people who can read its scope; null removes it.
create or replace function okb.okb_assign(p_record text, p_person text, p_reason text, p_preview boolean default false) returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare rid uuid:=okb_task.record_id(p_record); s uuid:=(okb_task.latest(rid)->'version'->>'scope_id')::uuid; people jsonb; who jsonb;
begin
 if p_person is null then return okb_task.change(rid,p_reason,'{"assignee_actor_id":null}',null,null,p_preview); end if;
 people:=okb.okb_find_people(s,p_person)->'items';
 if jsonb_array_length(people)>1 then
  select coalesce(jsonb_agg(x),'[]'::jsonb) into who from jsonb_array_elements(people) x where lower(x->>'display_name')=lower(btrim(p_person));
  if jsonb_array_length(who)=1 then people:=who; end if;
 end if;
 if jsonb_array_length(people)=0 then
  raise exception 'No person who can read % has a name with "%". An administrator can give them read in the scope',okb_task.scope_name(s),p_person using errcode='22023';
 end if;
 if jsonb_array_length(people)>1 then
  raise exception 'More than one person fits "%": %',p_person,(select string_agg(x->>'display_name',', ') from jsonb_array_elements(people) x) using errcode='22023';
 end if;
 return okb_task.change(rid,p_reason,jsonb_build_object('assignee_actor_id',people->0->'actor_id'),null,null,p_preview);
end $$;

-- A blocker: its own task under the same plan, at the task's index with -B and the next number, with
-- its requirements: what clears it. The task depends on it and lists it in its blockers. Both saves
-- are made together.
create or replace function okb.okb_add_blocker(p_task text, p_title text, p_requirements text, p_reason text, p_preview boolean default false) returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare t jsonb:=okb_task.task(okb_task.record_id(p_task)); tv jsonb:=t->'record'->'version'; idx text; n int; fields jsonb; b jsonb; tl jsonb;
begin
 if tv->'payload' ? 'index' then
  select coalesce(max(substr(x#>>'{}',length(tv->'payload'->>'index')+3)::int),0)+1 into n from jsonb_array_elements(t->'indexes') x
  where starts_with(x#>>'{}',(tv->'payload'->>'index')||'-B') and substr(x#>>'{}',length(tv->'payload'->>'index')+3) ~ '^[0-9]{1,6}$';
  idx:=(tv->'payload'->>'index')||'-B'||n;
 end if;
 if btrim(coalesce(p_requirements,''))='' then raise exception 'Give the blocker''s requirements: what clears it' using errcode='22023'; end if;
 fields:=jsonb_build_object('task_type','blocker','completion_requirements',p_requirements)||case when idx is not null then jsonb_build_object('index',idx) else '{}'::jsonb end
  ||case when tv->'payload' ? 'owner_actor_id' then jsonb_build_object('owner_actor_id',tv->'payload'->'owner_actor_id') else '{}'::jsonb end;
 if coalesce(p_preview,false) then
  return jsonb_build_object('preview',true,'saves',jsonb_build_array(
   jsonb_build_object('new_record',p_title,'kind','activity','fields',fields,'parent',t->'plan_id'),
   jsonb_build_object('record',tv->'title','depends_on',p_title,'blockers_add',p_title)));
 end if;
 b:=okb_task.add((tv->>'scope_id')::uuid,'activity',p_title,p_reason,fields,(t->>'plan_id')::uuid,false);
 tl:=okb_task.request_links(t->'record')||jsonb_build_array(jsonb_build_object('target_version_id',b->'version_id','relation','depends_on'));
 return jsonb_build_object('blocker',b,'task',okb_task.change((tv->>'record_id')::uuid,p_reason,
  jsonb_build_object('blockers',(tv->'payload'->'blockers')||jsonb_build_array(jsonb_build_object('blocker_id',b->'record_id','description',p_title))),null,tl,false));
end $$;

-- A deliverable: its own task under the same plan, at the task's index and the next letter, with its
-- requirements. The task depends on it. Both saves are made together.
create or replace function okb.okb_add_deliverable(p_task text, p_title text, p_requirements text, p_reason text, p_preview boolean default false) returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare t jsonb:=okb_task.task(okb_task.record_id(p_task)); tv jsonb:=t->'record'->'version'; idx text; last text; fields jsonb; d jsonb; tl jsonb;
begin
 if tv->'payload' ? 'index' then
  select max(right(x#>>'{}',1)) into last from jsonb_array_elements(t->'indexes') x
  where length(x#>>'{}')=length(tv->'payload'->>'index')+1 and starts_with(x#>>'{}',tv->'payload'->>'index') and right(x#>>'{}',1) between 'a' and 'z';
  if last='z' then raise exception 'The task has deliverables a to z' using errcode='22023'; end if;
  idx:=(tv->'payload'->>'index')||coalesce(chr(ascii(last)+1),'a');
 end if;
 fields:=jsonb_build_object('task_type','deliverable','completion_requirements',coalesce(p_requirements,''))
  ||case when idx is not null then jsonb_build_object('index',idx) else '{}'::jsonb end
  ||case when tv->'payload' ? 'owner_actor_id' then jsonb_build_object('owner_actor_id',tv->'payload'->'owner_actor_id') else '{}'::jsonb end;
 if coalesce(p_preview,false) then
  return jsonb_build_object('preview',true,'saves',jsonb_build_array(
   jsonb_build_object('new_record',p_title,'kind','activity','fields',fields,'parent',t->'plan_id'),
   jsonb_build_object('record',tv->'title','depends_on',p_title)));
 end if;
 d:=okb_task.add((tv->>'scope_id')::uuid,'activity',p_title,p_reason,fields,(t->>'plan_id')::uuid,false);
 tl:=okb_task.request_links(t->'record')||jsonb_build_array(jsonb_build_object('target_version_id',d->'version_id','relation','depends_on'));
 return jsonb_build_object('deliverable',d,'task',okb_task.change((tv->>'record_id')::uuid,p_reason,'{}'::jsonb,null,tl,false));
end $$;

-- A blocker cleared: it is started if it has not been, then completed with the note and a supports
-- link to the evidence that it is cleared, and each task that lists it leaves it out of its blockers.
-- The saves are made together.
create or replace function okb.okb_clear_blocker(p_blocker text, p_note text, p_evidence text, p_reason text, p_preview boolean default false) returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare bid uuid:=okb_task.record_id(p_blocker); bv jsonb:=okb_task.latest(bid)->'version'; st text; tasks jsonb; x jsonb; saves jsonb:='[]'::jsonb;
 eid uuid; ev jsonb;
begin
 if bv->'payload'->>'task_type' is distinct from 'blocker' then raise exception 'Name a blocker' using errcode='22023'; end if;
 st:=case bv->'payload'->>'state' when 'planned' then 'pending' when 'active' then 'in_progress' when 'on_hold' then 'paused' else bv->'payload'->>'state' end;
 if st not in ('completed','cancelled') then
  if btrim(coalesce(p_note,''))='' then raise exception 'Give the completion note: how the blocker was cleared' using errcode='22023'; end if;
  eid:=okb_task.record_id(p_evidence);
  ev:=okb_task.latest(eid)->'version';
  if okb_task.kind(ev->'payload') is distinct from 'evidence' then raise exception 'Name the evidence that the blocker is cleared' using errcode='22023'; end if;
 end if;
 select coalesce(jsonb_agg(a order by a->>'record_id'),'[]'::jsonb) into tasks from jsonb_array_elements(okb_task.activities((bv->>'scope_id')::uuid)) a
  where a->'payload'->'blockers' @> jsonb_build_array(jsonb_build_object('blocker_id',bid::text));
 if coalesce(p_preview,false) then
  return jsonb_build_object('preview',true,'saves',
   case when st in ('pending','paused') then jsonb_build_array(jsonb_build_object('record',bv->'title','state','in_progress')) else '[]'::jsonb end
   ||case when st not in ('completed','cancelled') then jsonb_build_array(jsonb_build_object('record',bv->'title','state','completed','completion_note',p_note,'supports',ev->'title')) else '[]'::jsonb end
   ||coalesce((select jsonb_agg(jsonb_build_object('record',a->'title','blockers_remove',bv->'title')) from jsonb_array_elements(tasks) a),'[]'::jsonb));
 end if;
 if st in ('pending','paused') then saves:=saves||jsonb_build_array(okb_task.change(bid,p_reason,'{"state":"in_progress"}',null,null,false)); end if;
 if st not in ('completed','cancelled') then
  saves:=saves||jsonb_build_array(okb_task.change(bid,p_reason,jsonb_build_object('state','completed','completion_note',p_note),null,
   okb_task.links_with(okb_task.latest(bid),eid,'supports',null,null),false));
 end if;
 for x in select value from jsonb_array_elements(tasks) loop
  saves:=saves||jsonb_build_array(okb_task.change((x->>'record_id')::uuid,p_reason,
   jsonb_build_object('blockers',(select coalesce(jsonb_agg(k),'[]'::jsonb) from jsonb_array_elements(okb_task.latest((x->>'record_id')::uuid)->'version'->'payload'->'blockers') k
    where k->>'blocker_id'<>bid::text)),null,null,false));
 end loop;
 return jsonb_build_object('saves',saves);
end $$;
reset role;

revoke create on schema okb from okb_reader;
set role okb_owner;
revoke create on schema okb_task from okb_reader;
reset role;
revoke all on all functions in schema okb_task from public, anon;
grant execute on all functions in schema okb_task to authenticated;
revoke all on function okb.okb_show_record(text), okb.okb_add_record(text,text,text,text,jsonb,text,boolean),
 okb.okb_change_record(text,text,jsonb,text,boolean), okb.okb_set_state(text,text,text,text,boolean),
 okb.okb_link(text,text,text,text,text,text,boolean), okb.okb_unlink(text,text,text,text,boolean),
 okb.okb_assign(text,text,text,boolean), okb.okb_add_blocker(text,text,text,text,boolean),
 okb.okb_add_deliverable(text,text,text,text,boolean), okb.okb_clear_blocker(text,text,text,text,boolean) from public, anon;
grant execute on function okb.okb_show_record(text), okb.okb_add_record(text,text,text,text,jsonb,text,boolean),
 okb.okb_change_record(text,text,jsonb,text,boolean), okb.okb_set_state(text,text,text,text,boolean),
 okb.okb_link(text,text,text,text,text,text,boolean), okb.okb_unlink(text,text,text,text,boolean),
 okb.okb_assign(text,text,text,boolean), okb.okb_add_blocker(text,text,text,text,boolean),
 okb.okb_add_deliverable(text,text,text,text,boolean), okb.okb_clear_blocker(text,text,text,text,boolean) to authenticated;
notify pgrst, 'reload schema';

-- ===================================================================
-- 10. Reference data: the glossary and the data dictionary, in the reference scope.
-- ===================================================================
-- The glossary says what the business's words mean, for people and agents alike. Each term is a plain
-- term; a class, a kind of thing records and the file search graph are about, such as vendor or
-- property; or a relationship, which names the classes at its two ends, such as owns, from vendor
-- to property. The classes and relationships are the business's ontology. The data dictionary says
-- where each fact is stored: dictionary_table, one row per record kind, linked to its glossary
-- class; dictionary_column, one row per field, with its type, whether it is required and the
-- glossary term it holds; and dictionary_source, the system each field comes from, such as Loop.
-- Setup creates the tables with no rows. Each term and each record kind is a model record in the
-- reference scope, saved with okb_save_term or okb_save_dictionary under the actor's grant there,
-- as a new version that keeps the old one, and so in the audit log. The rows here are each such
-- record's latest version, kept by a trigger on record_version, so a save of an approved request
-- with okb_save_version keeps them too.
set role okb_owner;
create table if not exists okb.glossary_term (
 term text primary key check (length(term) between 1 and 100 and term=btrim(term)),
 kind text not null check (kind in ('term','class','relationship')),
 definition text not null check (length(btrim(definition)) between 1 and 1000),
 other_names text[] not null default '{}' check (cardinality(other_names)<=20),
 from_class text,
 to_class text,
 -- 'class' for a relationship, so each of its ends must be a glossary term of kind class.
 end_kind text generated always as (case when from_class is not null or to_class is not null then 'class' end) stored,
 record_id uuid not null unique references okb.record(record_id),
 version_id uuid not null references okb.record_version(version_id),
 unique (term, kind),
 constraint glossary_term_ends_check check (case when kind='relationship' then from_class is not null and to_class is not null
  else from_class is null and to_class is null end),
 constraint glossary_term_from_class_fkey foreign key (from_class, end_kind) references okb.glossary_term(term, kind),
 constraint glossary_term_to_class_fkey foreign key (to_class, end_kind) references okb.glossary_term(term, kind)
);
create unique index if not exists glossary_term_name_idx on okb.glossary_term(lower(term));
create index if not exists glossary_term_from_idx on okb.glossary_term(from_class, end_kind);
create index if not exists glossary_term_to_idx on okb.glossary_term(to_class, end_kind);
create index if not exists glossary_term_version_idx on okb.glossary_term(version_id);
create table if not exists okb.dictionary_table (
 table_name text primary key check (table_name ~ '^[a-z][a-z0-9_]{0,62}$'),
 class_term text not null,
 class_kind text not null default 'class' check (class_kind='class'),
 meaning text not null check (length(btrim(meaning)) between 1 and 1000),
 record_id uuid not null unique references okb.record(record_id),
 version_id uuid not null references okb.record_version(version_id),
 constraint dictionary_table_class_fkey foreign key (class_term, class_kind) references okb.glossary_term(term, kind)
);
create index if not exists dictionary_table_class_idx on okb.dictionary_table(class_term, class_kind);
create index if not exists dictionary_table_version_idx on okb.dictionary_table(version_id);
create table if not exists okb.dictionary_column (
 table_name text not null references okb.dictionary_table(table_name),
 column_name text not null check (column_name ~ '^[a-z][a-z0-9_]{0,62}$'),
 type text not null check (length(type) between 1 and 40),
 required boolean not null,
 term text references okb.glossary_term(term),
 meaning text not null check (length(btrim(meaning)) between 1 and 1000),
 version_id uuid not null references okb.record_version(version_id),
 primary key (table_name, column_name)
);
create index if not exists dictionary_column_term_idx on okb.dictionary_column(term);
create index if not exists dictionary_column_version_idx on okb.dictionary_column(version_id);
create table if not exists okb.dictionary_source (
 table_name text not null,
 column_name text not null,
 system text not null references okb.glossary_term(term),
 field text not null check (length(btrim(field)) between 1 and 200),
 version_id uuid not null references okb.record_version(version_id),
 primary key (table_name, column_name, system),
 foreign key (table_name, column_name) references okb.dictionary_column(table_name, column_name)
);
create index if not exists dictionary_source_system_idx on okb.dictionary_source(system);
create index if not exists dictionary_source_version_idx on okb.dictionary_source(version_id);
alter table okb.glossary_term enable row level security;
alter table okb.dictionary_table enable row level security;
alter table okb.dictionary_column enable row level security;
alter table okb.dictionary_source enable row level security;
revoke all on okb.glossary_term, okb.dictionary_table, okb.dictionary_column, okb.dictionary_source from public, anon, authenticated;
grant select on okb.glossary_term, okb.dictionary_table, okb.dictionary_column, okb.dictionary_source to okb_writer, okb_reader;
grant insert, update, delete on okb.glossary_term, okb.dictionary_table, okb.dictionary_column, okb.dictionary_source to okb_writer;
-- The functions below read and write these rows for their caller, after their own checks.
drop policy if exists glossary_term_internal on okb.glossary_term;
create policy glossary_term_internal on okb.glossary_term for all to okb_writer, okb_reader using (true) with check (true);
drop policy if exists dictionary_table_internal on okb.dictionary_table;
create policy dictionary_table_internal on okb.dictionary_table for all to okb_writer, okb_reader using (true) with check (true);
drop policy if exists dictionary_column_internal on okb.dictionary_column;
create policy dictionary_column_internal on okb.dictionary_column for all to okb_writer, okb_reader using (true) with check (true);
drop policy if exists dictionary_source_internal on okb.dictionary_source;
create policy dictionary_source_internal on okb.dictionary_source for all to okb_writer, okb_reader using (true) with check (true);
reset role;

grant create on schema okb_private to okb_identity, okb_reader, okb_writer;
grant create on schema okb to okb_reader;
set role okb_owner;
grant create on schema okb_task to okb_reader;
reset role;

set role okb_identity;
-- Whether a record is a model record in the reference scope, where terms and record kinds are kept.
create or replace function okb_private.in_reference_scope(p_record uuid) returns boolean
language sql stable security definer set search_path=pg_catalog as $$
 select exists(select 1 from okb.record r join okb.scope s on s.scope_id=r.scope_id
  where r.record_id=p_record and r.kind='model' and s.code='reference')
$$;
revoke all on function okb_private.in_reference_scope(uuid) from public, anon, authenticated;
grant execute on function okb_private.in_reference_scope(uuid) to okb_writer;
-- The reference scope's id, or an error when the setup has not created it.
create or replace function okb_private.reference_scope() returns uuid
language plpgsql stable security definer set search_path=pg_catalog as $$
declare sid uuid;
begin
 select scope_id into sid from okb.scope where code='reference' and enabled;
 if sid is null then raise exception 'The reference scope is not set up' using errcode='42501'; end if;
 return sid;
end $$;
revoke all on function okb_private.reference_scope() from public, anon, authenticated;
grant execute on function okb_private.reference_scope() to okb_reader;
reset role;

set role okb_reader;

-- A glossary term, named in any case, as {term, kind, record_id, from_class, to_class, in_use_as_class},
-- or null. Needs read in the reference scope.
create or replace function okb_task.glossary_entry(p_term text) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
begin
 perform okb_private.read_actor();
 if not okb_private.can_read_scope(okb_private.reference_scope()) then raise exception 'Scope or record unavailable' using errcode='42501'; end if;
 return (select jsonb_build_object('term',g.term,'kind',g.kind,'record_id',g.record_id,'from_class',g.from_class,'to_class',g.to_class,
   'in_use_as_class',exists(select 1 from okb.glossary_term x where g.term in (x.from_class,x.to_class))
    or exists(select 1 from okb.dictionary_table t where t.class_term=g.term))
  from okb.glossary_term g where lower(g.term)=lower(btrim(coalesce(p_term,''))));
end $$;

-- A record kind of the data dictionary, as {table_name, class_term, record_id}, or null. Needs read
-- in the reference scope.
create or replace function okb_task.dictionary_entry(p_table text) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
begin
 perform okb_private.read_actor();
 if not okb_private.can_read_scope(okb_private.reference_scope()) then raise exception 'Scope or record unavailable' using errcode='42501'; end if;
 return (select jsonb_build_object('table_name',t.table_name,'class_term',t.class_term,'record_id',t.record_id)
  from okb.dictionary_table t where t.table_name=btrim(coalesce(p_table,'')));
end $$;

-- The glossary or the data dictionary as it stands, for an actor with read in the reference scope.
-- The glossary lists each term with its kind, definition and other names, and each relationship's
-- two classes. The data dictionary lists each record kind with its class, each field and each source.
create or replace function okb.okb_get_reference(p_part text) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
begin
 perform okb_private.read_actor();
 if p_part is null or p_part not in ('glossary','dictionary') then
  raise exception 'Name the glossary or the dictionary' using errcode='22023';
 end if;
 if not okb_private.can_read_scope(okb_private.reference_scope()) then raise exception 'Scope or record unavailable' using errcode='42501'; end if;
 if p_part='glossary' then
  return jsonb_build_object('part','glossary','rows',(select coalesce(jsonb_agg(jsonb_build_object('term',term,'kind',kind,'definition',definition,
    'other_names',to_jsonb(other_names),'from_class',from_class,'to_class',to_class,'record_id',record_id,'version_id',version_id)
    order by lower(term)),'[]'::jsonb) from okb.glossary_term));
 end if;
 return jsonb_build_object('part','dictionary',
  'tables',(select coalesce(jsonb_agg(jsonb_build_object('table',table_name,'class',class_term,'meaning',meaning,'record_id',record_id,'version_id',version_id)
    order by table_name),'[]'::jsonb) from okb.dictionary_table),
  'columns',(select coalesce(jsonb_agg(jsonb_build_object('table',table_name,'column',column_name,'type',type,'required',required,'term',term,'meaning',meaning)
    order by table_name,column_name),'[]'::jsonb) from okb.dictionary_column),
  'sources',(select coalesce(jsonb_agg(jsonb_build_object('table',table_name,'column',column_name,'system',system,'field',field)
    order by table_name,column_name,system),'[]'::jsonb) from okb.dictionary_source));
end $$;

-- Saves a glossary term, class or relationship, named in any case, as a new version of its model
-- record in the reference scope, under the caller's grant there, or with p_preview returns the
-- request and grant it would save with. A relationship names a class at each end, from p_from_class
-- to p_to_class; a term or a class has no ends. A class at the end of a relationship or a record
-- kind stays a class. A term's name is fixed: a new name is a new term.
create or replace function okb_task.save_term(p_term text, p_kind text, p_definition text, p_reason text,
 p_other_names text[] default '{}', p_from_class text default null, p_to_class text default null, p_preview boolean default false) returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare sid uuid:=(okb_task.scope('reference')->>'scope_id')::uuid; t text:=btrim(coalesce(p_term,'')); e jsonb; f jsonb; g jsonb;
 names jsonb; payload jsonb; req jsonb; latest jsonb;
begin
 if length(t) not between 1 and 100 then raise exception 'A term is 1 to 100 characters' using errcode='22023'; end if;
 if p_kind is null or p_kind not in ('term','class','relationship') then raise exception 'A term''s kind is term, class or relationship' using errcode='22023'; end if;
 if length(btrim(coalesce(p_definition,''))) not between 1 and 1000 then raise exception 'A definition is 1 to 1000 characters' using errcode='22023'; end if;
 select coalesce(jsonb_agg(distinct btrim(n)),'[]'::jsonb) into names from unnest(coalesce(p_other_names,'{}')) n where btrim(n)<>'' and lower(btrim(n))<>lower(t);
 if jsonb_array_length(names)>20 then raise exception 'A term has at most 20 other names' using errcode='22023'; end if;
 if p_kind='relationship' then
  if p_from_class is null or p_to_class is null then
   raise exception 'A relationship names the class at each of its ends, as p_from_class and p_to_class' using errcode='22023';
  end if;
  f:=okb_task.glossary_entry(p_from_class); g:=okb_task.glossary_entry(p_to_class);
  if f is null or f->>'kind'<>'class' then
   raise exception 'A relationship''s ends are classes, and "%" is not a class in the glossary',btrim(p_from_class) using errcode='23514';
  end if;
  if g is null or g->>'kind'<>'class' then
   raise exception 'A relationship''s ends are classes, and "%" is not a class in the glossary',btrim(p_to_class) using errcode='23514';
  end if;
 elsif p_from_class is not null or p_to_class is not null then
  raise exception 'Only a relationship names classes at its ends' using errcode='22023';
 end if;
 e:=okb_task.glossary_entry(t);
 if e is not null and e->>'kind'='class' and p_kind<>'class' and (e->>'in_use_as_class')::boolean then
  raise exception '"%" is the class at the end of a relationship or of a record kind, so it stays a class',e->>'term' using errcode='23514';
 end if;
 if e is not null then t:=e->>'term'; end if;
 payload:=jsonb_build_object('model_kind','observed_current','source_version','okb_save_term','source_status','saved',
  'description',btrim(p_definition),'graph',jsonb_build_object('format_version',1,'nodes',jsonb_build_array(jsonb_build_object(
   'id','term','type',p_kind,'label',t,'attributes',jsonb_build_object('term',t,'kind',p_kind,'definition',btrim(p_definition),'other_names',names,
    'from_class',f->>'term','to_class',g->>'term'))),'edges','[]'::jsonb));
 if e is null then
  req:=jsonb_build_object('request_id',gen_random_uuid(),'record_id',gen_random_uuid(),'scope_id',sid,'kind','model',
   'expected_previous_version_id',null,'title','Glossary: '||t,'reason',p_reason,'payload',payload,'links','[]'::jsonb);
  return okb_task.save(req,array['create'],p_preview);
 end if;
 latest:=okb_task.latest((e->>'record_id')::uuid);
 req:=jsonb_build_object('request_id',gen_random_uuid(),'record_id',e->'record_id','scope_id',sid,'kind','model',
  'expected_previous_version_id',latest->'version'->'version_id','title','Glossary: '||t,'reason',p_reason,'payload',payload,
  'links',okb_task.request_links(latest));
 return okb_task.save(req,array['edit'],p_preview);
end $$;

-- Saves one record kind of the data dictionary, with its glossary class, its meaning and its fields,
-- as a new version of its model record in the reference scope, under the caller's grant there, or
-- with p_preview returns the request and grant it would save with. p_columns is
-- [{column, type, required, term, meaning, sources: [{system, field}]}]: term, when given, is a
-- glossary term, and each source's system is a glossary term, such as Loop. The fields given replace
-- the record kind's fields.
create or replace function okb_task.save_dictionary(p_table text, p_class text, p_meaning text, p_columns jsonb, p_reason text,
 p_preview boolean default false) returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare sid uuid:=(okb_task.scope('reference')->>'scope_id')::uuid; t text:=btrim(coalesce(p_table,'')); e jsonb; c jsonb; x jsonb; s jsonb;
 nodes jsonb; payload jsonb; req jsonb; latest jsonb; col text; n int:=0;
begin
 if t !~ '^[a-z][a-z0-9_]{0,62}$' then raise exception 'A record kind''s name is lower case letters, digits and underscores, starting with a letter' using errcode='22023'; end if;
 if length(btrim(coalesce(p_meaning,''))) not between 1 and 1000 then raise exception 'A record kind''s meaning is 1 to 1000 characters' using errcode='22023'; end if;
 c:=okb_task.glossary_entry(p_class);
 if c is null or c->>'kind'<>'class' then
  raise exception 'A record kind needs its glossary class, and "%" is not a class in the glossary',coalesce(btrim(p_class),'') using errcode='23514';
 end if;
 if jsonb_typeof(coalesce(p_columns,'[]'::jsonb))<>'array' or jsonb_array_length(coalesce(p_columns,'[]'::jsonb))>200 then
  raise exception 'The fields are a list of at most 200' using errcode='22023';
 end if;
 nodes:=jsonb_build_array(jsonb_build_object('id','table','type','table','label',t,
  'attributes',jsonb_build_object('table',t,'class',c->>'term','meaning',btrim(p_meaning))));
 for x in select value from jsonb_array_elements(coalesce(p_columns,'[]'::jsonb)) loop
  col:=btrim(coalesce(x->>'column',''));
  if col !~ '^[a-z][a-z0-9_]{0,62}$' then raise exception 'A field''s name is lower case letters, digits and underscores, starting with a letter: "%"',col using errcode='22023'; end if;
  if nodes @> jsonb_build_array(jsonb_build_object('id','column:'||col)) then raise exception 'The field % is given twice',col using errcode='22023'; end if;
  if length(btrim(coalesce(x->>'type',''))) not between 1 and 40 then raise exception 'The field % has a type of 1 to 40 characters',col using errcode='22023'; end if;
  if jsonb_typeof(x->'required') is distinct from 'boolean' then raise exception 'The field % says whether it is required, true or false',col using errcode='22023'; end if;
  if length(btrim(coalesce(x->>'meaning',''))) not between 1 and 1000 then raise exception 'The field % has a meaning of 1 to 1000 characters',col using errcode='22023'; end if;
  e:=case when coalesce(btrim(x->>'term'),'')<>'' then okb_task.glossary_entry(x->>'term') end;
  if coalesce(btrim(x->>'term'),'')<>'' and e is null then
   raise exception 'The field % holds "%", which is not in the glossary',col,btrim(x->>'term') using errcode='23514';
  end if;
  nodes:=nodes||jsonb_build_array(jsonb_build_object('id','column:'||col,'type','column','label',col,'attributes',jsonb_build_object(
   'column',col,'type',btrim(x->>'type'),'required',x->'required','term',e->>'term','meaning',btrim(x->>'meaning'))));
  for s in select value from jsonb_array_elements(case when jsonb_typeof(x->'sources')='array' then x->'sources' else '[]'::jsonb end) loop
   e:=okb_task.glossary_entry(s->>'system');
   if e is null then raise exception 'The field % comes from "%", which is not in the glossary',col,coalesce(btrim(s->>'system'),'') using errcode='23514'; end if;
   if length(btrim(coalesce(s->>'field',''))) not between 1 and 200 then raise exception 'The field % names its field in % in 1 to 200 characters',col,e->>'term' using errcode='22023'; end if;
   n:=n+1;
   nodes:=nodes||jsonb_build_array(jsonb_build_object('id','source:'||n,'type','source','label',btrim(s->>'field'),'attributes',jsonb_build_object(
    'column',col,'system',e->>'term','field',btrim(s->>'field'))));
  end loop;
 end loop;
 payload:=jsonb_build_object('model_kind','observed_current','source_version','okb_save_dictionary','source_status','saved',
  'description',btrim(p_meaning),'graph',jsonb_build_object('format_version',1,'nodes',nodes,'edges','[]'::jsonb));
 e:=okb_task.dictionary_entry(t);
 if e is null then
  req:=jsonb_build_object('request_id',gen_random_uuid(),'record_id',gen_random_uuid(),'scope_id',sid,'kind','model',
   'expected_previous_version_id',null,'title','Data dictionary: '||t,'reason',p_reason,'payload',payload,'links','[]'::jsonb);
  return okb_task.save(req,array['create'],p_preview);
 end if;
 latest:=okb_task.latest((e->>'record_id')::uuid);
 req:=jsonb_build_object('request_id',gen_random_uuid(),'record_id',e->'record_id','scope_id',sid,'kind','model',
  'expected_previous_version_id',latest->'version'->'version_id','title','Data dictionary: '||t,'reason',p_reason,'payload',payload,
  'links',okb_task.request_links(latest));
 return okb_task.save(req,array['edit'],p_preview);
end $$;

-- The functions actors call. Each runs its body; a change refused for want of permission is undone,
-- logged and answered {"refused": true, "problem": <OKB's message>}, as every function that changes
-- data does (section 8t).
create or replace function okb.okb_save_term(p_term text, p_kind text, p_definition text, p_reason text,
 p_other_names text[] default '{}', p_from_class text default null, p_to_class text default null, p_preview boolean default false) returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare m text; c text;
begin
 return okb_task.save_term(p_term,p_kind,p_definition,p_reason,p_other_names,p_from_class,p_to_class,p_preview);
exception when insufficient_privilege then
 get stacked diagnostics m=message_text, c=pg_exception_context;
 if split_part(c,E'\n',1) not like '%at RAISE' then raise; end if;
 return okb_task.refused('okb_save_term',m,'reference','model',null);
end $$;

create or replace function okb.okb_save_dictionary(p_table text, p_class text, p_meaning text, p_columns jsonb, p_reason text,
 p_preview boolean default false) returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare m text; c text;
begin
 return okb_task.save_dictionary(p_table,p_class,p_meaning,p_columns,p_reason,p_preview);
exception when insufficient_privilege then
 get stacked diagnostics m=message_text, c=pg_exception_context;
 if split_part(c,E'\n',1) not like '%at RAISE' then raise; end if;
 return okb_task.refused('okb_save_dictionary',m,'reference','model',null);
end $$;
reset role;

set role okb_writer;
-- Keeps the glossary's and the data dictionary's rows at each term's and record kind's latest
-- version: runs after each saved version whose payload okb_save_term or okb_save_dictionary made,
-- and refuses one that breaks the rules above.
create or replace function okb_private.keep_reference() returns trigger
language plpgsql security definer set search_path=pg_catalog as $$
declare src text:=new.payload->>'source_version'; n jsonb; a jsonb; old_term text; x jsonb; t text;
begin
 if src is null or src not in ('okb_save_term','okb_save_dictionary') then return null; end if;
 if not okb_private.in_reference_scope(new.record_id) then
  raise exception 'A glossary term or a record kind is a model record in the reference scope' using errcode='23514';
 end if;
 n:=new.payload->'graph'->'nodes'->0; a:=n->'attributes';
 if src='okb_save_term' then
  if jsonb_array_length(new.payload->'graph'->'nodes')<>1 or n->>'type' is distinct from a->>'kind' or n->>'label' is distinct from a->>'term' then
   raise exception 'A glossary term''s record holds one node, the term' using errcode='23514';
  end if;
  select term into old_term from okb.glossary_term where record_id=new.record_id;
  if old_term is not null and old_term<>a->>'term' then
   raise exception 'A term''s name is fixed: save "%" as a new term',a->>'term' using errcode='23514';
  end if;
  if a->>'kind'='relationship' then
   foreach t in array array[a->>'from_class',a->>'to_class'] loop
    if not exists(select 1 from okb.glossary_term g where g.term=t and g.kind='class') then
     raise exception 'A relationship''s ends are classes, and "%" is not a class in the glossary',t using errcode='23514';
    end if;
   end loop;
  end if;
  insert into okb.glossary_term(term,kind,definition,other_names,from_class,to_class,record_id,version_id)
  values(a->>'term',a->>'kind',a->>'definition',coalesce((select array_agg(v order by v) from jsonb_array_elements_text(a->'other_names') v),'{}'),
   a->>'from_class',a->>'to_class',new.record_id,new.version_id)
  on conflict (record_id) do update set kind=excluded.kind,definition=excluded.definition,other_names=excluded.other_names,
   from_class=excluded.from_class,to_class=excluded.to_class,version_id=excluded.version_id;
  return null;
 end if;
 if n->>'type' is distinct from 'table' then raise exception 'A record kind''s record starts with its table node' using errcode='23514'; end if;
 if exists(select 1 from okb.dictionary_table d where d.record_id=new.record_id and d.table_name<>a->>'table')
  or exists(select 1 from okb.dictionary_table d where d.table_name=a->>'table' and d.record_id<>new.record_id) then
  raise exception 'A record kind''s name is fixed: save "%" as a new record kind',a->>'table' using errcode='23514';
 end if;
 if not exists(select 1 from okb.glossary_term g where g.term=a->>'class' and g.kind='class') then
  raise exception 'A record kind needs its glossary class, and "%" is not a class in the glossary',coalesce(a->>'class','') using errcode='23514';
 end if;
 delete from okb.dictionary_source where table_name=a->>'table';
 delete from okb.dictionary_column where table_name=a->>'table';
 insert into okb.dictionary_table(table_name,class_term,meaning,record_id,version_id) values(a->>'table',a->>'class',a->>'meaning',new.record_id,new.version_id)
 on conflict (record_id) do update set class_term=excluded.class_term,meaning=excluded.meaning,version_id=excluded.version_id;
 for x in select value->'attributes' from jsonb_array_elements(new.payload->'graph'->'nodes') where value->>'type'='column' loop
  insert into okb.dictionary_column(table_name,column_name,type,required,term,meaning,version_id)
  values(a->>'table',x->>'column',x->>'type',(x->>'required')::boolean,x->>'term',x->>'meaning',new.version_id);
 end loop;
 for x in select value->'attributes' from jsonb_array_elements(new.payload->'graph'->'nodes') where value->>'type'='source' loop
  insert into okb.dictionary_source(table_name,column_name,system,field,version_id)
  values(a->>'table',x->>'column',x->>'system',x->>'field',new.version_id);
 end loop;
 return null;
end $$;

-- A deleted term or record kind leaves the glossary or the data dictionary. A term still in use,
-- as a relationship's end, a record kind's class, a field's term or a field's source, cannot be
-- deleted until what uses it changes.
create or replace function okb_private.forget_reference() returns trigger
language plpgsql security definer set search_path=pg_catalog as $$
declare t text;
begin
 if old.deleted_at is not null or new.deleted_at is null then return null; end if;
 select table_name into t from okb.dictionary_table where record_id=new.record_id;
 if t is not null then
  delete from okb.dictionary_source where table_name=t;
  delete from okb.dictionary_column where table_name=t;
  delete from okb.dictionary_table where table_name=t;
 end if;
 delete from okb.glossary_term where record_id=new.record_id;
 return null;
exception when foreign_key_violation then
 raise exception 'This term is still used by a relationship or the data dictionary: change those first, then delete it' using errcode='23503';
end $$;
revoke all on function okb_private.keep_reference(), okb_private.forget_reference() from public, anon, authenticated;
grant execute on function okb_private.keep_reference(), okb_private.forget_reference() to okb_owner;
reset role;
set role okb_owner;
create trigger reference_rows after insert on okb.record_version
 for each row execute function okb_private.keep_reference();
create trigger reference_rows_deleted after update of deleted_at on okb.record
 for each row execute function okb_private.forget_reference();
reset role;

revoke create on schema okb_private from okb_identity, okb_reader, okb_writer;
revoke create on schema okb from okb_reader;
set role okb_owner;
revoke create on schema okb_task from okb_reader;
reset role;
revoke all on function okb_task.glossary_entry(text), okb_task.dictionary_entry(text) from public, anon;
grant execute on function okb_task.glossary_entry(text), okb_task.dictionary_entry(text) to authenticated;
revoke all on function okb_task.save_term(text,text,text,text,text[],text,text,boolean),
 okb_task.save_dictionary(text,text,text,jsonb,text,boolean) from public, anon;
grant execute on function okb_task.save_term(text,text,text,text,text[],text,text,boolean),
 okb_task.save_dictionary(text,text,text,jsonb,text,boolean) to authenticated;
revoke all on function okb.okb_get_reference(text),
 okb.okb_save_term(text,text,text,text,text[],text,text,boolean),
 okb.okb_save_dictionary(text,text,text,jsonb,text,boolean) from public, anon;
grant execute on function okb.okb_get_reference(text),
 okb.okb_save_term(text,text,text,text,text[],text,text,boolean),
 okb.okb_save_dictionary(text,text,text,jsonb,text,boolean) to authenticated;
notify pgrst, 'reload schema';
-- ===================================================================
-- 8e. Moving records.
-- ===================================================================
-- A person who is an administrator moves a set of records to another scope. Versions and links
-- take their scope from the record, so the move changes each record's scope and nothing else.
-- Each record moved from one scope to another: who moved it, when, why, and who lost and who
-- gained read access to it. Append-only, written only by okb_private.move_records.
set role okb_owner;
create table if not exists okb.record_move (
 move_id uuid primary key default gen_random_uuid(),
 request_id uuid not null,
 record_id uuid not null references okb.record(record_id),
 kind text not null,
 from_scope_id uuid not null,
 to_scope_id uuid not null,
 executor_actor_id uuid not null references okb.actor(actor_id),
 reason text not null check (length(btrim(reason)) between 1 and 4000),
 moved_at timestamptz not null default clock_timestamp(),
 losing_access jsonb not null check (jsonb_typeof(losing_access)='array'),
 gaining_access jsonb not null check (jsonb_typeof(gaining_access)='array'),
 unique (request_id,record_id),
 check (from_scope_id<>to_scope_id)
);
create index if not exists record_move_record_idx on okb.record_move(record_id);
create index if not exists record_move_from_idx on okb.record_move(from_scope_id);
create index if not exists record_move_to_idx on okb.record_move(to_scope_id);
create index if not exists record_move_executor_idx on okb.record_move(executor_actor_id);
create index if not exists record_move_time_idx on okb.record_move(moved_at desc);
alter table okb.record_move enable row level security;
revoke all on okb.record_move from public;
grant select on okb.record_move to okb_identity, okb_writer, okb_reader;
-- The move refuses a record that holds a glossary term or a record kind of the data dictionary.
grant select on okb.glossary_term, okb.dictionary_table to okb_identity;
drop policy if exists glossary_term_identity_read on okb.glossary_term;
create policy glossary_term_identity_read on okb.glossary_term for select to okb_identity using (true);
drop policy if exists dictionary_table_identity_read on okb.dictionary_table;
create policy dictionary_table_identity_read on okb.dictionary_table for select to okb_identity using (true);
reset role;

grant create on schema okb_private to okb_identity;
grant create on schema okb to okb_writer, okb_reader;

set role okb_identity;
-- The records a move in this transaction is moving; set only by okb_private.move_records.
create or replace function okb_private.moving_records() returns uuid[]
language sql stable set search_path=pg_catalog as $$
 select coalesce(nullif(current_setting('okb.moving_records',true),'')::uuid[],array[]::uuid[])
$$;

-- The scope named by its id, then its code, then its name, in any case, among every scope.
create or replace function okb_private.named_scope(p_scope text) returns okb.scope
language plpgsql stable security definer set search_path=pg_catalog as $$
declare s text:=lower(btrim(coalesce(p_scope,''))); k text; n integer; sc okb.scope;
begin
 foreach k in array array['scope_id','code','display_name'] loop
  select count(*) into n from okb.scope x where lower(to_jsonb(x)->>k)=s;
  if n=1 then select * into sc from okb.scope x where lower(to_jsonb(x)->>k)=s; return sc; end if;
  if n>1 then
   raise exception 'More than one scope has the name "%": %',p_scope,(select string_agg(format('%s (code %s, id %s)',x.display_name,x.code,x.scope_id),'; ' order by x.code)
    from okb.scope x where lower(to_jsonb(x)->>k)=s) using errcode='22023';
  end if;
 end loop;
 raise exception 'Scope unavailable: no scope has the id, code or name "%"',p_scope using errcode='42501';
end $$;

-- The record named by its id, or by the exact title of its latest version in any case, among every
-- record that is not deleted.
create or replace function okb_private.named_record(p_record text) returns uuid
language plpgsql stable security definer set search_path=pg_catalog as $$
declare t text:=btrim(coalesce(p_record,'')); hits uuid[];
begin
 if t='' then raise exception 'Name a record by its id or its title' using errcode='22023'; end if;
 if t ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
  if not exists(select 1 from okb.record where record_id=t::uuid) then raise exception 'Record unavailable: no record has the id %',t using errcode='42501'; end if;
  return t::uuid;
 end if;
 select array_agg(r.record_id order by r.record_id) into hits from okb.record r
  cross join lateral (select v.title from okb.record_version v where v.record_id=r.record_id order by v.change_no desc limit 1) lv
  where r.deleted_at is null and lower(btrim(lv.title))=lower(t);
 if cardinality(hits)=1 then return hits[1]; end if;
 if hits is null then raise exception 'Record unavailable: no record has the title "%"',t using errcode='42501'; end if;
 raise exception 'More than one record has the title "%": %',t,
  (select string_agg(format('%s (%s, id %s)',t,s.display_name,r.record_id),'; ' order by r.record_id)
   from okb.record r join okb.scope s using(scope_id) where r.record_id=any(hits)) using errcode='22023';
end $$;

-- What a move of p_records to p_to would do: the records, their scope, each link between one of
-- them and a record outside them, each record the move refuses and why, and each enabled actor
-- who would lose or gain read access to them. Every list is sorted, so two answers compare equal.
create or replace function okb_private.move_facts(p_records uuid[], p_to uuid) returns jsonb
language sql stable security definer set search_path=pg_catalog as $$
 with recs as (
  select r.record_id,r.kind,r.scope_id,r.deleted_at,
   (select v.title from okb.record_version v where v.record_id=r.record_id order by v.change_no desc limit 1) title
  from okb.record r where r.record_id=any(p_records)),
 mine as (select v.version_id,v.record_id from okb.record_version v where v.record_id in (select record_id from recs)),
 outside as (
  select distinct m.record_id,ov.record_id linked_record_id,l.relation,
   case when l.source_version_id=m.version_id then 'links_to' else 'linked_from' end direction
  from mine m join okb.version_link l on m.version_id in (l.source_version_id,l.target_version_id)
  join okb.record_version ov on ov.version_id=case when l.source_version_id=m.version_id then l.target_version_id else l.source_version_id end
  where ov.record_id not in (select record_id from recs)),
 refused as (
  select record_id,'The record was deleted' reason from recs where deleted_at is not null
  union all
  select record_id,'The record holds a glossary term or a record kind of the data dictionary' from recs
   where exists(select 1 from okb.glossary_term g where g.record_id=recs.record_id) or exists(select 1 from okb.dictionary_table d where d.record_id=recs.record_id)
  union all
  select record_id,'A live grant or an unused approval names the record: '||string_agg(z.authorisation_id::text,', ' order by z.authorisation_id)
  from recs join okb.authorisation z using(record_id)
  where z.revoked_at is null and (z.expires_at is null or z.expires_at>clock_timestamp())
   and z.consumed_version_id is null and z.consumed_deletion_id is null
  group by record_id),
 access as (
  select a.actor_id,a.display_name,r.record_id,
   okb_private.scope_read_for(a.actor_id,r.scope_id,r.kind,r.record_id) before,
   okb_private.scope_read_for(a.actor_id,p_to,r.kind,r.record_id) after
  from okb.actor a cross join recs r where a.enabled)
 select jsonb_build_object(
  'from_scope_id',case when (select count(distinct scope_id) from recs)=1 then (select min(scope_id::text) from recs)::uuid end,
  'from_scope_name',case when (select count(distinct scope_id) from recs)=1 then okb_private.scope_name((select min(scope_id::text) from recs)::uuid) end,
  'to_scope_name',okb_private.scope_name(p_to),
  'records',coalesce((select jsonb_agg(jsonb_build_object('record_id',record_id,'kind',kind,'title',title) order by record_id) from recs),'[]'::jsonb),
  'outside_links',coalesce((select jsonb_agg(jsonb_build_object('record_id',o.record_id,'linked_record_id',o.linked_record_id,
     'linked_title',(select v.title from okb.record_version v where v.record_id=o.linked_record_id order by v.change_no desc limit 1),
     'linked_scope_name',(select okb_private.scope_name(x.scope_id) from okb.record x where x.record_id=o.linked_record_id),
     'relation',o.relation,'direction',o.direction) order by o.record_id,o.linked_record_id,o.relation,o.direction) from outside o),'[]'::jsonb),
  'refused',coalesce((select jsonb_agg(jsonb_build_object('record_id',record_id,'reason',reason) order by record_id,reason) from refused),'[]'::jsonb),
  'losing_access',coalesce((select jsonb_agg(x order by x->>'actor_id') from (select jsonb_build_object('actor_id',actor_id,'name',display_name,
     'record_ids',jsonb_agg(record_id order by record_id)) x from access where before and not after group by actor_id,display_name) q),'[]'::jsonb),
  'gaining_access',coalesce((select jsonb_agg(x order by x->>'actor_id') from (select jsonb_build_object('actor_id',actor_id,'name',display_name,
     'record_ids',jsonb_agg(record_id order by record_id)) x from access where after and not before group by actor_id,display_name) q),'[]'::jsonb))
$$;

-- A move's result, from its log rows.
create or replace function okb_private.move_result(p_request_id uuid) returns jsonb
language sql stable security definer set search_path=pg_catalog as $$
 select jsonb_build_object('request_id',p_request_id,'from_scope_id',min(m.from_scope_id::text)::uuid,'to_scope_id',min(m.to_scope_id::text)::uuid,
  'from_scope_name',okb_private.scope_name(min(m.from_scope_id::text)::uuid),'to_scope_name',okb_private.scope_name(min(m.to_scope_id::text)::uuid),
  'moved_at',min(m.moved_at),'moved_by',okb_private.actor_name(min(m.executor_actor_id::text)::uuid),'reason',min(m.reason),
  'records',jsonb_agg(jsonb_build_object('record_id',m.record_id,'kind',m.kind,'move_id',m.move_id) order by m.record_id))
 from okb.record_move m where m.request_id=p_request_id
$$;
reset role;
revoke all on function okb_private.moving_records(), okb_private.named_scope(text), okb_private.named_record(text),
 okb_private.move_facts(uuid[],uuid), okb_private.move_result(uuid) from public, anon, authenticated;
grant execute on function okb_private.moving_records(), okb_private.named_scope(text), okb_private.named_record(text),
 okb_private.move_facts(uuid[],uuid), okb_private.move_result(uuid) to okb_owner, okb_writer, okb_reader;

set role okb_owner;
-- The move log takes a row only from move_records, for a record it is moving.
create or replace function okb_private.guard_record_move() returns trigger
language plpgsql set search_path=pg_catalog as $$
begin
 if tg_op='INSERT' and current_user='okb_owner' and new.record_id=any(okb_private.moving_records()) then return new; end if;
 raise exception 'Record moves are append-only; use okb_move_records' using errcode='23514';
end $$;
drop trigger if exists record_move_guard on okb.record_move;
create trigger record_move_guard before insert or update or delete on okb.record_move
 for each row execute function okb_private.guard_record_move();
drop trigger if exists record_move_immutable on okb.record_move;
create trigger record_move_immutable before truncate on okb.record_move
 for each statement execute function okb_private.guard_record_move();

drop policy if exists record_move_identity_read on okb.record_move;
create policy record_move_identity_read on okb.record_move for select to okb_identity using (true);
drop policy if exists record_move_writer_read on okb.record_move;
create policy record_move_writer_read on okb.record_move for select to okb_writer using (true);
drop policy if exists record_move_reader_read on okb.record_move;
create policy record_move_reader_read on okb.record_move for select to okb_reader
 using (okb_private.scope_read_for((select (okb_private.current_actor()).actor_id),from_scope_id,kind,record_id)
  or okb_private.scope_read_for((select (okb_private.current_actor()).actor_id),to_scope_id,kind,record_id));

-- Moves each record in p_request to its new scope and logs each move. okb_move_records calls it
-- after every check.
create or replace function okb_private.move_records(p_request jsonb, p_executor uuid, p_facts jsonb) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare ids uuid[]:=array(select (x->>'record_id')::uuid from jsonb_array_elements(p_request->'records') x order by 1);
 to_scope uuid:=(p_request->>'to_scope_id')::uuid; rid uuid;
begin
 perform 1 from okb.record where record_id=any(ids) for update;
 perform set_config('okb.moving_records',ids::text,true);
 insert into okb.record_move(request_id,record_id,kind,from_scope_id,to_scope_id,executor_actor_id,reason,losing_access,gaining_access)
 select (p_request->>'request_id')::uuid,r.record_id,r.kind,r.scope_id,to_scope,p_executor,p_request->>'reason',
  coalesce((select jsonb_agg(jsonb_build_object('actor_id',x->'actor_id','name',x->'name') order by x->>'actor_id')
   from jsonb_array_elements(p_facts->'losing_access') x where x->'record_ids' ? r.record_id::text),'[]'::jsonb),
  coalesce((select jsonb_agg(jsonb_build_object('actor_id',x->'actor_id','name',x->'name') order by x->>'actor_id')
   from jsonb_array_elements(p_facts->'gaining_access') x where x->'record_ids' ? r.record_id::text),'[]'::jsonb)
 from okb.record r where r.record_id=any(ids);
 update okb.record set scope_id=to_scope where record_id=any(ids);
 perform set_config('okb.moving_records','',true);
 return okb_private.move_result((p_request->>'request_id')::uuid);
end $$;
reset role;
revoke all on function okb_private.guard_record_move(), okb_private.move_records(jsonb,uuid,jsonb) from public, anon, authenticated;
grant execute on function okb_private.move_records(jsonb,uuid,jsonb) to okb_writer;

set role okb_reader;
-- What moving the named records to the named scope would do, as the request okb_move_records takes.
-- Only a person who is an administrator previews a move.
create or replace function okb.okb_preview_move(p_records text[], p_to_scope text, p_reason text default null) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare a okb.actor:=okb_private.read_actor(); ids uuid[]; t text; sc okb.scope; f jsonb;
begin
 if a.actor_kind<>'human' or a.authority_class<>'administrator' then
  raise exception 'Only a person who is an administrator moves records' using errcode='42501';
 end if;
 if p_records is null or cardinality(p_records)=0 then raise exception 'Name the records to move' using errcode='22023'; end if;
 foreach t in array p_records loop ids:=ids||okb_private.named_record(t); end loop;
 ids:=array(select distinct x from unnest(ids) x order by 1);
 sc:=okb_private.named_scope(p_to_scope);
 if not sc.enabled then raise exception 'Scope unavailable: % is disabled',sc.display_name using errcode='42501'; end if;
 f:=okb_private.move_facts(ids,sc.scope_id);
 if f->'from_scope_id'='null'::jsonb then
  raise exception 'Every record in a move is in the same scope. These are in %',(select string_agg(distinct okb_private.scope_name(r.scope_id),', ')
   from okb.record r where r.record_id=any(ids)) using errcode='22023';
 end if;
 if (f->>'from_scope_id')::uuid=sc.scope_id then raise exception 'The records are already in %',sc.display_name using errcode='22023'; end if;
 return jsonb_build_object('operation','move','request_id',gen_random_uuid(),'from_scope_id',f->'from_scope_id','from_scope_name',f->'from_scope_name',
  'to_scope_id',sc.scope_id,'to_scope_name',f->'to_scope_name','records',f->'records','reason',p_reason,
  'outside_links',f->'outside_links','refused',f->'refused','losing_access',f->'losing_access','gaining_access',f->'gaining_access');
end $$;
reset role;

set role okb_writer;
-- Moves the records in a request from okb_preview_move, unchanged but for its reason. Refused when
-- anything the preview showed has changed.
create or replace function okb.okb_move_records(p_request jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog set "TimeZone" to 'UTC' as $$
declare a okb.actor; f jsonb; ids uuid[]; to_scope okb.scope; k text; m okb.record_move;
begin
 perform okb_private.lock_writes(); a:=okb_private.current_actor();
 if a.actor_kind<>'human' or a.authority_class<>'administrator' then
  raise exception 'Only a person who is an administrator moves records' using errcode='42501';
 end if;
 perform okb_private.require_object(p_request,array['operation','request_id','from_scope_id','from_scope_name','to_scope_id','to_scope_name',
  'records','reason','outside_links','refused','losing_access','gaining_access']);
 if p_request->>'operation' is distinct from 'move' then raise exception 'A move request has operation move' using errcode='22023'; end if;
 foreach k in array array['request_id','from_scope_id','to_scope_id'] loop
  perform okb_private.require_text(p_request,k,false,36,true); perform (p_request->>k)::uuid;
 end loop;
 perform okb_private.require_array(p_request,'records',10000);
 ids:=array(select (x->>'record_id')::uuid from jsonb_array_elements(p_request->'records') x order by 1);
 select * into m from okb.record_move where request_id=(p_request->>'request_id')::uuid limit 1;
 if found then
  if m.executor_actor_id<>a.actor_id or ids is distinct from array(select record_id from okb.record_move where request_id=m.request_id order by 1) then
   raise exception 'Move retry unavailable or different' using errcode='42501';
  end if;
  return okb_private.move_result(m.request_id);
 end if;
 if jsonb_typeof(p_request->'reason') is distinct from 'string' or btrim(p_request->>'reason')='' then
  raise exception 'Give the reason for the move, as p_reason when previewing it' using errcode='22023';
 end if;
 perform okb_private.require_text(p_request,'reason',false,4000,true);
 if cardinality(ids)=0 then raise exception 'Name the records to move' using errcode='22023'; end if;
 select * into to_scope from okb.scope where scope_id=(p_request->>'to_scope_id')::uuid and enabled;
 if not found then raise exception 'Scope unavailable' using errcode='42501'; end if;
 -- The records wait for the saves under way on them and on records linking to them, and hold off new ones.
 perform okb_private.hold_records(ids,true);
 f:=okb_private.move_facts(ids,to_scope.scope_id);
 if f->'from_scope_id' is distinct from p_request->'from_scope_id' or f->'records' is distinct from p_request->'records'
  or f->'outside_links' is distinct from p_request->'outside_links' or f->'refused' is distinct from p_request->'refused'
  or f->'losing_access' is distinct from p_request->'losing_access' or f->'gaining_access' is distinct from p_request->'gaining_access' then
  raise exception 'The move has changed; preview it again' using errcode='23514';
 end if;
 if (f->>'from_scope_id')::uuid=to_scope.scope_id then raise exception 'The records are already in %',to_scope.display_name using errcode='22023'; end if;
 if jsonb_array_length(f->'outside_links')>0 then
  raise exception 'A record outside the move links to or from one in it. Add it to the move, or save a version without the link' using errcode='23514';
 end if;
 if jsonb_array_length(f->'refused')>0 then raise exception 'The preview refuses the move: %',f->'refused' using errcode='23514'; end if;
 return okb_private.move_records(p_request,a.actor_id,f);
end $$;
reset role;

revoke create on schema okb_private from okb_identity;
revoke create on schema okb from okb_writer, okb_reader;
revoke all on function okb.okb_preview_move(text[],text,text), okb.okb_move_records(jsonb) from public, anon;
grant execute on function okb.okb_preview_move(text[],text,text), okb.okb_move_records(jsonb) to authenticated;
notify pgrst, 'reload schema';

-- ===================================================================
-- 8f. Renaming a scope.
-- ===================================================================
-- A person who is an administrator changes a scope's name or description. Its id, code and
-- bucket stay the same, and its records, grants and files stay with it.
-- Each change to a scope's name or description: the old and new value, who changed it, when and
-- why. One row for each field changed. Append-only, written only by okb_private.rename_scope.
set role okb_owner;
create table if not exists okb.scope_change (
 event_id bigint generated always as identity primary key,
 at timestamptz not null default clock_timestamp(),
 scope_id uuid not null,
 field text not null check (field in ('display_name','description')),
 old_value text not null,
 new_value text not null,
 changed_by_actor_id uuid not null references okb.actor(actor_id),
 reason text not null check (length(btrim(reason)) between 1 and 4000),
 check (old_value<>new_value)
);
create index if not exists scope_change_scope_idx on okb.scope_change(scope_id);
create index if not exists scope_change_actor_idx on okb.scope_change(changed_by_actor_id);
create index if not exists scope_change_time_idx on okb.scope_change(at desc);
alter table okb.scope_change enable row level security;
revoke all on okb.scope_change from public;
grant select on okb.scope_change to okb_identity, okb_writer, okb_reader;

-- The scope a rename in this transaction is changing; set only by okb_private.rename_scope.
create or replace function okb_private.renaming_scope() returns uuid
language sql stable set search_path=pg_catalog as $$
 select nullif(current_setting('okb.renaming_scope',true),'')::uuid
$$;

-- The scope change log takes a row only from rename_scope, for the scope it is renaming.
create or replace function okb_private.guard_scope_change() returns trigger
language plpgsql set search_path=pg_catalog as $$
begin
 if tg_op='INSERT' and current_user='okb_owner' and new.scope_id=okb_private.renaming_scope() then return new; end if;
 raise exception 'Scope changes are append-only; use okb_rename_scope' using errcode='23514';
end $$;
drop trigger if exists scope_change_guard on okb.scope_change;
create trigger scope_change_guard before insert or update or delete on okb.scope_change
 for each row execute function okb_private.guard_scope_change();
drop trigger if exists scope_change_immutable on okb.scope_change;
create trigger scope_change_immutable before truncate on okb.scope_change
 for each statement execute function okb_private.guard_scope_change();

drop policy if exists scope_change_identity_read on okb.scope_change;
create policy scope_change_identity_read on okb.scope_change for select to okb_identity using (true);
drop policy if exists scope_change_writer_read on okb.scope_change;
create policy scope_change_writer_read on okb.scope_change for select to okb_writer using (true);
drop policy if exists scope_change_reader_read on okb.scope_change;
create policy scope_change_reader_read on okb.scope_change for select to okb_reader
 using (okb_private.scope_read_for((select (okb_private.current_actor()).actor_id),scope_id,null,null));

-- Changes the scope's name, its description, or both, and logs each field changed.
-- okb_rename_scope calls it after every check. A null leaves that field as it is.
create or replace function okb_private.rename_scope(p_scope uuid, p_display_name text, p_description text, p_executor uuid, p_reason text) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare o okb.scope; n okb.scope;
begin
 select * into o from okb.scope where scope_id=p_scope for update;
 perform set_config('okb.renaming_scope',p_scope::text,true);
 update okb.scope set display_name=coalesce(p_display_name,display_name),description=coalesce(p_description,description)
  where scope_id=p_scope returning * into n;
 insert into okb.scope_change(scope_id,field,old_value,new_value,changed_by_actor_id,reason)
 select p_scope,f.field,f.old_value,f.new_value,p_executor,p_reason
 from (values ('display_name',o.display_name,n.display_name),('description',o.description,n.description)) f(field,old_value,new_value)
 where f.old_value<>f.new_value;
 perform set_config('okb.renaming_scope','',true);
 return jsonb_build_object('scope_id',n.scope_id,'code',n.code,'old_name',o.display_name,'name',n.display_name,
  'old_description',o.description,'description',n.description,'changed_at',clock_timestamp(),
  'changed_by',okb_private.actor_name(p_executor),'reason',p_reason);
end $$;
reset role;
revoke all on function okb_private.renaming_scope(), okb_private.guard_scope_change(),
 okb_private.rename_scope(uuid,text,text,uuid,text) from public, anon, authenticated;
grant execute on function okb_private.renaming_scope() to okb_writer, okb_reader;
grant execute on function okb_private.rename_scope(uuid,text,text,uuid,text) to okb_writer;

grant create on schema okb to okb_writer;
set role okb_writer;
-- Changes a scope's name, its description, or both. The scope is named by its id, code or name.
-- Its id, code and files stay the same. Only a person who is an administrator renames a scope.
create or replace function okb.okb_rename_scope(p_scope text, p_display_name text default null, p_description text default null, p_reason text default null) returns jsonb
language plpgsql security definer set search_path=pg_catalog set "TimeZone" to 'UTC' as $$
declare a okb.actor; sc okb.scope; n text:=nullif(btrim(coalesce(p_display_name,'')),''); d text:=nullif(btrim(coalesce(p_description,'')),'');
 clash okb.scope;
begin
 perform okb_private.lock_writes(); a:=okb_private.current_actor();
 if a.actor_kind<>'human' or a.authority_class<>'administrator' then
  raise exception 'Only a person who is an administrator renames a scope' using errcode='42501';
 end if;
 if p_reason is null or btrim(p_reason)='' then raise exception 'Give the reason for the change, as p_reason' using errcode='22023'; end if;
 if length(btrim(p_reason))>4000 then raise exception 'A reason is at most 4000 characters' using errcode='22023'; end if;
 sc:=okb_private.named_scope(p_scope);
 if n is null and d is null then raise exception 'Give the new name, as p_display_name, or the new description, as p_description' using errcode='22023'; end if;
 if length(n)>200 then raise exception 'A scope''s name is at most 200 characters' using errcode='22023'; end if;
 if length(d)>4000 then raise exception 'A scope''s description is at most 4000 characters' using errcode='22023'; end if;
 if n=sc.display_name then n:=null; end if;
 if d=sc.description then d:=null; end if;
 if n is null and d is null then raise exception 'The scope % already has that name and description',sc.display_name using errcode='22023'; end if;
 select * into clash from okb.scope x where x.scope_id<>sc.scope_id and lower(n) in (lower(btrim(x.display_name)),lower(x.code)) limit 1;
 if found then
  raise exception 'Another scope has the name or code "%": % (code %)',n,clash.display_name,clash.code using errcode='23505';
 end if;
 return okb_private.rename_scope(sc.scope_id,n,d,a.actor_id,btrim(p_reason));
end $$;
reset role;
revoke create on schema okb from okb_writer;
revoke all on function okb.okb_rename_scope(text,text,text,text) from public, anon;
grant execute on function okb.okb_rename_scope(text,text,text,text) to authenticated;
notify pgrst, 'reload schema';

-- ===================================================================
-- 8g. Deleting an empty scope.
-- ===================================================================
-- A person who is an administrator deletes a scope that holds no record and no file. Its grants and
-- bucket go with it. The history of its files, moves and renames stays, without a link to the scope,
-- and a version saved under one of its grants keeps that grant's id.
-- Each deleted scope: its id, code, name and description, a summary of the grants deleted with it,
-- who deleted it, when and why. Append-only, written only by okb_private.delete_scope.
set role okb_owner;
create table if not exists okb.scope_deletion (
 event_id bigint generated always as identity primary key,
 at timestamptz not null default clock_timestamp(),
 scope_id uuid not null,
 code text not null,
 display_name text not null,
 description text not null,
 grants_removed jsonb not null check (jsonb_typeof(grants_removed)='array'),
 deleted_by_actor_id uuid not null references okb.actor(actor_id),
 reason text not null check (length(btrim(reason)) between 1 and 4000)
);
create index if not exists scope_deletion_actor_idx on okb.scope_deletion(deleted_by_actor_id);
create index if not exists scope_deletion_time_idx on okb.scope_deletion(at desc);
alter table okb.scope_deletion enable row level security;
revoke all on okb.scope_deletion from public;
grant select on okb.scope_deletion to okb_identity, okb_writer, okb_reader;

-- The scope a deletion in this transaction is deleting; set only by okb_private.delete_scope.
create or replace function okb_private.deleting_scope() returns uuid
language sql stable set search_path=pg_catalog as $$
 select nullif(current_setting('okb.deleting_scope',true),'')::uuid
$$;

-- The scope deletion log takes a row only from delete_scope, for the scope it is deleting.
create or replace function okb_private.guard_scope_deletion() returns trigger
language plpgsql set search_path=pg_catalog as $$
begin
 if tg_op='INSERT' and current_user='okb_owner' and new.scope_id=okb_private.deleting_scope() then return new; end if;
 raise exception 'Scope deletions are append-only; use okb_delete_scope' using errcode='23514';
end $$;
drop trigger if exists scope_deletion_guard on okb.scope_deletion;
create trigger scope_deletion_guard before insert or update or delete on okb.scope_deletion
 for each row execute function okb_private.guard_scope_deletion();
drop trigger if exists scope_deletion_immutable on okb.scope_deletion;
create trigger scope_deletion_immutable before truncate on okb.scope_deletion
 for each statement execute function okb_private.guard_scope_deletion();

drop policy if exists scope_deletion_identity_read on okb.scope_deletion;
create policy scope_deletion_identity_read on okb.scope_deletion for select to okb_identity using (true);
drop policy if exists scope_deletion_writer_read on okb.scope_deletion;
create policy scope_deletion_writer_read on okb.scope_deletion for select to okb_writer using (true);
drop policy if exists scope_deletion_reader_read on okb.scope_deletion;
create policy scope_deletion_reader_read on okb.scope_deletion for select to okb_reader
 using ((select (okb_private.current_actor()).authority_class)='administrator');
reset role;

-- Deletes the empty bucket of a deleted scope. Owned by postgres, which may write storage.buckets;
-- okb_owner may not. Storage refuses a direct delete unless storage.allow_delete_query is true.
create or replace function okb_storage.delete_scope_bucket(p_code text) returns void
language plpgsql security definer set search_path=pg_catalog as $$
declare n bigint;
begin
 select count(*) into n from storage.objects where bucket_id=p_code;
 if n>0 then raise exception 'The scope holds % files; delete them first',n using errcode='23503'; end if;
 perform set_config('storage.allow_delete_query','true',true);
 delete from storage.buckets where id=p_code;
 perform set_config('storage.allow_delete_query','false',true);
end $$;
revoke all on function okb_storage.delete_scope_bucket(text) from public, anon, authenticated;
grant execute on function okb_storage.delete_scope_bucket(text) to okb_owner;

set role okb_owner;
-- Deletes an empty scope, its grants and its bucket, and logs it. okb_delete_scope calls it after
-- every check except the scope's emptiness, which it checks here under the scope's lock.
create or replace function okb_private.delete_scope(p_scope uuid, p_executor uuid, p_reason text) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare s okb.scope; n bigint; k bigint; g jsonb;
begin
 select * into s from okb.scope where scope_id=p_scope for update;
 select count(*), count(*) filter (where deleted_at is not null) into n, k from okb.record where scope_id=p_scope;
 if n>0 then
  raise exception 'The scope % holds % records, % of them deleted; a scope is deleted only when it holds none',s.display_name,n,k using errcode='23503';
 end if;
 select coalesce(jsonb_agg(jsonb_build_object('authorisation_id',z.authorisation_id,'mode',z.mode,
   'executor',okb_private.actor_name(z.executor_actor_id),'accountable_human',okb_private.actor_name(z.accountable_human_id),
   'allowed_actions',z.allowed_actions,'record_kinds',z.record_kinds,'issued_at',z.issued_at,'revoked_at',z.revoked_at) order by z.issued_at,z.authorisation_id),'[]'::jsonb)
  into g from okb.authorisation z where z.scope_id=p_scope;
 perform set_config('okb.deleting_scope',p_scope::text,true);
 insert into okb.scope_deletion(scope_id,code,display_name,description,grants_removed,deleted_by_actor_id,reason)
 values (s.scope_id,s.code,s.display_name,s.description,g,p_executor,p_reason);
 delete from okb.authorisation where scope_id=p_scope;
 perform okb_storage.delete_scope_bucket(s.code);
 delete from okb.scope where scope_id=p_scope;
 perform set_config('okb.deleting_scope','',true);
 return jsonb_build_object('scope_id',s.scope_id,'code',s.code,'name',s.display_name,'description',s.description,
  'grants_removed',jsonb_array_length(g),'deleted_at',clock_timestamp(),
  'deleted_by',okb_private.actor_name(p_executor),'reason',p_reason);
end $$;
reset role;
revoke all on function okb_private.deleting_scope(), okb_private.guard_scope_deletion(),
 okb_private.delete_scope(uuid,uuid,text) from public, anon, authenticated;
grant execute on function okb_private.deleting_scope() to okb_writer, okb_reader;
grant execute on function okb_private.delete_scope(uuid,uuid,text) to okb_writer;

grant create on schema okb to okb_writer;
set role okb_writer;
-- Deletes a scope that holds no record and no file, with its grants and bucket. The scope is named
-- by its id, code or name. Only a person who is an administrator deletes a scope.
create or replace function okb.okb_delete_scope(p_scope text, p_reason text default null) returns jsonb
language plpgsql security definer set search_path=pg_catalog set "TimeZone" to 'UTC' as $$
declare a okb.actor; sc okb.scope;
begin
 perform okb_private.lock_writes(); a:=okb_private.current_actor();
 if a.actor_kind<>'human' or a.authority_class<>'administrator' then
  raise exception 'Only a person who is an administrator deletes a scope' using errcode='42501';
 end if;
 if p_reason is null or btrim(p_reason)='' then raise exception 'Give the reason for the deletion, as p_reason' using errcode='22023'; end if;
 if length(btrim(p_reason))>4000 then raise exception 'A reason is at most 4000 characters' using errcode='22023'; end if;
 sc:=okb_private.named_scope(p_scope);
 if sc.code in ('general','routines','reference','plugins','administration','guides') then
  raise exception 'The scope % is part of OKB''s setup and is not deleted',sc.display_name using errcode='42501';
 end if;
 return okb_private.delete_scope(sc.scope_id,a.actor_id,btrim(p_reason));
end $$;
reset role;
revoke create on schema okb from okb_writer;
revoke all on function okb.okb_delete_scope(text,text) from public, anon;
grant execute on function okb.okb_delete_scope(text,text) to authenticated;
notify pgrst, 'reload schema';

-- ===================================================================
-- 8n. Activity owners.
-- ===================================================================
-- Every activity has one owner, the person accountable for it: an enabled person who can read
-- activities in its scope. A save names the owner by actor id, and OKB writes the owner's name.
grant create on schema okb_private to okb_identity;
set role okb_identity;
-- Whether p_owner may own the activity p_record in p_scope: an enabled person who can read it. A
-- record not saved yet will be the saver's own, so a person whose read covers only their own
-- records may own it when they answer for the saver.
create or replace function okb_private.owner_ok(p_owner uuid, p_scope uuid, p_record uuid) returns boolean
language sql stable security definer set search_path=pg_catalog as $$
 select p_owner is not null
  and exists(select 1 from okb.actor x where x.actor_id=p_owner and x.actor_kind='human' and x.enabled)
  and (okb_private.scope_read_for(p_owner,p_scope,'activity',p_record)
   or (not exists(select 1 from okb.record r where r.record_id=p_record)
    and p_owner=(okb_private.current_actor()).accountable_human_id
    and exists(select 1 from okb.scope s join okb.authorisation z on z.scope_id=s.scope_id
     where s.scope_id=p_scope and s.enabled and z.executor_actor_id=p_owner and z.own_records and z.mode='standing_permission'
      and 'read'=any(z.allowed_actions) and 'activity'=any(z.record_kinds) and okb_private.authority_live(z.authorisation_id))))
$$;
-- A save request with its activity's owner_label set to the owner's name. A save hashes the request
-- as sent, and stores the payload with this name.
create or replace function okb_private.with_owner_label(p jsonb) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
begin
 if p->>'kind' is distinct from 'activity' or jsonb_typeof(p->'payload') is distinct from 'object' then
  return p;
 end if;
 if coalesce(p->'payload'->>'owner_actor_id','') ~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$' then
  p:=jsonb_set(p,'{payload,owner_label}',to_jsonb(okb_private.actor_name((p->'payload'->>'owner_actor_id')::uuid)));
 end if;
 return p;
end $$;
revoke all on function okb_private.owner_ok(uuid,uuid,uuid), okb_private.with_owner_label(jsonb) from public, anon, authenticated;
grant execute on function okb_private.owner_ok(uuid,uuid,uuid), okb_private.with_owner_label(jsonb) to okb_owner, okb_writer, okb_reader;
reset role;
revoke create on schema okb_private from okb_identity;

grant create on schema okb to okb_reader;
set role okb_reader;
-- The activities in a scope the caller may read whose latest version has no owner, or an owner who
-- is not an enabled person who can read activities in the scope. An actor who cannot read the
-- scope gets none.
create or replace function okb.okb_find_unowned(p_scope_id uuid) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
begin
 perform okb_private.read_actor();
 if p_scope_id is null or not okb_private.can_read_scope(p_scope_id) then return jsonb_build_object('items','[]'::jsonb); end if;
 return jsonb_build_object('items',coalesce((select jsonb_agg(jsonb_build_object('record_id',l.record_id,'index',l.payload->>'index','title',l.title,
   'activity_kind',l.payload->>'activity_kind','owner_actor_id',l.payload->>'owner_actor_id','owner_label',l.payload->>'owner_label')
   order by l.payload->>'index' nulls last,l.title,l.record_id)
  from (select distinct on(v.record_id) v.* from okb.record_version v join okb.record r using(record_id)
   where r.kind='activity' and r.scope_id=p_scope_id and r.deleted_at is null and r.record_id in (select okb_private.readable_records())
   order by v.record_id,v.change_no desc) l
  where not okb_private.owner_ok(case when coalesce(l.payload->>'owner_actor_id','') ~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$' then (l.payload->>'owner_actor_id')::uuid end,
   p_scope_id,l.record_id)),'[]'::jsonb));
end $$;

-- An activity's owner, found by words of their name among the people who can read its scope.
create or replace function okb.okb_set_owner(p_record text, p_person text, p_reason text, p_preview boolean default false) returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare rid uuid:=okb_task.record_id(p_record); r jsonb:=okb_task.latest(rid); s uuid:=(r->'version'->>'scope_id')::uuid; people jsonb; who jsonb;
begin
 if okb_task.kind(r->'version'->'payload') is distinct from 'activity' then raise exception 'Only an activity has an owner' using errcode='22023'; end if;
 if btrim(coalesce(p_person,''))='' then raise exception 'Name the person who owns the activity' using errcode='22023'; end if;
 people:=okb.okb_find_people(s,p_person)->'items';
 if jsonb_array_length(people)>1 then
  select coalesce(jsonb_agg(x),'[]'::jsonb) into who from jsonb_array_elements(people) x where lower(x->>'display_name')=lower(btrim(p_person));
  if jsonb_array_length(who)=1 then people:=who; end if;
 end if;
 if jsonb_array_length(people)=0 then
  raise exception 'No person who can read % has a name with "%". An administrator can give them read in the scope',okb_task.scope_name(s),p_person using errcode='22023';
 end if;
 if jsonb_array_length(people)>1 then
  raise exception 'More than one person fits "%": %',p_person,(select string_agg(x->>'display_name',', ') from jsonb_array_elements(people) x) using errcode='22023';
 end if;
 return okb_task.change(rid,p_reason,jsonb_build_object('owner_actor_id',people->0->'actor_id'),null,null,p_preview);
end $$;
reset role;
revoke create on schema okb from okb_reader;
revoke all on function okb.okb_find_unowned(uuid), okb.okb_set_owner(text,text,text,boolean) from public, anon;
grant execute on function okb.okb_find_unowned(uuid), okb.okb_set_owner(text,text,text,boolean) to authenticated;
notify pgrst, 'reload schema';

-- ===================================================================
-- 8p. Graph retrieval in file search.
-- ===================================================================
-- The graph's entity types are the glossary's classes, and its relation names the glossary's
-- relationships, so each fact links up under one name.
-- The chunks of a scope's files whose graph no agent has saved yet, for the caller's agent to read
-- and extract, with the glossary's classes and relationships to extract them with. Needs read in
-- the scope. Owned by postgres, which owns file search: the scope's bucket is checked here with
-- OKB's storage rules, and file search lists its chunks.
create or replace function okb.okb_get_unextracted(p_scope text, p_limit integer default 20) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare sc okb.scope;
begin
 perform okb_private.read_actor();
 begin
  sc:=okb_private.named_scope(p_scope);
 exception when insufficient_privilege then sc:=null;
 end;
 if sc.code is null or sc.code not in (select okb_storage.usable_buckets('read')) then
  raise exception 'Scope unavailable: no scope has the id, code or name "%"',p_scope using errcode='42501';
 end if;
 if to_regprocedure('file_search.unextracted(text,integer)') is null then
  raise exception 'File search''s graph is not set up yet: ask the administrator to run file-search.sql' using errcode='55000';
 end if;
 return jsonb_build_object('scope',sc.display_name,'code',sc.code,
  'classes',(select coalesce(jsonb_agg(term order by lower(term)),'[]'::jsonb) from okb.glossary_term where kind='class'),
  'relationships',(select coalesce(jsonb_agg(jsonb_build_object('relationship',term,'from_class',from_class,'to_class',to_class) order by lower(term)),'[]'::jsonb)
   from okb.glossary_term where kind='relationship'))||file_search.unextracted(sc.code,p_limit);
end $$;

-- Saves the entities and relations the caller's agent read in one chunk, once. Needs read and
-- create in the chunk's scope. Each entity's type is a glossary class, named in any case, and is
-- saved as the glossary names it. Each relation names a glossary relationship, as relationship,
-- from an entity of its from class to one of its to class, and keeps the relationship's name among
-- its keywords. Each entity merges by its normalised name and type, and the save names the caller
-- as the actor who saved it. With p_replace, the actor who saved the chunk's extraction, or an
-- administrator, replaces it.
create or replace function okb.okb_save_extraction(p_chunk uuid, p_entities jsonb, p_relations jsonb default '[]', p_replace boolean default false) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare a okb.actor; b text; saver uuid; x jsonb; cls text; rel okb.glossary_term; types jsonb:='{}'::jsonb;
 ents jsonb:='[]'::jsonb; rels jsonb:='[]'::jsonb; src text; tgt text;
begin
 a:=okb_private.current_actor();
 if to_regprocedure('file_search.save_extraction(uuid,jsonb,jsonb,uuid,text,boolean)') is null then
  raise exception 'File search''s graph is not set up yet: ask the administrator to run file-search.sql' using errcode='55000';
 end if;
 select v.bucket_id into b from file_search.chunk c join file_search.file_version v on v.version_id=c.version_id where c.chunk_id=p_chunk;
 if b is null or not exists(select 1 from okb.scope where code=b) or b not in (select okb_storage.usable_buckets('read')) then
  raise exception 'Chunk unavailable: no chunk with the id "%" in a scope you may read',p_chunk using errcode='42501';
 end if;
 if b not in (select okb_storage.usable_buckets('create')) then
  raise exception 'Saving a chunk''s entities and relations needs create permission in its scope' using errcode='42501';
 end if;
 if coalesce(p_replace,false) then
  select x.saved_by into saver from file_search.chunk_extraction x where x.chunk_id=p_chunk;
  if saver is not null and saver<>a.actor_id and a.authority_class<>'administrator' then
   raise exception 'Only the actor who saved this chunk''s entities and relations, or an administrator, may replace them: %',okb_private.actor_name(saver) using errcode='42501';
  end if;
 end if;
 if jsonb_typeof(coalesce(p_entities,'[]'::jsonb))<>'array' or jsonb_typeof(coalesce(p_relations,'[]'::jsonb))<>'array' then
  raise exception 'Entities and relations are each a list' using errcode='22023';
 end if;
 for x in select value from jsonb_array_elements(coalesce(p_entities,'[]'::jsonb)) loop
  cls:=(select g.term from okb.glossary_term g where g.kind='class' and lower(g.term)=lower(btrim(coalesce(x->>'type',''))));
  if cls is null then
   raise exception 'The entity "%" has the type "%", which is not a class in the glossary. An entity''s type is one of the classes okb_get_unextracted lists',
    x->>'name',coalesce(x->>'type','') using errcode='23514';
  end if;
  ents:=ents||jsonb_build_array(x||jsonb_build_object('type',cls));
  types:=types||jsonb_build_object(file_search.graph_key(x->>'name'),cls);
 end loop;
 for x in select value from jsonb_array_elements(coalesce(p_relations,'[]'::jsonb)) loop
  select g.* into rel from okb.glossary_term g where g.kind='relationship' and lower(g.term)=lower(btrim(coalesce(x->>'relationship','')));
  if rel.term is null then
   raise exception 'The relation from "%" to "%" names "%", which is not a relationship in the glossary. A relation names one of the relationships okb_get_unextracted lists',
    x->>'source',x->>'target',coalesce(x->>'relationship','') using errcode='23514';
  end if;
  src:=types->>file_search.graph_key(x->>'source'); tgt:=types->>file_search.graph_key(x->>'target');
  if src is not null and tgt is not null and (src<>rel.from_class or tgt<>rel.to_class) then
   raise exception 'The relationship "%" goes from a % to a %, and "%" is a % and "%" a %',rel.term,rel.from_class,rel.to_class,
    x->>'source',src,x->>'target',tgt using errcode='23514';
  end if;
  rels:=rels||jsonb_build_array(x||jsonb_build_object('keywords',jsonb_build_array(rel.term)||case jsonb_typeof(x->'keywords') when 'array' then x->'keywords'
   when 'string' then to_jsonb(string_to_array(x->>'keywords',',')) else '[]'::jsonb end));
 end loop;
 return file_search.save_extraction(p_chunk,ents,rels,a.actor_id,a.display_name,coalesce(p_replace,false));
end $$;
revoke all on function okb.okb_get_unextracted(text,integer), okb.okb_save_extraction(uuid,jsonb,jsonb,boolean) from public, anon;
grant execute on function okb.okb_get_unextracted(text,integer), okb.okb_save_extraction(uuid,jsonb,jsonb,boolean) to authenticated;
notify pgrst, 'reload schema';


-- ===================================================================
-- 8q. Links through a change of state.
-- ===================================================================
-- A supports link from evidence to a version of a record still counts for the record's later
-- versions whose only changes are its state, its assignee or its completion note. The completion
-- check and the progress read take it so, and an agent links evidence once.
grant create on schema okb_private to okb_identity;
set role okb_identity;
-- A version's payload without the fields a change of state alters, and without the owner's name,
-- which OKB sets from the owner at each save and a rename changes.
create or replace function okb_private.without_state(p_payload jsonb) returns jsonb
language sql immutable set search_path=pg_catalog as $$
 select p_payload-array['state','assignee_actor_id','completion_note','owner_label']
$$;
-- Each evidence record, not deleted, whose latest version within the cutoff links supports to a
-- version of p_record with the given title and the same payload apart from its state, and that
-- version of the evidence. A null cutoff reads every change.
create or replace function okb_private.evidence_through_state(p_record uuid, p_title text, p_payload jsonb, p_cutoff bigint)
returns table(record_id uuid, version_id uuid)
language sql stable security definer set search_path=pg_catalog as $$
 select distinct ev.record_id,ev.version_id
 from okb.record_version tv
 join okb.version_link vl on vl.target_version_id=tv.version_id and vl.relation='supports'
 join okb.record_version ev on ev.version_id=vl.source_version_id
 join okb.record er on er.record_id=ev.record_id and er.kind='evidence' and er.deleted_at is null
 where tv.record_id=p_record and (p_cutoff is null or tv.change_no<=p_cutoff) and tv.title=p_title
  and okb_private.without_state(tv.payload)=okb_private.without_state(p_payload)
  and ev.change_no=(select max(x.change_no) from okb.record_version x where x.record_id=ev.record_id and (p_cutoff is null or x.change_no<=p_cutoff))
$$;
revoke all on function okb_private.without_state(jsonb), okb_private.evidence_through_state(uuid,text,jsonb,bigint) from public, anon, authenticated;
grant execute on function okb_private.without_state(jsonb), okb_private.evidence_through_state(uuid,text,jsonb,bigint) to okb_owner, okb_writer, okb_reader;
reset role;
revoke create on schema okb_private from okb_identity;
notify pgrst, 'reload schema';

-- ===================================================================
-- 8r. Fast permission checks.
-- ===================================================================
-- An actor's live read grants are found once, as a set. Each read finds the actor's readable
-- records once, from them; the audit log passes its dates into that check, and a scope's
-- unowned activities their scope. A save's checks read without per-row
-- security, and still check the record and each link target against the actor's grants. Who may
-- read and save is unchanged.

-- Each standing permission an actor holds, by executor and scope.
set role okb_owner;
create index if not exists authorisation_standing_idx on okb.authorisation(executor_actor_id,scope_id)
 where mode='standing_permission' and revoked_at is null;
reset role;

grant create on schema okb_private to okb_identity;
set role okb_identity;
-- The actor's live read grants: each scope, with its record kinds and record, or null for every
-- one, and whether the grant is limited to the actor's own records. An administrator has every
-- scope. An actor that is not enabled, or answers to no enabled person, has none.
create or replace function okb_private.read_grants(p_actor uuid)
returns table(actor_id uuid, scope_id uuid, record_kinds text[], record_id uuid, own_records boolean)
language sql stable security definer set search_path=pg_catalog rows 20 as $$
 select a.actor_id,s.scope_id,null::text[],null::uuid,false
 from okb.actor a join okb.actor h on h.actor_id=a.accountable_human_id cross join okb.scope s
 where a.actor_id=p_actor and a.enabled and h.enabled and h.actor_kind='human' and a.authority_class='administrator'
 union all
 select a.actor_id,z.scope_id,z.record_kinds,z.record_id,z.own_records
 from okb.actor a join okb.actor h on h.actor_id=a.accountable_human_id
 join okb.authorisation z on z.executor_actor_id=a.actor_id and z.accountable_human_id=h.actor_id
  and z.mode='standing_permission' and z.revoked_at is null and 'read'=any(z.allowed_actions)
  and (z.expires_at is null or z.expires_at>clock_timestamp())
 join okb.scope s on s.scope_id=z.scope_id and s.enabled
 join okb.actor i on i.actor_id=z.issued_by_actor_id and i.enabled and i.authority_class='administrator'
 join okb.actor ih on ih.actor_id=i.accountable_human_id and ih.enabled and ih.actor_kind='human'
 where a.actor_id=p_actor and a.enabled and h.enabled and h.actor_kind='human' and a.authority_class<>'administrator'
$$;

-- The current actor's live read grants.
create or replace function okb_private.read_grants()
returns table(actor_id uuid, scope_id uuid, record_kinds text[], record_id uuid, own_records boolean)
language sql stable security definer set search_path=pg_catalog rows 20 as $$
 select * from okb_private.read_grants((okb_private.current_actor()).actor_id)
$$;

-- Whether the actor may read a record of the kind in the scope, or the scope as a whole when the
-- record is null. A grant limited to the actor's own records is checked against the record only.
create or replace function okb_private.scope_read_for(p_actor uuid, p_scope uuid, p_kind text, p_record uuid) returns boolean
language sql stable security definer set search_path=pg_catalog as $$
 select exists(select 1 from okb_private.read_grants(p_actor) g where g.scope_id=p_scope
  and (p_kind is null or g.record_kinds is null or p_kind=any(g.record_kinds))
  and (g.record_id is null or g.record_id=p_record)
  and case when g.own_records then p_record is not null and okb_private.is_own_record(p_actor,p_record) else true end)
$$;

-- Whether the current actor can read the scope as a whole. A grant limited to the actor's own
-- records does not make the scope readable as a whole.
create or replace function okb_private.can_read_scope(p_scope uuid) returns boolean
language sql stable security definer set search_path=pg_catalog as $$
 select exists(select 1 from okb_private.read_grants() g where g.scope_id=p_scope and not g.own_records)
$$;

-- Whether the current actor can see that the scope exists: any live read grant, limited or not.
create or replace function okb_private.can_see_scope(p_scope uuid) returns boolean
language sql stable security definer set search_path=pg_catalog as $$
 select exists(select 1 from okb_private.read_grants() g where g.scope_id=p_scope)
$$;

-- Every record is_own_record(p_actor, record) is true for, found as a set: each record whose creator
-- answers to the same person as the actor.
create or replace function okb_private.own_records_of(p_actor uuid) returns setof uuid
language sql stable security definer set search_path=pg_catalog rows 200 as $$
 select r.record_id from okb.actor x join okb.actor c on c.accountable_human_id=x.accountable_human_id
  join okb.record r on r.created_by=c.actor_id
 where x.actor_id=p_actor
$$;

-- The records the current actor may read, as can_read_record checks each, found as a set. Each
-- argument that is not null narrows them: the scope, the kind, words that all appear in one of the
-- record's titles, in any case, and a version saved from p_from until p_to. A grant limited to the
-- actor's own records reads them from own_records_of, once for each read.
create or replace function okb_private.readable_records(p_scope uuid, p_kind text, p_title text, p_from timestamptz, p_to timestamptz)
returns setof uuid
language sql stable security definer set search_path=pg_catalog as $$
 with g as materialized (select * from okb_private.read_grants()),
 o as materialized (select okb_private.own_records_of(a.actor_id) record_id from (select distinct g.actor_id from g where g.own_records) a),
 w as materialized (select replace(replace(replace(x,'\','\\'),'%','\%'),'_','\_') w from regexp_split_to_table(btrim(coalesce(p_title,'')),'\s+') x where x<>'')
 select r.record_id from okb.record r
 where (p_scope is null or r.scope_id=p_scope) and (p_kind is null or r.kind=p_kind)
  and (not exists(select 1 from w) or exists(select 1 from okb.record_version v where v.record_id=r.record_id
   and not exists(select 1 from w where v.title not ilike '%'||w.w||'%')))
  and (p_from is null or exists(select 1 from okb.record_version v where v.record_id=r.record_id and v.recorded_at>=p_from and v.recorded_at<p_to))
  and exists(select 1 from g where g.scope_id=r.scope_id and (g.record_kinds is null or r.kind=any(g.record_kinds))
   and (g.record_id is null or g.record_id=r.record_id)
   and case when g.own_records then r.record_id in (select o.record_id from o) else true end)
$$;

-- The records the current actor may read.
create or replace function okb_private.readable_records() returns setof uuid
language sql stable security definer set search_path=pg_catalog as $$
 select okb_private.readable_records(null,null,null,null,null)
$$;

-- The versions saved from p_from until p_to whose record the current actor may read, with each
-- record's kind and scope. Only the records with a version in the period are checked.
create or replace function okb_private.audit_versions(p_from timestamptz, p_to timestamptz)
returns table(recorded_at timestamptz, version_id uuid, record_id uuid, title text, change_reason text, executor_actor_id uuid,
 version_number integer, authorisation_id uuid, accountable_human_id uuid, kind text, scope_id uuid)
language sql stable security definer set search_path=pg_catalog as $$
 select v.recorded_at,v.version_id,v.record_id,v.title,v.change_reason,v.executor_actor_id,v.version_number,v.authorisation_id,v.accountable_human_id,r.kind,r.scope_id
 from okb.record_version v join okb.record r on r.record_id=v.record_id
 where v.recorded_at>=p_from and v.recorded_at<p_to and r.record_id in (select okb_private.readable_records(null,null,null,p_from,p_to))
$$;

-- The records a save request links to, read without per-row security, for hold_records.
create or replace function okb_private.link_targets(p_request jsonb) returns uuid[]
language sql stable security definer set search_path=pg_catalog as $$
 select array(select tv.record_id from okb.record_version tv
  where tv.version_id in (select (lnk->>'target_version_id')::uuid from jsonb_array_elements(p_request->'links') lnk))
$$;

-- Whether a link from p_source to p_target is in one scope and the current actor reads both
-- records. Each record is checked once.
create or replace function okb_private.can_link(p_source uuid,p_target uuid) returns boolean
language sql stable security definer set search_path=pg_catalog as $$
 select exists(select 1 from okb.record_version sv join okb.record sr on sr.record_id=sv.record_id
  join okb.record_version tv on tv.version_id=p_target join okb.record tr on tr.record_id=tv.record_id
  where sv.version_id=p_source and sr.scope_id=tr.scope_id)
 and okb_private.can_read_record((select record_id from okb.record_version where version_id=p_source))
 and okb_private.can_read_record((select record_id from okb.record_version where version_id=p_target))
$$;

revoke all on function okb_private.read_grants(uuid), okb_private.read_grants(),
 okb_private.readable_records(uuid,text,text,timestamptz,timestamptz), okb_private.link_targets(jsonb) from public, anon, authenticated;
grant execute on function okb_private.read_grants(uuid), okb_private.read_grants() to okb_owner, okb_writer, okb_reader;
grant execute on function okb_private.readable_records(uuid,text,text,timestamptz,timestamptz) to okb_owner, okb_reader;
grant execute on function okb_private.link_targets(jsonb) to okb_writer;
revoke all on function okb_private.own_records_of(uuid) from public, anon, authenticated;
grant execute on function okb_private.own_records_of(uuid) to okb_owner, okb_writer, okb_reader;

reset role;

-- check_version reads as okb_identity and calls what validate_version calls.
grant execute on function okb_private.validate_shape(jsonb), okb_private.require_object(jsonb,text[],text[]),
 okb_private.require_text(jsonb,text,boolean,integer,boolean), okb_private.require_array(jsonb,text,integer),
 okb_private.iso_time(jsonb,text), okb_private.validate_reference(text,text),
 okb_private.owner_ok(uuid,uuid,uuid), okb_private.with_owner_label(jsonb), okb_private.evidence_through_state(uuid,text,jsonb,bigint) to okb_identity;
set role okb_identity;
-- A save request's checks, run as okb_identity, without per-row security. Each check of the
-- record and each link target against the actor's grants stays.
CREATE OR REPLACE FUNCTION okb_private.check_version(p jsonb)
 RETURNS text[]
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare oldv okb.record_version; b jsonb:=p->'payload'; link_item jsonb; target_row record; rid uuid:=(p->>'record_id')::uuid;
 actions text[]; oldstate text; newstate text; k text; added uuid[]; problems text[];
begin
 perform okb_private.validate_shape(p);
 perform okb_private.assert_request_scope(p,(okb_private.current_actor()).actor_id);
 select * into oldv from okb.record_version where record_id=rid order by change_no desc limit 1;
 if oldv.version_id is distinct from (p->>'expected_previous_version_id')::uuid then raise exception 'Previous version is stale' using errcode='40001'; end if;
 if oldv.version_id is null then
  if exists(select 1 from okb.record where record_id=rid) then raise exception 'Record has no saved version' using errcode='23514'; end if;
  actions:=array['create'];
 else
  if (select kind from okb.record where record_id=rid)<>p->>'kind' then raise exception 'Record kind is fixed' using errcode='23514'; end if;
  actions:=array['edit'];
 end if;
 if p->>'kind'='activity' then
  newstate:=b->>'state'; oldstate:=okb_private.activity_state(oldv.payload->>'state');
  if oldv.version_id is null and newstate<>'pending' then raise exception 'New activity starts pending' using errcode='23514'; end if;
  if oldv.version_id is not null then
   -- The baseline may change, in any state, and the version's reason says why.
   if b->>'activity_kind'<>oldv.payload->>'activity_kind' then raise exception 'Activity kind is fixed' using errcode='23514'; end if;
   if oldstate<>newstate then
    if not ((oldstate='pending' and newstate in ('in_progress','cancelled')) or (oldstate='in_progress' and newstate in ('paused','completed','cancelled')) or
      (oldstate='paused' and newstate in ('in_progress','cancelled')) or (oldstate='completed' and newstate='in_progress')) then
     raise exception 'Invalid activity state transition' using errcode='23514';
    end if;
    actions:=actions||case when newstate='in_progress' and oldstate='completed' then 'reopen' when newstate='in_progress' then 'start'
      when newstate='paused' then 'hold' when newstate='completed' then 'complete' else 'cancel' end;
   end if;
   if oldstate='completed' and b->'completion_requirements' is distinct from oldv.payload->'completion_requirements' and newstate<>'in_progress' then
    raise exception 'Changed completion requirements must reopen the activity' using errcode='23514';
   end if;
  end if;
  -- A new assignee is an enabled person who can read activities in the scope.
  if b->>'assignee_actor_id' is not null and b->'assignee_actor_id' is distinct from oldv.payload->'assignee_actor_id' and (
    not exists(select 1 from okb.actor x where x.actor_id=(b->>'assignee_actor_id')::uuid and x.actor_kind='human' and x.enabled)
    or not okb_private.scope_read_for((b->>'assignee_actor_id')::uuid,(p->>'scope_id')::uuid,'activity',rid)) then
   raise exception 'Assignee is not a person who can read this scope' using errcode='23514';
  end if;
  -- Every activity's owner is an enabled person who can read activities in the scope.
  if not okb_private.owner_ok((b->>'owner_actor_id')::uuid,(p->>'scope_id')::uuid,rid) then
   raise exception 'Owner is not a person who can read this scope' using errcode='23514';
  end if;
  if exists(select 1 from jsonb_array_elements(b->'blockers') n join okb.record_version v on v.record_id=rid
    cross join lateral jsonb_array_elements(v.payload->'blockers') prev
    where n->>'blocker_id'=prev->>'blocker_id' and n->>'description'<>prev->>'description') then
   raise exception 'Blocker IDs cannot be reused for different descriptions' using errcode='23514';
  end if;
  -- Supporting evidence: a supports link from this version to evidence, or from evidence to a version
  -- of this record that differs from this one only in its state.
  if newstate='completed' and (length(btrim(b->>'completion_requirements'))=0 or length(btrim(b->>'completion_note'))=0 or jsonb_array_length(b->'blockers')<>0 or
    (not exists(select 1 from jsonb_array_elements(p->'links') z join okb.record_version v on v.version_id=(z->>'target_version_id')::uuid
      join okb.record r on r.record_id=v.record_id where z->>'relation'='supports' and r.kind='evidence')
     and not exists(select 1 from okb_private.evidence_through_state(rid,p->>'title',okb_private.with_owner_label(p)->'payload',null)))) then
   raise exception 'Completion requires requirements, note, no blockers and supporting evidence' using errcode='23514';
  end if;
 elsif p->>'kind'='decision' then
  if (oldv.version_id is null and b->>'decision'<>'') or (oldv.version_id is not null and b->'decision' is distinct from oldv.payload->'decision') then actions:=actions||'decide'::text; end if;
 end if;
 for link_item in select value from jsonb_array_elements(p->'links') loop
  select v.*,r.kind,r.scope_id into target_row from okb.record_version v join okb.record r using(record_id) where v.version_id=(link_item->>'target_version_id')::uuid;
  if not found or target_row.scope_id<>(p->>'scope_id')::uuid or not okb_private.can_read_record(target_row.record_id) then raise exception 'Link target unavailable' using errcode='42501'; end if;
  if link_item->>'relation' in ('parent','depends_on') then
   if p->>'kind'<>'activity' or target_row.kind<>'activity' or target_row.record_id=rid then raise exception 'Invalid activity link' using errcode='23514'; end if;
   if link_item->>'relation'='parent' and target_row.payload->>'activity_kind'<>'plan' then raise exception 'Parent must be a plan' using errcode='23514'; end if;
  end if;
 end loop;
 if (select count(*) from jsonb_array_elements(p->'links') z where z->>'relation'='parent')>1 then raise exception 'Only one parent is allowed' using errcode='23514'; end if;
 -- A link that adds a target record can close a loop: walk from each added target.
 foreach k in array array['depends_on','parent'] loop
  added:=array(select distinct t.record_id from jsonb_array_elements(p->'links') z join okb.record_version t on t.version_id=(z->>'target_version_id')::uuid
   where z->>'relation'=k and t.record_id not in (select pt.record_id from okb.version_link pl join okb.record_version pt on pt.version_id=pl.target_version_id
    where pl.source_version_id=oldv.version_id and pl.relation=k));
  if cardinality(added)>0 then
   -- Saves that add a parent or a dependency wait for each other, so two of them never close a loop together.
   perform pg_advisory_xact_lock(19483,31002);
   if okb_private.activity_loop(rid,k,added) then raise exception 'Circular activity relationship' using errcode='23514'; end if;
  end if;
 end loop;
 -- No activity finishes before what it contains or waits on.
 if p->>'kind'='activity' then
  -- Only a save that changes a finish, a task type, a parent or a dependency can break the order.
  -- Those saves wait for each other, so two of them never break it together.
  if oldv.version_id is null or coalesce(b->>'forecast_finish_at',b->>'baseline_finish_at')::timestamptz
    is distinct from coalesce(oldv.payload->>'forecast_finish_at',oldv.payload->>'baseline_finish_at')::timestamptz
   or b->>'task_type' is distinct from oldv.payload->>'task_type'
   or array(select z->>'relation'||' '||t.record_id from jsonb_array_elements(p->'links') z join okb.record_version t on t.version_id=(z->>'target_version_id')::uuid
     where z->>'relation' in ('parent','depends_on') order by 1)
    is distinct from array(select pl.relation||' '||pt.record_id from okb.version_link pl join okb.record_version pt on pt.version_id=pl.target_version_id
     where pl.source_version_id=oldv.version_id and pl.relation in ('parent','depends_on') order by 1) then
   perform pg_advisory_xact_lock(19483,31003);
   problems:=okb_private.finish_order_problems(p);
   if cardinality(problems)>0 then
    raise exception 'This finish cannot be saved: %.',array_to_string(problems,'; ') using errcode='23514';
   end if;
  end if;
 end if;
 return actions;
end $function$
;
revoke all on function okb_private.check_version(jsonb) from public, anon, authenticated;
grant execute on function okb_private.check_version(jsonb) to okb_writer;
reset role;
revoke create on schema okb_private from okb_identity;

grant create on schema okb, okb_private to okb_writer;
set role okb_writer;
-- A save request's checks, and the actions it takes: check_version's.
create or replace function okb_private.validate_version(p jsonb) returns text[]
language sql set search_path=pg_catalog as $$
 select okb_private.check_version(p)
$$;

reset role;
revoke create on schema okb, okb_private from okb_writer;

-- Who may read which file events: an administrator every one, others those in the scopes where they
-- hold read of the scope as a whole.
drop policy if exists file_event_reader_read on okb.file_event;
create policy file_event_reader_read on okb.file_event for select to okb_reader
 using (scope_id in (select g.scope_id from okb_private.read_grants() g where g.record_id is null and not g.own_records));

set role okb_owner;
-- The record named by its id, or by its exact title in any case among the records the caller may
-- read, in p_scope when it is given. Only the records whose title holds each word are read.
create or replace function okb_task.record_id(p_record text, p_scope uuid) returns uuid
language plpgsql stable set search_path=pg_catalog as $$
declare t text:=btrim(coalesce(p_record,'')); page jsonb; cut bigint; cur bigint; hits jsonb:='[]'::jsonb;
begin
 if t='' then raise exception 'Name a record by its id or its title' using errcode='22023'; end if;
 if t ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then return t::uuid; end if;
 loop
  page:=okb.okb_find_records(null,p_scope,t,cut,cur,100);
  cut:=(page->>'cutoff')::bigint;
  hits:=hits||coalesce((select jsonb_agg(x) from jsonb_array_elements(page->'items') x where lower(btrim(x->>'title'))=lower(t)),'[]'::jsonb);
  cur:=(page->>'next_cursor')::bigint;
  exit when cur is null;
 end loop;
 if jsonb_array_length(hits)=1 then return (hits->0->>'record_id')::uuid; end if;
 if jsonb_array_length(hits)=0 then raise exception 'Record unavailable: no record you can read has the title "%"',t using errcode='42501'; end if;
 raise exception 'More than one record has the title "%": %',t,
  (select string_agg(format('%s (%s, saved %s, id %s)',x->>'title',okb_task.scope_name((x->>'scope_id')::uuid),x->>'saved_at',x->>'record_id'),'; ')
   from jsonb_array_elements(hits) x) using errcode='22023';
end $$;

-- The record named by its id, or by its exact title in any case among the records the caller may read.
create or replace function okb_task.record_id(p_record text) returns uuid
language sql stable set search_path=pg_catalog as $$
 select okb_task.record_id(p_record,null::uuid)
$$;
revoke all on function okb_task.record_id(text,uuid) from public, anon;
grant execute on function okb_task.record_id(text,uuid) to authenticated;
reset role;

grant create on schema okb to okb_reader;
set role okb_reader;
-- A new record. Fields not given take their empty value; a new task's type is work.
create or replace function okb.okb_add_record(p_scope text, p_kind text, p_title text, p_reason text, p_fields jsonb default '{}',
 p_parent text default null, p_preview boolean default false) returns jsonb
language sql set search_path=pg_catalog as $$
 select okb_task.add((okb_task.scope(p_scope)->>'scope_id')::uuid,p_kind,p_title,p_reason,p_fields,
  case when p_parent is not null then okb_task.record_id(p_parent,(okb_task.scope(p_scope)->>'scope_id')::uuid) end,p_preview)
$$;

-- The activities in a scope the caller may read whose latest version has no owner, or an owner who
-- is not an enabled person who can read activities in the scope. An actor who cannot read the
-- scope gets none.
create or replace function okb.okb_find_unowned(p_scope_id uuid) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
begin
 perform okb_private.read_actor();
 if p_scope_id is null or not okb_private.can_read_scope(p_scope_id) then return jsonb_build_object('items','[]'::jsonb); end if;
 return jsonb_build_object('items',coalesce((select jsonb_agg(jsonb_build_object('record_id',l.record_id,'index',l.payload->>'index','title',l.title,
   'activity_kind',l.payload->>'activity_kind','owner_actor_id',l.payload->>'owner_actor_id','owner_label',l.payload->>'owner_label')
   order by l.payload->>'index' nulls last,l.title,l.record_id)
  from (select distinct on(v.record_id) v.* from okb.record_version v join okb.record r using(record_id)
   where r.kind='activity' and r.scope_id=p_scope_id and r.deleted_at is null and r.record_id in (select okb_private.readable_records(p_scope_id,'activity',null,null,null))
   order by v.record_id,v.change_no desc) l
  where not okb_private.owner_ok(case when coalesce(l.payload->>'owner_actor_id','') ~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$' then (l.payload->>'owner_actor_id')::uuid end,
   p_scope_id,l.record_id)),'[]'::jsonb));
end $$;
reset role;
revoke create on schema okb from okb_reader;
notify pgrst, 'reload schema';

-- ===================================================================
-- 8s. Private scopes.
-- ===================================================================
-- A scope can be private, with an owner: the person who made it, or the person an administrator
-- made it for. Only the owner and the people the owner grants read or change anything in it, and
-- administrator authority grants nothing there. The owner gives and ends its grants, and approves
-- each change, deletion and move in it. An administrator sees that it exists, its name and its
-- owner. Its privacy is fixed when it is made. Its owner hands it to another person, who then
-- holds the grants in it alone.
set role okb_owner;
alter table okb.scope add column if not exists is_private boolean not null default false;
alter table okb.scope add column if not exists owner_actor_id uuid references okb.actor(actor_id);
alter table okb.scope drop constraint if exists scope_private_owner_check;
alter table okb.scope add constraint scope_private_owner_check check (not is_private or owner_actor_id is not null);
-- A workflow plugin's scope, plugins_<workflow>, never takes the name of one of Big Puffin's own plugins, which okb
-- sync takes only from the plugins scope.
alter table okb.scope drop constraint if exists scope_code_not_own_plugin;
alter table okb.scope add constraint scope_code_not_own_plugin check (code not in ('plugins_bigpuffin','plugins_okb','plugins_business_analyst','plugins_project'));
create index if not exists scope_owner_idx on okb.scope(owner_actor_id);
alter table okb.scope_change drop constraint if exists scope_change_field_check;
alter table okb.scope_change add constraint scope_change_field_check check (field in ('display_name','description','owner_actor_id'));
alter table okb.scope_deletion add column if not exists is_private boolean not null default false;

-- The private scope a making or a handing on in this transaction opens to its owner; set only by
-- okb_private.open_scope_for.
create or replace function okb_private.opening_scope() returns uuid
language sql stable set search_path=pg_catalog as $$
 select nullif(current_setting('okb.opening_scope',true),'')::uuid
$$;

-- The private scope a handing on in this transaction is changing; set only by
-- okb_private.hand_on_scope.
create or replace function okb_private.handing_on_scope() returns uuid
language sql stable set search_path=pg_catalog as $$
 select nullif(current_setting('okb.handing_on_scope',true),'')::uuid
$$;
reset role;
revoke all on function okb_private.opening_scope(), okb_private.handing_on_scope() from public, anon, authenticated;
grant execute on function okb_private.opening_scope(), okb_private.handing_on_scope() to okb_writer, okb_reader;

grant create on schema okb_private to okb_identity;
set role okb_owner;
grant create on schema okb_storage to okb_identity;
reset role;
set role okb_identity;
-- A private scope's owner, or null for a scope that is not private.
create or replace function okb_private.scope_owner(p_scope uuid) returns uuid
language sql stable security definer set search_path=pg_catalog as $$
 select owner_actor_id from okb.scope where scope_id=p_scope and is_private
$$;

-- Whether a grant or approval is live. In a private scope, its owner issued it; elsewhere, an
-- administrator.
create or replace function okb_private.authority_live(p_id uuid) returns boolean
language sql stable security definer set search_path=pg_catalog as $$
 select exists(select 1 from okb.authorisation z
 join okb.scope s on s.scope_id=z.scope_id and s.enabled
 join okb.actor e on e.actor_id=z.executor_actor_id
 join okb.actor h on h.actor_id=z.accountable_human_id
 join okb.actor i on i.actor_id=z.issued_by_actor_id
 join okb.actor ih on ih.actor_id=i.accountable_human_id
 where z.authorisation_id=p_id and z.revoked_at is null and (z.expires_at is null or z.expires_at>clock_timestamp())
 and e.enabled and h.enabled and i.enabled and ih.enabled and h.actor_kind='human' and ih.actor_kind='human'
 and e.accountable_human_id=h.actor_id
 and case when s.is_private then z.issued_by_actor_id=s.owner_actor_id else i.authority_class='administrator' end)
$$;

-- The actor's live read grants: each scope, with its record kinds and record, or null for every
-- one, and whether the grant is limited to the actor's own records. An administrator has every
-- scope that is not private. In a private scope, every actor has only the grants its owner gave.
-- An actor that is not enabled, or answers to no enabled person, has none.
create or replace function okb_private.read_grants(p_actor uuid)
returns table(actor_id uuid, scope_id uuid, record_kinds text[], record_id uuid, own_records boolean)
language sql stable security definer set search_path=pg_catalog rows 20 as $$
 select a.actor_id,s.scope_id,null::text[],null::uuid,false
 from okb.actor a join okb.actor h on h.actor_id=a.accountable_human_id cross join okb.scope s
 where a.actor_id=p_actor and a.enabled and h.enabled and h.actor_kind='human' and a.authority_class='administrator' and not s.is_private
 union all
 select a.actor_id,z.scope_id,z.record_kinds,z.record_id,z.own_records
 from okb.actor a join okb.actor h on h.actor_id=a.accountable_human_id
 join okb.authorisation z on z.executor_actor_id=a.actor_id and z.accountable_human_id=h.actor_id
  and z.mode='standing_permission' and z.revoked_at is null and 'read'=any(z.allowed_actions)
  and (z.expires_at is null or z.expires_at>clock_timestamp())
 join okb.scope s on s.scope_id=z.scope_id and s.enabled
 join okb.actor i on i.actor_id=z.issued_by_actor_id and i.enabled
  and case when s.is_private then i.actor_id=s.owner_actor_id else i.authority_class='administrator' end
 join okb.actor ih on ih.actor_id=i.accountable_human_id and ih.enabled and ih.actor_kind='human'
 where a.actor_id=p_actor and a.enabled and h.enabled and h.actor_kind='human' and (a.authority_class<>'administrator' or s.is_private)
$$;

-- The scopes where the acting actor gives grants and approvals: each private scope they own, and,
-- for an administrator, every scope that is not private.
create or replace function okb_private.granting_scopes() returns setof uuid
language sql stable security definer set search_path=pg_catalog as $$
 select s.scope_id from okb.scope s, lateral (select okb_private.acting_actor() a) x
 where case when s.is_private then s.owner_actor_id=(x.a).actor_id else (x.a).authority_class='administrator' end
$$;

-- Whether the actor may move records from p_from to p_to: a person who owns each private scope of
-- the two, and is an administrator where either is not private.
create or replace function okb_private.can_move(p_actor uuid, p_from uuid, p_to uuid) returns boolean
language sql stable security definer set search_path=pg_catalog as $$
 select exists(select 1 from okb.actor a join okb.scope f on f.scope_id=p_from join okb.scope t on t.scope_id=p_to
  where a.actor_id=p_actor and a.actor_kind='human'
   and case when f.is_private then f.owner_actor_id=a.actor_id else a.authority_class='administrator' end
   and case when t.is_private then t.owner_actor_id=a.actor_id else a.authority_class='administrator' end)
$$;

-- The scopes the current actor sees, as okb_get_scopes lists them: each scope they hold a read grant
-- in, and, for an administrator, each private scope with its name and owner and no description.
create or replace function okb_private.read_scopes(p_cursor uuid, p_limit integer) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare a okb.actor; result jsonb;
begin
 a:=okb_private.read_actor();
 if p_limit is null or p_limit not between 1 and 100 then raise exception 'Limit must be 1 through 100' using errcode='22023'; end if;
 with g as materialized (select distinct x.scope_id from okb_private.read_grants() x),
 page as (select s.scope_id,s.code,s.display_name,case when s.scope_id in (select scope_id from g) then s.description end description,
   s.enabled,s.is_private,s.owner_actor_id,okb_private.actor_name(s.owner_actor_id) owner_name
  from okb.scope s
  where (s.scope_id in (select scope_id from g) or (s.is_private and a.authority_class='administrator'))
   and (p_cursor is null or s.scope_id>p_cursor) order by s.scope_id limit p_limit)
 select jsonb_build_object('items',coalesce(jsonb_agg(to_jsonb(page) order by scope_id),'[]'::jsonb),
  'next_cursor',case when count(*)=p_limit then (array_agg(scope_id order by scope_id desc))[1] end) into result from page;
 return result;
end $$;

-- The people in p_people, a list of objects with actor_id and display_name, that p_name names: by
-- actor id, or by words that all appear in the name, in any case. Of several, the one whose whole
-- name it is.
create or replace function okb_private.named_people(p_people jsonb, p_name text) returns jsonb
language sql immutable set search_path=pg_catalog as $$
 with hits as (select x from jsonb_array_elements(p_people) x
  where x->>'actor_id'=lower(btrim(coalesce(p_name,'')))
   or (btrim(coalesce(p_name,''))<>'' and not exists(select 1 from regexp_split_to_table(btrim(p_name),'\s+') w
    where w<>'' and strpos(lower(x->>'display_name'),lower(w))=0))),
 whole as (select x from hits where lower(x->>'display_name')=lower(btrim(p_name)))
 select case when (select count(*) from hits)>1 and (select count(*) from whole)=1 then (select jsonb_agg(x) from whole)
  else coalesce((select jsonb_agg(x order by x->>'display_name',x->>'actor_id') from hits),'[]'::jsonb) end
$$;

-- The enabled actors p_name names, for an administrator or the owner of a private scope to name the
-- actor they grant. An administrator finds any actor; anyone else finds a person, or an agent or
-- application they answer for.
create or replace function okb_private.find_actors(p_name text) returns jsonb
language sql stable security definer set search_path=pg_catalog as $$
 select okb_private.named_people(coalesce(jsonb_agg(jsonb_build_object('actor_id',x.actor_id,'display_name',x.display_name,'actor_kind',x.actor_kind,
   'accountable_human_id',x.accountable_human_id,'accountable_human_name',h.display_name)),'[]'::jsonb),p_name)
 from okb.actor x join okb.actor h on h.actor_id=x.accountable_human_id
 cross join lateral (select okb_private.current_actor() a) me
 where x.enabled and h.enabled
  and ((me.a).authority_class='administrator' or x.actor_kind='human' or x.accountable_human_id=(me.a).accountable_human_id)
$$;

-- The scope named by its id, then its code, then its name, in any case, among the scopes the current
-- actor sees, as okb_get_scopes lists them.
create or replace function okb_private.named_scope(p_scope text) returns okb.scope
language plpgsql stable security definer set search_path=pg_catalog as $$
declare s text:=lower(btrim(coalesce(p_scope,''))); k text; n integer; sc okb.scope; admin boolean:=(okb_private.current_actor()).authority_class='administrator';
begin
 foreach k in array array['scope_id','code','display_name'] loop
  select count(*) into n from okb.scope x where lower(to_jsonb(x)->>k)=s and (okb_private.can_see_scope(x.scope_id) or (admin and x.is_private));
  if n=1 then select * into sc from okb.scope x where lower(to_jsonb(x)->>k)=s and (okb_private.can_see_scope(x.scope_id) or (admin and x.is_private)); return sc; end if;
  if n>1 then
   raise exception 'More than one scope has the name "%": %',p_scope,(select string_agg(format('%s (code %s, id %s)',x.display_name,x.code,x.scope_id),'; ' order by x.code)
    from okb.scope x where lower(to_jsonb(x)->>k)=s and (okb_private.can_see_scope(x.scope_id) or (admin and x.is_private))) using errcode='22023';
  end if;
 end loop;
 raise exception 'Scope unavailable: no scope has the id, code or name "%"',p_scope using errcode='42501';
end $$;

-- The record named by its id, or by the exact title of its latest version in any case, among every
-- record the current actor may read that is not deleted.
create or replace function okb_private.named_record(p_record text) returns uuid
language plpgsql stable security definer set search_path=pg_catalog as $$
declare t text:=btrim(coalesce(p_record,'')); hits uuid[];
begin
 if t='' then raise exception 'Name a record by its id or its title' using errcode='22023'; end if;
 if t ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
  if not exists(select 1 from okb.record where record_id=t::uuid) or not okb_private.can_read_record(t::uuid) then
   raise exception 'Record unavailable: no record has the id %',t using errcode='42501';
  end if;
  return t::uuid;
 end if;
 select array_agg(r.record_id order by r.record_id) into hits from okb.record r
  cross join lateral (select v.title from okb.record_version v where v.record_id=r.record_id order by v.change_no desc limit 1) lv
  where r.deleted_at is null and lower(btrim(lv.title))=lower(t) and okb_private.can_read_record(r.record_id);
 if cardinality(hits)=1 then return hits[1]; end if;
 if hits is null then raise exception 'Record unavailable: no record has the title "%"',t using errcode='42501'; end if;
 raise exception 'More than one record has the title "%": %',t,
  (select string_agg(format('%s (%s, id %s)',t,s.display_name,r.record_id),'; ' order by r.record_id)
   from okb.record r join okb.scope s using(scope_id) where r.record_id=any(hits)) using errcode='22023';
end $$;
reset role;

set role okb_identity;
-- Every bucket the signed-in actor may take an action in: each scope where they hold a live grant
-- of that action for the whole scope, and, for an administrator, every scope that is not private.
create or replace function okb_storage.usable_buckets(p_action text) returns setof text
language sql stable security definer set search_path=pg_catalog as $$
 select s.code from okb.actor x
  join okb.actor h on h.actor_id=x.accountable_human_id
  join okb.scope s on s.enabled
  where x.auth_user_id=okb_private.request_auth_uid()
   and x.enabled and h.enabled and h.actor_kind='human'
   and ((x.authority_class='administrator' and not s.is_private)
    or exists(select 1 from okb.authorisation z
     where z.executor_actor_id=x.actor_id and z.scope_id=s.scope_id and z.mode='standing_permission'
      and z.record_id is null and not z.own_records and p_action=any(z.allowed_actions)
      and okb_private.authority_live(z.authorisation_id)))
$$;
reset role;
set role okb_owner;
revoke create on schema okb_storage from okb_identity;
reset role;
revoke create on schema okb_private from okb_identity;
revoke all on function okb_private.scope_owner(uuid), okb_private.granting_scopes(), okb_private.can_move(uuid,uuid,uuid),
 okb_private.read_scopes(uuid,integer), okb_private.find_actors(text) from public, anon, authenticated;
grant execute on function okb_private.scope_owner(uuid), okb_private.granting_scopes(), okb_private.can_move(uuid,uuid,uuid)
 to okb_owner, okb_writer, okb_reader;
grant execute on function okb_private.read_scopes(uuid,integer), okb_private.find_actors(text) to okb_owner, okb_reader;
revoke all on function okb_private.named_people(jsonb,text) from public, anon, authenticated;
grant execute on function okb_private.named_people(jsonb,text) to okb_owner, okb_writer, okb_reader;

-- Who may read which deleted scopes: an administrator, and the person who deleted a private one.
drop policy if exists scope_deletion_reader_read on okb.scope_deletion;
create policy scope_deletion_reader_read on okb.scope_deletion for select to okb_reader
 using ((select (okb_private.current_actor()).authority_class)='administrator'
  or deleted_by_actor_id=(select (okb_private.current_actor()).actor_id));

-- Who may read which grants and approvals: the actor each names, and whoever gives them in its scope.
drop policy if exists authorisation_reader_read on okb.authorisation;
create policy authorisation_reader_read on okb.authorisation for select to okb_reader
 using (executor_actor_id=(select (okb_private.acting_actor()).actor_id)
  or scope_id in (select okb_private.granting_scopes()));

set role okb_owner;
create or replace function okb_private.guard_scope() returns trigger language plpgsql set search_path=pg_catalog as $$
begin
 perform okb_private.lock_writes();
 if tg_op='DELETE' then
  if current_user='okb_owner' and old.scope_id=okb_private.deleting_scope() then return old; end if;
  raise exception 'Disable scopes; delete only an empty one, with okb_delete_scope' using errcode='23514';
 end if;
 if tg_op='UPDATE' and row(new.scope_id,new.code,new.created_by,new.created_at,new.created_reason,new.is_private) is distinct from row(old.scope_id,old.code,old.created_by,old.created_at,old.created_reason,old.is_private) then
  raise exception 'Scope identity is fixed' using errcode='23514';
 end if;
 if tg_op='UPDATE' and new.owner_actor_id is distinct from old.owner_actor_id
  and not (current_user='okb_owner' and new.scope_id=okb_private.handing_on_scope()) then
  raise exception 'A private scope changes owner only when its owner hands it on, with okb_hand_on_scope' using errcode='23514';
 end if;
 return new;
end $$;

create or replace function okb_private.guard_authorisation() returns trigger
language plpgsql set search_path=pg_catalog as $$
declare a okb.actor; own uuid;
begin
 -- Deleting an empty scope deletes its grants and approvals, only from okb_private.delete_scope.
 if tg_op='DELETE' and current_user='okb_owner' and old.scope_id=okb_private.deleting_scope() then return old; end if;
 -- A deletion empties the approval requests that carried its record's content.
 if tg_op='UPDATE' and current_user='okb_owner' and okb_private.deleting_record() is not null then
  if old.mode='explicit_approval' and okb_private.carries_record(old.request_payload,okb_private.deleting_record())
   and (to_jsonb(new)-array['request_payload','reason'])=(to_jsonb(old)-array['request_payload','reason'])
   and new.request_payload=okb_private.erased_request(old.request_payload,okb_private.deleting_record())
   and new.reason=(case when old.request_payload->>'record_id'=okb_private.deleting_record()::text then 'Deleted' else old.reason end) then
   return new;
  end if;
  raise exception 'A deletion empties only the approvals that carry its record' using errcode='42501';
 end if;
 -- Handing a private scope on ends each grant and unused approval its old owner gave there, only
 -- from okb_private.hand_on_scope.
 if tg_op='UPDATE' and current_user='okb_owner' and old.scope_id=okb_private.handing_on_scope() then
  if old.revoked_at is null and new.revoked_at is not null and new.revoked_by_actor_id=old.issued_by_actor_id
   and (to_jsonb(new)-array['revoked_at','revoked_by_actor_id','revocation_reason'])=(to_jsonb(old)-array['revoked_at','revoked_by_actor_id','revocation_reason']) then
   return new;
  end if;
  raise exception 'Handing a scope on ends only the grants its old owner gave' using errcode='42501';
 end if;
 -- A private scope opens to its owner with one full grant, issued in their own name, only from
 -- okb_private.open_scope_for.
 if tg_op='INSERT' and current_user='okb_owner' and new.scope_id=okb_private.opening_scope() then
  if new.issued_by_actor_id=okb_private.scope_owner(new.scope_id) and new.executor_actor_id=new.issued_by_actor_id
   and new.accountable_human_id=new.issued_by_actor_id and new.mode='standing_permission' and new.record_id is null
   and not new.own_records and new.expires_at is null then
   return new;
  end if;
  raise exception 'A private scope opens with one full grant to its owner' using errcode='42501';
 end if;
 if current_user<>'okb_writer' then raise exception 'Use authority functions' using errcode='42501'; end if;
 a:=okb_private.acting_actor();
 if tg_op='DELETE' then raise exception 'Authorisations are retained' using errcode='23514'; end if;
 -- In a private scope, its owner gives and ends every grant and approval; elsewhere, an administrator.
 own:=okb_private.scope_owner(new.scope_id);
 if tg_op='INSERT' then
  if new.issued_by_actor_id<>a.actor_id or (own is null and a.authority_class<>'administrator') or (own is not null and a.actor_id<>own) then
   raise exception '%',case when own is null then 'Administrator issuer required' else 'Only the scope''s owner gives grants and approvals in a private scope' end using errcode='42501';
  end if;
  if not exists(select 1 from okb.actor e join okb.actor h on h.actor_id=e.accountable_human_id
   where e.actor_id=new.executor_actor_id and h.actor_id=new.accountable_human_id and h.actor_kind='human' and e.enabled and h.enabled) then
   raise exception 'Invalid executor or accountable human' using errcode='23514';
  end if;
  if new.expires_at is null and new.mode='explicit_approval' then
   raise exception 'Exact approval requires expiry' using errcode='23514';
  end if;
  return new;
 end if;
 if (to_jsonb(new)-array['revoked_at','revoked_by_actor_id','revocation_reason','consumed_version_id','consumed_deletion_id'])
   is distinct from (to_jsonb(old)-array['revoked_at','revoked_by_actor_id','revocation_reason','consumed_version_id','consumed_deletion_id']) then
  raise exception 'Authority scope is immutable; revoke and issue another grant' using errcode='23514';
 end if;
 if row(new.revoked_at,new.revoked_by_actor_id,new.revocation_reason) is distinct from row(old.revoked_at,old.revoked_by_actor_id,old.revocation_reason) then
  if (own is null and a.authority_class<>'administrator') or (own is not null and a.actor_id<>own)
   or old.revoked_at is not null or new.revoked_at is null or new.revoked_by_actor_id<>a.actor_id then
   raise exception 'Invalid revocation' using errcode='42501';
  end if;
 end if;
 if new.consumed_version_id is distinct from old.consumed_version_id then
  if old.consumed_version_id is not null or new.consumed_version_id is null or old.mode<>'explicit_approval'
    or new.executor_actor_id<>a.actor_id or not okb_private.authority_live(new.authorisation_id)
    or not exists(select 1 from okb.record_version where version_id=new.consumed_version_id and authorisation_id=new.authorisation_id and executor_actor_id=a.actor_id) then
   raise exception 'Invalid approval consumption' using errcode='42501';
  end if;
 end if;
 if new.consumed_deletion_id is distinct from old.consumed_deletion_id then
  if old.consumed_deletion_id is not null or old.consumed_version_id is not null or new.consumed_deletion_id is null or old.mode<>'explicit_approval'
    or new.executor_actor_id<>a.actor_id or not okb_private.authority_live(new.authorisation_id)
    or not exists(select 1 from okb.record_deletion where deletion_id=new.consumed_deletion_id and authorisation_id=new.authorisation_id and executor_actor_id=a.actor_id) then
   raise exception 'Invalid approval consumption' using errcode='42501';
  end if;
 end if;
 return new;
end $$;

-- Opens a private scope to its owner: one full grant, issued in their own name. Called only by
-- add_scope and hand_on_scope.
create or replace function okb_private.open_scope_for(p_scope uuid, p_owner uuid) returns uuid
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare kinds text[]:=array['activity','decision','model','evidence']; actions text[]:=array['read','create','edit','start','hold','complete','reopen','cancel','decide','delete'];
 req jsonb; g uuid;
begin
 req:=jsonb_build_object('scope_id',p_scope,'operation','grant','executor',p_owner,'kinds',kinds,'record',null,'actions',actions,'expiry',null,'reason','Owner of the private scope');
 perform set_config('okb.opening_scope',p_scope::text,true);
 insert into okb.authorisation(scope_id,executor_actor_id,accountable_human_id,issued_by_actor_id,mode,issuance_request_id,issuance_hash,record_kinds,record_id,allowed_actions,own_records,expires_at,reason)
 values(p_scope,p_owner,p_owner,p_owner,'standing_permission',gen_random_uuid(),
  encode(sha256(convert_to(jsonb_build_object('format',1,'request',req,'executor',p_owner,'human',p_owner)::text,'UTF8')),'hex'),
  kinds,null,actions,false,null,'Owner of the private scope') returning authorisation_id into g;
 perform set_config('okb.opening_scope','',true);
 return g;
end $$;

-- Adds a scope, with its bucket, and opens a private one to its owner. The audit log shows it as
-- scope_created, with who added it, when and why. okb_add_scope calls it after every check.
create or replace function okb_private.add_scope(p_code text, p_display_name text, p_description text, p_private boolean, p_owner uuid, p_creator uuid, p_reason text) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare s okb.scope; g uuid;
begin
 insert into okb.scope(code,display_name,description,created_by,created_reason,is_private,owner_actor_id)
 values(p_code,p_display_name,p_description,p_creator,p_reason,p_private,case when p_private then p_owner end) returning * into s;
 if p_private then g:=okb_private.open_scope_for(s.scope_id,p_owner); end if;
 return jsonb_build_object('scope_id',s.scope_id,'code',s.code,'name',s.display_name,'description',s.description,
  'created_at',s.created_at,'created_by',okb_private.actor_name(p_creator),'reason',p_reason,
  'is_private',s.is_private,'owner_actor_id',s.owner_actor_id,'owner_name',okb_private.actor_name(s.owner_actor_id),'owner_grant_id',g);
end $$;

-- Hands a private scope to p_owner, logs it, ends each grant and unused approval the old owner gave
-- there, and opens it to the new owner. okb_hand_on_scope calls it after every check.
create or replace function okb_private.hand_on_scope(p_scope uuid, p_owner uuid, p_executor uuid, p_reason text) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare o okb.scope; n okb.scope; g uuid;
begin
 select * into o from okb.scope where scope_id=p_scope for update;
 if not o.is_private or o.owner_actor_id is distinct from p_executor then raise exception 'Only the scope''s owner hands it on' using errcode='42501'; end if;
 perform set_config('okb.handing_on_scope',p_scope::text,true);
 update okb.scope set owner_actor_id=p_owner where scope_id=p_scope returning * into n;
 update okb.authorisation set revoked_at=clock_timestamp(),revoked_by_actor_id=p_executor,revocation_reason='The scope was handed on: '||p_reason
 where scope_id=p_scope and issued_by_actor_id=o.owner_actor_id and revoked_at is null and consumed_version_id is null and consumed_deletion_id is null;
 perform set_config('okb.handing_on_scope','',true);
 perform set_config('okb.renaming_scope',p_scope::text,true);
 insert into okb.scope_change(scope_id,field,old_value,new_value,changed_by_actor_id,reason)
 values(p_scope,'owner_actor_id',o.owner_actor_id::text,p_owner::text,p_executor,p_reason);
 perform set_config('okb.renaming_scope','',true);
 g:=okb_private.open_scope_for(p_scope,p_owner);
 return jsonb_build_object('scope_id',n.scope_id,'code',n.code,'name',n.display_name,
  'old_owner_actor_id',o.owner_actor_id,'old_owner_name',okb_private.actor_name(o.owner_actor_id),
  'owner_actor_id',n.owner_actor_id,'owner_name',okb_private.actor_name(n.owner_actor_id),'owner_grant_id',g,
  'changed_at',clock_timestamp(),'reason',p_reason);
end $$;

-- Deletes an empty scope, its grants and its bucket, and logs it. okb_delete_scope calls it after
-- every check except the scope's emptiness, which it checks here under the scope's lock.
create or replace function okb_private.delete_scope(p_scope uuid, p_executor uuid, p_reason text) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare s okb.scope; n bigint; k bigint; g jsonb;
begin
 select * into s from okb.scope where scope_id=p_scope for update;
 select count(*), count(*) filter (where deleted_at is not null) into n, k from okb.record where scope_id=p_scope;
 if n>0 then
  raise exception 'The scope % holds % records, % of them deleted; a scope is deleted only when it holds none',s.display_name,n,k using errcode='23503';
 end if;
 select coalesce(jsonb_agg(jsonb_build_object('authorisation_id',z.authorisation_id,'mode',z.mode,
   'executor',okb_private.actor_name(z.executor_actor_id),'accountable_human',okb_private.actor_name(z.accountable_human_id),
   'allowed_actions',z.allowed_actions,'record_kinds',z.record_kinds,'issued_at',z.issued_at,'revoked_at',z.revoked_at) order by z.issued_at,z.authorisation_id),'[]'::jsonb)
  into g from okb.authorisation z where z.scope_id=p_scope;
 perform set_config('okb.deleting_scope',p_scope::text,true);
 insert into okb.scope_deletion(scope_id,code,display_name,description,grants_removed,deleted_by_actor_id,reason,is_private)
 values (s.scope_id,s.code,s.display_name,s.description,g,p_executor,p_reason,s.is_private);
 delete from okb.authorisation where scope_id=p_scope;
 perform okb_storage.delete_scope_bucket(s.code);
 delete from okb.scope where scope_id=p_scope;
 perform set_config('okb.deleting_scope','',true);
 return jsonb_build_object('scope_id',s.scope_id,'code',s.code,'name',s.display_name,'description',s.description,
  'grants_removed',jsonb_array_length(g),'deleted_at',clock_timestamp(),
  'deleted_by',okb_private.actor_name(p_executor),'reason',p_reason);
end $$;

-- The grant to save a request with: none for a person who is an administrator, outside a private
-- scope, or for an actor whose every save needs an approval; otherwise the caller's live standing
-- grant in the request's scope that covers its kind, its record and every action, soonest expiry first.
create or replace function okb_task.grant_for(p_request jsonb, p_actions text[]) returns uuid
language plpgsql stable set search_path=pg_catalog as $$
declare me jsonb:=okb.okb_get_actor(); page jsonb; cur uuid; acc jsonb:='[]'::jsonb; g uuid; private boolean;
begin
 if (me->>'requires_human_approval')::boolean then return null; end if;
 if me->>'actor_kind'='human' and me->>'authority_class'='administrator' then
  private:=coalesce((select (x->>'is_private')::boolean from jsonb_array_elements(okb_task.scopes()) x where x->>'scope_id'=p_request->>'scope_id'),false);
  if not private then return null; end if;
 end if;
 loop
  page:=okb.okb_get_authorisations((me->>'actor_id')::uuid,cur,100);
  acc:=acc||(page->'items');
  cur:=(page->>'next_cursor')::uuid;
  exit when cur is null;
 end loop;
 select (z->>'authorisation_id')::uuid into g from jsonb_array_elements(acc) z
 where z->>'mode'='standing_permission' and z->>'revoked_at' is null
  and (z->>'expires_at' is null or (z->>'expires_at')::timestamptz>clock_timestamp())
  and z->>'scope_id'=p_request->>'scope_id'
  and (z->'record_kinds') ? (p_request->>'kind')
  and (z->>'record_id' is null or z->>'record_id'=p_request->>'record_id')
  and (select coalesce(bool_and((z->'allowed_actions') ? x),true) from unnest(p_actions) x)
 order by (z->>'own_records')::boolean,(z->>'expires_at')::timestamptz nulls last,z->>'authorisation_id' limit 1;
 if g is null then
  private:=coalesce(private,(select (x->>'is_private')::boolean from jsonb_array_elements(okb_task.scopes()) x where x->>'scope_id'=p_request->>'scope_id'),false);
  raise exception 'No grant of yours covers % on % records in %. %',
   array_to_string(p_actions,', '),p_request->>'kind',okb_task.scope_name((p_request->>'scope_id')::uuid),
   case when private then 'Its owner can grant it, or approve this exact change' else 'An administrator can grant it, or approve this exact change' end using errcode='42501';
 end if;
 return g;
end $$;
reset role;
revoke all on function okb_private.open_scope_for(uuid,uuid), okb_private.add_scope(text,text,text,boolean,uuid,uuid,text),
 okb_private.hand_on_scope(uuid,uuid,uuid,text) from public, anon, authenticated;
grant execute on function okb_private.add_scope(text,text,text,boolean,uuid,uuid,text), okb_private.hand_on_scope(uuid,uuid,uuid,text) to okb_writer;

grant create on schema okb, okb_private to okb_writer;
set role okb_writer;
-- Administrator provisioning, run in the SQL Editor by the postgres login only. A private scope's
-- grants are its owner's to give.
CREATE OR REPLACE FUNCTION okb_private.provision_grant(p_approver_actor_id uuid, p_issuance_request_id uuid, p_executor_id uuid, p_scope_id uuid, p_record_kinds text[], p_record_id uuid, p_actions text[], p_expires_at timestamp with time zone, p_reason text, p_own_records boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
 SET "TimeZone" TO 'UTC'
AS $function$
declare previous_actor text; a okb.actor; e okb.actor; z okb.authorisation; h text; req jsonb;
begin
 if okb_private.request_auth_uid() is not null or not pg_has_role(session_user,'okb_owner','MEMBER') then
  raise exception 'Provisioning requires the administrator login without an Auth identity' using errcode='42501';
 end if;
 if p_approver_actor_id is null then raise exception 'Administrator approver required' using errcode='22023'; end if;
 if okb_private.scope_owner(p_scope_id) is not null then
  raise exception 'A private scope''s grants are given by its owner, with okb_grant_permission' using errcode='42501';
 end if;
 previous_actor:=current_setting('okb.provisioning_actor',true);
 perform set_config('okb.provisioning_actor',p_approver_actor_id::text,true);
 perform okb_private.lock_writes(); a:=okb_private.acting_actor();
 if a.authority_class<>'administrator' then raise exception 'Administrator authority required' using errcode='42501'; end if;
 select * into e from okb.actor where actor_id=p_executor_id and enabled;
 if not found then raise exception 'Executor unavailable' using errcode='22023'; end if;
 if p_scope_id is null or not exists(select 1 from okb.scope where scope_id=p_scope_id and enabled) then raise exception 'Scope unavailable' using errcode='22023'; end if;
 req:=jsonb_build_object('scope_id',p_scope_id,'operation','grant','executor',p_executor_id,'kinds',p_record_kinds,'record',p_record_id,'actions',p_actions,'expiry',p_expires_at,'reason',p_reason)
  ||case when coalesce(p_own_records,false) then jsonb_build_object('own_records',true) else '{}'::jsonb end;
 h:=okb_private.canonical_request_hash(req,a.actor_id,e.accountable_human_id);
 select * into z from okb.authorisation where issued_by_actor_id=a.actor_id and issuance_request_id=p_issuance_request_id;
 if found then
  if z.issuance_hash<>h then raise exception 'Issuance retry differs' using errcode='22023'; end if;
  perform set_config('okb.provisioning_actor',coalesce(previous_actor,''),true); return to_jsonb(z);
 end if;
 if p_expires_at is not null and (not isfinite(p_expires_at) or p_expires_at<=clock_timestamp()) then raise exception 'Expiry must be in the future' using errcode='22023'; end if;
 if p_record_id is not null and not exists(select 1 from okb.record where record_id=p_record_id and scope_id=p_scope_id and kind=any(p_record_kinds)) then
  raise exception 'Record scope does not match kinds' using errcode='22023';
 end if;
 if coalesce(p_own_records,false) then
  if p_record_id is not null then raise exception 'A grant limited to own records covers no single record' using errcode='22023'; end if;
  if p_actions is null or 'delete'=any(p_actions) then raise exception 'A grant limited to own records does not carry delete' using errcode='22023'; end if;
  if not 'read'=any(p_actions) then raise exception 'A grant limited to own records carries read' using errcode='22023'; end if;
 end if;
 insert into okb.authorisation(scope_id,executor_actor_id,accountable_human_id,issued_by_actor_id,mode,issuance_request_id,issuance_hash,record_kinds,record_id,allowed_actions,own_records,expires_at,reason)
 values(p_scope_id,e.actor_id,e.accountable_human_id,a.actor_id,'standing_permission',p_issuance_request_id,h,p_record_kinds,p_record_id,p_actions,coalesce(p_own_records,false),p_expires_at,p_reason) returning * into z;
 perform set_config('okb.provisioning_actor',coalesce(previous_actor,''),true); return to_jsonb(z);
exception when others then
 perform set_config('okb.provisioning_actor',coalesce(previous_actor,''),true);
 raise;
end $function$
;

CREATE OR REPLACE FUNCTION okb_private.provision_revocation(p_approver_actor_id uuid, p_authorisation_id uuid, p_reason text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare previous_actor text; a okb.actor; z okb.authorisation;
begin
 if okb_private.request_auth_uid() is not null or not pg_has_role(session_user,'okb_owner','MEMBER') then
  raise exception 'Provisioning requires the administrator login without an Auth identity' using errcode='42501';
 end if;
 if p_approver_actor_id is null then raise exception 'Administrator approver required' using errcode='22023'; end if;
 if okb_private.scope_owner((select scope_id from okb.authorisation where authorisation_id=p_authorisation_id)) is not null then
  raise exception 'A private scope''s grants are ended by its owner, with okb_revoke_authorisation' using errcode='42501';
 end if;
 previous_actor:=current_setting('okb.provisioning_actor',true);
 perform set_config('okb.provisioning_actor',p_approver_actor_id::text,true);
 perform okb_private.lock_writes(); a:=okb_private.acting_actor();
 if a.authority_class<>'administrator' then raise exception 'Administrator authority required' using errcode='42501'; end if;
 if p_reason is null or length(btrim(p_reason)) not between 1 and 4000 then raise exception 'Revocation reason required' using errcode='22023'; end if;
 select * into z from okb.authorisation where authorisation_id=p_authorisation_id;
 if not found then raise exception 'Authorisation unavailable' using errcode='22023'; end if;
 if z.revoked_at is not null then perform set_config('okb.provisioning_actor',coalesce(previous_actor,''),true); return to_jsonb(z); end if;
 update okb.authorisation set revoked_at=clock_timestamp(),revoked_by_actor_id=a.actor_id,revocation_reason=p_reason
 where authorisation_id=p_authorisation_id returning * into z;
 perform set_config('okb.provisioning_actor',coalesce(previous_actor,''),true); return to_jsonb(z);
exception when others then
 perform set_config('okb.provisioning_actor',coalesce(previous_actor,''),true);
 raise;
end $function$
;

reset role;
revoke create on schema okb, okb_private from okb_writer;

grant create on schema okb to okb_reader;
set role okb_reader;
-- Each grant and approval the caller may read, with p_executor_id the ones it names: an
-- administrator's, or a private scope's owner's, of anyone; anyone else's, their own.
create or replace function okb.okb_get_authorisations(p_executor_id uuid default null,p_cursor uuid default null,p_limit integer default 100) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare a okb.actor; result jsonb;
begin
 a:=okb_private.read_actor();
 if p_limit is null or p_limit not between 1 and 100 then raise exception 'Limit must be 1 through 100' using errcode='22023'; end if;
 if a.authority_class<>'administrator' and p_executor_id is not null and p_executor_id<>a.actor_id
  and not exists(select 1 from okb_private.granting_scopes()) then return jsonb_build_object('items','[]'::jsonb,'next_cursor',null); end if;
 with page as (select * from okb.authorisation where (p_executor_id is null or executor_actor_id=p_executor_id)
  and (p_cursor is null or authorisation_id>p_cursor) order by authorisation_id limit p_limit)
 select jsonb_build_object('items',coalesce(jsonb_agg(to_jsonb(page) order by authorisation_id),'[]'::jsonb),
  'next_cursor',case when count(*)=p_limit then (array_agg(authorisation_id order by authorisation_id desc))[1] end) into result from page;
 return result;
end $$;

create or replace function okb.okb_get_scopes(p_cursor uuid default null,p_limit integer default 100) returns jsonb
language sql stable security definer set search_path=pg_catalog as $$
 select okb_private.read_scopes(p_cursor,p_limit)
$$;

-- The enabled actors whose names hold every word given, for an administrator or the owner of a
-- private scope, to name the actor they grant.
create or replace function okb.okb_find_actors(p_name text) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare a okb.actor:=okb_private.read_actor();
begin
 if a.actor_kind<>'human' or (a.authority_class<>'administrator' and not exists(select 1 from okb_private.granting_scopes())) then
  raise exception 'Only an administrator, or the owner of a private scope, finds people to grant' using errcode='42501';
 end if;
 if btrim(coalesce(p_name,''))='' then raise exception 'Give words of the name, as p_name' using errcode='22023'; end if;
 return jsonb_build_object('items',okb_private.find_actors(p_name));
end $$;

-- What moving the named records to the named scope would do, as the request okb_move_records takes.
-- A person who owns each private scope of the two previews it, and is an administrator where either
-- is not private.
create or replace function okb.okb_preview_move(p_records text[], p_to_scope text, p_reason text default null) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare a okb.actor:=okb_private.read_actor(); ids uuid[]; t text; sc okb.scope; f jsonb;
begin
 if a.actor_kind<>'human' or (a.authority_class<>'administrator' and not exists(select 1 from okb_private.granting_scopes())) then
  raise exception 'Only a person who is an administrator moves records' using errcode='42501';
 end if;
 if p_records is null or cardinality(p_records)=0 then raise exception 'Name the records to move' using errcode='22023'; end if;
 foreach t in array p_records loop ids:=ids||okb_private.named_record(t); end loop;
 ids:=array(select distinct x from unnest(ids) x order by 1);
 sc:=okb_private.named_scope(p_to_scope);
 if not sc.enabled then raise exception 'Scope unavailable: % is disabled',sc.display_name using errcode='42501'; end if;
 f:=okb_private.move_facts(ids,sc.scope_id);
 if f->'from_scope_id'='null'::jsonb then
  raise exception 'Every record in a move is in the same scope. These are in %',(select string_agg(distinct okb_private.scope_name(r.scope_id),', ')
   from okb.record r where r.record_id=any(ids)) using errcode='22023';
 end if;
 if not okb_private.can_move(a.actor_id,(f->>'from_scope_id')::uuid,sc.scope_id) then
  raise exception 'Only the owner of a private scope moves records into or out of it, and only an administrator moves them elsewhere' using errcode='42501';
 end if;
 if (f->>'from_scope_id')::uuid=sc.scope_id then raise exception 'The records are already in %',sc.display_name using errcode='22023'; end if;
 return jsonb_build_object('operation','move','request_id',gen_random_uuid(),'from_scope_id',f->'from_scope_id','from_scope_name',f->'from_scope_name',
  'to_scope_id',sc.scope_id,'to_scope_name',f->'to_scope_name','records',f->'records','reason',p_reason,
  'outside_links',f->'outside_links','refused',f->'refused','losing_access',f->'losing_access','gaining_access',f->'gaining_access');
end $$;

reset role;
revoke create on schema okb from okb_reader;
notify pgrst, 'reload schema';

-- ===================================================================
-- 8t. Refused changes are logged.
-- ===================================================================
-- Each change OKB refuses for want of permission: when, the actor, the function, the scope, the
-- record's kind and id where the call names them, and OKB's message. Append-only, written only by
-- okb_private.log_refusal.
set role okb_owner;
create table if not exists okb.refusal_event (
 event_id bigint generated always as identity primary key,
 at timestamptz not null default clock_timestamp(),
 actor_id uuid references okb.actor(actor_id),
 auth_user_id uuid,
 function_name text not null,
 scope_id uuid,
 kind text,
 record_id uuid,
 problem text not null
);
create index if not exists refusal_event_time_idx on okb.refusal_event(at desc);
create index if not exists refusal_event_scope_time_idx on okb.refusal_event(scope_id,at desc);
create index if not exists refusal_event_actor_idx on okb.refusal_event(actor_id);
alter table okb.refusal_event enable row level security;
revoke all on okb.refusal_event from public;
grant select on okb.refusal_event to okb_reader;

create or replace function okb_private.guard_refusal_event()
returns trigger language plpgsql set search_path=pg_catalog as $$
begin
 raise exception 'The refusal log is append-only' using errcode='23514';
end $$;
revoke all on function okb_private.guard_refusal_event() from public, anon, authenticated;
drop trigger if exists refusal_event_immutable on okb.refusal_event;
create trigger refusal_event_immutable before update or delete on okb.refusal_event
 for each row execute function okb_private.guard_refusal_event();
drop trigger if exists refusal_event_no_truncate on okb.refusal_event;
create trigger refusal_event_no_truncate before truncate on okb.refusal_event
 for each statement execute function okb_private.guard_refusal_event();

-- Logs a refusal as the signed-in actor, and gives the answer a refused call returns. The scope is
-- named by its id, code or name, and the record by its id. Where only the record is named, its scope
-- and kind are those of a record the actor may read. An actor OKB refuses as disabled is named by
-- their sign-in.
create or replace function okb_private.log_refusal(p_function text, p_problem text, p_scope text, p_kind text, p_record text) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare a okb.actor; sid uuid; rid uuid; k text:=left(nullif(btrim(coalesce(p_kind,'')),''),200); s text:=lower(btrim(coalesce(p_scope,'')));
 known boolean:=true; uuid_shape text:='^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
begin
 begin a:=okb_private.current_actor();
 exception when others then
  known:=false;
  select * into a from okb.actor where auth_user_id=okb_private.request_auth_uid() limit 1;
 end;
 if s ~ uuid_shape then
  select scope_id into sid from okb.scope where scope_id=s::uuid;
 elsif s<>'' then
  select min(scope_id::text)::uuid into sid from okb.scope where code=s or lower(btrim(display_name))=s having count(*)=1;
 end if;
 if lower(btrim(coalesce(p_record,''))) ~ uuid_shape then
  rid:=lower(btrim(p_record))::uuid;
  if (sid is null or k is null) and known and okb_private.can_read_record(rid) then
   select coalesce(sid,r.scope_id),coalesce(k,r.kind) into sid,k from okb.record r where r.record_id=rid;
  end if;
 end if;
 insert into okb.refusal_event(actor_id,auth_user_id,function_name,scope_id,kind,record_id,problem)
 values(a.actor_id,okb_private.request_auth_uid(),p_function,sid,k,rid,coalesce(p_problem,'Refused'));
 return jsonb_build_object('refused',true,'problem',coalesce(p_problem,'Refused'));
end $$;
reset role;
revoke all on function okb_private.log_refusal(text,text,text,text,text) from public, anon, authenticated;
grant execute on function okb_private.log_refusal(text,text,text,text,text) to okb_writer;

-- Who may read which refusals: the refused actor their own, an administrator each one outside a
-- private scope, and a private scope's owner those in it.
drop policy if exists refusal_event_reader_read on okb.refusal_event;
create policy refusal_event_reader_read on okb.refusal_event for select to okb_reader
 using (actor_id=(select (okb_private.current_actor()).actor_id)
 or ((select (okb_private.current_actor()).authority_class)='administrator' and (scope_id is null or okb_private.scope_owner(scope_id) is null))
 or (scope_id is not null and okb_private.scope_owner(scope_id)=(select (okb_private.current_actor()).actor_id)));

-- The bodies of the functions that change data, as they were, each under its name without okb_. A
-- body that calls another calls its body, so a refusal there still undoes the whole call.
grant create on schema okb_private to okb_writer;
set role okb_writer;
CREATE OR REPLACE FUNCTION okb_private.grant_permission(p_issuance_request_id uuid, p_executor_id uuid, p_scope_id uuid, p_record_kinds text[], p_record_id uuid, p_actions text[], p_expires_at timestamp with time zone, p_reason text, p_own_records boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
 SET "TimeZone" TO 'UTC'
AS $function$
declare a okb.actor; e okb.actor; z okb.authorisation; h text; req jsonb; own uuid;
begin
 perform okb_private.lock_writes(); a:=okb_private.current_actor();
 -- In a private scope, its owner gives every grant; elsewhere, an administrator.
 own:=okb_private.scope_owner(p_scope_id);
 if own is not null then
  if a.actor_id<>own then raise exception 'Only the scope''s owner gives grants in a private scope' using errcode='42501'; end if;
 elsif a.authority_class<>'administrator' then raise exception 'Administrator authority required' using errcode='42501'; end if;
 select * into e from okb.actor where actor_id=p_executor_id and enabled;
 if not found then raise exception 'Executor unavailable' using errcode='22023'; end if;
 if p_scope_id is null or not exists(select 1 from okb.scope where scope_id=p_scope_id and enabled) then raise exception 'Scope unavailable' using errcode='22023'; end if;
 req:=jsonb_build_object('scope_id',p_scope_id,'operation','grant','executor',p_executor_id,'kinds',p_record_kinds,'record',p_record_id,'actions',p_actions,'expiry',p_expires_at,'reason',p_reason)
  ||case when coalesce(p_own_records,false) then jsonb_build_object('own_records',true) else '{}'::jsonb end;
 h:=okb_private.canonical_request_hash(req,a.actor_id,e.accountable_human_id);
 select * into z from okb.authorisation where issued_by_actor_id=a.actor_id and issuance_request_id=p_issuance_request_id;
 if found then
  if z.issuance_hash<>h then raise exception 'Issuance retry differs' using errcode='22023'; end if;
  return to_jsonb(z);
 end if;
 if p_expires_at is not null and (not isfinite(p_expires_at) or p_expires_at<=clock_timestamp()) then raise exception 'Expiry must be in the future' using errcode='22023'; end if;
 if p_record_id is not null and not exists(select 1 from okb.record where record_id=p_record_id and scope_id=p_scope_id and kind=any(p_record_kinds)) then
  raise exception 'Record scope does not match kinds' using errcode='22023';
 end if;
 if coalesce(p_own_records,false) then
  if p_record_id is not null then raise exception 'A grant limited to own records covers no single record' using errcode='22023'; end if;
  if p_actions is null or 'delete'=any(p_actions) then raise exception 'A grant limited to own records does not carry delete' using errcode='22023'; end if;
  if not 'read'=any(p_actions) then raise exception 'A grant limited to own records carries read' using errcode='22023'; end if;
 end if;
 insert into okb.authorisation(scope_id,executor_actor_id,accountable_human_id,issued_by_actor_id,mode,issuance_request_id,issuance_hash,record_kinds,record_id,allowed_actions,own_records,expires_at,reason)
 values(p_scope_id,e.actor_id,e.accountable_human_id,a.actor_id,'standing_permission',p_issuance_request_id,h,p_record_kinds,p_record_id,p_actions,coalesce(p_own_records,false),p_expires_at,p_reason) returning * into z;
 return to_jsonb(z);
end $function$
;

create or replace function okb_private.grant_permission(p_issuance_request_id uuid,p_executor_id uuid,p_record_kinds text[],p_record_id uuid,p_actions text[],p_expires_at timestamptz,p_reason text) returns jsonb
language plpgsql security definer set search_path=pg_catalog as $$
begin raise exception 'scope_id is required; use the scoped grant function' using errcode='22023'; end $$;

CREATE OR REPLACE FUNCTION okb_private.approve_change(p_issuance_request_id uuid, p_executor_id uuid, p_request jsonb, p_expires_at timestamp with time zone, p_reason text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
 SET "TimeZone" TO 'UTC'
AS $function$
declare a okb.actor; e okb.actor; z okb.authorisation; ih text; rh text; actions text[]; existing_id uuid; own uuid;
begin
 perform okb_private.lock_writes(); a:=okb_private.current_actor();
 -- In a private scope, its owner approves every change; elsewhere, an administrator.
 own:=okb_private.scope_owner(case when p_request->>'scope_id' ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then (p_request->>'scope_id')::uuid end);
 if own is not null then
  if a.actor_id<>own then raise exception 'Only the scope''s owner approves changes in a private scope' using errcode='42501'; end if;
 elsif a.authority_class<>'administrator' then raise exception 'Administrator authority required' using errcode='42501'; end if;
 if p_request ? 'operation' then
  if a.actor_kind<>'human' then raise exception 'Record deletion needs a human administrator''s approval' using errcode='42501'; end if;
 else
  perform okb_private.validate_shape(p_request);
 end if;
 select * into e from okb.actor where actor_id=p_executor_id and enabled;
 if not found then raise exception 'Executor unavailable' using errcode='22023'; end if;
 if e.requires_human_approval and a.actor_kind<>'human' then raise exception 'Executor requires human-issued approval' using errcode='42501'; end if;
 perform okb_private.assert_request_scope(p_request,e.actor_id);
 rh:=okb_private.canonical_request_hash(p_request,e.actor_id,e.accountable_human_id);
 ih:=okb_private.canonical_request_hash(jsonb_build_object('operation','approve','request',p_request,'executor',p_executor_id,'expiry',p_expires_at,'reason',p_reason),a.actor_id,e.accountable_human_id);
 select * into z from okb.authorisation where issued_by_actor_id=a.actor_id and issuance_request_id=p_issuance_request_id;
 if found then
  if z.issuance_hash<>ih then raise exception 'Issuance retry differs' using errcode='22023'; end if;
  return to_jsonb(z);
 end if;
 if p_expires_at is null or not isfinite(p_expires_at) or p_expires_at<=clock_timestamp() then raise exception 'Exact approval needs future expiry' using errcode='22023'; end if;
 actions:=case when p_request ? 'operation' then okb_private.validate_deletion(p_request) else okb_private.validate_version(p_request) end;
 select record_id into existing_id from okb.record where record_id=(p_request->>'record_id')::uuid;
 insert into okb.authorisation(scope_id,executor_actor_id,accountable_human_id,issued_by_actor_id,mode,issuance_request_id,issuance_hash,record_kinds,record_id,allowed_actions,request_id,request_payload,request_hash,expires_at,reason)
 values((p_request->>'scope_id')::uuid,e.actor_id,e.accountable_human_id,a.actor_id,'explicit_approval',p_issuance_request_id,ih,array[p_request->>'kind'],existing_id,actions,
  (p_request->>'request_id')::uuid,p_request,rh,p_expires_at,p_reason) returning * into z;
 return to_jsonb(z);
end $function$
;

create or replace function okb_private.revoke_authorisation(p_authorisation_id uuid,p_reason text) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare a okb.actor; z okb.authorisation; own uuid;
begin
 perform okb_private.lock_writes(); a:=okb_private.current_actor();
 select * into z from okb.authorisation where authorisation_id=p_authorisation_id;
 -- In a private scope, its owner ends every grant; elsewhere, an administrator.
 own:=okb_private.scope_owner(z.scope_id);
 if own is not null then
  if a.actor_id<>own then raise exception 'Only the scope''s owner ends grants in a private scope' using errcode='42501'; end if;
 elsif a.authority_class<>'administrator' then raise exception 'Administrator authority required' using errcode='42501'; end if;
 if p_reason is null or length(btrim(p_reason)) not between 1 and 4000 then raise exception 'Revocation reason required' using errcode='22023'; end if;
 if z.authorisation_id is null then raise exception 'Authorisation unavailable' using errcode='22023'; end if;
 if z.revoked_at is not null then return to_jsonb(z); end if;
 update okb.authorisation set revoked_at=clock_timestamp(),revoked_by_actor_id=a.actor_id,revocation_reason=p_reason
 where authorisation_id=p_authorisation_id returning * into z;
 return to_jsonb(z);
end $$;

CREATE OR REPLACE FUNCTION okb_private.save_version(p_request jsonb, p_authorisation_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
 SET "TimeZone" TO 'UTC'
AS $function$
declare a okb.actor; z okb.authorisation; v okb.record_version; oldv okb.record_version;
 h text; actions text[]; aid uuid:=p_authorisation_id; l jsonb; rid uuid; vnum integer; vid uuid; t timestamptz; w jsonb:='[]'::jsonb; k text; own uuid;
begin
 perform okb_private.lock_writes(); a:=okb_private.current_actor();
 perform okb_private.validate_shape(p_request);
 rid:=(p_request->>'record_id')::uuid;
 -- The record and each record it links to stay as they are until the save ends: a deletion or a
 -- move waits. Other saves go on.
 perform okb_private.hold_records(rid||okb_private.link_targets(p_request),false);
 perform okb_private.assert_request_scope(p_request,a.actor_id);
 h:=okb_private.canonical_request_hash(p_request,a.actor_id,a.accountable_human_id);
 select * into v from okb.record_version where request_id=(p_request->>'request_id')::uuid;
 if found then
  if v.executor_actor_id<>a.actor_id or v.request_hash<>h or not okb_private.can_read_record(v.record_id) then
   raise exception 'Save retry unavailable or different' using errcode='42501';
  end if;
  return to_jsonb(v)||jsonb_build_object('scope_id',(p_request->>'scope_id')::uuid,'warnings',w);
 end if;
 actions:=okb_private.validate_version(p_request);
 if aid is null then
  -- A person approves their own change where they approve others': as an administrator outside a
  -- private scope, or as a private scope's owner in it.
  own:=okb_private.scope_owner((p_request->>'scope_id')::uuid);
  if a.actor_kind<>'human' or (own is null and a.authority_class<>'administrator') or (own is not null and a.actor_id<>own) then
   raise exception 'Supply the id of a grant or approval that covers this change' using errcode='42501';
  end if;
  aid:=(okb_private.approve_change((p_request->>'request_id')::uuid,a.actor_id,p_request,clock_timestamp()+interval '5 minutes',p_request->>'reason')->>'authorisation_id')::uuid;
 end if;
 perform okb_private.hold_approval(aid);
 z:=okb_private.assert_authority(p_request,aid,actions);
 select * into oldv from okb.record_version where record_id=rid order by change_no desc limit 1;
 -- A save of the same record kept after this one checked its version is refused here. Upgrade 0010-save-version-check.
 if oldv.version_id is distinct from (p_request->>'expected_previous_version_id')::uuid then
  raise exception 'This record was changed by another save. Read it again, then save again.' using errcode='40001';
 end if;
 t:=clock_timestamp(); vid:=gen_random_uuid(); vnum:=coalesce(oldv.version_number,0)+1;
 begin
  if oldv.version_id is null then
   insert into okb.record(record_id,kind,scope_id,created_by,created_at) values(rid,p_request->>'kind',(p_request->>'scope_id')::uuid,a.actor_id,t);
  end if;
  insert into okb.record_version(version_id,record_id,version_number,previous_version_id,change_no,request_id,request_hash,recorded_at,
   executor_actor_id,accountable_human_id,authority_mode,authorisation_id,title,change_reason,payload)
  values(vid,rid,vnum,oldv.version_id,nextval('okb.change_no_seq'::regclass),(p_request->>'request_id')::uuid,h,t,
   a.actor_id,a.accountable_human_id,z.mode,z.authorisation_id,p_request->>'title',p_request->>'reason',okb_private.with_owner_label(p_request)->'payload') returning * into v;
 exception when unique_violation then
  -- Another save of the same record, or of the same request, finished first.
  get stacked diagnostics k=constraint_name;
  if k in ('record_pkey','record_version_record_id_version_number_key','record_version_request_id_key') then
   raise exception 'This record was changed by another save. Read it again, then save again.' using errcode='40001';
  end if;
  raise;
 end;
 perform set_config('okb.saving_version',vid::text,true);
 for l in select value from jsonb_array_elements(p_request->'links') loop
  insert into okb.version_link(source_version_id,target_version_id,relation,locator,note)
   values(vid,(l->>'target_version_id')::uuid,l->>'relation',l->>'locator',l->>'note');
 end loop;
 perform set_config('okb.saving_version','',true);
 if z.mode='explicit_approval' then
  update okb.authorisation set consumed_version_id=vid where authorisation_id=z.authorisation_id;
 end if;
 return to_jsonb(v)||jsonb_build_object('scope_id',(p_request->>'scope_id')::uuid,'warnings',w);
end $function$
;

-- Deletes a record's content under an exact approval, used once: a human administrator's, or, in a
-- private scope, its owner's. The actor needs a live grant with delete for the record's kind, unless
-- an administrator outside a private scope.
create or replace function okb_private.delete_record(p_request jsonb, p_authorisation_id uuid default null)
returns jsonb language plpgsql security definer set search_path=pg_catalog set "TimeZone" to 'UTC' as $$
declare a okb.actor; z okb.authorisation; d okb.record_deletion; actions text[]; own uuid;
begin
 perform okb_private.lock_writes(); a:=okb_private.current_actor();
 if jsonb_typeof(p_request) is distinct from 'object' or p_request->>'operation' is distinct from 'delete' then
  raise exception 'A deletion request has operation delete' using errcode='22023';
 end if;
 select * into d from okb.record_deletion where request_id=(p_request->>'request_id')::uuid;
 if found then
  if d.executor_actor_id<>a.actor_id or d.record_id::text is distinct from p_request->>'record_id' then
   raise exception 'Deletion retry unavailable or different' using errcode='42501';
  end if;
  return to_jsonb(d);
 end if;
 -- The record waits for the saves under way on it and on records linking to it, and holds off new ones.
 perform okb_private.hold_records(array[(p_request->>'record_id')::uuid],true);
 perform okb_private.assert_request_scope(p_request,a.actor_id);
 actions:=okb_private.validate_deletion(p_request);
 if p_authorisation_id is null then raise exception 'Record deletion needs an approval' using errcode='42501'; end if;
 perform okb_private.hold_approval(p_authorisation_id);
 z:=okb_private.assert_authority(p_request,p_authorisation_id,actions);
 own:=okb_private.scope_owner((p_request->>'scope_id')::uuid);
 if own is not null then
  if z.mode<>'explicit_approval' or z.issued_by_actor_id<>own then
   raise exception 'Record deletion in a private scope needs its owner''s approval' using errcode='42501';
  end if;
 elsif z.mode<>'explicit_approval' or not exists(select 1 from okb.actor where actor_id=z.issued_by_actor_id and actor_kind='human' and authority_class='administrator') then
  raise exception 'Record deletion needs a human administrator''s approval' using errcode='42501';
 end if;
 if (own is not null or a.authority_class<>'administrator') and not exists(select 1 from okb.authorisation g where g.executor_actor_id=a.actor_id
   and g.scope_id=(p_request->>'scope_id')::uuid and g.mode='standing_permission' and 'delete'=any(g.allowed_actions)
   and p_request->>'kind'=any(g.record_kinds) and (g.record_id is null or g.record_id=(p_request->>'record_id')::uuid)
   and okb_private.authority_live(g.authorisation_id)) then
  raise exception 'Action outside authority scope' using errcode='42501';
 end if;
 d:=okb_private.erase_record(p_request,z.authorisation_id,a.actor_id,a.accountable_human_id);
 update okb.authorisation set consumed_deletion_id=d.deletion_id where authorisation_id=z.authorisation_id;
 return to_jsonb(d);
end $$;

-- Moves the records in a request from okb_preview_move, unchanged but for its reason. Refused when
-- anything the preview showed has changed. A person who owns each private scope of the two moves
-- them, and is an administrator where either is not private.
create or replace function okb_private.move_records(p_request jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog set "TimeZone" to 'UTC' as $$
declare a okb.actor; f jsonb; ids uuid[]; to_scope okb.scope; k text; m okb.record_move;
begin
 perform okb_private.lock_writes(); a:=okb_private.current_actor();
 if a.actor_kind<>'human' or (a.authority_class<>'administrator' and not exists(select 1 from okb_private.granting_scopes())) then
  raise exception 'Only a person who is an administrator moves records' using errcode='42501';
 end if;
 perform okb_private.require_object(p_request,array['operation','request_id','from_scope_id','from_scope_name','to_scope_id','to_scope_name',
  'records','reason','outside_links','refused','losing_access','gaining_access']);
 if p_request->>'operation' is distinct from 'move' then raise exception 'A move request has operation move' using errcode='22023'; end if;
 foreach k in array array['request_id','from_scope_id','to_scope_id'] loop
  perform okb_private.require_text(p_request,k,false,36,true); perform (p_request->>k)::uuid;
 end loop;
 perform okb_private.require_array(p_request,'records',10000);
 ids:=array(select (x->>'record_id')::uuid from jsonb_array_elements(p_request->'records') x order by 1);
 select * into m from okb.record_move where request_id=(p_request->>'request_id')::uuid limit 1;
 if found then
  if m.executor_actor_id<>a.actor_id or ids is distinct from array(select record_id from okb.record_move where request_id=m.request_id order by 1) then
   raise exception 'Move retry unavailable or different' using errcode='42501';
  end if;
  return okb_private.move_result(m.request_id);
 end if;
 if jsonb_typeof(p_request->'reason') is distinct from 'string' or btrim(p_request->>'reason')='' then
  raise exception 'Give the reason for the move, as p_reason when previewing it' using errcode='22023';
 end if;
 perform okb_private.require_text(p_request,'reason',false,4000,true);
 if cardinality(ids)=0 then raise exception 'Name the records to move' using errcode='22023'; end if;
 select * into to_scope from okb.scope where scope_id=(p_request->>'to_scope_id')::uuid and enabled;
 if not found then raise exception 'Scope unavailable' using errcode='42501'; end if;
 -- The records wait for the saves under way on them and on records linking to them, and hold off new ones.
 perform okb_private.hold_records(ids,true);
 f:=okb_private.move_facts(ids,to_scope.scope_id);
 if not okb_private.can_move(a.actor_id,(f->>'from_scope_id')::uuid,to_scope.scope_id) then
  raise exception 'Only the owner of a private scope moves records into or out of it, and only an administrator moves them elsewhere' using errcode='42501';
 end if;
 if f->'from_scope_id' is distinct from p_request->'from_scope_id' or f->'records' is distinct from p_request->'records'
  or f->'outside_links' is distinct from p_request->'outside_links' or f->'refused' is distinct from p_request->'refused'
  or f->'losing_access' is distinct from p_request->'losing_access' or f->'gaining_access' is distinct from p_request->'gaining_access' then
  raise exception 'The move has changed; preview it again' using errcode='23514';
 end if;
 if (f->>'from_scope_id')::uuid=to_scope.scope_id then raise exception 'The records are already in %',to_scope.display_name using errcode='22023'; end if;
 if jsonb_array_length(f->'outside_links')>0 then
  raise exception 'A record outside the move links to or from one in it. Add it to the move, or save a version without the link' using errcode='23514';
 end if;
 if jsonb_array_length(f->'refused')>0 then raise exception 'The preview refuses the move: %',f->'refused' using errcode='23514'; end if;
 return okb_private.move_records(p_request,a.actor_id,f);
end $$;

-- Changes a scope's name, its description, or both. The scope is named by its id, code or name.
-- Its id, code and files stay the same. A person who is an administrator renames a scope that is
-- not private, and its owner renames a private one.
create or replace function okb_private.rename_scope(p_scope text, p_display_name text default null, p_description text default null, p_reason text default null) returns jsonb
language plpgsql security definer set search_path=pg_catalog set "TimeZone" to 'UTC' as $$
declare a okb.actor; sc okb.scope; n text:=nullif(btrim(coalesce(p_display_name,'')),''); d text:=nullif(btrim(coalesce(p_description,'')),'');
 clash okb.scope;
begin
 perform okb_private.lock_writes(); a:=okb_private.current_actor();
 if a.actor_kind<>'human' or (a.authority_class<>'administrator' and not exists(select 1 from okb_private.granting_scopes())) then
  raise exception 'Only a person who is an administrator renames a scope' using errcode='42501';
 end if;
 if p_reason is null or btrim(p_reason)='' then raise exception 'Give the reason for the change, as p_reason' using errcode='22023'; end if;
 if length(btrim(p_reason))>4000 then raise exception 'A reason is at most 4000 characters' using errcode='22023'; end if;
 sc:=okb_private.named_scope(p_scope);
 if sc.is_private then
  if a.actor_id<>sc.owner_actor_id then raise exception 'Only the scope''s owner renames a private scope' using errcode='42501'; end if;
 elsif a.authority_class<>'administrator' then raise exception 'Only a person who is an administrator renames a scope' using errcode='42501'; end if;
 if n is null and d is null then raise exception 'Give the new name, as p_display_name, or the new description, as p_description' using errcode='22023'; end if;
 if length(n)>200 then raise exception 'A scope''s name is at most 200 characters' using errcode='22023'; end if;
 if length(d)>4000 then raise exception 'A scope''s description is at most 4000 characters' using errcode='22023'; end if;
 if n=sc.display_name then n:=null; end if;
 if d=sc.description then d:=null; end if;
 if n is null and d is null then raise exception 'The scope % already has that name and description',sc.display_name using errcode='22023'; end if;
 select * into clash from okb.scope x where x.scope_id<>sc.scope_id and lower(n) in (lower(btrim(x.display_name)),lower(x.code)) limit 1;
 if found then
  raise exception 'Another scope has the name or code "%": % (code %)',n,clash.display_name,clash.code using errcode='23505';
 end if;
 return okb_private.rename_scope(sc.scope_id,n,d,a.actor_id,btrim(p_reason));
end $$;

-- Deletes a scope that holds no record and no file, with its grants and bucket. The scope is named
-- by its id, code or name. A person who is an administrator deletes a scope that is not private,
-- and its owner deletes a private one.
create or replace function okb_private.delete_scope(p_scope text, p_reason text default null) returns jsonb
language plpgsql security definer set search_path=pg_catalog set "TimeZone" to 'UTC' as $$
declare a okb.actor; sc okb.scope;
begin
 perform okb_private.lock_writes(); a:=okb_private.current_actor();
 if a.actor_kind<>'human' or (a.authority_class<>'administrator' and not exists(select 1 from okb_private.granting_scopes())) then
  raise exception 'Only a person who is an administrator deletes a scope' using errcode='42501';
 end if;
 if p_reason is null or btrim(p_reason)='' then raise exception 'Give the reason for the deletion, as p_reason' using errcode='22023'; end if;
 if length(btrim(p_reason))>4000 then raise exception 'A reason is at most 4000 characters' using errcode='22023'; end if;
 sc:=okb_private.named_scope(p_scope);
 if sc.is_private then
  if a.actor_id<>sc.owner_actor_id then raise exception 'Only the scope''s owner deletes a private scope' using errcode='42501'; end if;
 elsif a.authority_class<>'administrator' then raise exception 'Only a person who is an administrator deletes a scope' using errcode='42501'; end if;
 if sc.code in ('general','routines','reference','plugins','administration','guides') then
  raise exception 'The scope % is part of OKB''s setup and is not deleted',sc.display_name using errcode='42501';
 end if;
 return okb_private.delete_scope(sc.scope_id,a.actor_id,btrim(p_reason));
end $$;

create or replace function okb_private.add_scope(p_code text, p_display_name text, p_description text, p_reason text default null,
 p_private boolean default false, p_owner text default null) returns jsonb
language plpgsql security definer set search_path=pg_catalog set "TimeZone" to 'UTC' as $$
declare a okb.actor; c text:=btrim(coalesce(p_code,'')); n text:=btrim(coalesce(p_display_name,'')); d text:=btrim(coalesce(p_description,''));
 private boolean:=coalesce(p_private,false); o uuid; people jsonb; clash okb.scope;
begin
 perform okb_private.lock_writes(); a:=okb_private.current_actor();
 if a.actor_kind<>'human' or a.authority_class<>'administrator' then
  raise exception 'Only a person who is an administrator adds a scope' using errcode='42501';
 end if;
 if p_reason is null or btrim(p_reason)='' then raise exception 'Give the reason for the change, as p_reason' using errcode='22023'; end if;
 if length(btrim(p_reason))>4000 then raise exception 'A reason is at most 4000 characters' using errcode='22023'; end if;
 if not private and p_owner is not null then raise exception 'Only a private scope has an owner' using errcode='22023'; end if;
 if c !~ '^[a-z][a-z0-9_]{0,62}$' then
  raise exception 'A scope''s code is lower case letters, digits and underscores, starting with a letter, at most 63 characters' using errcode='22023';
 end if;
 if private and (c in ('general','routines','reference','plugins') or starts_with(c,'plugins_') or starts_with(c,'sessions_')) then
  raise exception 'The code % is kept for OKB''s own scopes',c using errcode='22023';
 end if;
 if c in ('plugins_bigpuffin','plugins_okb','plugins_business_analyst','plugins_project') then
  raise exception 'The code % names one of Big Puffin''s own plugins, which only the plugins scope keeps',c using errcode='22023';
 end if;
 if n='' or length(n)>200 then raise exception 'Give the scope''s name, at most 200 characters, as p_display_name' using errcode='22023'; end if;
 if d='' or length(d)>4000 then raise exception 'Give what the scope covers, at most 4000 characters, as p_description' using errcode='22023'; end if;
 select * into clash from okb.scope x where c=x.code or lower(n) in (lower(btrim(x.display_name)),lower(x.code)) limit 1;
 if found then
  raise exception 'Another scope has the name or code "%": % (code %)',case when c=clash.code then c else n end,clash.display_name,clash.code using errcode='23505';
 end if;
 if private then
  if p_owner is null then
   o:=a.actor_id;
  else
   people:=okb_private.named_people((select coalesce(jsonb_agg(jsonb_build_object('actor_id',x.actor_id,'display_name',x.display_name)),'[]'::jsonb)
    from okb.actor x where x.actor_kind='human' and x.enabled),p_owner);
   if jsonb_array_length(people)=0 then raise exception 'No enabled person has a name with "%"',p_owner using errcode='22023'; end if;
   if jsonb_array_length(people)>1 then
    raise exception 'More than one person fits "%": %',p_owner,(select string_agg(x->>'display_name',', ') from jsonb_array_elements(people) x) using errcode='22023';
   end if;
   o:=(people->0->>'actor_id')::uuid;
  end if;
 end if;
 return okb_private.add_scope(c,n,d,private,o,a.actor_id,btrim(p_reason));
end $$;

-- Hands a private scope to another person, named by words of their name among the people who can
-- read the whole scope. Only its owner hands it on. Each grant the old owner gave there ends, their
-- own among them, and the new owner holds a full grant.
create or replace function okb_private.hand_on_scope(p_scope text, p_person text, p_reason text default null) returns jsonb
language plpgsql security definer set search_path=pg_catalog set "TimeZone" to 'UTC' as $$
declare a okb.actor; sc okb.scope; people jsonb;
begin
 perform okb_private.lock_writes(); a:=okb_private.current_actor();
 if p_reason is null or btrim(p_reason)='' then raise exception 'Give the reason for handing the scope on, as p_reason' using errcode='22023'; end if;
 if length(btrim(p_reason))>4000 then raise exception 'A reason is at most 4000 characters' using errcode='22023'; end if;
 sc:=okb_private.named_scope(p_scope);
 if not sc.is_private then raise exception 'Only a private scope is handed on' using errcode='22023'; end if;
 if a.actor_id is distinct from sc.owner_actor_id then raise exception 'Only the scope''s owner hands it on' using errcode='42501'; end if;
 if btrim(coalesce(p_person,''))='' then raise exception 'Name the person to hand the scope to, as p_person' using errcode='22023'; end if;
 people:=okb_private.named_people((select coalesce(jsonb_agg(jsonb_build_object('actor_id',x.actor_id,'display_name',x.display_name)),'[]'::jsonb)
  from okb.actor x where x.actor_kind='human' and x.enabled and x.actor_id<>a.actor_id
   and okb_private.scope_read_for(x.actor_id,sc.scope_id,null,null)),p_person);
 if jsonb_array_length(people)=0 then
  raise exception 'No other person who can read % has a name with "%". Give them read in the scope first, with okb_grant_permission',sc.display_name,p_person using errcode='22023';
 end if;
 if jsonb_array_length(people)>1 then
  raise exception 'More than one person fits "%": %',p_person,(select string_agg(x->>'display_name',', ') from jsonb_array_elements(people) x) using errcode='22023';
 end if;
 return okb_private.hand_on_scope(sc.scope_id,(people->0->>'actor_id')::uuid,a.actor_id,btrim(p_reason));
end $$;

reset role;
revoke create on schema okb_private from okb_writer;
create or replace function okb_private.save_extraction(p_chunk uuid, p_entities jsonb, p_relations jsonb default '[]', p_replace boolean default false) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare a okb.actor; b text; saver uuid; x jsonb; cls text; rel okb.glossary_term; types jsonb:='{}'::jsonb;
 ents jsonb:='[]'::jsonb; rels jsonb:='[]'::jsonb; src text; tgt text;
begin
 a:=okb_private.current_actor();
 if to_regprocedure('file_search.save_extraction(uuid,jsonb,jsonb,uuid,text,boolean)') is null then
  raise exception 'File search''s graph is not set up yet: ask the administrator to run file-search.sql' using errcode='55000';
 end if;
 select v.bucket_id into b from file_search.chunk c join file_search.file_version v on v.version_id=c.version_id where c.chunk_id=p_chunk;
 if b is null or not exists(select 1 from okb.scope where code=b) or b not in (select okb_storage.usable_buckets('read')) then
  raise exception 'Chunk unavailable: no chunk with the id "%" in a scope you may read',p_chunk using errcode='42501';
 end if;
 if b not in (select okb_storage.usable_buckets('create')) then
  raise exception 'Saving a chunk''s entities and relations needs create permission in its scope' using errcode='42501';
 end if;
 if coalesce(p_replace,false) then
  select x.saved_by into saver from file_search.chunk_extraction x where x.chunk_id=p_chunk;
  if saver is not null and saver<>a.actor_id and a.authority_class<>'administrator' then
   raise exception 'Only the actor who saved this chunk''s entities and relations, or an administrator, may replace them: %',okb_private.actor_name(saver) using errcode='42501';
  end if;
 end if;
 if jsonb_typeof(coalesce(p_entities,'[]'::jsonb))<>'array' or jsonb_typeof(coalesce(p_relations,'[]'::jsonb))<>'array' then
  raise exception 'Entities and relations are each a list' using errcode='22023';
 end if;
 for x in select value from jsonb_array_elements(coalesce(p_entities,'[]'::jsonb)) loop
  cls:=(select g.term from okb.glossary_term g where g.kind='class' and lower(g.term)=lower(btrim(coalesce(x->>'type',''))));
  if cls is null then
   raise exception 'The entity "%" has the type "%", which is not a class in the glossary. An entity''s type is one of the classes okb_get_unextracted lists',
    x->>'name',coalesce(x->>'type','') using errcode='23514';
  end if;
  ents:=ents||jsonb_build_array(x||jsonb_build_object('type',cls));
  types:=types||jsonb_build_object(file_search.graph_key(x->>'name'),cls);
 end loop;
 for x in select value from jsonb_array_elements(coalesce(p_relations,'[]'::jsonb)) loop
  select g.* into rel from okb.glossary_term g where g.kind='relationship' and lower(g.term)=lower(btrim(coalesce(x->>'relationship','')));
  if rel.term is null then
   raise exception 'The relation from "%" to "%" names "%", which is not a relationship in the glossary. A relation names one of the relationships okb_get_unextracted lists',
    x->>'source',x->>'target',coalesce(x->>'relationship','') using errcode='23514';
  end if;
  src:=types->>file_search.graph_key(x->>'source'); tgt:=types->>file_search.graph_key(x->>'target');
  if src is not null and tgt is not null and (src<>rel.from_class or tgt<>rel.to_class) then
   raise exception 'The relationship "%" goes from a % to a %, and "%" is a % and "%" a %',rel.term,rel.from_class,rel.to_class,
    x->>'source',src,x->>'target',tgt using errcode='23514';
  end if;
  rels:=rels||jsonb_build_array(x||jsonb_build_object('keywords',jsonb_build_array(rel.term)||case jsonb_typeof(x->'keywords') when 'array' then x->'keywords'
   when 'string' then to_jsonb(string_to_array(x->>'keywords',',')) else '[]'::jsonb end));
 end loop;
 return file_search.save_extraction(p_chunk,ents,rels,a.actor_id,a.display_name,coalesce(p_replace,false));
end $$;
revoke all on function okb_private.grant_permission(uuid,uuid,uuid,text[],uuid,text[],timestamptz,text,boolean),
 okb_private.grant_permission(uuid,uuid,text[],uuid,text[],timestamptz,text),
 okb_private.approve_change(uuid,uuid,jsonb,timestamptz,text),
 okb_private.revoke_authorisation(uuid,text),
 okb_private.save_version(jsonb,uuid),
 okb_private.delete_record(jsonb,uuid),
 okb_private.move_records(jsonb),
 okb_private.rename_scope(text,text,text,text),
 okb_private.delete_scope(text,text),
 okb_private.add_scope(text,text,text,text,boolean,text),
 okb_private.hand_on_scope(text,text,text),
 okb_private.save_extraction(uuid,jsonb,jsonb,boolean) from public, anon, authenticated;

-- Each function that changes data runs its body. On a permission refusal, the body's work is
-- undone, the refusal is logged, and the call answers {"refused": true, "problem": <OKB's message>}
-- in place of the error. Any other error is raised as before.
grant create on schema okb to okb_writer;
set role okb_writer;
CREATE OR REPLACE FUNCTION okb.okb_grant_permission(p_issuance_request_id uuid, p_executor_id uuid, p_scope_id uuid, p_record_kinds text[], p_record_id uuid, p_actions text[], p_expires_at timestamp with time zone, p_reason text, p_own_records boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
 SET "TimeZone" TO 'UTC'
AS $function$
declare m text; c text;
begin
 return okb_private.grant_permission(p_issuance_request_id,p_executor_id,p_scope_id,p_record_kinds,p_record_id,p_actions,p_expires_at,p_reason,p_own_records);
exception when insufficient_privilege then
 get stacked diagnostics m=message_text, c=pg_exception_context;
 if split_part(c,E'\n',1) not like '%at RAISE' then raise; end if;
 return okb_private.log_refusal('okb_grant_permission',m,p_scope_id::text,array_to_string(p_record_kinds,', '),p_record_id::text);
end $function$
;

create or replace function okb.okb_grant_permission(p_issuance_request_id uuid,p_executor_id uuid,p_record_kinds text[],p_record_id uuid,p_actions text[],p_expires_at timestamptz,p_reason text) returns jsonb
language plpgsql security definer set search_path=pg_catalog as $$
declare m text; c text;
begin
 return okb_private.grant_permission(p_issuance_request_id,p_executor_id,p_record_kinds,p_record_id,p_actions,p_expires_at,p_reason);
exception when insufficient_privilege then
 get stacked diagnostics m=message_text, c=pg_exception_context;
 if split_part(c,E'\n',1) not like '%at RAISE' then raise; end if;
 return okb_private.log_refusal('okb_grant_permission',m,null,array_to_string(p_record_kinds,', '),p_record_id::text);
end $$;

CREATE OR REPLACE FUNCTION okb.okb_approve_change(p_issuance_request_id uuid, p_executor_id uuid, p_request jsonb, p_expires_at timestamp with time zone, p_reason text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
 SET "TimeZone" TO 'UTC'
AS $function$
declare m text; c text;
begin
 return okb_private.approve_change(p_issuance_request_id,p_executor_id,p_request,p_expires_at,p_reason);
exception when insufficient_privilege then
 get stacked diagnostics m=message_text, c=pg_exception_context;
 if split_part(c,E'\n',1) not like '%at RAISE' then raise; end if;
 return okb_private.log_refusal('okb_approve_change',m,p_request->>'scope_id',p_request->>'kind',p_request->>'record_id');
end $function$
;

create or replace function okb.okb_revoke_authorisation(p_authorisation_id uuid,p_reason text) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare m text; c text;
begin
 return okb_private.revoke_authorisation(p_authorisation_id,p_reason);
exception when insufficient_privilege then
 get stacked diagnostics m=message_text, c=pg_exception_context;
 if split_part(c,E'\n',1) not like '%at RAISE' then raise; end if;
 return okb_private.log_refusal('okb_revoke_authorisation',m,(select z.scope_id::text from okb.authorisation z where z.authorisation_id=p_authorisation_id),null,null);
end $$;

CREATE OR REPLACE FUNCTION okb.okb_save_version(p_request jsonb, p_authorisation_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
 SET "TimeZone" TO 'UTC'
AS $function$
declare m text; c text;
begin
 return okb_private.save_version(p_request,p_authorisation_id);
exception when insufficient_privilege then
 get stacked diagnostics m=message_text, c=pg_exception_context;
 if split_part(c,E'\n',1) not like '%at RAISE' then raise; end if;
 return okb_private.log_refusal('okb_save_version',m,p_request->>'scope_id',p_request->>'kind',p_request->>'record_id');
end $function$
;

create or replace function okb.okb_delete_record(p_request jsonb, p_authorisation_id uuid default null)
returns jsonb language plpgsql security definer set search_path=pg_catalog set "TimeZone" to 'UTC' as $$
declare m text; c text;
begin
 return okb_private.delete_record(p_request,p_authorisation_id);
exception when insufficient_privilege then
 get stacked diagnostics m=message_text, c=pg_exception_context;
 if split_part(c,E'\n',1) not like '%at RAISE' then raise; end if;
 return okb_private.log_refusal('okb_delete_record',m,p_request->>'scope_id',p_request->>'kind',p_request->>'record_id');
end $$;

create or replace function okb.okb_move_records(p_request jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog set "TimeZone" to 'UTC' as $$
declare m text; c text;
begin
 return okb_private.move_records(p_request);
exception when insufficient_privilege then
 get stacked diagnostics m=message_text, c=pg_exception_context;
 if split_part(c,E'\n',1) not like '%at RAISE' then raise; end if;
 return okb_private.log_refusal('okb_move_records',m,p_request->>'from_scope_id',null,null);
end $$;

create or replace function okb.okb_rename_scope(p_scope text, p_display_name text default null, p_description text default null, p_reason text default null) returns jsonb
language plpgsql security definer set search_path=pg_catalog set "TimeZone" to 'UTC' as $$
declare m text; c text;
begin
 return okb_private.rename_scope(p_scope,p_display_name,p_description,p_reason);
exception when insufficient_privilege then
 get stacked diagnostics m=message_text, c=pg_exception_context;
 if split_part(c,E'\n',1) not like '%at RAISE' then raise; end if;
 return okb_private.log_refusal('okb_rename_scope',m,p_scope,null,null);
end $$;

create or replace function okb.okb_delete_scope(p_scope text, p_reason text default null) returns jsonb
language plpgsql security definer set search_path=pg_catalog set "TimeZone" to 'UTC' as $$
declare m text; c text;
begin
 return okb_private.delete_scope(p_scope,p_reason);
exception when insufficient_privilege then
 get stacked diagnostics m=message_text, c=pg_exception_context;
 if split_part(c,E'\n',1) not like '%at RAISE' then raise; end if;
 return okb_private.log_refusal('okb_delete_scope',m,p_scope,null,null);
end $$;

-- Adds a scope, with its private bucket for files. Only a person who is an administrator adds one,
-- giving the reason. The code is lower case letters, digits and underscores, starting with a letter;
-- no other scope may have the same code or name. A private scope's owner is the person named as
-- p_owner, by their id or words of their name, or the administrator themselves; it opens to its
-- owner with a full grant.
create or replace function okb.okb_add_scope(p_code text, p_display_name text, p_description text, p_reason text default null,
 p_private boolean default false, p_owner text default null) returns jsonb
language plpgsql security definer set search_path=pg_catalog set "TimeZone" to 'UTC' as $$
declare m text; c text;
begin
 return okb_private.add_scope(p_code,p_display_name,p_description,p_reason,p_private,p_owner);
exception when insufficient_privilege then
 get stacked diagnostics m=message_text, c=pg_exception_context;
 if split_part(c,E'\n',1) not like '%at RAISE' then raise; end if;
 return okb_private.log_refusal('okb_add_scope',m,null,null,null);
end $$;

create or replace function okb.okb_hand_on_scope(p_scope text, p_person text, p_reason text default null) returns jsonb
language plpgsql security definer set search_path=pg_catalog set "TimeZone" to 'UTC' as $$
declare m text; c text;
begin
 return okb_private.hand_on_scope(p_scope,p_person,p_reason);
exception when insufficient_privilege then
 get stacked diagnostics m=message_text, c=pg_exception_context;
 if split_part(c,E'\n',1) not like '%at RAISE' then raise; end if;
 return okb_private.log_refusal('okb_hand_on_scope',m,p_scope,null,null);
end $$;

reset role;
revoke create on schema okb from okb_writer;
revoke all on function okb.okb_add_scope(text,text,text,text,boolean,text), okb.okb_hand_on_scope(text,text,text), okb.okb_find_actors(text) from public, anon;
grant execute on function okb.okb_add_scope(text,text,text,text,boolean,text), okb.okb_hand_on_scope(text,text,text), okb.okb_find_actors(text) to authenticated;
create or replace function okb.okb_save_extraction(p_chunk uuid, p_entities jsonb, p_relations jsonb default '[]', p_replace boolean default false) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare m text; c text;
begin
 return okb_private.save_extraction(p_chunk,p_entities,p_relations,p_replace);
exception when insufficient_privilege then
 get stacked diagnostics m=message_text, c=pg_exception_context;
 if split_part(c,E'\n',1) not like '%at RAISE' then raise; end if;
 return okb_private.log_refusal('okb_save_extraction',m,(select v.bucket_id from file_search.chunk c join file_search.file_version v on v.version_id=c.version_id where c.chunk_id=p_chunk),null,null);
end $$;

-- The task functions' bodies, as they were, each under its name without okb_. A task function saves
-- through save_version's body, so a refusal raises and undoes all of the task function's saves, and
-- the task function's wrapper alone logs it.
set role okb_owner;
grant create on schema okb_task to okb_writer;
reset role;
set role okb_writer;
create or replace function okb_task.save_version(p_request jsonb, p_authorisation_id uuid) returns jsonb
language sql volatile security definer set search_path=pg_catalog as $$
 select okb_private.save_version(p_request,p_authorisation_id)
$$;
reset role;
set role okb_owner;
revoke create on schema okb_task from okb_writer;
grant create on schema okb_task to okb_reader;
create or replace function okb_task.save(p_request jsonb, p_actions text[], p_preview boolean) returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare g uuid:=okb_task.grant_for(p_request,p_actions);
begin
 if coalesce(p_preview,false) then
  perform okb_task.check_shape(p_request);
  return jsonb_build_object('preview',true,'request',p_request,'authorisation_id',g,'actions',to_jsonb(p_actions));
 end if;
 if (okb.okb_get_actor()->>'requires_human_approval')::boolean then
  raise exception 'Every save by this actor needs a person''s approval. Save the preview''s request with an approval, as the okb:records skill''s section 5 describes'
   using errcode='42501';
 end if;
 return okb_task.save_version(p_request,g);
end $$;

-- Logs a task function's refusal as the signed-in actor.
create or replace function okb_task.refused(p_function text, p_problem text, p_scope text, p_kind text, p_record text) returns jsonb
language sql volatile security definer set search_path=pg_catalog as $$
 select okb_private.log_refusal(p_function,p_problem,p_scope,p_kind,p_record)
$$;
reset role;
grant create on schema okb to okb_reader;
set role okb_reader;
create or replace function okb_task.add_record(p_scope text, p_kind text, p_title text, p_reason text, p_fields jsonb default '{}',
 p_parent text default null, p_preview boolean default false) returns jsonb
language sql set search_path=pg_catalog as $$
 select okb_task.add((okb_task.scope(p_scope)->>'scope_id')::uuid,p_kind,p_title,p_reason,p_fields,
  case when p_parent is not null then okb_task.record_id(p_parent,(okb_task.scope(p_scope)->>'scope_id')::uuid) end,p_preview)
$$;

create or replace function okb_task.change_record(p_record text, p_reason text, p_fields jsonb default '{}', p_title text default null,
 p_preview boolean default false) returns jsonb
language sql set search_path=pg_catalog as $$
 select okb_task.change(okb_task.record_id(p_record),p_reason,p_fields,p_title,null,p_preview)
$$;

create or replace function okb_task.set_state(p_record text, p_state text, p_reason text, p_note text default null,
 p_preview boolean default false) returns jsonb
language sql set search_path=pg_catalog as $$
 select okb_task.change(okb_task.record_id(p_record),p_reason,
  jsonb_build_object('state',p_state)||case when p_note is not null then jsonb_build_object('completion_note',p_note) else '{}'::jsonb end,null,null,p_preview)
$$;

create or replace function okb_task.link(p_record text, p_target text, p_relation text, p_reason text, p_note text default null,
 p_locator text default null, p_preview boolean default false) returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare rid uuid:=okb_task.record_id(p_record);
begin
 return okb_task.change(rid,p_reason,'{}'::jsonb,null,
  okb_task.links_with(okb_task.latest(rid),okb_task.record_id(p_target),p_relation,p_note,p_locator),p_preview);
end $$;

create or replace function okb_task.unlink(p_record text, p_target text, p_relation text, p_reason text,
 p_preview boolean default false) returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare rid uuid:=okb_task.record_id(p_record); tid uuid:=okb_task.record_id(p_target); r jsonb:=okb_task.latest(rid);
 gone jsonb; links jsonb;
begin
 select coalesce(jsonb_agg(m->'link_id'),'[]'::jsonb) into gone from jsonb_array_elements(okb_task.version_links((r->'version'->>'version_id')::uuid)) m
 where m->>'relation'=p_relation and m->>'target_record_id'=tid::text;
 if jsonb_array_length(gone)=0 then raise exception 'The record has no % link to that record',p_relation using errcode='22023'; end if;
 select coalesce(jsonb_agg(jsonb_strip_nulls(jsonb_build_object('target_version_id',l->'target_version_id','relation',l->'relation','locator',l->'locator','note',l->'note'))
  order by (l->>'link_id')::uuid),'[]'::jsonb) into links
 from jsonb_array_elements(r->'links') l where not gone @> jsonb_build_array(l->'link_id');
 return okb_task.change(rid,p_reason,'{}'::jsonb,null,links,p_preview);
end $$;

create or replace function okb_task.assign(p_record text, p_person text, p_reason text, p_preview boolean default false) returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare rid uuid:=okb_task.record_id(p_record); s uuid:=(okb_task.latest(rid)->'version'->>'scope_id')::uuid; people jsonb; who jsonb;
begin
 if p_person is null then return okb_task.change(rid,p_reason,'{"assignee_actor_id":null}',null,null,p_preview); end if;
 people:=okb.okb_find_people(s,p_person)->'items';
 if jsonb_array_length(people)>1 then
  select coalesce(jsonb_agg(x),'[]'::jsonb) into who from jsonb_array_elements(people) x where lower(x->>'display_name')=lower(btrim(p_person));
  if jsonb_array_length(who)=1 then people:=who; end if;
 end if;
 if jsonb_array_length(people)=0 then
  raise exception 'No person who can read % has a name with "%". An administrator can give them read in the scope',okb_task.scope_name(s),p_person using errcode='22023';
 end if;
 if jsonb_array_length(people)>1 then
  raise exception 'More than one person fits "%": %',p_person,(select string_agg(x->>'display_name',', ') from jsonb_array_elements(people) x) using errcode='22023';
 end if;
 return okb_task.change(rid,p_reason,jsonb_build_object('assignee_actor_id',people->0->'actor_id'),null,null,p_preview);
end $$;

create or replace function okb_task.add_blocker(p_task text, p_title text, p_requirements text, p_reason text, p_preview boolean default false) returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare t jsonb:=okb_task.task(okb_task.record_id(p_task)); tv jsonb:=t->'record'->'version'; idx text; n int; fields jsonb; b jsonb; tl jsonb;
begin
 if tv->'payload' ? 'index' then
  select coalesce(max(substr(x#>>'{}',length(tv->'payload'->>'index')+3)::int),0)+1 into n from jsonb_array_elements(t->'indexes') x
  where starts_with(x#>>'{}',(tv->'payload'->>'index')||'-B') and substr(x#>>'{}',length(tv->'payload'->>'index')+3) ~ '^[0-9]{1,6}$';
  idx:=(tv->'payload'->>'index')||'-B'||n;
 end if;
 if btrim(coalesce(p_requirements,''))='' then raise exception 'Give the blocker''s requirements: what clears it' using errcode='22023'; end if;
 fields:=jsonb_build_object('task_type','blocker','completion_requirements',p_requirements)||case when idx is not null then jsonb_build_object('index',idx) else '{}'::jsonb end
  ||case when tv->'payload' ? 'owner_actor_id' then jsonb_build_object('owner_actor_id',tv->'payload'->'owner_actor_id') else '{}'::jsonb end;
 if coalesce(p_preview,false) then
  return jsonb_build_object('preview',true,'saves',jsonb_build_array(
   jsonb_build_object('new_record',p_title,'kind','activity','fields',fields,'parent',t->'plan_id'),
   jsonb_build_object('record',tv->'title','depends_on',p_title,'blockers_add',p_title)));
 end if;
 b:=okb_task.add((tv->>'scope_id')::uuid,'activity',p_title,p_reason,fields,(t->>'plan_id')::uuid,false);
 tl:=okb_task.request_links(t->'record')||jsonb_build_array(jsonb_build_object('target_version_id',b->'version_id','relation','depends_on'));
 return jsonb_build_object('blocker',b,'task',okb_task.change((tv->>'record_id')::uuid,p_reason,
  jsonb_build_object('blockers',(tv->'payload'->'blockers')||jsonb_build_array(jsonb_build_object('blocker_id',b->'record_id','description',p_title))),null,tl,false));
end $$;

create or replace function okb_task.add_deliverable(p_task text, p_title text, p_requirements text, p_reason text, p_preview boolean default false) returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare t jsonb:=okb_task.task(okb_task.record_id(p_task)); tv jsonb:=t->'record'->'version'; idx text; last text; fields jsonb; d jsonb; tl jsonb;
begin
 if tv->'payload' ? 'index' then
  select max(right(x#>>'{}',1)) into last from jsonb_array_elements(t->'indexes') x
  where length(x#>>'{}')=length(tv->'payload'->>'index')+1 and starts_with(x#>>'{}',tv->'payload'->>'index') and right(x#>>'{}',1) between 'a' and 'z';
  if last='z' then raise exception 'The task has deliverables a to z' using errcode='22023'; end if;
  idx:=(tv->'payload'->>'index')||coalesce(chr(ascii(last)+1),'a');
 end if;
 fields:=jsonb_build_object('task_type','deliverable','completion_requirements',coalesce(p_requirements,''))
  ||case when idx is not null then jsonb_build_object('index',idx) else '{}'::jsonb end
  ||case when tv->'payload' ? 'owner_actor_id' then jsonb_build_object('owner_actor_id',tv->'payload'->'owner_actor_id') else '{}'::jsonb end;
 if coalesce(p_preview,false) then
  return jsonb_build_object('preview',true,'saves',jsonb_build_array(
   jsonb_build_object('new_record',p_title,'kind','activity','fields',fields,'parent',t->'plan_id'),
   jsonb_build_object('record',tv->'title','depends_on',p_title)));
 end if;
 d:=okb_task.add((tv->>'scope_id')::uuid,'activity',p_title,p_reason,fields,(t->>'plan_id')::uuid,false);
 tl:=okb_task.request_links(t->'record')||jsonb_build_array(jsonb_build_object('target_version_id',d->'version_id','relation','depends_on'));
 return jsonb_build_object('deliverable',d,'task',okb_task.change((tv->>'record_id')::uuid,p_reason,'{}'::jsonb,null,tl,false));
end $$;

create or replace function okb_task.clear_blocker(p_blocker text, p_note text, p_evidence text, p_reason text, p_preview boolean default false) returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare bid uuid:=okb_task.record_id(p_blocker); bv jsonb:=okb_task.latest(bid)->'version'; st text; tasks jsonb; x jsonb; saves jsonb:='[]'::jsonb;
 eid uuid; ev jsonb;
begin
 if bv->'payload'->>'task_type' is distinct from 'blocker' then raise exception 'Name a blocker' using errcode='22023'; end if;
 st:=case bv->'payload'->>'state' when 'planned' then 'pending' when 'active' then 'in_progress' when 'on_hold' then 'paused' else bv->'payload'->>'state' end;
 if st not in ('completed','cancelled') then
  if btrim(coalesce(p_note,''))='' then raise exception 'Give the completion note: how the blocker was cleared' using errcode='22023'; end if;
  eid:=okb_task.record_id(p_evidence);
  ev:=okb_task.latest(eid)->'version';
  if okb_task.kind(ev->'payload') is distinct from 'evidence' then raise exception 'Name the evidence that the blocker is cleared' using errcode='22023'; end if;
 end if;
 select coalesce(jsonb_agg(a order by a->>'record_id'),'[]'::jsonb) into tasks from jsonb_array_elements(okb_task.activities((bv->>'scope_id')::uuid)) a
  where a->'payload'->'blockers' @> jsonb_build_array(jsonb_build_object('blocker_id',bid::text));
 if coalesce(p_preview,false) then
  return jsonb_build_object('preview',true,'saves',
   case when st in ('pending','paused') then jsonb_build_array(jsonb_build_object('record',bv->'title','state','in_progress')) else '[]'::jsonb end
   ||case when st not in ('completed','cancelled') then jsonb_build_array(jsonb_build_object('record',bv->'title','state','completed','completion_note',p_note,'supports',ev->'title')) else '[]'::jsonb end
   ||coalesce((select jsonb_agg(jsonb_build_object('record',a->'title','blockers_remove',bv->'title')) from jsonb_array_elements(tasks) a),'[]'::jsonb));
 end if;
 if st in ('pending','paused') then saves:=saves||jsonb_build_array(okb_task.change(bid,p_reason,'{"state":"in_progress"}',null,null,false)); end if;
 if st not in ('completed','cancelled') then
  saves:=saves||jsonb_build_array(okb_task.change(bid,p_reason,jsonb_build_object('state','completed','completion_note',p_note),null,
   okb_task.links_with(okb_task.latest(bid),eid,'supports',null,null),false));
 end if;
 for x in select value from jsonb_array_elements(tasks) loop
  saves:=saves||jsonb_build_array(okb_task.change((x->>'record_id')::uuid,p_reason,
   jsonb_build_object('blockers',(select coalesce(jsonb_agg(k),'[]'::jsonb) from jsonb_array_elements(okb_task.latest((x->>'record_id')::uuid)->'version'->'payload'->'blockers') k
    where k->>'blocker_id'<>bid::text)),null,null,false));
 end loop;
 return jsonb_build_object('saves',saves);
end $$;

create or replace function okb_task.set_owner(p_record text, p_person text, p_reason text, p_preview boolean default false) returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare rid uuid:=okb_task.record_id(p_record); r jsonb:=okb_task.latest(rid); s uuid:=(r->'version'->>'scope_id')::uuid; people jsonb; who jsonb;
begin
 if okb_task.kind(r->'version'->'payload') is distinct from 'activity' then raise exception 'Only an activity has an owner' using errcode='22023'; end if;
 if btrim(coalesce(p_person,''))='' then raise exception 'Name the person who owns the activity' using errcode='22023'; end if;
 people:=okb.okb_find_people(s,p_person)->'items';
 if jsonb_array_length(people)>1 then
  select coalesce(jsonb_agg(x),'[]'::jsonb) into who from jsonb_array_elements(people) x where lower(x->>'display_name')=lower(btrim(p_person));
  if jsonb_array_length(who)=1 then people:=who; end if;
 end if;
 if jsonb_array_length(people)=0 then
  raise exception 'No person who can read % has a name with "%". An administrator can give them read in the scope',okb_task.scope_name(s),p_person using errcode='22023';
 end if;
 if jsonb_array_length(people)>1 then
  raise exception 'More than one person fits "%": %',p_person,(select string_agg(x->>'display_name',', ') from jsonb_array_elements(people) x) using errcode='22023';
 end if;
 return okb_task.change(rid,p_reason,jsonb_build_object('owner_actor_id',people->0->'actor_id'),null,null,p_preview);
end $$;

-- Each task function runs its body, and answers a permission refusal as the functions that change
-- data do.
create or replace function okb.okb_add_record(p_scope text, p_kind text, p_title text, p_reason text, p_fields jsonb default '{}',
 p_parent text default null, p_preview boolean default false) returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare m text; c text;
begin
 return okb_task.add_record(p_scope,p_kind,p_title,p_reason,p_fields,p_parent,p_preview);
exception when insufficient_privilege then
 get stacked diagnostics m=message_text, c=pg_exception_context;
 if split_part(c,E'\n',1) not like '%at RAISE' then raise; end if;
 return okb_task.refused('okb_add_record',m,p_scope,p_kind,null);
end $$;

create or replace function okb.okb_change_record(p_record text, p_reason text, p_fields jsonb default '{}', p_title text default null,
 p_preview boolean default false) returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare m text; c text; r uuid;
begin
 return okb_task.change_record(p_record,p_reason,p_fields,p_title,p_preview);
exception when insufficient_privilege then
 get stacked diagnostics m=message_text, c=pg_exception_context;
 if split_part(c,E'\n',1) not like '%at RAISE' then raise; end if;
 begin r:=okb_task.record_id(p_record); exception when others then r:=null; end;
 return okb_task.refused('okb_change_record',m,null,null,coalesce(r::text,p_record));
end $$;

create or replace function okb.okb_set_state(p_record text, p_state text, p_reason text, p_note text default null,
 p_preview boolean default false) returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare m text; c text; r uuid;
begin
 return okb_task.set_state(p_record,p_state,p_reason,p_note,p_preview);
exception when insufficient_privilege then
 get stacked diagnostics m=message_text, c=pg_exception_context;
 if split_part(c,E'\n',1) not like '%at RAISE' then raise; end if;
 begin r:=okb_task.record_id(p_record); exception when others then r:=null; end;
 return okb_task.refused('okb_set_state',m,null,null,coalesce(r::text,p_record));
end $$;

create or replace function okb.okb_link(p_record text, p_target text, p_relation text, p_reason text, p_note text default null,
 p_locator text default null, p_preview boolean default false) returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare m text; c text; r uuid;
begin
 return okb_task.link(p_record,p_target,p_relation,p_reason,p_note,p_locator,p_preview);
exception when insufficient_privilege then
 get stacked diagnostics m=message_text, c=pg_exception_context;
 if split_part(c,E'\n',1) not like '%at RAISE' then raise; end if;
 begin r:=okb_task.record_id(p_record); exception when others then r:=null; end;
 return okb_task.refused('okb_link',m,null,null,coalesce(r::text,p_record));
end $$;

create or replace function okb.okb_unlink(p_record text, p_target text, p_relation text, p_reason text,
 p_preview boolean default false) returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare m text; c text; r uuid;
begin
 return okb_task.unlink(p_record,p_target,p_relation,p_reason,p_preview);
exception when insufficient_privilege then
 get stacked diagnostics m=message_text, c=pg_exception_context;
 if split_part(c,E'\n',1) not like '%at RAISE' then raise; end if;
 begin r:=okb_task.record_id(p_record); exception when others then r:=null; end;
 return okb_task.refused('okb_unlink',m,null,null,coalesce(r::text,p_record));
end $$;

create or replace function okb.okb_assign(p_record text, p_person text, p_reason text, p_preview boolean default false) returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare m text; c text; r uuid;
begin
 return okb_task.assign(p_record,p_person,p_reason,p_preview);
exception when insufficient_privilege then
 get stacked diagnostics m=message_text, c=pg_exception_context;
 if split_part(c,E'\n',1) not like '%at RAISE' then raise; end if;
 begin r:=okb_task.record_id(p_record); exception when others then r:=null; end;
 return okb_task.refused('okb_assign',m,null,null,coalesce(r::text,p_record));
end $$;

create or replace function okb.okb_add_blocker(p_task text, p_title text, p_requirements text, p_reason text, p_preview boolean default false) returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare m text; c text; r uuid;
begin
 return okb_task.add_blocker(p_task,p_title,p_requirements,p_reason,p_preview);
exception when insufficient_privilege then
 get stacked diagnostics m=message_text, c=pg_exception_context;
 if split_part(c,E'\n',1) not like '%at RAISE' then raise; end if;
 begin r:=okb_task.record_id(p_task); exception when others then r:=null; end;
 return okb_task.refused('okb_add_blocker',m,null,null,coalesce(r::text,p_task));
end $$;

create or replace function okb.okb_add_deliverable(p_task text, p_title text, p_requirements text, p_reason text, p_preview boolean default false) returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare m text; c text; r uuid;
begin
 return okb_task.add_deliverable(p_task,p_title,p_requirements,p_reason,p_preview);
exception when insufficient_privilege then
 get stacked diagnostics m=message_text, c=pg_exception_context;
 if split_part(c,E'\n',1) not like '%at RAISE' then raise; end if;
 begin r:=okb_task.record_id(p_task); exception when others then r:=null; end;
 return okb_task.refused('okb_add_deliverable',m,null,null,coalesce(r::text,p_task));
end $$;

create or replace function okb.okb_clear_blocker(p_blocker text, p_note text, p_evidence text, p_reason text, p_preview boolean default false) returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare m text; c text; r uuid;
begin
 return okb_task.clear_blocker(p_blocker,p_note,p_evidence,p_reason,p_preview);
exception when insufficient_privilege then
 get stacked diagnostics m=message_text, c=pg_exception_context;
 if split_part(c,E'\n',1) not like '%at RAISE' then raise; end if;
 begin r:=okb_task.record_id(p_blocker); exception when others then r:=null; end;
 return okb_task.refused('okb_clear_blocker',m,null,null,coalesce(r::text,p_blocker));
end $$;

create or replace function okb.okb_set_owner(p_record text, p_person text, p_reason text, p_preview boolean default false) returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare m text; c text; r uuid;
begin
 return okb_task.set_owner(p_record,p_person,p_reason,p_preview);
exception when insufficient_privilege then
 get stacked diagnostics m=message_text, c=pg_exception_context;
 if split_part(c,E'\n',1) not like '%at RAISE' then raise; end if;
 begin r:=okb_task.record_id(p_record); exception when others then r:=null; end;
 return okb_task.refused('okb_set_owner',m,null,null,coalesce(r::text,p_record));
end $$;
reset role;
revoke create on schema okb from okb_reader;
set role okb_owner;
revoke create on schema okb_task from okb_reader;
reset role;
revoke all on function okb_task.refused(text,text,text,text,text), okb_task.save_version(jsonb,uuid), okb_task.add_record(text,text,text,text,jsonb,text,boolean), okb_task.change_record(text,text,jsonb,text,boolean), okb_task.set_state(text,text,text,text,boolean), okb_task.link(text,text,text,text,text,text,boolean), okb_task.unlink(text,text,text,text,boolean), okb_task.assign(text,text,text,boolean), okb_task.add_blocker(text,text,text,text,boolean), okb_task.add_deliverable(text,text,text,text,boolean), okb_task.clear_blocker(text,text,text,text,boolean), okb_task.set_owner(text,text,text,boolean) from public, anon;
grant execute on function okb_task.refused(text,text,text,text,text), okb_task.save_version(jsonb,uuid), okb_task.add_record(text,text,text,text,jsonb,text,boolean), okb_task.change_record(text,text,jsonb,text,boolean), okb_task.set_state(text,text,text,text,boolean), okb_task.link(text,text,text,text,text,text,boolean), okb_task.unlink(text,text,text,text,boolean), okb_task.assign(text,text,text,boolean), okb_task.add_blocker(text,text,text,text,boolean), okb_task.add_deliverable(text,text,text,text,boolean), okb_task.clear_blocker(text,text,text,text,boolean), okb_task.set_owner(text,text,text,boolean) to authenticated;

notify pgrst, 'reload schema';

-- ===================================================================
-- 8u. Access templates live in OKB.
-- ===================================================================
-- An access template is a named set of grants: its code, description, authority class and grants.
-- Each grant names a scope by its code, its record kinds, its actions and whether it is limited to
-- the person's own records. Every signed-in actor reads the templates. Only a person who is an
-- administrator changes one, giving a reason, and each change is logged with the old and new grants.
set role okb_owner;
create table if not exists okb.access_template (
 code text primary key check (code ~ '^[a-z][a-z0-9_]{0,62}$'),
 description text not null check (length(btrim(description)) between 1 and 4000),
 authority_class text not null check (authority_class in ('restricted','administrator')),
 grants jsonb not null default '[]'::jsonb check (jsonb_typeof(grants)='array'),
 changed_at timestamptz not null default clock_timestamp(),
 changed_by_actor_id uuid references okb.actor(actor_id)
);
create index if not exists access_template_actor_idx on okb.access_template(changed_by_actor_id);
alter table okb.access_template enable row level security;
revoke all on okb.access_template from public;

-- Each change to an access template: its code, its description, authority class and grants before
-- (null for a new template) and after, who changed it, when and why. Append-only, written only by
-- okb_private.save_access_template.
create table if not exists okb.access_template_change (
 event_id bigint generated always as identity primary key,
 at timestamptz not null default clock_timestamp(),
 code text not null,
 old_value jsonb,
 new_value jsonb not null,
 changed_by_actor_id uuid not null references okb.actor(actor_id),
 reason text not null check (length(btrim(reason)) between 1 and 4000)
);
create index if not exists access_template_change_actor_idx on okb.access_template_change(changed_by_actor_id);
create index if not exists access_template_change_time_idx on okb.access_template_change(at desc);
alter table okb.access_template_change enable row level security;
revoke all on okb.access_template_change from public;
grant select on okb.access_template_change to okb_reader;
drop policy if exists access_template_change_reader_read on okb.access_template_change;
create policy access_template_change_reader_read on okb.access_template_change for select to okb_reader using (true);

create or replace function okb_private.guard_access_template_change()
returns trigger language plpgsql set search_path=pg_catalog as $$
begin
 raise exception 'The access template log is append-only' using errcode='23514';
end $$;
revoke all on function okb_private.guard_access_template_change() from public, anon, authenticated;
drop trigger if exists access_template_change_immutable on okb.access_template_change;
create trigger access_template_change_immutable before update or delete on okb.access_template_change
 for each row execute function okb_private.guard_access_template_change();
drop trigger if exists access_template_change_no_truncate on okb.access_template_change;
create trigger access_template_change_no_truncate before truncate on okb.access_template_change
 for each statement execute function okb_private.guard_access_template_change();

-- The templates every OKB starts with: administrator, basic and bigpuffin. A template an
-- administrator has already changed stays as it is. Only bigpuffin names the administration scope,
-- where the setup and access records are kept, and only to read it. basic and bigpuffin read the
-- guides scope, Big Puffin's guides, and only bigpuffin changes its files.
insert into okb.access_template(code,description,authority_class,grants) values
 ('administrator','The client''s administrator: administrator authority, which reads and changes every scope''s records with no grant, and keeps scopes and staff. Reads the plugins and guides scopes'' files and changes none.','administrator',
  '[]'),
 ('basic','A member of staff: works in General, writes down routines and proposes terms, and reads the plugins scope and Big Puffin''s guides.','restricted',
  '[{"scope":"general","record_kinds":["activity","decision","model","evidence"],"actions":["read","create","edit","start","hold","complete","reopen","cancel","decide"],"own_records":false},
    {"scope":"routines","record_kinds":["activity","decision","model","evidence"],"actions":["read","create","edit"],"own_records":false},
    {"scope":"reference","record_kinds":["activity","decision","model","evidence"],"actions":["read","create","edit"],"own_records":false},
    {"scope":"plugins","record_kinds":["activity","decision","model","evidence"],"actions":["read"],"own_records":false},
    {"scope":"guides","record_kinds":["activity","decision","model","evidence"],"actions":["read"],"own_records":false}]'),
 ('bigpuffin','Big Puffin''s staff: interviews, designs and supports in General, Routines and Reference, publishes the client''s plugins and Big Puffin''s guides, the one template that changes the plugins and guides scopes'' files, and reads the setup and access records in Administration.','restricted',
  '[{"scope":"general","record_kinds":["activity","decision","model","evidence"],"actions":["read","create","edit","start","hold","complete","reopen","cancel","decide"],"own_records":false},
    {"scope":"routines","record_kinds":["activity","decision","model","evidence"],"actions":["read","create","edit","start","hold","complete","reopen","cancel","decide"],"own_records":false},
    {"scope":"reference","record_kinds":["activity","decision","model","evidence"],"actions":["read","create","edit"],"own_records":false},
    {"scope":"plugins","record_kinds":["activity","decision","model","evidence"],"actions":["read","create","edit","delete"],"own_records":false},
    {"scope":"administration","record_kinds":["activity","decision","model","evidence"],"actions":["read"],"own_records":false},
    {"scope":"guides","record_kinds":["activity","decision","model","evidence"],"actions":["read","create","edit","delete"],"own_records":false}]')
on conflict (code) do nothing;

-- Every template, for any signed-in actor, in code order. Each grant also names its scope.
create or replace function okb_private.access_templates() returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare a okb.actor;
begin
 a:=okb_private.current_actor();
 return jsonb_build_object('items',coalesce((select jsonb_agg(jsonb_build_object('code',t.code,'description',t.description,'authority_class',t.authority_class,
   'grants',(select coalesce(jsonb_agg(g||jsonb_build_object('scope_name',s.display_name) order by o),'[]'::jsonb)
     from jsonb_array_elements(t.grants) with ordinality x(g,o) left join okb.scope s on s.code=g->>'scope'),
   'changed_at',t.changed_at,'changed_by',okb_private.actor_name(t.changed_by_actor_id)) order by t.code) from okb.access_template t),'[]'::jsonb));
end $$;

-- A template's grants in their stored form, each kind and action once and in OKB's order, or the
-- error that refuses them: a scope that does not exist, is private or is a sessions scope, an
-- unknown kind or action, or a grant limited to own records that carries delete or lacks read.
create or replace function okb_private.template_grants(p_grants jsonb) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare g jsonb; sc okb.scope; kinds text[]; acts text[]; out jsonb:='[]'::jsonb;
 all_kinds text[]:=array['activity','decision','model','evidence'];
 all_actions text[]:=array['read','create','edit','start','hold','complete','reopen','cancel','decide','delete'];
begin
 if jsonb_typeof(p_grants) is distinct from 'array' then raise exception 'A template''s grants are a list' using errcode='22023'; end if;
 for g in select x from jsonb_array_elements(p_grants) x loop
  if jsonb_typeof(g)<>'object' or (select array_agg(k order by k) from jsonb_object_keys(g) k)<>array['actions','own_records','record_kinds','scope']
   or jsonb_typeof(g->'scope')<>'string' or jsonb_typeof(g->'record_kinds')<>'array' or jsonb_typeof(g->'actions')<>'array'
   or jsonb_typeof(g->'own_records')<>'boolean' then
   raise exception 'Each grant has exactly scope, record_kinds, actions and own_records: %',g using errcode='22023';
  end if;
  select * into sc from okb.scope where code=g->>'scope';
  if not found or not sc.enabled then raise exception 'There is no scope with the code %',g->>'scope' using errcode='22023'; end if;
  if sc.is_private or sc.code like 'sessions\_%' then raise exception 'A template names shared scopes only, and % is not one',sc.display_name using errcode='22023'; end if;
  if exists(select 1 from jsonb_array_elements(g->'record_kinds') k where jsonb_typeof(k)<>'string' or not k#>>'{}'=any(all_kinds)) then
   raise exception 'A grant''s record kinds are activity, decision, model and evidence: %',g->'record_kinds' using errcode='22023'; end if;
  if exists(select 1 from jsonb_array_elements(g->'actions') k where jsonb_typeof(k)<>'string' or not k#>>'{}'=any(all_actions)) then
   raise exception 'A grant''s actions are %: %',array_to_string(all_actions,', '),g->'actions' using errcode='22023'; end if;
  kinds:=array(select k from unnest(all_kinds) with ordinality u(k,o) where g->'record_kinds' ? k order by o);
  acts:=array(select k from unnest(all_actions) with ordinality u(k,o) where g->'actions' ? k order by o);
  if cardinality(kinds)=0 or cardinality(acts)=0 then raise exception 'A grant names at least one record kind and one action: %',g using errcode='22023'; end if;
  if (g->>'own_records')::boolean and 'delete'=any(acts) then raise exception 'A grant limited to own records does not carry delete' using errcode='22023'; end if;
  if (g->>'own_records')::boolean and not 'read'=any(acts) then raise exception 'A grant limited to own records carries read' using errcode='22023'; end if;
  if exists(select 1 from jsonb_array_elements(out) o where o->>'scope'=sc.code and o->'own_records'=g->'own_records') then
   raise exception 'The template has two grants in % that are both % own records',sc.display_name,
    case when (g->>'own_records')::boolean then 'limited to' else 'beyond' end using errcode='22023'; end if;
  out:=out||jsonb_build_array(jsonb_build_object('scope',sc.code,'record_kinds',to_jsonb(kinds),'actions',to_jsonb(acts),'own_records',g->'own_records'));
 end loop;
 return out;
end $$;

-- Adds a template, or changes one's grants, description or authority class, and logs the change. A
-- null leaves that part as it is. Only a person who is an administrator changes a template, only
-- the bigpuffin template changes the plugins and guides scopes, and only it names the administration
-- scope, to read it.
create or replace function okb_private.save_access_template(p_code text, p_grants jsonb, p_description text, p_authority_class text, p_reason text) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog set "TimeZone" to 'UTC' as $$
declare a okb.actor; o okb.access_template; n okb.access_template; c text:=lower(btrim(coalesce(p_code,'')));
 old_value jsonb; new_value jsonb;
begin
 a:=okb_private.current_actor();
 if a.actor_kind<>'human' or a.authority_class<>'administrator' then
  raise exception 'Only a person who is an administrator changes an access template' using errcode='42501';
 end if;
 if p_reason is null or btrim(p_reason)='' then raise exception 'Give the reason for the change, as p_reason' using errcode='22023'; end if;
 if length(btrim(p_reason))>4000 then raise exception 'A reason is at most 4000 characters' using errcode='22023'; end if;
 if c !~ '^[a-z][a-z0-9_]{0,62}$' then raise exception 'A template''s code is lower case letters, digits and underscores, starting with a letter' using errcode='22023'; end if;
 lock table okb.access_template in share row exclusive mode;
 select * into o from okb.access_template where code=c;
 if found then
  n:=o;
  old_value:=jsonb_build_object('description',o.description,'authority_class',o.authority_class,'grants',o.grants);
 elsif p_description is null or p_authority_class is null or p_grants is null then
  raise exception 'A new template needs its description, authority class and grants' using errcode='22023';
 end if;
 n.code:=c;
 n.description:=coalesce(nullif(btrim(coalesce(p_description,'')),''),o.description);
 n.authority_class:=coalesce(p_authority_class,o.authority_class);
 n.grants:=case when p_grants is null then o.grants else okb_private.template_grants(p_grants) end;
 -- Only Big Puffin's template changes the plugins scope's files; every other template only reads them.
 if c<>'bigpuffin' and exists(select 1 from jsonb_array_elements(n.grants) x where x->>'scope'='plugins' and x->'actions'<>'["read"]'::jsonb) then
  raise exception 'Only the bigpuffin template changes the plugins scope; the % template only reads it',c using errcode='22023'; end if;
 -- Big Puffin's guides change only with Big Puffin's template; every other template only reads them.
 if c<>'bigpuffin' and exists(select 1 from jsonb_array_elements(n.grants) x where x->>'scope'='guides' and x->'actions'<>'["read"]'::jsonb) then
  raise exception 'Only the bigpuffin template changes the guides scope; the % template only reads it',c using errcode='22023'; end if;
 -- The setup and access records in Administration are read by the client's administrators and Big Puffin alone.
 if exists(select 1 from jsonb_array_elements(n.grants) x where x->>'scope'='administration' and (c<>'bigpuffin' or x->'actions'<>'["read"]'::jsonb)) then
  raise exception 'Only administrators and Big Puffin read the administration scope; the bigpuffin template reads it, and no template changes it' using errcode='22023'; end if;
 if n.description is null or length(n.description)>4000 then raise exception 'A template''s description is 1 to 4000 characters' using errcode='22023'; end if;
 if n.authority_class not in ('restricted','administrator') then raise exception 'A template''s authority class is restricted or administrator' using errcode='22023'; end if;
 if n.authority_class='administrator' and jsonb_array_length(n.grants)>0 then
  raise exception 'The administrator authority class reads and changes every scope, and its template has no grants' using errcode='22023'; end if;
 new_value:=jsonb_build_object('description',n.description,'authority_class',n.authority_class,'grants',n.grants);
 if new_value=old_value then raise exception 'The % access template already has that description, authority class and grants',c using errcode='22023'; end if;
 insert into okb.access_template(code,description,authority_class,grants,changed_at,changed_by_actor_id)
 values(c,n.description,n.authority_class,n.grants,clock_timestamp(),a.actor_id)
 on conflict (code) do update set description=excluded.description,authority_class=excluded.authority_class,grants=excluded.grants,
  changed_at=excluded.changed_at,changed_by_actor_id=excluded.changed_by_actor_id;
 insert into okb.access_template_change(code,old_value,new_value,changed_by_actor_id,reason) values(c,old_value,new_value,a.actor_id,btrim(p_reason));
 return jsonb_build_object('code',c,'old',old_value,'new',new_value,'changed_at',clock_timestamp(),'changed_by',a.display_name,'reason',btrim(p_reason));
end $$;

-- Issues each grant of a template that the person lacks, approved by p_approver, and gives each grant
-- it issued. A grant is held when the person has a live grant on the whole of its scope with each of
-- its record kinds and actions, limited to own records only where the template's grant is. Run as the
-- postgres login, as bootstrap.sql step 3f does, it issues each grant with provision_grant. Called by
-- a signed-in person, through okb_apply_access_template, it issues each one as them, and they must be
-- an administrator. A scope the template names and OKB lacks stops it before any grant.
create or replace function okb_private.apply_access_template(p_approver uuid, p_person uuid, p_template text) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog set "TimeZone" to 'UTC' as $$
declare a okb.actor; t okb.access_template; g jsonb; sid uuid; kinds text[]; acts text[]; own boolean; z jsonb;
 issued jsonb:='[]'::jsonb; held int:=0; missing text; approver uuid:=p_approver; signed_in boolean:=okb_private.request_auth_uid() is not null;
begin
 if signed_in then
  a:=okb_private.current_actor();
  if a.actor_kind<>'human' or a.authority_class<>'administrator' then
   raise exception 'Only a person who is an administrator applies an access template' using errcode='42501'; end if;
  if approver is not null and approver<>a.actor_id then
   raise exception 'A template''s grants are approved by the administrator who applies it' using errcode='42501'; end if;
  approver:=a.actor_id;
 end if;
 select * into t from okb.access_template where code=lower(btrim(coalesce(p_template,'')));
 if not found then raise exception 'There is no access template %',p_template using errcode='22023'; end if;
 if not exists(select 1 from okb.actor where actor_id=p_person and enabled) then raise exception 'Executor unavailable' using errcode='22023'; end if;
 select string_agg(distinct x->>'scope',', ') into missing from jsonb_array_elements(t.grants) x
  where not exists(select 1 from okb.scope s where s.code=x->>'scope' and s.enabled);
 if missing is not null then raise exception 'The % access template names scopes this OKB lacks: %',t.code,missing using errcode='22023'; end if;
 for g in select x from jsonb_array_elements(t.grants) x loop
  select scope_id into sid from okb.scope where code=g->>'scope';
  kinds:=array(select jsonb_array_elements_text(g->'record_kinds'));
  acts:=array(select jsonb_array_elements_text(g->'actions'));
  own:=(g->>'own_records')::boolean;
  if exists(select 1 from okb.authorisation z where z.executor_actor_id=p_person and z.scope_id=sid and z.record_id is null
   and z.mode='standing_permission' and z.record_kinds @> kinds and z.allowed_actions @> acts and (own or not z.own_records)
   and okb_private.authority_live(z.authorisation_id)) then
   held:=held+1;
   continue;
  end if;
  if signed_in then
   z:=okb_private.grant_permission(gen_random_uuid(),p_person,sid,kinds,null,acts,null,'The '||t.code||' access template.',own);
  else
   z:=okb_private.provision_grant(approver,gen_random_uuid(),p_person,sid,kinds,null,acts,null,'The '||t.code||' access template.',own);
  end if;
  issued:=issued||jsonb_build_array(jsonb_build_object('authorisation_id',z->'authorisation_id','scope',g->>'scope','record_kinds',g->'record_kinds',
   'actions',g->'actions','own_records',own));
 end loop;
 return jsonb_build_object('template',t.code,'person_id',p_person,'person_name',okb_private.actor_name(p_person),'issued',issued,'already_held',held);
end $$;
reset role;
revoke all on function okb_private.access_templates(), okb_private.template_grants(jsonb),
 okb_private.save_access_template(text,jsonb,text,text,text), okb_private.apply_access_template(uuid,uuid,text) from public, anon, authenticated;
grant execute on function okb_private.grant_permission(uuid,uuid,uuid,text[],uuid,text[],timestamptz,text,boolean) to okb_owner;
grant execute on function okb_private.access_templates(), okb_private.save_access_template(text,jsonb,text,text,text),
 okb_private.apply_access_template(uuid,uuid,text) to okb_writer;

-- The functions actors call. A change refused for want of permission is logged and answered, as the
-- other functions that change data do.
grant create on schema okb to okb_writer;
set role okb_writer;
-- Every access template, for any signed-in actor.
create or replace function okb.okb_get_access_templates() returns jsonb
language sql stable security definer set search_path=pg_catalog as $$
 select okb_private.access_templates()
$$;

-- Adds a template, or changes one, with the reason. A null leaves that part as it is.
create or replace function okb.okb_save_access_template(p_code text, p_grants jsonb default null, p_description text default null,
 p_authority_class text default null, p_reason text default null) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog set "TimeZone" to 'UTC' as $$
declare m text; c text;
begin
 return okb_private.save_access_template(p_code,p_grants,p_description,p_authority_class,p_reason);
exception when insufficient_privilege then
 get stacked diagnostics m=message_text, c=pg_exception_context;
 if split_part(c,E'\n',1) not like '%at RAISE' then raise; end if;
 return okb_private.log_refusal('okb_save_access_template',m,null,null,null);
end $$;

-- Issues each grant of the template the person lacks, as the signed-in administrator.
create or replace function okb.okb_apply_access_template(p_person uuid, p_template text) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog set "TimeZone" to 'UTC' as $$
declare m text; c text;
begin
 return okb_private.apply_access_template(null,p_person,p_template);
exception when insufficient_privilege then
 get stacked diagnostics m=message_text, c=pg_exception_context;
 if split_part(c,E'\n',1) not like '%at RAISE' then raise; end if;
 return okb_private.log_refusal('okb_apply_access_template',m,null,null,null);
end $$;
reset role;
revoke create on schema okb from okb_writer;
revoke all on function okb.okb_get_access_templates(), okb.okb_save_access_template(text,jsonb,text,text,text),
 okb.okb_apply_access_template(uuid,text) from public, anon;
grant execute on function okb.okb_get_access_templates(), okb.okb_save_access_template(text,jsonb,text,text,text),
 okb.okb_apply_access_template(uuid,text) to authenticated;

-- The audit log gives each change to an access template as access_template_changed, with the old and
-- new grants, to every reader.
grant create on schema okb to okb_reader;
set role okb_reader;
-- What happened from p_from until p_to, newest first, as far as the caller may read. Each item
-- names its time, event, scope, actor and subject, with the ids that lead to the full entry. A
-- private scope's handing on is scope_handed_on, and an administrator sees no description of a
-- deleted private scope, nor its grants, unless they deleted it. A refused change is change_refused,
-- for the refused actor, an administrator, and a private scope's owner, with the scope only for a
-- reader who can see it. A change to an access template is access_template_changed. A scope's making
-- is scope_created, with the reason it was added.
create or replace function okb.okb_get_audit(p_from timestamptz, p_to timestamptz, p_cursor text default null, p_limit integer default 100)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog as $$
declare a okb.actor; c_at bigint; c_key text; result jsonb;
begin
 a:=okb_private.read_actor();
 if p_limit is null or p_limit not between 1 and 100 then raise exception 'Limit must be 1 through 100' using errcode='22023'; end if;
 if p_from is null or p_to is null or p_from>=p_to then raise exception 'A period needs a start before its end' using errcode='22023'; end if;
 if p_cursor is not null then
  if p_cursor !~ '^[0-9]+/[a-z]:[0-9a-f-]+$' then raise exception 'Invalid audit cursor' using errcode='22023'; end if;
  c_at:=split_part(p_cursor,'/',1)::bigint; c_key:=split_part(p_cursor,'/',2);
 end if;
 with events as (
  select v.recorded_at at,'v:'||v.version_id::text k,'record_saved' event,r.scope_id,v.executor_actor_id actor_id,v.title subject,v.change_reason reason,
   jsonb_build_object('record_id',v.record_id,'kind',r.kind,'version_id',v.version_id,'version_number',v.version_number,
    'authorisation_id',v.authorisation_id,'accountable_human_id',v.accountable_human_id,'accountable_human_name',okb_private.actor_name(v.accountable_human_id)) details
  from okb_private.audit_versions(p_from,p_to) v cross join lateral (select v.kind,v.scope_id) r
  union all
  select d.deleted_at,'d:'||d.deletion_id::text,'record_deleted',d.scope_id,d.executor_actor_id,d.kind,d.reason,
   jsonb_build_object('record_id',d.record_id,'kind',d.kind,'deletion_id',d.deletion_id,'authorisation_id',d.authorisation_id,
    'accountable_human_id',d.accountable_human_id,'accountable_human_name',okb_private.actor_name(d.accountable_human_id),
    'approved_by_actor_id',z.issued_by_actor_id,'approved_by_name',okb_private.actor_name(z.issued_by_actor_id),'content_sha256',d.content_sha256)
  from okb.record_deletion d left join okb.authorisation z on z.authorisation_id=d.authorisation_id
  where d.deleted_at>=p_from and d.deleted_at<p_to
  union all
  select m.moved_at,'m:'||m.move_id::text,'record_moved',m.to_scope_id,m.executor_actor_id,
   coalesce(case when okb_private.can_read_record(m.record_id) then
    (select v.title from okb.record_version v where v.record_id=m.record_id order by v.change_no desc limit 1) end,m.kind),m.reason,
   jsonb_build_object('record_id',m.record_id,'kind',m.kind,'move_id',m.move_id,'request_id',m.request_id,
    'from_scope_id',m.from_scope_id,'from_scope_name',okb_private.scope_name(m.from_scope_id),
    'to_scope_id',m.to_scope_id,'to_scope_name',okb_private.scope_name(m.to_scope_id))
   ||case when a.authority_class='administrator' then jsonb_build_object('losing_access',m.losing_access,'gaining_access',m.gaining_access) else '{}'::jsonb end
  from okb.record_move m where m.moved_at>=p_from and m.moved_at<p_to
  union all
  select c.at,'c:'||lpad(c.event_id::text,19,'0'),case when c.field='owner_actor_id' then 'scope_handed_on' else 'scope_renamed' end,c.scope_id,c.changed_by_actor_id,
   case when c.field='owner_actor_id' then okb_private.actor_name(c.new_value::uuid) else c.new_value end,c.reason,
   jsonb_build_object('field',c.field,'old_value',c.old_value,'new_value',c.new_value)
   ||case when c.field='owner_actor_id' then jsonb_build_object('old_owner_name',okb_private.actor_name(c.old_value::uuid),
    'new_owner_name',okb_private.actor_name(c.new_value::uuid)) else '{}'::jsonb end
  from okb.scope_change c where c.at>=p_from and c.at<p_to
  union all
  select s.created_at,'o:'||s.scope_id::text,'scope_created',s.scope_id,s.created_by,s.display_name,coalesce(s.created_reason,'Made at setup'),
   jsonb_build_object('code',s.code,'description',s.description,'is_private',s.is_private,'owner_name',okb_private.actor_name(s.owner_actor_id))
  from okb.scope s where s.created_at>=p_from and s.created_at<p_to
  union all
  select x.at,'x:'||lpad(x.event_id::text,19,'0'),'scope_deleted',null::uuid,x.deleted_by_actor_id,x.display_name,x.reason,
   jsonb_build_object('deleted_scope_id',x.scope_id,'code',x.code,'is_private',x.is_private,
    'description',case when x.is_private and x.deleted_by_actor_id<>a.actor_id then null else x.description end,
    'grants_removed',case when x.is_private and x.deleted_by_actor_id<>a.actor_id then null else x.grants_removed end)
  from okb.scope_deletion x where x.at>=p_from and x.at<p_to
  union all
  select z.issued_at,'g:'||z.authorisation_id::text,case when z.mode='explicit_approval' then 'approval_given' else 'grant_issued' end,z.scope_id,z.issued_by_actor_id,
   okb_private.actor_name(z.executor_actor_id),z.reason,
   jsonb_build_object('authorisation_id',z.authorisation_id,'executor_actor_id',z.executor_actor_id,'allowed_actions',z.allowed_actions,
    'record_kinds',z.record_kinds,'record_id',z.record_id,'own_records',z.own_records,'expires_at',z.expires_at)
  from okb.authorisation z where z.issued_at>=p_from and z.issued_at<p_to
  union all
  select z.revoked_at,'r:'||z.authorisation_id::text,'grant_revoked',z.scope_id,z.revoked_by_actor_id,
   okb_private.actor_name(z.executor_actor_id),z.revocation_reason,
   jsonb_build_object('authorisation_id',z.authorisation_id,'executor_actor_id',z.executor_actor_id,'allowed_actions',z.allowed_actions,'record_kinds',z.record_kinds)
  from okb.authorisation z where z.revoked_at>=p_from and z.revoked_at<p_to
  union all
  select c.changed_at,'a:'||c.change_id::text,case when c.old_value is null then 'actor_created' else 'actor_changed' end,null::uuid,c.changed_by_actor_id,
   okb_private.actor_name(c.actor_id),null::text,
   jsonb_build_object('changed_actor_id',c.actor_id)||case when c.old_value is null then '{}'::jsonb
    else jsonb_build_object('field',c.field,'old_value',c.old_value,'new_value',c.new_value) end
  from okb.actor_change c where c.changed_at>=p_from and c.changed_at<p_to and (c.old_value is not null or c.field='actor_id')
  union all
  select f.at,'f:'||lpad(f.event_id::text,19,'0'),'file_'||f.event,f.scope_id,f.actor_id,f.name,null::text,
   jsonb_build_object('object_id',f.object_id,'previous_name',f.previous_name,'attributed_by',f.attributed_by,'login',f.login)
  from okb.file_event f where f.at>=p_from and f.at<p_to
  union all
  select s.at,'s:'||lpad(s.event_id::text,19,'0'),s.event,null::uuid,s.actor_id,okb_private.actor_name(s.actor_id),null::text,
   jsonb_build_object('session_id',s.session_id,'auth_user_id',s.auth_user_id,'user_agent',s.user_agent,'ip',s.ip)
  from okb.sign_in_event s where s.at>=p_from and s.at<p_to
  union all
  select n.at,'n:'||lpad(n.event_id::text,19,'0'),'change_refused',
   case when a.authority_class='administrator' or okb_private.can_see_scope(n.scope_id) or okb_private.scope_owner(n.scope_id)=a.actor_id then n.scope_id end,
   n.actor_id,n.problem,null::text,
   jsonb_build_object('function',n.function_name,'kind',n.kind,'record_id',n.record_id,'problem',n.problem,'auth_user_id',n.auth_user_id)
  from okb.refusal_event n where n.at>=p_from and n.at<p_to
  union all
  select t.at,'t:'||lpad(t.event_id::text,19,'0'),'access_template_changed',null::uuid,t.changed_by_actor_id,t.code,t.reason,
   jsonb_build_object('code',t.code,'old_grants',t.old_value->'grants','new_grants',t.new_value->'grants',
    'old_description',t.old_value->>'description','new_description',t.new_value->>'description',
    'old_authority_class',t.old_value->>'authority_class','new_authority_class',t.new_value->>'authority_class')
  from okb.access_template_change t where t.at>=p_from and t.at<p_to),
 keyed as (select e.*,(extract(epoch from e.at)*1000000)::bigint micros from events e),
 page as (select * from keyed where p_cursor is null or (micros,k)<(c_at,c_key) order by micros desc,k desc limit p_limit)
 select jsonb_build_object(
  'items',coalesce(jsonb_agg(jsonb_build_object('at',p.at,'event',p.event,'scope_id',p.scope_id,'scope_name',okb_private.scope_name(p.scope_id),
    'actor_id',p.actor_id,'actor_name',okb_private.actor_name(p.actor_id),'subject',p.subject,'reason',p.reason)||p.details order by p.micros desc,p.k desc),'[]'::jsonb),
  'next_cursor',case when count(*)=p_limit then (array_agg(p.micros::text||'/'||p.k order by p.micros,p.k))[1] end) into result
 from page p;
 return result;
end $$;
reset role;
revoke create on schema okb from okb_reader;
notify pgrst, 'reload schema';

-- ===================================================================

-- ===================================================================
-- 8v. Invitation codes.
-- ===================================================================
-- An administrator adds a person before they have a sign-in: the okb-invite hosted function makes their actor with
-- no Auth user, gives their grants, and keeps a one-time invitation code for their email, as its SHA-256 alone. The
-- okb-join hosted function takes the email, the code and the password the person chooses: it makes their Auth user
-- and links it to the actor, once. Both run as the postgres login, and no client role reads this table.
set role okb_owner;
create table if not exists okb_private.invitation (
 invitation_id uuid primary key default gen_random_uuid(),
 actor_id uuid not null references okb.actor(actor_id),
 email text not null check (email = lower(btrim(email)) and email ~ '^[^[:space:]@]+@[^[:space:]@]+[.][^[:space:]@]+$'),
 code_sha256 text not null check (code_sha256 ~ '^[0-9a-f]{64}$'),
 invited_by_actor_id uuid not null references okb.actor(actor_id),
 created_at timestamptz not null default clock_timestamp(),
 expires_at timestamptz not null,
 wrong_tries integer not null default 0 check (wrong_tries between 0 and 5),
 used_at timestamptz,
 replaced_at timestamptz,
 check (expires_at > created_at),
 check (used_at is null or replaced_at is null)
);
-- One open code per email: a new invitation replaces the unused one.
create unique index if not exists invitation_open_email_idx on okb_private.invitation(email) where used_at is null and replaced_at is null;
create index if not exists invitation_actor_idx on okb_private.invitation(actor_id);
alter table okb_private.invitation enable row level security;
revoke all on okb_private.invitation from public, anon, authenticated;
comment on table okb_private.invitation is 'One-time invitation codes, kept as their SHA-256 alone: okb-invite writes them and okb-join spends them.';

-- An invited person's actor, before they have a sign-in: a human, accountable to themselves, with no Auth user.
create or replace function okb_private.provision_invited_actor(p_approver_actor_id uuid, p_display_name text, p_authority_class text)
returns uuid language plpgsql security definer set search_path=pg_catalog as $$
declare id uuid:=gen_random_uuid(); previous_actor text;
begin
 if okb_private.request_auth_uid() is not null or not pg_has_role(session_user,'okb_owner','MEMBER') then
  raise exception 'Provisioning requires the administrator login without an Auth identity' using errcode='42501';
 end if;
 if p_approver_actor_id is null then raise exception 'Administrator approver required' using errcode='22023'; end if;
 previous_actor:=current_setting('okb.provisioning_actor',true);
 perform set_config('okb.provisioning_actor',p_approver_actor_id::text,true);
 insert into okb.actor(actor_id,auth_user_id,display_name,actor_kind,accountable_human_id,authority_class,requires_human_approval,enabled)
 values(id,null,p_display_name,'human',id,p_authority_class,false,true);
 perform set_config('okb.provisioning_actor',coalesce(previous_actor,''),true);
 return id;
exception when others then
 perform set_config('okb.provisioning_actor',coalesce(previous_actor,''),true);
 raise;
end $$;

-- Links an invited person's actor to the Auth user okb-join made for them, once, approved by the inviting administrator.
create or replace function okb_private.provision_actor_sign_in(p_approver_actor_id uuid, p_actor_id uuid, p_auth_user_id uuid)
returns void language plpgsql security definer set search_path=pg_catalog as $$
declare previous_actor text;
begin
 if okb_private.request_auth_uid() is not null or not pg_has_role(session_user,'okb_owner','MEMBER') then
  raise exception 'Provisioning requires the administrator login without an Auth identity' using errcode='42501';
 end if;
 if p_approver_actor_id is null then raise exception 'Administrator approver required' using errcode='22023'; end if;
 if p_auth_user_id is null then raise exception 'Auth user id required' using errcode='22023'; end if;
 previous_actor:=current_setting('okb.provisioning_actor',true);
 perform set_config('okb.provisioning_actor',p_approver_actor_id::text,true);
 update okb.actor set auth_user_id=p_auth_user_id where actor_id=p_actor_id and auth_user_id is null and enabled;
 if not found then raise exception 'The invited actor is unavailable or already has a sign-in' using errcode='22023'; end if;
 perform set_config('okb.provisioning_actor',coalesce(previous_actor,''),true);
exception when others then
 perform set_config('okb.provisioning_actor',coalesce(previous_actor,''),true);
 raise;
end $$;
revoke all on function okb_private.provision_invited_actor(uuid,text,text), okb_private.provision_actor_sign_in(uuid,uuid,uuid) from public, anon, authenticated;
grant execute on function okb_private.provision_invited_actor(uuid,text,text), okb_private.provision_actor_sign_in(uuid,uuid,uuid) to okb_owner;
reset role;

-- ===================================================================
-- 8w. A record named by its title, and a read's cutoff, found from the readable records as a set.
-- Upgrade 0005-set-based-lookups.
-- ===================================================================
grant create on schema okb_private to okb_identity;
set role okb_identity;
-- The highest change number among the records the current actor may read.
create or replace function okb_private.readable_cutoff() returns bigint
language sql stable security definer set search_path=pg_catalog as $$
 select coalesce(max(v.change_no),0) from okb.record_version v where v.record_id in (select okb_private.readable_records())
$$;

-- The record named by its id, or by the exact title of its latest version in any case, among every
-- record the current actor may read that is not deleted. A title is looked up among the readable
-- records whose titles hold its words.
create or replace function okb_private.named_record(p_record text) returns uuid
language plpgsql stable security definer set search_path=pg_catalog as $$
declare t text:=btrim(coalesce(p_record,'')); hits uuid[];
begin
 if t='' then raise exception 'Name a record by its id or its title' using errcode='22023'; end if;
 if t ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
  if not exists(select 1 from okb.record where record_id=t::uuid) or not okb_private.can_read_record(t::uuid) then
   raise exception 'Record unavailable: no record has the id %',t using errcode='42501';
  end if;
  return t::uuid;
 end if;
 select array_agg(r.record_id order by r.record_id) into hits from okb.record r
  cross join lateral (select v.title from okb.record_version v where v.record_id=r.record_id order by v.change_no desc limit 1) lv
  where r.record_id in (select okb_private.readable_records(null,null,t,null,null))
   and r.deleted_at is null and lower(btrim(lv.title))=lower(t);
 if cardinality(hits)=1 then return hits[1]; end if;
 if hits is null then raise exception 'Record unavailable: no record has the title "%"',t using errcode='42501'; end if;
 raise exception 'More than one record has the title "%": %',t,
  (select string_agg(format('%s (%s, id %s)',t,s.display_name,r.record_id),'; ' order by r.record_id)
   from okb.record r join okb.scope s using(scope_id) where r.record_id=any(hits)) using errcode='22023';
end $$;
reset role;
revoke create on schema okb_private from okb_identity;
revoke all on function okb_private.readable_cutoff() from public, anon, authenticated;
grant execute on function okb_private.readable_cutoff() to okb_owner, okb_writer, okb_reader;

grant create on schema okb_private to okb_reader;
set role okb_reader;
create or replace function okb_private.read_cutoff(p_cutoff bigint) returns bigint
language plpgsql stable set search_path=pg_catalog as $$
declare m bigint;
begin
 perform okb_private.read_actor();
 m:=okb_private.readable_cutoff();
 if p_cutoff is not null and (p_cutoff<0 or p_cutoff>m) then raise exception 'Cutoff outside accessible history' using errcode='22023'; end if;
 return coalesce(p_cutoff,m);
end $$;
reset role;
revoke create on schema okb_private from okb_reader;

-- Row-level security reads the person's grants a fixed number of times, however many records OKB
-- holds, and matches each record's scope, kind and creator against them. A version, a deletion and
-- a link are visible when their records are, and a link joins two records in one scope.
set role okb_owner;
alter policy record_writer_read on okb.record using (exists(select 1 from okb_private.read_grants() g
 where g.scope_id=record.scope_id and (g.record_kinds is null or record.kind=any(g.record_kinds))
 and (g.record_id is null or g.record_id=record.record_id)
 and (not g.own_records or okb_private.is_own_record(g.actor_id,record.record_id))));
alter policy record_reader_read on okb.record using (exists(select 1 from okb_private.read_grants() g
 where g.scope_id=record.scope_id and (g.record_kinds is null or record.kind=any(g.record_kinds))
 and (g.record_id is null or g.record_id=record.record_id)
 and (not g.own_records or okb_private.is_own_record(g.actor_id,record.record_id))));
alter policy version_writer_read on okb.record_version using (exists(select 1 from okb.record r where r.record_id=record_version.record_id));
alter policy version_reader_read on okb.record_version using (exists(select 1 from okb.record r where r.record_id=record_version.record_id));
alter policy deletion_reader_read on okb.record_deletion using (exists(select 1 from okb.record r where r.record_id=record_deletion.record_id));
alter policy link_writer_read on okb.version_link using (exists(select 1 from okb.record_version sv join okb.record sr on sr.record_id=sv.record_id
 join okb.record_version tv on tv.version_id=version_link.target_version_id join okb.record tr on tr.record_id=tv.record_id
 where sv.version_id=version_link.source_version_id and sr.scope_id=tr.scope_id));
alter policy link_reader_read on okb.version_link using (exists(select 1 from okb.record_version sv join okb.record sr on sr.record_id=sv.record_id
 join okb.record_version tv on tv.version_id=version_link.target_version_id join okb.record tr on tr.record_id=tv.record_id
 where sv.version_id=version_link.source_version_id and sr.scope_id=tr.scope_id));
alter policy link_writer_insert on okb.version_link with check (exists(select 1 from okb.record_version sv join okb.record sr on sr.record_id=sv.record_id
 join okb.record_version tv on tv.version_id=version_link.target_version_id join okb.record tr on tr.record_id=tv.record_id
 where sv.version_id=version_link.source_version_id and sr.scope_id=tr.scope_id));
reset role;

-- ===================================================================
-- 9. The upgrades this build already contains, so a new project has none pending.
-- ===================================================================
-- ===================================================================
-- 8x. A second factor at sign-in, for administrators.
-- ===================================================================
-- One setting: off or administrators. Under administrators, a call signed in with a password alone is refused to each
-- actor whose authority class is administrator: request_auth_uid() gives no caller for it, so each OKB function, Storage
-- policy and file search policy refuses it. Every other actor, Big Puffin's included, keeps its password sign-in. The
-- level of a sign-in is the access token's aal claim: aal2 once the sign-in gave a code from an authenticator app.
set role okb_owner;
create table if not exists okb_private.sign_in_setting (
 only_row boolean primary key default true check (only_row),
 second_factor text not null default 'off' check (second_factor in ('off','administrators')),
 changed_at timestamptz not null default clock_timestamp()
);
insert into okb_private.sign_in_setting(second_factor) values('off') on conflict (only_row) do nothing;
revoke all on okb_private.sign_in_setting from public, anon, authenticated;
grant select, update on okb_private.sign_in_setting to okb_writer;

-- Each change of the setting: its old and new value, the reason, the administrator and the time. Append-only.
create table if not exists okb.sign_in_setting_change (
 event_id bigint generated always as identity primary key,
 at timestamptz not null default clock_timestamp(),
 old_value text not null check (old_value in ('off','administrators')),
 new_value text not null check (new_value in ('off','administrators')),
 reason text not null check (length(btrim(reason)) between 1 and 4000),
 changed_by_actor_id uuid not null references okb.actor(actor_id)
);
create index if not exists sign_in_setting_change_time_idx on okb.sign_in_setting_change(at desc);
create index if not exists sign_in_setting_change_actor_idx on okb.sign_in_setting_change(changed_by_actor_id);
alter table okb.sign_in_setting_change enable row level security;
revoke all on okb.sign_in_setting_change from public, anon, authenticated;
grant select on okb.sign_in_setting_change to okb_writer, okb_reader;
grant insert on okb.sign_in_setting_change to okb_writer;
drop policy if exists sign_in_setting_change_internal on okb.sign_in_setting_change;
create policy sign_in_setting_change_internal on okb.sign_in_setting_change for all to okb_writer using (true) with check (true);
drop policy if exists sign_in_setting_change_reader_read on okb.sign_in_setting_change;
create policy sign_in_setting_change_reader_read on okb.sign_in_setting_change for select to okb_reader using (true);

create or replace function okb_private.guard_sign_in_setting_change()
returns trigger language plpgsql set search_path=pg_catalog as $$
begin
 raise exception 'The second factor log is append-only' using errcode='23514';
end $$;
revoke all on function okb_private.guard_sign_in_setting_change() from public, anon, authenticated;
drop trigger if exists sign_in_setting_change_immutable on okb.sign_in_setting_change;
create trigger sign_in_setting_change_immutable before update or delete on okb.sign_in_setting_change
 for each row execute function okb_private.guard_sign_in_setting_change();
drop trigger if exists sign_in_setting_change_no_truncate on okb.sign_in_setting_change;
create trigger sign_in_setting_change_no_truncate before truncate on okb.sign_in_setting_change
 for each statement execute function okb_private.guard_sign_in_setting_change();
reset role;

-- Owned by the postgres login, as request_auth_uid() is. The level of the caller's sign-in: aal2 or aal1.
create or replace function okb_private.request_aal()
returns text language sql stable security definer set search_path=pg_catalog
as $$ select case when auth.jwt()->>'aal'='aal2' then 'aal2' else 'aal1' end $$;

-- True when the setting covers the Auth user and the sign-in's level is not aal2.
create or replace function okb_private.second_factor_missing(p_auth_user_id uuid, p_aal text)
returns boolean language sql stable security definer set search_path=pg_catalog
as $$
 select p_auth_user_id is not null and p_aal is distinct from 'aal2' and exists(
  select 1 from okb_private.sign_in_setting s where s.second_factor='administrators'
   and exists(select 1 from okb.actor a where a.auth_user_id=p_auth_user_id and a.authority_class='administrator'))
$$;

-- The caller's Auth user, or null for a sign-in the setting refuses.
create or replace function okb_private.request_auth_uid()
returns uuid language sql stable security definer set search_path=pg_catalog
as $$ select case when okb_private.second_factor_missing(auth.uid(), okb_private.request_aal()) then null else auth.uid() end $$;

revoke all on function okb_private.request_aal(), okb_private.second_factor_missing(uuid,text), okb_private.request_auth_uid() from public, anon, authenticated;
grant execute on function okb_private.request_aal(), okb_private.request_auth_uid() to okb_owner, okb_identity, okb_writer, okb_reader;

-- Sets the second factor. Only a person who is an administrator sets it, with a reason. Turning it on needs the
-- administrator's own sign-in to carry a code, so an administrator with no authenticator app leaves it off.
grant create on schema okb_private to okb_writer;
set role okb_writer;
create or replace function okb_private.set_second_factor(p_value text, p_reason text) returns jsonb
language plpgsql security definer set search_path=pg_catalog set "TimeZone" to 'UTC' as $$
declare a okb.actor; was text; at_ timestamptz:=clock_timestamp();
begin
 a:=okb_private.current_actor();
 if a.actor_kind<>'human' or a.authority_class<>'administrator' then
  raise exception 'Only a person who is an administrator sets the second factor' using errcode='42501';
 end if;
 if p_value is null or p_value not in ('off','administrators') then
  raise exception 'The second factor is off or administrators, as p_value' using errcode='22023';
 end if;
 if p_reason is null or btrim(p_reason)='' then raise exception 'Give the reason for the change, as p_reason' using errcode='22023'; end if;
 if length(btrim(p_reason))>4000 then raise exception 'A reason is at most 4000 characters' using errcode='22023'; end if;
 if p_value<>'off' and okb_private.request_aal()<>'aal2' then
  raise exception 'Sign in with a code from your authenticator app, then set the second factor' using errcode='22023';
 end if;
 select s.second_factor into was from okb_private.sign_in_setting s for update;
 if was=p_value then raise exception 'The second factor is already %',p_value using errcode='22023'; end if;
 update okb_private.sign_in_setting set second_factor=p_value, changed_at=at_;
 insert into okb.sign_in_setting_change(at,old_value,new_value,reason,changed_by_actor_id) values(at_,was,p_value,btrim(p_reason),a.actor_id);
 return jsonb_build_object('second_factor',p_value,'was',was,'changed_at',at_);
end $$;
reset role;
revoke create on schema okb_private from okb_writer;
revoke all on function okb_private.set_second_factor(text,text) from public, anon, authenticated;

grant create on schema okb to okb_writer;
set role okb_writer;
create or replace function okb.okb_set_second_factor(p_value text, p_reason text) returns jsonb
language plpgsql security definer set search_path=pg_catalog set "TimeZone" to 'UTC' as $$
declare m text; c text;
begin
 return okb_private.set_second_factor(p_value,p_reason);
exception when insufficient_privilege then
 get stacked diagnostics m=message_text, c=pg_exception_context;
 if split_part(c,E'\n',1) not like '%at RAISE' then raise; end if;
 return okb_private.log_refusal('okb_set_second_factor',m,null,null,null);
end $$;
reset role;
revoke create on schema okb from okb_writer;
revoke all on function okb.okb_set_second_factor(text,text) from public, anon;
grant execute on function okb.okb_set_second_factor(text,text) to authenticated;

-- The audit log, with each change of the second factor, as second_factor_set, to administrators.
grant create on schema okb to okb_reader;
set role okb_reader;
-- What happened from p_from until p_to, newest first, as far as the caller may read. Each item
-- names its time, event, scope, actor and subject, with the ids that lead to the full entry. A
-- private scope's handing on is scope_handed_on, and an administrator sees no description of a
-- deleted private scope, nor its grants, unless they deleted it. A refused change is change_refused,
-- for the refused actor, an administrator, and a private scope's owner, with the scope only for a
-- reader who can see it. A change to an access template is access_template_changed. A scope's making
-- is scope_created, with the reason it was added. A change of the second factor is second_factor_set,
-- for administrators.
create or replace function okb.okb_get_audit(p_from timestamptz, p_to timestamptz, p_cursor text default null, p_limit integer default 100)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog as $$
declare a okb.actor; c_at bigint; c_key text; result jsonb;
begin
 a:=okb_private.read_actor();
 if p_limit is null or p_limit not between 1 and 100 then raise exception 'Limit must be 1 through 100' using errcode='22023'; end if;
 if p_from is null or p_to is null or p_from>=p_to then raise exception 'A period needs a start before its end' using errcode='22023'; end if;
 if p_cursor is not null then
  if p_cursor !~ '^[0-9]+/[a-z]:[0-9a-f-]+$' then raise exception 'Invalid audit cursor' using errcode='22023'; end if;
  c_at:=split_part(p_cursor,'/',1)::bigint; c_key:=split_part(p_cursor,'/',2);
 end if;
 with events as (
  select v.recorded_at at,'v:'||v.version_id::text k,'record_saved' event,r.scope_id,v.executor_actor_id actor_id,v.title subject,v.change_reason reason,
   jsonb_build_object('record_id',v.record_id,'kind',r.kind,'version_id',v.version_id,'version_number',v.version_number,
    'authorisation_id',v.authorisation_id,'accountable_human_id',v.accountable_human_id,'accountable_human_name',okb_private.actor_name(v.accountable_human_id)) details
  from okb_private.audit_versions(p_from,p_to) v cross join lateral (select v.kind,v.scope_id) r
  union all
  select d.deleted_at,'d:'||d.deletion_id::text,'record_deleted',d.scope_id,d.executor_actor_id,d.kind,d.reason,
   jsonb_build_object('record_id',d.record_id,'kind',d.kind,'deletion_id',d.deletion_id,'authorisation_id',d.authorisation_id,
    'accountable_human_id',d.accountable_human_id,'accountable_human_name',okb_private.actor_name(d.accountable_human_id),
    'approved_by_actor_id',z.issued_by_actor_id,'approved_by_name',okb_private.actor_name(z.issued_by_actor_id),'content_sha256',d.content_sha256)
  from okb.record_deletion d left join okb.authorisation z on z.authorisation_id=d.authorisation_id
  where d.deleted_at>=p_from and d.deleted_at<p_to
  union all
  select m.moved_at,'m:'||m.move_id::text,'record_moved',m.to_scope_id,m.executor_actor_id,
   coalesce(case when okb_private.can_read_record(m.record_id) then
    (select v.title from okb.record_version v where v.record_id=m.record_id order by v.change_no desc limit 1) end,m.kind),m.reason,
   jsonb_build_object('record_id',m.record_id,'kind',m.kind,'move_id',m.move_id,'request_id',m.request_id,
    'from_scope_id',m.from_scope_id,'from_scope_name',okb_private.scope_name(m.from_scope_id),
    'to_scope_id',m.to_scope_id,'to_scope_name',okb_private.scope_name(m.to_scope_id))
   ||case when a.authority_class='administrator' then jsonb_build_object('losing_access',m.losing_access,'gaining_access',m.gaining_access) else '{}'::jsonb end
  from okb.record_move m where m.moved_at>=p_from and m.moved_at<p_to
  union all
  select c.at,'c:'||lpad(c.event_id::text,19,'0'),case when c.field='owner_actor_id' then 'scope_handed_on' else 'scope_renamed' end,c.scope_id,c.changed_by_actor_id,
   case when c.field='owner_actor_id' then okb_private.actor_name(c.new_value::uuid) else c.new_value end,c.reason,
   jsonb_build_object('field',c.field,'old_value',c.old_value,'new_value',c.new_value)
   ||case when c.field='owner_actor_id' then jsonb_build_object('old_owner_name',okb_private.actor_name(c.old_value::uuid),
    'new_owner_name',okb_private.actor_name(c.new_value::uuid)) else '{}'::jsonb end
  from okb.scope_change c where c.at>=p_from and c.at<p_to
  union all
  select s.created_at,'o:'||s.scope_id::text,'scope_created',s.scope_id,s.created_by,s.display_name,coalesce(s.created_reason,'Made at setup'),
   jsonb_build_object('code',s.code,'description',s.description,'is_private',s.is_private,'owner_name',okb_private.actor_name(s.owner_actor_id))
  from okb.scope s where s.created_at>=p_from and s.created_at<p_to
  union all
  select x.at,'x:'||lpad(x.event_id::text,19,'0'),'scope_deleted',null::uuid,x.deleted_by_actor_id,x.display_name,x.reason,
   jsonb_build_object('deleted_scope_id',x.scope_id,'code',x.code,'is_private',x.is_private,
    'description',case when x.is_private and x.deleted_by_actor_id<>a.actor_id then null else x.description end,
    'grants_removed',case when x.is_private and x.deleted_by_actor_id<>a.actor_id then null else x.grants_removed end)
  from okb.scope_deletion x where x.at>=p_from and x.at<p_to
  union all
  select z.issued_at,'g:'||z.authorisation_id::text,case when z.mode='explicit_approval' then 'approval_given' else 'grant_issued' end,z.scope_id,z.issued_by_actor_id,
   okb_private.actor_name(z.executor_actor_id),z.reason,
   jsonb_build_object('authorisation_id',z.authorisation_id,'executor_actor_id',z.executor_actor_id,'allowed_actions',z.allowed_actions,
    'record_kinds',z.record_kinds,'record_id',z.record_id,'own_records',z.own_records,'expires_at',z.expires_at)
  from okb.authorisation z where z.issued_at>=p_from and z.issued_at<p_to
  union all
  select z.revoked_at,'r:'||z.authorisation_id::text,'grant_revoked',z.scope_id,z.revoked_by_actor_id,
   okb_private.actor_name(z.executor_actor_id),z.revocation_reason,
   jsonb_build_object('authorisation_id',z.authorisation_id,'executor_actor_id',z.executor_actor_id,'allowed_actions',z.allowed_actions,'record_kinds',z.record_kinds)
  from okb.authorisation z where z.revoked_at>=p_from and z.revoked_at<p_to
  union all
  select c.changed_at,'a:'||c.change_id::text,case when c.old_value is null then 'actor_created' else 'actor_changed' end,null::uuid,c.changed_by_actor_id,
   okb_private.actor_name(c.actor_id),null::text,
   jsonb_build_object('changed_actor_id',c.actor_id)||case when c.old_value is null then '{}'::jsonb
    else jsonb_build_object('field',c.field,'old_value',c.old_value,'new_value',c.new_value) end
  from okb.actor_change c where c.changed_at>=p_from and c.changed_at<p_to and (c.old_value is not null or c.field='actor_id')
  union all
  select f.at,'f:'||lpad(f.event_id::text,19,'0'),'file_'||f.event,f.scope_id,f.actor_id,f.name,null::text,
   jsonb_build_object('object_id',f.object_id,'previous_name',f.previous_name,'attributed_by',f.attributed_by,'login',f.login)
  from okb.file_event f where f.at>=p_from and f.at<p_to
  union all
  select s.at,'s:'||lpad(s.event_id::text,19,'0'),s.event,null::uuid,s.actor_id,okb_private.actor_name(s.actor_id),null::text,
   jsonb_build_object('session_id',s.session_id,'auth_user_id',s.auth_user_id,'user_agent',s.user_agent,'ip',s.ip)
  from okb.sign_in_event s where s.at>=p_from and s.at<p_to
  union all
  select n.at,'n:'||lpad(n.event_id::text,19,'0'),'change_refused',
   case when a.authority_class='administrator' or okb_private.can_see_scope(n.scope_id) or okb_private.scope_owner(n.scope_id)=a.actor_id then n.scope_id end,
   n.actor_id,n.problem,null::text,
   jsonb_build_object('function',n.function_name,'kind',n.kind,'record_id',n.record_id,'problem',n.problem,'auth_user_id',n.auth_user_id)
  from okb.refusal_event n where n.at>=p_from and n.at<p_to
  union all
  select t.at,'t:'||lpad(t.event_id::text,19,'0'),'access_template_changed',null::uuid,t.changed_by_actor_id,t.code,t.reason,
   jsonb_build_object('code',t.code,'old_grants',t.old_value->'grants','new_grants',t.new_value->'grants',
    'old_description',t.old_value->>'description','new_description',t.new_value->>'description',
    'old_authority_class',t.old_value->>'authority_class','new_authority_class',t.new_value->>'authority_class')
  from okb.access_template_change t where t.at>=p_from and t.at<p_to
  union all
  select q2.at,'h:'||lpad(q2.event_id::text,19,'0'),'second_factor_set',null::uuid,q2.changed_by_actor_id,q2.new_value,q2.reason,
   jsonb_build_object('old_value',q2.old_value,'new_value',q2.new_value)
  from okb.sign_in_setting_change q2 where q2.at>=p_from and q2.at<p_to and a.authority_class='administrator'),
 keyed as (select e.*,(extract(epoch from e.at)*1000000)::bigint micros from events e),
 page as (select * from keyed where p_cursor is null or (micros,k)<(c_at,c_key) order by micros desc,k desc limit p_limit)
 select jsonb_build_object(
  'items',coalesce(jsonb_agg(jsonb_build_object('at',p.at,'event',p.event,'scope_id',p.scope_id,'scope_name',okb_private.scope_name(p.scope_id),
    'actor_id',p.actor_id,'actor_name',okb_private.actor_name(p.actor_id),'subject',p.subject,'reason',p.reason)||p.details order by p.micros desc,p.k desc),'[]'::jsonb),
  'next_cursor',case when count(*)=p_limit then (array_agg(p.micros::text||'/'||p.k order by p.micros,p.k))[1] end) into result
 from page p;
 return result;
end $$;
reset role;
revoke create on schema okb from okb_reader;
notify pgrst, 'reload schema';

-- ===================================================================

-- ===================================================================
-- 8y. The graph reader, off until the business adds its own Anthropic API key.
-- ===================================================================
-- The hosted function graph-reader reads each waiting part of the business's files with Claude, through Anthropic's
-- Message Batches API, every 15 minutes, and saves what it finds as the part's entities and relations, in the name of
-- Graph reader, an application actor with no sign-in. It is off until an administrator keeps the business's own
-- Anthropic API key in the Vault with graph-reader's set_key, so the business decides what goes to Claude, and pays
-- for it. Until then, and in the scopes it leaves out, a person's agent reads parts in the person's own Claude
-- subscription, as before. It reads no private scope's files, no sessions scope's, no Administration file, no
-- Guides file and no plugin scope's. Each entity's type is one of the glossary's classes and each relation one of its
-- relationships; a finding that fits none is dropped and kept with its reason. okb_get_graph_reader says whether it
-- is on and which scopes it reads, and okb_get_file_parts gives a file's parts, for a person to correct one. The
-- audit log gives each batch to administrators.
-- Owned by the postgres login, which owns file search and reads the Vault.

-- Graph reader's actor id, or null before its first save.
create or replace function okb_private.graph_reader_id() returns uuid
language sql stable set search_path=pg_catalog as $$
 select x.actor_id from okb.actor x
 where x.actor_kind='application' and x.auth_user_id is null and x.display_name='Graph reader' order by x.actor_id limit 1
$$;

-- Graph reader's actor id, made the first time, accountable to the first enabled administrator, who approves it.
create or replace function okb_private.graph_reader() returns uuid
language plpgsql volatile set search_path=pg_catalog as $$
declare id uuid:=okb_private.graph_reader_id(); admin uuid; previous text;
begin
 if id is not null then return id; end if;
 perform pg_advisory_xact_lock(hashtextextended('okb_private.graph_reader',19483));
 id:=okb_private.graph_reader_id();
 if id is not null then return id; end if;
 select x.actor_id into admin from okb.actor x
 where x.actor_kind='human' and x.authority_class='administrator' and x.enabled order by x.actor_id limit 1;
 if admin is null then raise exception 'OKB has no administrator yet' using errcode='55000'; end if;
 previous:=current_setting('okb.provisioning_actor',true);
 perform set_config('okb.provisioning_actor',admin::text,true);
 insert into okb.actor(display_name,actor_kind,accountable_human_id,authority_class,requires_human_approval,enabled)
 values('Graph reader','application',admin,'restricted',false,true) returning actor_id into id;
 perform set_config('okb.provisioning_actor',coalesce(previous,''),true);
 return id;
end $$;

-- The scopes whose files graph-reader reads, by their buckets' names: every enabled scope except private scopes,
-- sessions scopes, the Administration and Guides scopes, the Plugins scope and each workflow plugin's scope.
create or replace function okb_private.graph_reader_buckets() returns text[]
language sql stable set search_path=pg_catalog as $$
 select coalesce(array_agg(s.code order by s.code),'{}') from okb.scope s
 where s.enabled and not s.is_private and s.code not in ('administration','guides','plugins')
  and s.code not like 'sessions\_%' and s.code not like 'plugins\_%'
$$;

-- True once an administrator has kept the business's Anthropic API key in the Vault with graph-reader's set_key.
create or replace function okb_private.graph_reader_on() returns boolean
language sql stable security definer set search_path=pg_catalog as $$
 select exists(select 1 from vault.decrypted_secrets where name='anthropic_api_key' and coalesce(decrypted_secret,'')<>'')
$$;

-- A read's entities and relations fitted to the glossary, as okb_save_extraction holds a person's: each entity's type
-- is a class, written as the glossary writes it, and each relation names a relationship from an entity of its from
-- class to one of its to class, with the relationship's name among its keywords. A finding that fits none is dropped,
-- with its reason, in place of refusing the part. Lists that are not lists are given back as they came.
create or replace function okb_private.fit_glossary(p_entities jsonb, p_relations jsonb) returns jsonb
language plpgsql stable set search_path=pg_catalog as $$
declare x jsonb; cls text; rel okb.glossary_term; types jsonb:='{}'::jsonb; src text; tgt text;
 ents jsonb:='[]'::jsonb; rels jsonb:='[]'::jsonb; dropped jsonb:='[]'::jsonb;
begin
 if jsonb_typeof(coalesce(p_entities,'null'))<>'array' or jsonb_typeof(coalesce(p_relations,'null'))<>'array' then
  return jsonb_build_object('entities',p_entities,'relations',p_relations,'dropped','[]'::jsonb);
 end if;
 for x in select value from jsonb_array_elements(p_entities) loop
  cls:=(select g.term from okb.glossary_term g where g.kind='class' and lower(g.term)=lower(btrim(coalesce(x->>'type',''))));
  if cls is null then
   dropped:=dropped||jsonb_build_array(jsonb_build_object('reason','An entity''s type is not a class in the glossary','item',x));
   continue;
  end if;
  ents:=ents||jsonb_build_array(x||jsonb_build_object('type',cls));
  -- A name given twice keeps its first class, as file search's trim keeps its first entity.
  if not types ? file_search.graph_key(x->>'name') then types:=types||jsonb_build_object(file_search.graph_key(x->>'name'),cls); end if;
 end loop;
 for x in select value from jsonb_array_elements(p_relations) loop
  select g.* into rel from okb.glossary_term g where g.kind='relationship' and lower(g.term)=lower(btrim(coalesce(x->>'relationship','')));
  if rel.term is null then
   dropped:=dropped||jsonb_build_array(jsonb_build_object('reason','A relation names no relationship in the glossary','item',x));
   continue;
  end if;
  src:=types->>file_search.graph_key(x->>'source'); tgt:=types->>file_search.graph_key(x->>'target');
  if src is not null and tgt is not null and (src<>rel.from_class or tgt<>rel.to_class) then
   dropped:=dropped||jsonb_build_array(jsonb_build_object('reason','A relation''s ends are not the classes its relationship joins','item',x));
   continue;
  end if;
  rels:=rels||jsonb_build_array(x||jsonb_build_object('keywords',jsonb_build_array(rel.term)||case jsonb_typeof(x->'keywords') when 'array' then x->'keywords' else '[]'::jsonb end));
 end loop;
 return jsonb_build_object('entities',ents,'relations',rels,'dropped',dropped);
end $$;

-- Closes graph-reader's open batch with its results, each read fitted to the glossary, saved under Graph reader.
create or replace function okb_private.save_graph_batch(p_batch uuid, p_results jsonb, p_usage jsonb) returns jsonb
language plpgsql volatile set search_path=pg_catalog as $$
declare r jsonb; f jsonb; fitted jsonb:='[]'::jsonb;
begin
 if jsonb_typeof(coalesce(p_results,'null'))<>'array' then raise exception 'The results are a list' using errcode='22023'; end if;
 for r in select value from jsonb_array_elements(p_results) loop
  if r ? 'entities' then
   f:=okb_private.fit_glossary(r->'entities',r->'relations');
   r:=r||jsonb_build_object('entities',f->'entities','relations',f->'relations','dropped',f->'dropped');
  end if;
  fitted:=fitted||jsonb_build_array(r);
 end loop;
 return file_search.close_graph_batch(p_batch,fitted,p_usage,okb_private.graph_reader(),'Graph reader');
end $$;

-- Called every 15 minutes by the schedule schedule.sql sets up. Calls graph-reader while a batch is open, or, once
-- the business's key is in the Vault and its glossary has a class, while a part waits and the month's cost is
-- under the cap.
create or replace function okb_private.graph_reader_dispatch() returns boolean
language plpgsql volatile set search_path=pg_catalog as $$
declare address text; secret text;
begin
 if to_regprocedure('file_search.graph_has_work(text[])') is null then return false; end if;
 if not okb_private.graph_reader_on() then return false; end if;
 if not exists(select 1 from file_search.graph_batch where closed_at is null)
    and not exists(select 1 from okb.glossary_term where kind='class') then return false; end if;
 select decrypted_secret into address from vault.decrypted_secrets where name='file_search_project_url';
 select decrypted_secret into secret from vault.decrypted_secrets where name='graph_reader_secret';
 if address is null or secret is null then
  raise exception 'The project address or the graph reader secret is missing from Vault: run schedule.sql' using errcode='55000';
 end if;
 if not file_search.graph_has_work(okb_private.graph_reader_buckets()) then return false; end if;
 perform net.http_post(url:=address||'/functions/v1/graph-reader', body:='{}'::jsonb,
  headers:=jsonb_build_object('Content-Type','application/json','Authorization','Bearer '||secret), timeout_milliseconds:=150000);
 return true;
end $$;

-- Each batch graph-reader sent, and each it closed, with its drops by reason, for the audit log.
create or replace function okb_private.graph_batch_events(p_from timestamptz, p_to timestamptz)
returns table(at timestamptz, k text, event text, actor_id uuid, subject text, details jsonb)
language plpgsql stable security definer set search_path=pg_catalog as $$
begin
 if to_regclass('file_search.graph_batch') is null then return; end if;
 return query execute $q$
  select b.sent_at,'b:'||b.batch_id::text,'graph_batch_sent',okb_private.graph_reader_id(),
   format('%s parts sent to Claude',cardinality(b.chunks)),
   jsonb_build_object('batch_id',b.batch_id,'api_batch_id',b.api_batch_id,'model',b.model,'parts',cardinality(b.chunks))
  from file_search.graph_batch b where b.sent_at>=$1 and b.sent_at<$2
  union all
  select b.closed_at,'e:'||b.batch_id::text,'graph_batch_saved',okb_private.graph_reader_id(),
   format('%s parts saved, %s failed, %s findings dropped',b.saved,b.failed,b.dropped),
   jsonb_build_object('batch_id',b.batch_id,'api_batch_id',b.api_batch_id,'model',b.model,'parts',cardinality(b.chunks),
    'saved',b.saved,'failed',b.failed,'retried',b.retried,'input_tokens',b.input_tokens,'cache_write_tokens',b.cache_write_tokens,
    'cache_read_tokens',b.cache_read_tokens,'output_tokens',b.output_tokens,'cost_usd',b.cost_usd,'problem',b.problem,'dropped',b.dropped,
    'drops',coalesce((select jsonb_object_agg(r.reason,r.n) from (select d.reason,count(*)::int as n from file_search.graph_drop d
     where d.batch_id=b.batch_id group by d.reason) r),'{}'::jsonb))
  from file_search.graph_batch b where b.closed_at>=$1 and b.closed_at<$2 and b.sent_at is not null$q$ using p_from,p_to;
end $$;

revoke all on function okb_private.graph_reader_id(), okb_private.graph_reader(), okb_private.graph_reader_buckets(),
 okb_private.graph_reader_on(), okb_private.fit_glossary(jsonb,jsonb), okb_private.save_graph_batch(uuid,jsonb,jsonb),
 okb_private.graph_reader_dispatch(), okb_private.graph_batch_events(timestamptz,timestamptz) from public, anon, authenticated;
grant execute on function okb_private.graph_reader_id() to okb_writer, okb_reader;
grant execute on function okb_private.graph_batch_events(timestamptz,timestamptz) to okb_reader;

-- Whether graph-reader is on, the scopes it reads, and, for an administrator, the month's cost and its cap. An agent
-- reads a part itself only where it is off, or the scope is not one it reads. waiting_for_classes is true while the key
-- is kept and the glossary has no class: graph_reader_dispatch then sends no new batch, so no part is read until a
-- class is saved.
create or replace function okb.okb_get_graph_reader() returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare a okb.actor; result jsonb; cost jsonb; is_on boolean:=okb_private.graph_reader_on();
begin
 a:=okb_private.read_actor();
 result:=jsonb_build_object('on',is_on,
  'waiting_for_classes',is_on and not exists(select 1 from okb.glossary_term g where g.kind='class'),
  'scopes',(select coalesce(jsonb_agg(s.code order by s.code),'[]'::jsonb) from unnest(okb_private.graph_reader_buckets()) s(code)
   where s.code in (select okb_storage.usable_buckets('read'))));
 if a.authority_class='administrator' and to_regclass('file_search.graph_settings') is not null then
  execute 'select jsonb_build_object(''month_cost_usd'',file_search.graph_month_cost(),''monthly_cap_usd'',s.monthly_cap_usd) from file_search.graph_settings s'
   into strict cost;
  result:=result||cost;
 end if;
 return result;
end $$;
revoke all on function okb.okb_get_graph_reader() from public, anon;
grant execute on function okb.okb_get_graph_reader() to authenticated;

-- Each part of a file in a scope, from p_from on, with its text and where its graph stands: read, with who saved it;
-- failed, with the reason; in a batch; or waiting. Needs read in the scope. A person reads a part's text and chunk_id
-- here to correct its graph with okb_save_extraction.
create or replace function okb.okb_get_file_parts(p_scope text, p_file text, p_from integer default 0, p_limit integer default 20) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare sc okb.scope;
begin
 perform okb_private.read_actor();
 begin
  sc:=okb_private.named_scope(p_scope);
 exception when insufficient_privilege then sc:=null;
 end;
 if sc.code is null or sc.code not in (select okb_storage.usable_buckets('read')) then
  raise exception 'Scope unavailable: no scope has the id, code or name "%"',p_scope using errcode='42501';
 end if;
 if to_regprocedure('file_search.file_parts(text,text,integer,integer)') is null then
  raise exception 'File search''s graph reader is not set up yet: ask Big Puffin to apply file search''s upgrade 0003-graph-reader' using errcode='55000';
 end if;
 return jsonb_build_object('scope',sc.display_name,'code',sc.code)||file_search.file_parts(sc.code,p_file,p_from,p_limit);
end $$;
revoke all on function okb.okb_get_file_parts(text,text,integer,integer) from public, anon;
grant execute on function okb.okb_get_file_parts(text,text,integer,integer) to authenticated;

-- okb_save_extraction, as section 8p holds it, with Graph reader's save replaceable by a person with read and create.
-- Saves the entities and relations the caller's agent read in one chunk, once. Needs read and
-- create in the chunk's scope. Each entity's type is a glossary class, named in any case, and is
-- saved as the glossary names it. Each relation names a glossary relationship, as relationship,
-- from an entity of its from class to one of its to class, and keeps the relationship's name among
-- its keywords. Each entity merges by its normalised name and type, and the save names the caller
-- as the actor who saved it. With p_replace, the actor who saved the chunk's extraction, or an
-- administrator, replaces it, and a person with read and create in the scope replaces Graph reader's.
create or replace function okb.okb_save_extraction(p_chunk uuid, p_entities jsonb, p_relations jsonb default '[]', p_replace boolean default false) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare a okb.actor; b text; saver uuid; x jsonb; cls text; rel okb.glossary_term; types jsonb:='{}'::jsonb;
 ents jsonb:='[]'::jsonb; rels jsonb:='[]'::jsonb; src text; tgt text;
begin
 a:=okb_private.current_actor();
 if to_regprocedure('file_search.save_extraction(uuid,jsonb,jsonb,uuid,text,boolean)') is null then
  raise exception 'File search''s graph is not set up yet: ask the administrator to run file-search.sql' using errcode='55000';
 end if;
 select v.bucket_id into b from file_search.chunk c join file_search.file_version v on v.version_id=c.version_id where c.chunk_id=p_chunk;
 if b is null or not exists(select 1 from okb.scope where code=b) or b not in (select okb_storage.usable_buckets('read')) then
  raise exception 'Chunk unavailable: no chunk with the id "%" in a scope you may read',p_chunk using errcode='42501';
 end if;
 if b not in (select okb_storage.usable_buckets('create')) then
  raise exception 'Saving a chunk''s entities and relations needs create permission in its scope' using errcode='42501';
 end if;
 if coalesce(p_replace,false) then
  select x.saved_by into saver from file_search.chunk_extraction x where x.chunk_id=p_chunk;
  if saver is not null and saver<>a.actor_id and a.authority_class<>'administrator' and saver is distinct from okb_private.graph_reader_id() then
   raise exception 'Only the actor who saved this chunk''s entities and relations, or an administrator, may replace them: %',okb_private.actor_name(saver) using errcode='42501';
  end if;
 end if;
 if jsonb_typeof(coalesce(p_entities,'[]'::jsonb))<>'array' or jsonb_typeof(coalesce(p_relations,'[]'::jsonb))<>'array' then
  raise exception 'Entities and relations are each a list' using errcode='22023';
 end if;
 for x in select value from jsonb_array_elements(coalesce(p_entities,'[]'::jsonb)) loop
  cls:=(select g.term from okb.glossary_term g where g.kind='class' and lower(g.term)=lower(btrim(coalesce(x->>'type',''))));
  if cls is null then
   raise exception 'The entity "%" has the type "%", which is not a class in the glossary. An entity''s type is one of the classes okb_get_unextracted lists',
    x->>'name',coalesce(x->>'type','') using errcode='23514';
  end if;
  ents:=ents||jsonb_build_array(x||jsonb_build_object('type',cls));
  types:=types||jsonb_build_object(file_search.graph_key(x->>'name'),cls);
 end loop;
 for x in select value from jsonb_array_elements(coalesce(p_relations,'[]'::jsonb)) loop
  select g.* into rel from okb.glossary_term g where g.kind='relationship' and lower(g.term)=lower(btrim(coalesce(x->>'relationship','')));
  if rel.term is null then
   raise exception 'The relation from "%" to "%" names "%", which is not a relationship in the glossary. A relation names one of the relationships okb_get_unextracted lists',
    x->>'source',x->>'target',coalesce(x->>'relationship','') using errcode='23514';
  end if;
  src:=types->>file_search.graph_key(x->>'source'); tgt:=types->>file_search.graph_key(x->>'target');
  if src is not null and tgt is not null and (src<>rel.from_class or tgt<>rel.to_class) then
   raise exception 'The relationship "%" goes from a % to a %, and "%" is a % and "%" a %',rel.term,rel.from_class,rel.to_class,
    x->>'source',src,x->>'target',tgt using errcode='23514';
  end if;
  rels:=rels||jsonb_build_array(x||jsonb_build_object('keywords',jsonb_build_array(rel.term)||case jsonb_typeof(x->'keywords') when 'array' then x->'keywords'
   when 'string' then to_jsonb(string_to_array(x->>'keywords',',')) else '[]'::jsonb end));
 end loop;
 return file_search.save_extraction(p_chunk,ents,rels,a.actor_id,a.display_name,coalesce(p_replace,false));
end $$;

-- The audit log, with each batch graph-reader sent and closed, as graph_batch_sent and graph_batch_saved, to
-- administrators.
grant create on schema okb to okb_reader;
set role okb_reader;
-- What happened from p_from until p_to, newest first, as far as the caller may read. Each item
-- names its time, event, scope, actor and subject, with the ids that lead to the full entry. A
-- private scope's handing on is scope_handed_on, and an administrator sees no description of a
-- deleted private scope, nor its grants, unless they deleted it. A refused change is change_refused,
-- for the refused actor, an administrator, and a private scope's owner, with the scope only for a
-- reader who can see it. A change to an access template is access_template_changed. A scope's making
-- is scope_created, with the reason it was added. A change of the second factor is second_factor_set,
-- for administrators. Each batch graph-reader sent and closed is graph_batch_sent and graph_batch_saved, for
-- administrators.
create or replace function okb.okb_get_audit(p_from timestamptz, p_to timestamptz, p_cursor text default null, p_limit integer default 100)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog as $$
declare a okb.actor; c_at bigint; c_key text; result jsonb;
begin
 a:=okb_private.read_actor();
 if p_limit is null or p_limit not between 1 and 100 then raise exception 'Limit must be 1 through 100' using errcode='22023'; end if;
 if p_from is null or p_to is null or p_from>=p_to then raise exception 'A period needs a start before its end' using errcode='22023'; end if;
 if p_cursor is not null then
  if p_cursor !~ '^[0-9]+/[a-z]:[0-9a-f-]+$' then raise exception 'Invalid audit cursor' using errcode='22023'; end if;
  c_at:=split_part(p_cursor,'/',1)::bigint; c_key:=split_part(p_cursor,'/',2);
 end if;
 with events as (
  select v.recorded_at at,'v:'||v.version_id::text k,'record_saved' event,r.scope_id,v.executor_actor_id actor_id,v.title subject,v.change_reason reason,
   jsonb_build_object('record_id',v.record_id,'kind',r.kind,'version_id',v.version_id,'version_number',v.version_number,
    'authorisation_id',v.authorisation_id,'accountable_human_id',v.accountable_human_id,'accountable_human_name',okb_private.actor_name(v.accountable_human_id)) details
  from okb_private.audit_versions(p_from,p_to) v cross join lateral (select v.kind,v.scope_id) r
  union all
  select d.deleted_at,'d:'||d.deletion_id::text,'record_deleted',d.scope_id,d.executor_actor_id,d.kind,d.reason,
   jsonb_build_object('record_id',d.record_id,'kind',d.kind,'deletion_id',d.deletion_id,'authorisation_id',d.authorisation_id,
    'accountable_human_id',d.accountable_human_id,'accountable_human_name',okb_private.actor_name(d.accountable_human_id),
    'approved_by_actor_id',z.issued_by_actor_id,'approved_by_name',okb_private.actor_name(z.issued_by_actor_id),'content_sha256',d.content_sha256)
  from okb.record_deletion d left join okb.authorisation z on z.authorisation_id=d.authorisation_id
  where d.deleted_at>=p_from and d.deleted_at<p_to
  union all
  select m.moved_at,'m:'||m.move_id::text,'record_moved',m.to_scope_id,m.executor_actor_id,
   coalesce(case when okb_private.can_read_record(m.record_id) then
    (select v.title from okb.record_version v where v.record_id=m.record_id order by v.change_no desc limit 1) end,m.kind),m.reason,
   jsonb_build_object('record_id',m.record_id,'kind',m.kind,'move_id',m.move_id,'request_id',m.request_id,
    'from_scope_id',m.from_scope_id,'from_scope_name',okb_private.scope_name(m.from_scope_id),
    'to_scope_id',m.to_scope_id,'to_scope_name',okb_private.scope_name(m.to_scope_id))
   ||case when a.authority_class='administrator' then jsonb_build_object('losing_access',m.losing_access,'gaining_access',m.gaining_access) else '{}'::jsonb end
  from okb.record_move m where m.moved_at>=p_from and m.moved_at<p_to
  union all
  select c.at,'c:'||lpad(c.event_id::text,19,'0'),case when c.field='owner_actor_id' then 'scope_handed_on' else 'scope_renamed' end,c.scope_id,c.changed_by_actor_id,
   case when c.field='owner_actor_id' then okb_private.actor_name(c.new_value::uuid) else c.new_value end,c.reason,
   jsonb_build_object('field',c.field,'old_value',c.old_value,'new_value',c.new_value)
   ||case when c.field='owner_actor_id' then jsonb_build_object('old_owner_name',okb_private.actor_name(c.old_value::uuid),
    'new_owner_name',okb_private.actor_name(c.new_value::uuid)) else '{}'::jsonb end
  from okb.scope_change c where c.at>=p_from and c.at<p_to
  union all
  select s.created_at,'o:'||s.scope_id::text,'scope_created',s.scope_id,s.created_by,s.display_name,coalesce(s.created_reason,'Made at setup'),
   jsonb_build_object('code',s.code,'description',s.description,'is_private',s.is_private,'owner_name',okb_private.actor_name(s.owner_actor_id))
  from okb.scope s where s.created_at>=p_from and s.created_at<p_to
  union all
  select x.at,'x:'||lpad(x.event_id::text,19,'0'),'scope_deleted',null::uuid,x.deleted_by_actor_id,x.display_name,x.reason,
   jsonb_build_object('deleted_scope_id',x.scope_id,'code',x.code,'is_private',x.is_private,
    'description',case when x.is_private and x.deleted_by_actor_id<>a.actor_id then null else x.description end,
    'grants_removed',case when x.is_private and x.deleted_by_actor_id<>a.actor_id then null else x.grants_removed end)
  from okb.scope_deletion x where x.at>=p_from and x.at<p_to
  union all
  select z.issued_at,'g:'||z.authorisation_id::text,case when z.mode='explicit_approval' then 'approval_given' else 'grant_issued' end,z.scope_id,z.issued_by_actor_id,
   okb_private.actor_name(z.executor_actor_id),z.reason,
   jsonb_build_object('authorisation_id',z.authorisation_id,'executor_actor_id',z.executor_actor_id,'allowed_actions',z.allowed_actions,
    'record_kinds',z.record_kinds,'record_id',z.record_id,'own_records',z.own_records,'expires_at',z.expires_at)
  from okb.authorisation z where z.issued_at>=p_from and z.issued_at<p_to
  union all
  select z.revoked_at,'r:'||z.authorisation_id::text,'grant_revoked',z.scope_id,z.revoked_by_actor_id,
   okb_private.actor_name(z.executor_actor_id),z.revocation_reason,
   jsonb_build_object('authorisation_id',z.authorisation_id,'executor_actor_id',z.executor_actor_id,'allowed_actions',z.allowed_actions,'record_kinds',z.record_kinds)
  from okb.authorisation z where z.revoked_at>=p_from and z.revoked_at<p_to
  union all
  select c.changed_at,'a:'||c.change_id::text,case when c.old_value is null then 'actor_created' else 'actor_changed' end,null::uuid,c.changed_by_actor_id,
   okb_private.actor_name(c.actor_id),null::text,
   jsonb_build_object('changed_actor_id',c.actor_id)||case when c.old_value is null then '{}'::jsonb
    else jsonb_build_object('field',c.field,'old_value',c.old_value,'new_value',c.new_value) end
  from okb.actor_change c where c.changed_at>=p_from and c.changed_at<p_to and (c.old_value is not null or c.field='actor_id')
  union all
  select f.at,'f:'||lpad(f.event_id::text,19,'0'),'file_'||f.event,f.scope_id,f.actor_id,f.name,null::text,
   jsonb_build_object('object_id',f.object_id,'previous_name',f.previous_name,'attributed_by',f.attributed_by,'login',f.login)
  from okb.file_event f where f.at>=p_from and f.at<p_to
  union all
  select s.at,'s:'||lpad(s.event_id::text,19,'0'),s.event,null::uuid,s.actor_id,okb_private.actor_name(s.actor_id),null::text,
   jsonb_build_object('session_id',s.session_id,'auth_user_id',s.auth_user_id,'user_agent',s.user_agent,'ip',s.ip)
  from okb.sign_in_event s where s.at>=p_from and s.at<p_to
  union all
  select n.at,'n:'||lpad(n.event_id::text,19,'0'),'change_refused',
   case when a.authority_class='administrator' or okb_private.can_see_scope(n.scope_id) or okb_private.scope_owner(n.scope_id)=a.actor_id then n.scope_id end,
   n.actor_id,n.problem,null::text,
   jsonb_build_object('function',n.function_name,'kind',n.kind,'record_id',n.record_id,'problem',n.problem,'auth_user_id',n.auth_user_id)
  from okb.refusal_event n where n.at>=p_from and n.at<p_to
  union all
  select t.at,'t:'||lpad(t.event_id::text,19,'0'),'access_template_changed',null::uuid,t.changed_by_actor_id,t.code,t.reason,
   jsonb_build_object('code',t.code,'old_grants',t.old_value->'grants','new_grants',t.new_value->'grants',
    'old_description',t.old_value->>'description','new_description',t.new_value->>'description',
    'old_authority_class',t.old_value->>'authority_class','new_authority_class',t.new_value->>'authority_class')
  from okb.access_template_change t where t.at>=p_from and t.at<p_to
  union all
  select q2.at,'h:'||lpad(q2.event_id::text,19,'0'),'second_factor_set',null::uuid,q2.changed_by_actor_id,q2.new_value,q2.reason,
   jsonb_build_object('old_value',q2.old_value,'new_value',q2.new_value)
  from okb.sign_in_setting_change q2 where q2.at>=p_from and q2.at<p_to and a.authority_class='administrator'
  union all
  select g.at,g.k,g.event,null::uuid,g.actor_id,g.subject,null::text,g.details
  from okb_private.graph_batch_events(p_from,p_to) g where a.authority_class='administrator'),
 keyed as (select e.*,(extract(epoch from e.at)*1000000)::bigint micros from events e),
 page as (select * from keyed where p_cursor is null or (micros,k)<(c_at,c_key) order by micros desc,k desc limit p_limit)
 select jsonb_build_object(
  'items',coalesce(jsonb_agg(jsonb_build_object('at',p.at,'event',p.event,'scope_id',p.scope_id,'scope_name',okb_private.scope_name(p.scope_id),
    'actor_id',p.actor_id,'actor_name',okb_private.actor_name(p.actor_id),'subject',p.subject,'reason',p.reason)||p.details order by p.micros desc,p.k desc),'[]'::jsonb),
  'next_cursor',case when count(*)=p_limit then (array_agg(p.micros::text||'/'||p.k order by p.micros,p.k))[1] end) into result
 from page p;
 return result;
end $$;
reset role;
revoke create on schema okb from okb_reader;
notify pgrst, 'reload schema';

-- ===================================================================

-- ===================================================================
-- 8z. Private sessions, for named people.
-- ===================================================================
-- Each person's agent uploads the text of every session to the person's sessions scope, and an administrator reads
-- every scope that is not private, so administrators read every person's sessions. An administrator makes one
-- person's sessions scope private, owned by that person, on the business's instruction, with
-- okb_make_sessions_private: each grant there ends, and the person holds one grant on evidence, issued in their own
-- name. An administrator then sees the scope's name and owner, and nothing in it. Its owner alone makes it ordinary
-- again, with okb_make_sessions_ordinary. okb_add_scope makes a private sessions scope for the person its code names.
-- The audit log gives sessions_made_private and sessions_made_ordinary.
set role okb_owner;
alter table okb.scope_change drop constraint if exists scope_change_field_check;
alter table okb.scope_change add constraint scope_change_field_check check (field in ('display_name','description','owner_actor_id','is_private'));

-- The sessions scope a change of privacy in this transaction is changing; set only by
-- okb_private.set_sessions_privacy.
create or replace function okb_private.changing_privacy() returns uuid
language sql stable set search_path=pg_catalog as $$
 select nullif(current_setting('okb.changing_privacy',true),'')::uuid
$$;
reset role;
revoke all on function okb_private.changing_privacy() from public, anon, authenticated;
grant execute on function okb_private.changing_privacy() to okb_writer, okb_reader;

-- Who may read which scope changes: whoever reads the scope, and an administrator, of a change to a
-- sessions scope's privacy.
drop policy if exists scope_change_reader_read on okb.scope_change;
create policy scope_change_reader_read on okb.scope_change for select to okb_reader
 using (okb_private.scope_read_for((select (okb_private.current_actor()).actor_id),scope_id,null,null)
  or (field='is_private' and (select (okb_private.current_actor()).authority_class)='administrator'));

set role okb_owner;
create or replace function okb_private.guard_scope() returns trigger language plpgsql set search_path=pg_catalog as $$
begin
 perform okb_private.lock_writes();
 if tg_op='DELETE' then
  if current_user='okb_owner' and old.scope_id=okb_private.deleting_scope() then return old; end if;
  raise exception 'Disable scopes; delete only an empty one, with okb_delete_scope' using errcode='23514';
 end if;
 -- A sessions scope becomes private, or ordinary again, only from okb_private.set_sessions_privacy.
 if tg_op='UPDATE' and current_user='okb_owner' and new.scope_id=okb_private.changing_privacy() and starts_with(new.code,'sessions_')
  and row(new.scope_id,new.code,new.created_by,new.created_at,new.created_reason) is not distinct from row(old.scope_id,old.code,old.created_by,old.created_at,old.created_reason) then
  return new;
 end if;
 if tg_op='UPDATE' and row(new.scope_id,new.code,new.created_by,new.created_at,new.created_reason,new.is_private) is distinct from row(old.scope_id,old.code,old.created_by,old.created_at,old.created_reason,old.is_private) then
  raise exception 'Scope identity is fixed' using errcode='23514';
 end if;
 if tg_op='UPDATE' and new.owner_actor_id is distinct from old.owner_actor_id
  and not (current_user='okb_owner' and new.scope_id=okb_private.handing_on_scope()) then
  raise exception 'A private scope changes owner only when its owner hands it on, with okb_hand_on_scope' using errcode='23514';
 end if;
 return new;
end $$;

create or replace function okb_private.guard_authorisation() returns trigger
language plpgsql set search_path=pg_catalog as $$
declare a okb.actor; own uuid;
begin
 -- Deleting an empty scope deletes its grants and approvals, only from okb_private.delete_scope.
 if tg_op='DELETE' and current_user='okb_owner' and old.scope_id=okb_private.deleting_scope() then return old; end if;
 -- A deletion empties the approval requests that carried its record's content.
 if tg_op='UPDATE' and current_user='okb_owner' and okb_private.deleting_record() is not null then
  if old.mode='explicit_approval' and okb_private.carries_record(old.request_payload,okb_private.deleting_record())
   and (to_jsonb(new)-array['request_payload','reason'])=(to_jsonb(old)-array['request_payload','reason'])
   and new.request_payload=okb_private.erased_request(old.request_payload,okb_private.deleting_record())
   and new.reason=(case when old.request_payload->>'record_id'=okb_private.deleting_record()::text then 'Deleted' else old.reason end) then
   return new;
  end if;
  raise exception 'A deletion empties only the approvals that carry its record' using errcode='42501';
 end if;
 -- Handing a private scope on ends each grant and unused approval its old owner gave there, only
 -- from okb_private.hand_on_scope.
 if tg_op='UPDATE' and current_user='okb_owner' and old.scope_id=okb_private.handing_on_scope() then
  if old.revoked_at is null and new.revoked_at is not null and new.revoked_by_actor_id=old.issued_by_actor_id
   and (to_jsonb(new)-array['revoked_at','revoked_by_actor_id','revocation_reason'])=(to_jsonb(old)-array['revoked_at','revoked_by_actor_id','revocation_reason']) then
   return new;
  end if;
  raise exception 'Handing a scope on ends only the grants its old owner gave' using errcode='42501';
 end if;
 -- Making a sessions scope private, or ordinary again, ends each grant there, only from
 -- okb_private.set_sessions_privacy. A sessions scope opens to its person with one grant on
 -- evidence, from its owner where it is private and from an administrator where it is not, only from
 -- okb_private.open_sessions_for.
 if tg_op in ('INSERT','UPDATE') and current_user='okb_owner' and new.scope_id=okb_private.changing_privacy() then
  if tg_op='UPDATE' and old.revoked_at is null and new.revoked_at is not null
   and (to_jsonb(new)-array['revoked_at','revoked_by_actor_id','revocation_reason'])=(to_jsonb(old)-array['revoked_at','revoked_by_actor_id','revocation_reason']) then
   return new;
  end if;
  if tg_op='INSERT' and new.executor_actor_id=new.accountable_human_id and new.mode='standing_permission' and new.record_id is null
   and not new.own_records and new.expires_at is null and new.record_kinds=array['evidence']
   and (new.issued_by_actor_id=okb_private.scope_owner(new.scope_id)
    or (okb_private.scope_owner(new.scope_id) is null and exists(select 1 from okb.actor i where i.actor_id=new.issued_by_actor_id
     and i.enabled and i.actor_kind='human' and i.authority_class='administrator'))) then
   return new;
  end if;
  raise exception 'Changing a sessions scope''s privacy ends its grants and opens it to its person alone' using errcode='42501';
 end if;
 -- A private scope opens to its owner with one full grant, issued in their own name, only from
 -- okb_private.open_scope_for.
 if tg_op='INSERT' and current_user='okb_owner' and new.scope_id=okb_private.opening_scope() then
  if new.issued_by_actor_id=okb_private.scope_owner(new.scope_id) and new.executor_actor_id=new.issued_by_actor_id
   and new.accountable_human_id=new.issued_by_actor_id and new.mode='standing_permission' and new.record_id is null
   and not new.own_records and new.expires_at is null then
   return new;
  end if;
  raise exception 'A private scope opens with one full grant to its owner' using errcode='42501';
 end if;
 if current_user<>'okb_writer' then raise exception 'Use authority functions' using errcode='42501'; end if;
 a:=okb_private.acting_actor();
 if tg_op='DELETE' then raise exception 'Authorisations are retained' using errcode='23514'; end if;
 -- In a private scope, its owner gives and ends every grant and approval; elsewhere, an administrator.
 own:=okb_private.scope_owner(new.scope_id);
 if tg_op='INSERT' then
  -- A private sessions scope holds its person's own grant alone, so the upload hook finds one
  -- sessions scope for each person.
  if own is not null and exists(select 1 from okb.scope s where s.scope_id=new.scope_id and starts_with(s.code,'sessions_')) then
   raise exception 'A private sessions scope holds its person''s own grant alone' using errcode='42501';
  end if;
  if new.issued_by_actor_id<>a.actor_id or (own is null and a.authority_class<>'administrator') or (own is not null and a.actor_id<>own) then
   raise exception '%',case when own is null then 'Administrator issuer required' else 'Only the scope''s owner gives grants and approvals in a private scope' end using errcode='42501';
  end if;
  if not exists(select 1 from okb.actor e join okb.actor h on h.actor_id=e.accountable_human_id
   where e.actor_id=new.executor_actor_id and h.actor_id=new.accountable_human_id and h.actor_kind='human' and e.enabled and h.enabled) then
   raise exception 'Invalid executor or accountable human' using errcode='23514';
  end if;
  if new.expires_at is null and new.mode='explicit_approval' then
   raise exception 'Exact approval requires expiry' using errcode='23514';
  end if;
  return new;
 end if;
 if (to_jsonb(new)-array['revoked_at','revoked_by_actor_id','revocation_reason','consumed_version_id','consumed_deletion_id'])
   is distinct from (to_jsonb(old)-array['revoked_at','revoked_by_actor_id','revocation_reason','consumed_version_id','consumed_deletion_id']) then
  raise exception 'Authority scope is immutable; revoke and issue another grant' using errcode='23514';
 end if;
 if row(new.revoked_at,new.revoked_by_actor_id,new.revocation_reason) is distinct from row(old.revoked_at,old.revoked_by_actor_id,old.revocation_reason) then
  if (own is null and a.authority_class<>'administrator') or (own is not null and a.actor_id<>own)
   or old.revoked_at is not null or new.revoked_at is null or new.revoked_by_actor_id<>a.actor_id then
   raise exception 'Invalid revocation' using errcode='42501';
  end if;
 end if;
 if new.consumed_version_id is distinct from old.consumed_version_id then
  if old.consumed_version_id is not null or new.consumed_version_id is null or old.mode<>'explicit_approval'
    or new.executor_actor_id<>a.actor_id or not okb_private.authority_live(new.authorisation_id)
    or not exists(select 1 from okb.record_version where version_id=new.consumed_version_id and authorisation_id=new.authorisation_id and executor_actor_id=a.actor_id) then
   raise exception 'Invalid approval consumption' using errcode='42501';
  end if;
 end if;
 if new.consumed_deletion_id is distinct from old.consumed_deletion_id then
  if old.consumed_deletion_id is not null or old.consumed_version_id is not null or new.consumed_deletion_id is null or old.mode<>'explicit_approval'
    or new.executor_actor_id<>a.actor_id or not okb_private.authority_live(new.authorisation_id)
    or not exists(select 1 from okb.record_deletion where deletion_id=new.consumed_deletion_id and authorisation_id=new.authorisation_id and executor_actor_id=a.actor_id) then
   raise exception 'Invalid approval consumption' using errcode='42501';
  end if;
 end if;
 return new;
end $$;

-- Opens a sessions scope to its person: one grant on evidence, with read, create, edit and delete,
-- issued by p_issuer, as okb-invite's and bootstrap.sql's is. Called only by add_scope and set_sessions_privacy.
create or replace function okb_private.open_sessions_for(p_scope uuid, p_person uuid, p_issuer uuid) returns uuid
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare kinds text[]:=array['evidence']; actions text[]:=array['read','create','edit','delete']; req jsonb; g uuid;
begin
 req:=jsonb_build_object('scope_id',p_scope,'operation','grant','executor',p_person,'kinds',kinds,'record',null,'actions',actions,'expiry',null,
  'reason','Their agent keeps the text of each session with them here.');
 perform set_config('okb.changing_privacy',p_scope::text,true);
 insert into okb.authorisation(scope_id,executor_actor_id,accountable_human_id,issued_by_actor_id,mode,issuance_request_id,issuance_hash,record_kinds,record_id,allowed_actions,own_records,expires_at,reason)
 values(p_scope,p_person,p_person,p_issuer,'standing_permission',gen_random_uuid(),
  encode(sha256(convert_to(jsonb_build_object('format',1,'request',req,'executor',p_person,'human',p_person)::text,'UTF8')),'hex'),
  kinds,null,actions,false,null,'Their agent keeps the text of each session with them here.') returning authorisation_id into g;
 perform set_config('okb.changing_privacy','',true);
 return g;
end $$;

-- Adds a scope, with its bucket, and opens a private one to its owner: a private sessions scope
-- with one grant on evidence, and any other with a full grant. okb_add_scope calls it after every check.
create or replace function okb_private.add_scope(p_code text, p_display_name text, p_description text, p_private boolean, p_owner uuid, p_creator uuid, p_reason text) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare s okb.scope; g uuid;
begin
 insert into okb.scope(code,display_name,description,created_by,created_reason,is_private,owner_actor_id)
 values(p_code,p_display_name,p_description,p_creator,p_reason,p_private,case when p_private then p_owner end) returning * into s;
 if p_private and starts_with(p_code,'sessions_') then
  g:=okb_private.open_sessions_for(s.scope_id,p_owner,p_owner);
 elsif p_private then
  g:=okb_private.open_scope_for(s.scope_id,p_owner);
 end if;
 return jsonb_build_object('scope_id',s.scope_id,'code',s.code,'name',s.display_name,'description',s.description,
  'created_at',s.created_at,'created_by',okb_private.actor_name(p_creator),'reason',p_reason,
  'is_private',s.is_private,'owner_actor_id',s.owner_actor_id,'owner_name',okb_private.actor_name(s.owner_actor_id),'owner_grant_id',g);
end $$;

-- The sessions scopes of a person: the scope whose code names their Auth user id, and each scope
-- whose code starts sessions_ where they hold a live grant with create on the whole scope.
create or replace function okb_private.sessions_scopes(p_person uuid) returns setof uuid
language sql stable security definer set search_path=pg_catalog as $$
 select s.scope_id from okb.scope s join okb.actor p on p.actor_id=p_person
 where s.code='sessions_'||replace(p.auth_user_id::text,'-','')
  or (starts_with(s.code,'sessions_') and exists(select 1 from okb.authorisation z where z.scope_id=s.scope_id and z.executor_actor_id=p_person
   and z.mode='standing_permission' and z.record_id is null and not z.own_records and 'create'=any(z.allowed_actions)
   and okb_private.authority_live(z.authorisation_id)))
$$;

-- Makes a sessions scope private, owned by p_person, or ordinary again. Ends each grant and unused
-- approval there, opens the scope to p_person with a grant p_issuer gives, and logs the change.
-- make_sessions_private and make_sessions_ordinary call it after every check.
create or replace function okb_private.set_sessions_privacy(p_scope uuid, p_private boolean, p_person uuid, p_executor uuid, p_issuer uuid, p_reason text) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare o okb.scope; n okb.scope; g uuid; ended integer;
begin
 select * into o from okb.scope where scope_id=p_scope for update;
 if o.is_private=p_private then
  raise exception 'The scope % is already %',o.display_name,case when p_private then 'private' else 'ordinary' end using errcode='22023';
 end if;
 perform set_config('okb.changing_privacy',p_scope::text,true);
 update okb.authorisation set revoked_at=clock_timestamp(),revoked_by_actor_id=p_executor,
  revocation_reason=case when p_private then 'The sessions were made private: ' else 'The sessions were made ordinary: ' end||p_reason
 where scope_id=p_scope and revoked_at is null and consumed_version_id is null and consumed_deletion_id is null;
 get diagnostics ended=row_count;
 update okb.scope set is_private=p_private,owner_actor_id=case when p_private then p_person end where scope_id=p_scope returning * into n;
 g:=okb_private.open_sessions_for(p_scope,p_person,p_issuer);
 perform set_config('okb.changing_privacy','',true);
 perform set_config('okb.renaming_scope',p_scope::text,true);
 insert into okb.scope_change(scope_id,field,old_value,new_value,changed_by_actor_id,reason)
 values(p_scope,'is_private',o.is_private::text,p_private::text,p_executor,p_reason);
 perform set_config('okb.renaming_scope','',true);
 return jsonb_build_object('scope_id',n.scope_id,'code',n.code,'name',n.display_name,'is_private',n.is_private,
  'owner_actor_id',n.owner_actor_id,'owner_name',okb_private.actor_name(n.owner_actor_id),
  'person_actor_id',p_person,'person_name',okb_private.actor_name(p_person),'grants_ended',ended,
  'grant_id',g,'issued_by',okb_private.actor_name(p_issuer),
  'changed_at',clock_timestamp(),'changed_by',okb_private.actor_name(p_executor),'reason',p_reason);
end $$;
reset role;
revoke all on function okb_private.open_sessions_for(uuid,uuid,uuid), okb_private.sessions_scopes(uuid),
 okb_private.set_sessions_privacy(uuid,boolean,uuid,uuid,uuid,text) from public, anon, authenticated;
grant execute on function okb_private.sessions_scopes(uuid), okb_private.set_sessions_privacy(uuid,boolean,uuid,uuid,uuid,text) to okb_writer;

grant create on schema okb_private to okb_writer;
set role okb_writer;
-- Checks a new scope and adds it. A private scope's code starts sessions_ only when it names its owner's Auth user id.
create or replace function okb_private.add_scope(p_code text, p_display_name text, p_description text, p_reason text default null,
 p_private boolean default false, p_owner text default null) returns jsonb
language plpgsql security definer set search_path=pg_catalog set "TimeZone" to 'UTC' as $$
declare a okb.actor; c text:=btrim(coalesce(p_code,'')); n text:=btrim(coalesce(p_display_name,'')); d text:=btrim(coalesce(p_description,''));
 private boolean:=coalesce(p_private,false); o uuid; people jsonb; clash okb.scope;
begin
 perform okb_private.lock_writes(); a:=okb_private.current_actor();
 if a.actor_kind<>'human' or a.authority_class<>'administrator' then
  raise exception 'Only a person who is an administrator adds a scope' using errcode='42501';
 end if;
 if p_reason is null or btrim(p_reason)='' then raise exception 'Give the reason for the change, as p_reason' using errcode='22023'; end if;
 if length(btrim(p_reason))>4000 then raise exception 'A reason is at most 4000 characters' using errcode='22023'; end if;
 if not private and p_owner is not null then raise exception 'Only a private scope has an owner' using errcode='22023'; end if;
 if c !~ '^[a-z][a-z0-9_]{0,62}$' then
  raise exception 'A scope''s code is lower case letters, digits and underscores, starting with a letter, at most 63 characters' using errcode='22023';
 end if;
 if private and (c in ('general','routines','reference','plugins') or starts_with(c,'plugins_')) then
  raise exception 'The code % is kept for OKB''s own scopes',c using errcode='22023';
 end if;
 if c in ('plugins_bigpuffin','plugins_okb','plugins_business_analyst','plugins_project') then
  raise exception 'The code % names one of Big Puffin''s own plugins, which only the plugins scope keeps',c using errcode='22023';
 end if;
 if n='' or length(n)>200 then raise exception 'Give the scope''s name, at most 200 characters, as p_display_name' using errcode='22023'; end if;
 if d='' or length(d)>4000 then raise exception 'Give what the scope covers, at most 4000 characters, as p_description' using errcode='22023'; end if;
 select * into clash from okb.scope x where c=x.code or lower(n) in (lower(btrim(x.display_name)),lower(x.code)) limit 1;
 if found then
  raise exception 'Another scope has the name or code "%": % (code %)',case when c=clash.code then c else n end,clash.display_name,clash.code using errcode='23505';
 end if;
 if private then
  if p_owner is null then
   o:=a.actor_id;
  else
   people:=okb_private.named_people((select coalesce(jsonb_agg(jsonb_build_object('actor_id',x.actor_id,'display_name',x.display_name)),'[]'::jsonb)
    from okb.actor x where x.actor_kind='human' and x.enabled),p_owner);
   if jsonb_array_length(people)=0 then raise exception 'No enabled person has a name with "%"',p_owner using errcode='22023'; end if;
   if jsonb_array_length(people)>1 then
    raise exception 'More than one person fits "%": %',p_owner,(select string_agg(x->>'display_name',', ') from jsonb_array_elements(people) x) using errcode='22023';
   end if;
   o:=(people->0->>'actor_id')::uuid;
  end if;
 end if;
 if private and starts_with(c,'sessions_') and c is distinct from (select 'sessions_'||replace(x.auth_user_id::text,'-','') from okb.actor x where x.actor_id=o) then
  raise exception 'The code % is kept for OKB''s own scopes. A private sessions scope''s code is sessions_ and its owner''s Auth user id with its hyphens removed',c using errcode='22023';
 end if;
 return okb_private.add_scope(c,n,d,private,o,a.actor_id,btrim(p_reason));
end $$;

create or replace function okb_private.make_sessions_private(p_person text, p_reason text default null) returns jsonb
language plpgsql security definer set search_path=pg_catalog set "TimeZone" to 'UTC' as $$
declare a okb.actor; people jsonb; p uuid; hits uuid[]; sc okb.scope;
begin
 perform okb_private.lock_writes(); a:=okb_private.current_actor();
 if a.actor_kind<>'human' or a.authority_class<>'administrator' then
  raise exception 'Only a person who is an administrator makes a person''s sessions private' using errcode='42501';
 end if;
 if p_reason is null or btrim(p_reason)='' then raise exception 'Give the reason for making the sessions private, as p_reason' using errcode='22023'; end if;
 if length(btrim(p_reason))>4000 then raise exception 'A reason is at most 4000 characters' using errcode='22023'; end if;
 if btrim(coalesce(p_person,''))='' then raise exception 'Name the person whose sessions are made private, as p_person' using errcode='22023'; end if;
 people:=okb_private.named_people((select coalesce(jsonb_agg(jsonb_build_object('actor_id',x.actor_id,'display_name',x.display_name)),'[]'::jsonb)
  from okb.actor x where x.actor_kind='human' and x.enabled),p_person);
 if jsonb_array_length(people)=0 then raise exception 'No enabled person has a name with "%"',p_person using errcode='22023'; end if;
 if jsonb_array_length(people)>1 then
  raise exception 'More than one person fits "%": %',p_person,(select string_agg(x->>'display_name',', ') from jsonb_array_elements(people) x) using errcode='22023';
 end if;
 p:=(people->0->>'actor_id')::uuid;
 select array_agg(distinct x) into hits from okb_private.sessions_scopes(p) x;
 if hits is null then
  raise exception '% has no sessions scope. Make it as adding the person does',people->0->>'display_name' using errcode='22023';
 end if;
 if cardinality(hits)>1 then
  raise exception '% has more than one sessions scope: %',people->0->>'display_name',
   (select string_agg(format('%s (code %s)',x.display_name,x.code),'; ' order by x.code) from okb.scope x where x.scope_id=any(hits)) using errcode='22023';
 end if;
 select * into sc from okb.scope where scope_id=hits[1];
 if sc.is_private then raise exception 'The scope % is already private',sc.display_name using errcode='22023'; end if;
 return okb_private.set_sessions_privacy(sc.scope_id,true,p,a.actor_id,p,btrim(p_reason));
end $$;

create or replace function okb_private.make_sessions_ordinary(p_reason text default null) returns jsonb
language plpgsql security definer set search_path=pg_catalog set "TimeZone" to 'UTC' as $$
declare a okb.actor; sc okb.scope; issuer uuid;
begin
 perform okb_private.lock_writes(); a:=okb_private.current_actor();
 select s.* into sc from okb.scope s where s.is_private and s.owner_actor_id=a.actor_id and starts_with(s.code,'sessions_')
  order by s.code='sessions_'||replace(a.auth_user_id::text,'-','') desc, s.code limit 1;
 if not found or a.actor_kind<>'human' then
  raise exception 'Only the owner of a private sessions scope makes it ordinary' using errcode='42501';
 end if;
 if p_reason is null or btrim(p_reason)='' then raise exception 'Give the reason for making the sessions ordinary, as p_reason' using errcode='22023'; end if;
 if length(btrim(p_reason))>4000 then raise exception 'A reason is at most 4000 characters' using errcode='22023'; end if;
 select x.actor_id into issuer from okb.actor x
  where x.enabled and x.actor_kind='human' and x.authority_class='administrator'
  order by x.actor_id=sc.created_by desc,
   x.actor_id is not distinct from (select c.changed_by_actor_id from okb.scope_change c where c.scope_id=sc.scope_id and c.field='is_private' and c.new_value='true'
    order by c.event_id desc limit 1) desc,
   x.actor_id limit 1;
 if issuer is null then
  raise exception 'OKB has no enabled administrator to give the grant in %',sc.display_name using errcode='22023';
 end if;
 return okb_private.set_sessions_privacy(sc.scope_id,false,a.actor_id,a.actor_id,issuer,btrim(p_reason));
end $$;
reset role;
revoke create on schema okb_private from okb_writer;
revoke all on function okb_private.make_sessions_private(text,text), okb_private.make_sessions_ordinary(text) from public, anon, authenticated;

grant create on schema okb to okb_writer;
set role okb_writer;
-- Makes a person's sessions scope private, owned by them, and ends each grant there. Only a person who is an
-- administrator makes it, on the business's instruction.
create or replace function okb.okb_make_sessions_private(p_person text, p_reason text default null) returns jsonb
language plpgsql security definer set search_path=pg_catalog set "TimeZone" to 'UTC' as $$
declare m text; c text;
begin
 return okb_private.make_sessions_private(p_person,p_reason);
exception when insufficient_privilege then
 get stacked diagnostics m=message_text, c=pg_exception_context;
 if split_part(c,E'\n',1) not like '%at RAISE' then raise; end if;
 return okb_private.log_refusal('okb_make_sessions_private',m,null,null,null);
end $$;

-- Makes the caller's private sessions scope ordinary again, so administrators read it.
create or replace function okb.okb_make_sessions_ordinary(p_reason text default null) returns jsonb
language plpgsql security definer set search_path=pg_catalog set "TimeZone" to 'UTC' as $$
declare m text; c text;
begin
 return okb_private.make_sessions_ordinary(p_reason);
exception when insufficient_privilege then
 get stacked diagnostics m=message_text, c=pg_exception_context;
 if split_part(c,E'\n',1) not like '%at RAISE' then raise; end if;
 return okb_private.log_refusal('okb_make_sessions_ordinary',m,null,null,null);
end $$;
reset role;
revoke create on schema okb from okb_writer;
revoke all on function okb.okb_make_sessions_private(text,text), okb.okb_make_sessions_ordinary(text) from public, anon;
grant execute on function okb.okb_make_sessions_private(text,text), okb.okb_make_sessions_ordinary(text) to authenticated;

-- The audit log, with each change of a sessions scope's privacy, as sessions_made_private and sessions_made_ordinary.
grant create on schema okb to okb_reader;
set role okb_reader;
-- What happened from p_from until p_to, newest first, as far as the caller may read. Each item
-- names its time, event, scope, actor and subject, with the ids that lead to the full entry. A
-- private scope's handing on is scope_handed_on, and an administrator sees no description of a
-- deleted private scope, nor its grants, unless they deleted it. A refused change is change_refused,
-- for the refused actor, an administrator, and a private scope's owner, with the scope only for a
-- reader who can see it. A change to an access template is access_template_changed. A scope's making
-- is scope_created, with the reason it was added. A change of the second factor is second_factor_set,
-- for administrators. Each batch graph-reader sent and closed is graph_batch_sent and graph_batch_saved, for
-- administrators.
create or replace function okb.okb_get_audit(p_from timestamptz, p_to timestamptz, p_cursor text default null, p_limit integer default 100)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog as $$
declare a okb.actor; c_at bigint; c_key text; result jsonb;
begin
 a:=okb_private.read_actor();
 if p_limit is null or p_limit not between 1 and 100 then raise exception 'Limit must be 1 through 100' using errcode='22023'; end if;
 if p_from is null or p_to is null or p_from>=p_to then raise exception 'A period needs a start before its end' using errcode='22023'; end if;
 if p_cursor is not null then
  if p_cursor !~ '^[0-9]+/[a-z]:[0-9a-f-]+$' then raise exception 'Invalid audit cursor' using errcode='22023'; end if;
  c_at:=split_part(p_cursor,'/',1)::bigint; c_key:=split_part(p_cursor,'/',2);
 end if;
 with events as (
  select v.recorded_at at,'v:'||v.version_id::text k,'record_saved' event,r.scope_id,v.executor_actor_id actor_id,v.title subject,v.change_reason reason,
   jsonb_build_object('record_id',v.record_id,'kind',r.kind,'version_id',v.version_id,'version_number',v.version_number,
    'authorisation_id',v.authorisation_id,'accountable_human_id',v.accountable_human_id,'accountable_human_name',okb_private.actor_name(v.accountable_human_id)) details
  from okb_private.audit_versions(p_from,p_to) v cross join lateral (select v.kind,v.scope_id) r
  union all
  select d.deleted_at,'d:'||d.deletion_id::text,'record_deleted',d.scope_id,d.executor_actor_id,d.kind,d.reason,
   jsonb_build_object('record_id',d.record_id,'kind',d.kind,'deletion_id',d.deletion_id,'authorisation_id',d.authorisation_id,
    'accountable_human_id',d.accountable_human_id,'accountable_human_name',okb_private.actor_name(d.accountable_human_id),
    'approved_by_actor_id',z.issued_by_actor_id,'approved_by_name',okb_private.actor_name(z.issued_by_actor_id),'content_sha256',d.content_sha256)
  from okb.record_deletion d left join okb.authorisation z on z.authorisation_id=d.authorisation_id
  where d.deleted_at>=p_from and d.deleted_at<p_to
  union all
  select m.moved_at,'m:'||m.move_id::text,'record_moved',m.to_scope_id,m.executor_actor_id,
   coalesce(case when okb_private.can_read_record(m.record_id) then
    (select v.title from okb.record_version v where v.record_id=m.record_id order by v.change_no desc limit 1) end,m.kind),m.reason,
   jsonb_build_object('record_id',m.record_id,'kind',m.kind,'move_id',m.move_id,'request_id',m.request_id,
    'from_scope_id',m.from_scope_id,'from_scope_name',okb_private.scope_name(m.from_scope_id),
    'to_scope_id',m.to_scope_id,'to_scope_name',okb_private.scope_name(m.to_scope_id))
   ||case when a.authority_class='administrator' then jsonb_build_object('losing_access',m.losing_access,'gaining_access',m.gaining_access) else '{}'::jsonb end
  from okb.record_move m where m.moved_at>=p_from and m.moved_at<p_to
  union all
  select c.at,'c:'||lpad(c.event_id::text,19,'0'),case c.field when 'owner_actor_id' then 'scope_handed_on'
    when 'is_private' then case when c.new_value='true' then 'sessions_made_private' else 'sessions_made_ordinary' end else 'scope_renamed' end,c.scope_id,c.changed_by_actor_id,
   case c.field when 'owner_actor_id' then okb_private.actor_name(c.new_value::uuid) when 'is_private' then okb_private.scope_name(c.scope_id) else c.new_value end,c.reason,
   jsonb_build_object('field',c.field,'old_value',c.old_value,'new_value',c.new_value)
   ||case when c.field='owner_actor_id' then jsonb_build_object('old_owner_name',okb_private.actor_name(c.old_value::uuid),
    'new_owner_name',okb_private.actor_name(c.new_value::uuid)) else '{}'::jsonb end
  from okb.scope_change c where c.at>=p_from and c.at<p_to
  union all
  select s.created_at,'o:'||s.scope_id::text,'scope_created',s.scope_id,s.created_by,s.display_name,coalesce(s.created_reason,'Made at setup'),
   jsonb_build_object('code',s.code,'description',s.description,'is_private',s.is_private,'owner_name',okb_private.actor_name(s.owner_actor_id))
  from okb.scope s where s.created_at>=p_from and s.created_at<p_to
  union all
  select x.at,'x:'||lpad(x.event_id::text,19,'0'),'scope_deleted',null::uuid,x.deleted_by_actor_id,x.display_name,x.reason,
   jsonb_build_object('deleted_scope_id',x.scope_id,'code',x.code,'is_private',x.is_private,
    'description',case when x.is_private and x.deleted_by_actor_id<>a.actor_id then null else x.description end,
    'grants_removed',case when x.is_private and x.deleted_by_actor_id<>a.actor_id then null else x.grants_removed end)
  from okb.scope_deletion x where x.at>=p_from and x.at<p_to
  union all
  select z.issued_at,'g:'||z.authorisation_id::text,case when z.mode='explicit_approval' then 'approval_given' else 'grant_issued' end,z.scope_id,z.issued_by_actor_id,
   okb_private.actor_name(z.executor_actor_id),z.reason,
   jsonb_build_object('authorisation_id',z.authorisation_id,'executor_actor_id',z.executor_actor_id,'allowed_actions',z.allowed_actions,
    'record_kinds',z.record_kinds,'record_id',z.record_id,'own_records',z.own_records,'expires_at',z.expires_at)
  from okb.authorisation z where z.issued_at>=p_from and z.issued_at<p_to
  union all
  select z.revoked_at,'r:'||z.authorisation_id::text,'grant_revoked',z.scope_id,z.revoked_by_actor_id,
   okb_private.actor_name(z.executor_actor_id),z.revocation_reason,
   jsonb_build_object('authorisation_id',z.authorisation_id,'executor_actor_id',z.executor_actor_id,'allowed_actions',z.allowed_actions,'record_kinds',z.record_kinds)
  from okb.authorisation z where z.revoked_at>=p_from and z.revoked_at<p_to
  union all
  select c.changed_at,'a:'||c.change_id::text,case when c.old_value is null then 'actor_created' else 'actor_changed' end,null::uuid,c.changed_by_actor_id,
   okb_private.actor_name(c.actor_id),null::text,
   jsonb_build_object('changed_actor_id',c.actor_id)||case when c.old_value is null then '{}'::jsonb
    else jsonb_build_object('field',c.field,'old_value',c.old_value,'new_value',c.new_value) end
  from okb.actor_change c where c.changed_at>=p_from and c.changed_at<p_to and (c.old_value is not null or c.field='actor_id')
  union all
  select f.at,'f:'||lpad(f.event_id::text,19,'0'),'file_'||f.event,f.scope_id,f.actor_id,f.name,null::text,
   jsonb_build_object('object_id',f.object_id,'previous_name',f.previous_name,'attributed_by',f.attributed_by,'login',f.login)
  from okb.file_event f where f.at>=p_from and f.at<p_to
  union all
  select s.at,'s:'||lpad(s.event_id::text,19,'0'),s.event,null::uuid,s.actor_id,okb_private.actor_name(s.actor_id),null::text,
   jsonb_build_object('session_id',s.session_id,'auth_user_id',s.auth_user_id,'user_agent',s.user_agent,'ip',s.ip)
  from okb.sign_in_event s where s.at>=p_from and s.at<p_to
  union all
  select n.at,'n:'||lpad(n.event_id::text,19,'0'),'change_refused',
   case when a.authority_class='administrator' or okb_private.can_see_scope(n.scope_id) or okb_private.scope_owner(n.scope_id)=a.actor_id then n.scope_id end,
   n.actor_id,n.problem,null::text,
   jsonb_build_object('function',n.function_name,'kind',n.kind,'record_id',n.record_id,'problem',n.problem,'auth_user_id',n.auth_user_id)
  from okb.refusal_event n where n.at>=p_from and n.at<p_to
  union all
  select t.at,'t:'||lpad(t.event_id::text,19,'0'),'access_template_changed',null::uuid,t.changed_by_actor_id,t.code,t.reason,
   jsonb_build_object('code',t.code,'old_grants',t.old_value->'grants','new_grants',t.new_value->'grants',
    'old_description',t.old_value->>'description','new_description',t.new_value->>'description',
    'old_authority_class',t.old_value->>'authority_class','new_authority_class',t.new_value->>'authority_class')
  from okb.access_template_change t where t.at>=p_from and t.at<p_to
  union all
  select q2.at,'h:'||lpad(q2.event_id::text,19,'0'),'second_factor_set',null::uuid,q2.changed_by_actor_id,q2.new_value,q2.reason,
   jsonb_build_object('old_value',q2.old_value,'new_value',q2.new_value)
  from okb.sign_in_setting_change q2 where q2.at>=p_from and q2.at<p_to and a.authority_class='administrator'
  union all
  select g.at,g.k,g.event,null::uuid,g.actor_id,g.subject,null::text,g.details
  from okb_private.graph_batch_events(p_from,p_to) g where a.authority_class='administrator'),
 keyed as (select e.*,(extract(epoch from e.at)*1000000)::bigint micros from events e),
 page as (select * from keyed where p_cursor is null or (micros,k)<(c_at,c_key) order by micros desc,k desc limit p_limit)
 select jsonb_build_object(
  'items',coalesce(jsonb_agg(jsonb_build_object('at',p.at,'event',p.event,'scope_id',p.scope_id,'scope_name',okb_private.scope_name(p.scope_id),
    'actor_id',p.actor_id,'actor_name',okb_private.actor_name(p.actor_id),'subject',p.subject,'reason',p.reason)||p.details order by p.micros desc,p.k desc),'[]'::jsonb),
  'next_cursor',case when count(*)=p_limit then (array_agg(p.micros::text||'/'||p.k order by p.micros,p.k))[1] end) into result
 from page p;
 return result;
end $$;
reset role;
revoke create on schema okb from okb_reader;
notify pgrst, 'reload schema';

-- ===================================================================
-- 8ab. Reads cost in step with their data. Upgrade 0011-cost-growth.
-- ===================================================================
-- The audit log reads the caller's readable records once, as a set, for the moves, in place of a check of the
-- caller's grants for each row. It reads the moves and deletions with the caller's grants read once. Each kind of
-- event applies the cursor and takes one page before the merge.
-- The moves and deletions in a period the caller reads, as the reader's row rules give them, from the caller's grants
-- read once.
grant create on schema okb_private to okb_identity;
set role okb_identity;
create or replace function okb_private.audit_moves(p_from timestamptz, p_to timestamptz) returns setof okb.record_move
language sql stable security definer set search_path=pg_catalog as $$
 with g as materialized (select * from okb_private.read_grants())
 select m.* from okb.record_move m where m.moved_at>=p_from and m.moved_at<p_to
  and exists(select 1 from g where g.scope_id in (m.from_scope_id,m.to_scope_id) and (g.record_kinds is null or m.kind=any(g.record_kinds))
   and (g.record_id is null or g.record_id=m.record_id) and (not g.own_records or okb_private.is_own_record(g.actor_id,m.record_id)))
$$;
create or replace function okb_private.audit_deletions(p_from timestamptz, p_to timestamptz) returns setof okb.record_deletion
language sql stable security definer set search_path=pg_catalog as $$
 select d.* from okb.record_deletion d where d.deleted_at>=p_from and d.deleted_at<p_to
  and d.record_id in (select okb_private.readable_records())
$$;
reset role;
revoke create on schema okb_private from okb_identity;
revoke all on function okb_private.audit_moves(timestamptz,timestamptz), okb_private.audit_deletions(timestamptz,timestamptz) from public, anon, authenticated;
grant execute on function okb_private.audit_moves(timestamptz,timestamptz), okb_private.audit_deletions(timestamptz,timestamptz) to okb_reader;
grant create on schema okb to okb_reader;
set role okb_reader;
-- What happened from p_from until p_to, newest first, as far as the caller may read. Each item
-- names its time, event, scope, actor and subject, with the ids that lead to the full entry. A
-- private scope's handing on is scope_handed_on, and an administrator sees no description of a
-- deleted private scope, nor its grants, unless they deleted it. A refused change is change_refused,
-- for the refused actor, an administrator, and a private scope's owner, with the scope only for a
-- reader who can see it. A change to an access template is access_template_changed. A scope's making
-- is scope_created, with the reason it was added. A change of the second factor is second_factor_set,
-- for administrators. Each batch graph-reader sent and closed is graph_batch_sent and graph_batch_saved, for
-- administrators.
create or replace function okb.okb_get_audit(p_from timestamptz, p_to timestamptz, p_cursor text default null, p_limit integer default 100)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog as $$
declare a okb.actor; c_at bigint; c_key text; result jsonb;
begin
 a:=okb_private.read_actor();
 if p_limit is null or p_limit not between 1 and 100 then raise exception 'Limit must be 1 through 100' using errcode='22023'; end if;
 if p_from is null or p_to is null or p_from>=p_to then raise exception 'A period needs a start before its end' using errcode='22023'; end if;
 if p_cursor is not null then
  if p_cursor !~ '^[0-9]+/[a-z]:[0-9a-f-]+$' then raise exception 'Invalid audit cursor' using errcode='22023'; end if;
  c_at:=split_part(p_cursor,'/',1)::bigint; c_key:=split_part(p_cursor,'/',2);
 end if;
 with readable as materialized (select okb_private.readable_records() record_id),
 events as (
  (select * from (
  select v.recorded_at at,'v:'||v.version_id::text k,'record_saved' event,r.scope_id,v.executor_actor_id actor_id,v.title subject,v.change_reason reason,
   jsonb_build_object('record_id',v.record_id,'kind',r.kind,'version_id',v.version_id,'version_number',v.version_number,
    'authorisation_id',v.authorisation_id,'accountable_human_id',v.accountable_human_id,'accountable_human_name',okb_private.actor_name(v.accountable_human_id)) details
  from okb_private.audit_versions(p_from,p_to) v cross join lateral (select v.kind,v.scope_id) r) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select d.deleted_at,'d:'||d.deletion_id::text,'record_deleted',d.scope_id,d.executor_actor_id,d.kind,d.reason,
   jsonb_build_object('record_id',d.record_id,'kind',d.kind,'deletion_id',d.deletion_id,'authorisation_id',d.authorisation_id,
    'accountable_human_id',d.accountable_human_id,'accountable_human_name',okb_private.actor_name(d.accountable_human_id),
    'approved_by_actor_id',z.issued_by_actor_id,'approved_by_name',okb_private.actor_name(z.issued_by_actor_id),'content_sha256',d.content_sha256)
  from okb_private.audit_deletions(p_from,p_to) d left join okb.authorisation z on z.authorisation_id=d.authorisation_id) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select m.moved_at,'m:'||m.move_id::text,'record_moved',m.to_scope_id,m.executor_actor_id,
   coalesce(case when m.record_id in (select x.record_id from readable x) then
    (select v.title from okb.record_version v where v.record_id=m.record_id order by v.change_no desc limit 1) end,m.kind),m.reason,
   jsonb_build_object('record_id',m.record_id,'kind',m.kind,'move_id',m.move_id,'request_id',m.request_id,
    'from_scope_id',m.from_scope_id,'from_scope_name',okb_private.scope_name(m.from_scope_id),
    'to_scope_id',m.to_scope_id,'to_scope_name',okb_private.scope_name(m.to_scope_id))
   ||case when a.authority_class='administrator' then jsonb_build_object('losing_access',m.losing_access,'gaining_access',m.gaining_access) else '{}'::jsonb end
  from okb_private.audit_moves(p_from,p_to) m) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select c.at,'c:'||lpad(c.event_id::text,19,'0'),case c.field when 'owner_actor_id' then 'scope_handed_on'
    when 'is_private' then case when c.new_value='true' then 'sessions_made_private' else 'sessions_made_ordinary' end else 'scope_renamed' end,c.scope_id,c.changed_by_actor_id,
   case c.field when 'owner_actor_id' then okb_private.actor_name(c.new_value::uuid) when 'is_private' then okb_private.scope_name(c.scope_id) else c.new_value end,c.reason,
   jsonb_build_object('field',c.field,'old_value',c.old_value,'new_value',c.new_value)
   ||case when c.field='owner_actor_id' then jsonb_build_object('old_owner_name',okb_private.actor_name(c.old_value::uuid),
    'new_owner_name',okb_private.actor_name(c.new_value::uuid)) else '{}'::jsonb end
  from okb.scope_change c where c.at>=p_from and c.at<p_to) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select s.created_at,'o:'||s.scope_id::text,'scope_created',s.scope_id,s.created_by,s.display_name,coalesce(s.created_reason,'Made at setup'),
   jsonb_build_object('code',s.code,'description',s.description,'is_private',s.is_private,'owner_name',okb_private.actor_name(s.owner_actor_id))
  from okb.scope s where s.created_at>=p_from and s.created_at<p_to) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select x.at,'x:'||lpad(x.event_id::text,19,'0'),'scope_deleted',null::uuid,x.deleted_by_actor_id,x.display_name,x.reason,
   jsonb_build_object('deleted_scope_id',x.scope_id,'code',x.code,'is_private',x.is_private,
    'description',case when x.is_private and x.deleted_by_actor_id<>a.actor_id then null else x.description end,
    'grants_removed',case when x.is_private and x.deleted_by_actor_id<>a.actor_id then null else x.grants_removed end)
  from okb.scope_deletion x where x.at>=p_from and x.at<p_to) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select z.issued_at,'g:'||z.authorisation_id::text,case when z.mode='explicit_approval' then 'approval_given' else 'grant_issued' end,z.scope_id,z.issued_by_actor_id,
   okb_private.actor_name(z.executor_actor_id),z.reason,
   jsonb_build_object('authorisation_id',z.authorisation_id,'executor_actor_id',z.executor_actor_id,'allowed_actions',z.allowed_actions,
    'record_kinds',z.record_kinds,'record_id',z.record_id,'own_records',z.own_records,'expires_at',z.expires_at)
  from okb.authorisation z where z.issued_at>=p_from and z.issued_at<p_to) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select z.revoked_at,'r:'||z.authorisation_id::text,'grant_revoked',z.scope_id,z.revoked_by_actor_id,
   okb_private.actor_name(z.executor_actor_id),z.revocation_reason,
   jsonb_build_object('authorisation_id',z.authorisation_id,'executor_actor_id',z.executor_actor_id,'allowed_actions',z.allowed_actions,'record_kinds',z.record_kinds)
  from okb.authorisation z where z.revoked_at>=p_from and z.revoked_at<p_to) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select c.changed_at,'a:'||c.change_id::text,case when c.old_value is null then 'actor_created' else 'actor_changed' end,null::uuid,c.changed_by_actor_id,
   okb_private.actor_name(c.actor_id),null::text,
   jsonb_build_object('changed_actor_id',c.actor_id)||case when c.old_value is null then '{}'::jsonb
    else jsonb_build_object('field',c.field,'old_value',c.old_value,'new_value',c.new_value) end
  from okb.actor_change c where c.changed_at>=p_from and c.changed_at<p_to and (c.old_value is not null or c.field='actor_id')) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select f.at,'f:'||lpad(f.event_id::text,19,'0'),'file_'||f.event,f.scope_id,f.actor_id,f.name,null::text,
   jsonb_build_object('object_id',f.object_id,'previous_name',f.previous_name,'attributed_by',f.attributed_by,'login',f.login)
  from okb.file_event f where f.at>=p_from and f.at<p_to) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select s.at,'s:'||lpad(s.event_id::text,19,'0'),s.event,null::uuid,s.actor_id,okb_private.actor_name(s.actor_id),null::text,
   jsonb_build_object('session_id',s.session_id,'auth_user_id',s.auth_user_id,'user_agent',s.user_agent,'ip',s.ip)
  from okb.sign_in_event s where s.at>=p_from and s.at<p_to) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select n.at,'n:'||lpad(n.event_id::text,19,'0'),'change_refused',
   case when a.authority_class='administrator' or okb_private.can_see_scope(n.scope_id) or okb_private.scope_owner(n.scope_id)=a.actor_id then n.scope_id end,
   n.actor_id,n.problem,null::text,
   jsonb_build_object('function',n.function_name,'kind',n.kind,'record_id',n.record_id,'problem',n.problem,'auth_user_id',n.auth_user_id)
  from okb.refusal_event n where n.at>=p_from and n.at<p_to) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select t.at,'t:'||lpad(t.event_id::text,19,'0'),'access_template_changed',null::uuid,t.changed_by_actor_id,t.code,t.reason,
   jsonb_build_object('code',t.code,'old_grants',t.old_value->'grants','new_grants',t.new_value->'grants',
    'old_description',t.old_value->>'description','new_description',t.new_value->>'description',
    'old_authority_class',t.old_value->>'authority_class','new_authority_class',t.new_value->>'authority_class')
  from okb.access_template_change t where t.at>=p_from and t.at<p_to) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select q2.at,'h:'||lpad(q2.event_id::text,19,'0'),'second_factor_set',null::uuid,q2.changed_by_actor_id,q2.new_value,q2.reason,
   jsonb_build_object('old_value',q2.old_value,'new_value',q2.new_value)
  from okb.sign_in_setting_change q2 where q2.at>=p_from and q2.at<p_to and a.authority_class='administrator') b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select g.at,g.k,g.event,null::uuid,g.actor_id,g.subject,null::text,g.details
  from okb_private.graph_batch_events(p_from,p_to) g where a.authority_class='administrator') b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)),
 keyed as (select e.*,(extract(epoch from e.at)*1000000)::bigint micros from events e),
 page as (select * from keyed where p_cursor is null or (micros,k)<(c_at,c_key) order by micros desc,k desc limit p_limit)
 select jsonb_build_object(
  'items',coalesce(jsonb_agg(jsonb_build_object('at',p.at,'event',p.event,'scope_id',p.scope_id,'scope_name',okb_private.scope_name(p.scope_id),
    'actor_id',p.actor_id,'actor_name',okb_private.actor_name(p.actor_id),'subject',p.subject,'reason',p.reason)||p.details order by p.micros desc,p.k desc),'[]'::jsonb),
  'next_cursor',case when count(*)=p_limit then (array_agg(p.micros::text||'/'||p.k order by p.micros,p.k))[1] end) into result
 from page p;
 return result;
end $$;
reset role;
revoke create on schema okb from okb_reader;
notify pgrst, 'reload schema';
-- Finding the unowned activities reads each owner's grants in the scope once, as a set, in place of
-- owner_ok for each activity.
grant create on schema okb_private to okb_identity;
set role okb_identity;
-- The read grants in a scope of each of the people named, who are enabled human actors.
create or replace function okb_private.owner_grants(p_scope uuid, p_owners uuid[])
returns table(owner_id uuid, record_kinds text[], record_id uuid, own_records boolean)
language sql stable security definer set search_path=pg_catalog as $$
 select x.actor_id,g.record_kinds,g.record_id,g.own_records
 from okb.actor x cross join lateral okb_private.read_grants(x.actor_id) g
 where x.actor_id=any(p_owners) and x.actor_kind='human' and x.enabled and g.scope_id=p_scope
$$;
reset role;
revoke create on schema okb_private from okb_identity;
revoke all on function okb_private.owner_grants(uuid,uuid[]) from public, anon, authenticated;
grant execute on function okb_private.owner_grants(uuid,uuid[]) to okb_reader;

grant create on schema okb to okb_reader;
set role okb_reader;
-- The activities in a scope the caller may read whose latest version has no owner, or an owner who
-- is not an enabled person who can read activities in the scope. An actor who cannot read the
-- scope gets none.
create or replace function okb.okb_find_unowned(p_scope_id uuid) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
begin
 perform okb_private.read_actor();
 if p_scope_id is null or not okb_private.can_read_scope(p_scope_id) then return jsonb_build_object('items','[]'::jsonb); end if;
 return jsonb_build_object('items',coalesce((
  with l as materialized (select o.*,case when coalesce(o.payload->>'owner_actor_id','') ~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
     then (o.payload->>'owner_actor_id')::uuid end owner_id
    from (select distinct on(v.record_id) v.* from okb.record_version v join okb.record r using(record_id)
     where r.kind='activity' and r.scope_id=p_scope_id and r.deleted_at is null and r.record_id in (select okb_private.readable_records(p_scope_id,'activity',null,null,null))
     order by v.record_id,v.change_no desc) o),
  g as materialized (select * from okb_private.owner_grants(p_scope_id,array(select distinct l.owner_id from l where l.owner_id is not null)))
  select jsonb_agg(jsonb_build_object('record_id',l.record_id,'index',l.payload->>'index','title',l.title,
   'activity_kind',l.payload->>'activity_kind','owner_actor_id',l.payload->>'owner_actor_id','owner_label',l.payload->>'owner_label')
   order by l.payload->>'index' nulls last,l.title,l.record_id)
  from l
  where not exists(select 1 from g where g.owner_id=l.owner_id and (g.record_kinds is null or 'activity'=any(g.record_kinds))
   and (g.record_id is null or g.record_id=l.record_id) and (not g.own_records or okb_private.is_own_record(g.owner_id,l.record_id)))),'[]'::jsonb));
end $$;
reset role;
revoke create on schema okb from okb_reader;

-- The task functions read a scope's activities in one query, in place of paging through them 100 at a time,
-- each page reading the scope's whole history again.
grant create on schema okb_private to okb_identity;
set role okb_identity;
-- The progress of the activities the caller reads, as okb_get_progress gives it: one page, or with p_all every activity
-- after the cursor, with no next cursor.
create or replace function okb_private.progress_of(p_cutoff bigint, p_observed_at timestamptz, p_cursor uuid, p_limit integer, p_scope_id uuid, p_all boolean)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog set "TimeZone" to 'UTC' as $$
declare rr uuid[]; m bigint; c bigint; obs timestamptz:=coalesce(p_observed_at,clock_timestamp()); latest_time timestamptz; result jsonb;
begin
 perform okb_private.read_actor();
 rr:=array(select okb_private.readable_records());
 select coalesce(max(v.change_no),0) into m from okb.record_version v where v.record_id in (select unnest(rr));
 if p_cutoff is not null and (p_cutoff<0 or p_cutoff>m) then raise exception 'Cutoff outside accessible history' using errcode='22023'; end if;
 c:=coalesce(p_cutoff,m);
 if (not p_all and (p_limit is null or p_limit not between 1 and 100)) or not isfinite(obs) or obs>clock_timestamp() then raise exception 'Invalid progress page or observation time' using errcode='22023'; end if;
 select max(v.recorded_at) into latest_time from okb.record_version v join okb.record r using(record_id) where v.change_no<=c and (p_scope_id is null or r.scope_id=p_scope_id) and r.record_id in (select unnest(rr));
 if obs<latest_time then raise exception 'Observation time precedes selected content' using errcode='22023'; end if;
 with hist as (
  select v.*,r.scope_id,okb_private.activity_state(v.payload->>'state') state,
   lag(okb_private.activity_state(v.payload->>'state')) over(partition by v.record_id order by v.change_no) prior_state
  from okb.record_version v join okb.record r using(record_id) where r.kind='activity' and r.deleted_at is null and r.record_id in (select unnest(rr)) and v.change_no<=c and (p_scope_id is null or r.scope_id=p_scope_id)
 ), latest as (select distinct on(record_id) * from hist order by record_id,change_no desc),
 times as (select record_id,min(recorded_at) first_saved_at,min(recorded_at) filter(where state='in_progress' and prior_state is distinct from 'in_progress') started_at,
  max(recorded_at) filter(where state='completed' and prior_state is distinct from 'completed') finished_at from hist group by record_id),
 page as (select l.*,t.first_saved_at,t.started_at,case when l.state='completed' then t.finished_at else null end actual_finish
  from latest l join times t using(record_id) where p_cursor is null or l.record_id>p_cursor order by l.record_id limit case when p_all then null else p_limit end),
 items as (select q.record_id,to_jsonb(q)||jsonb_build_object(
  'assignee_name',okb_private.actor_name((q.payload->>'assignee_actor_id')::uuid),
  'creator_actor_id',case when q.payload->>'activity_kind'='plan' then (select okb_private.actor_person(o.created_by) from okb.record o where o.record_id=q.record_id) end,
  'creator_name',case when q.payload->>'activity_kind'='plan' then (select okb_private.actor_name(okb_private.actor_person(o.created_by)) from okb.record o where o.record_id=q.record_id) end,
  'baseline_finish_variance_seconds',extract(epoch from (q.actual_finish-(q.payload->>'baseline_finish_at')::timestamptz)),
  'forecast_finish_variance_seconds',extract(epoch from (q.actual_finish-(q.payload->>'forecast_finish_at')::timestamptz)),
  'baseline_overdue_seconds',case when q.payload->>'state' not in ('completed','cancelled') and q.payload->>'baseline_finish_at' is not null then greatest(0,extract(epoch from(obs-(q.payload->>'baseline_finish_at')::timestamptz))) else null end,
  'forecast_overdue_seconds',case when q.payload->>'state' not in ('completed','cancelled') and q.payload->>'forecast_finish_at' is not null then greatest(0,extract(epoch from(obs-(q.payload->>'forecast_finish_at')::timestamptz))) else null end,
  'overdue_seconds',case when q.payload->>'state' not in ('completed','cancelled') and coalesce(q.payload->>'forecast_finish_at',q.payload->>'baseline_finish_at') is not null then greatest(0,extract(epoch from(obs-coalesce(q.payload->>'forecast_finish_at',q.payload->>'baseline_finish_at')::timestamptz))) else null end,
  'dependencies',coalesce((select jsonb_agg(jsonb_build_object('record_id',d.record_id,'referenced_version_id',vl.target_version_id,'current_version_id',d.version_id,'state',d.state,'unfinished',d.state<>'completed') order by d.record_id)
   from okb.version_link vl join okb.record_version referenced on referenced.version_id=vl.target_version_id
   join latest d on d.record_id=referenced.record_id where vl.source_version_id=q.version_id and vl.relation='depends_on'),'[]'::jsonb),
  'parent',(select jsonb_build_object('record_id',referenced.record_id,'referenced_version_id',vl.target_version_id)
   from okb.version_link vl join okb.record_version referenced on referenced.version_id=vl.target_version_id
   join latest pl on pl.record_id=referenced.record_id where vl.source_version_id=q.version_id and vl.relation='parent'),
  -- The activity's links to evidence, and the evidence linked to a version of the activity that
  -- differs from this one only in its state.
  'evidence',coalesce((select jsonb_agg(e.item order by e.record_id,e.referenced_version_id) from (
   select referenced.record_id,vl.target_version_id referenced_version_id,jsonb_build_object('record_id',referenced.record_id,'referenced_version_id',vl.target_version_id,
    'current_version_id',(select cv.version_id from okb.record_version cv where cv.record_id=referenced.record_id and cv.change_no<=c order by cv.change_no desc limit 1),
    'title',referenced.title,'standing',referenced.payload->>'standing','deleted',er.deleted_at is not null) item
   from okb.version_link vl join okb.record_version referenced on referenced.version_id=vl.target_version_id
   join okb.record er on er.record_id=referenced.record_id where vl.source_version_id=q.version_id and vl.relation='supports' and er.kind='evidence' and er.record_id in (select unnest(rr))
   union all
   select ev.record_id,ev.version_id,jsonb_build_object('record_id',ev.record_id,'referenced_version_id',ev.version_id,'current_version_id',ev.version_id,
    'title',ev.title,'standing',ev.payload->>'standing','deleted',false)
   from okb_private.evidence_through_state(q.record_id,q.title,q.payload,c) t join okb.record_version ev on ev.version_id=t.version_id
   where t.record_id in (select unnest(rr)) and not exists(select 1 from okb.version_link ol join okb.record_version ot on ot.version_id=ol.target_version_id
    where ol.source_version_id=q.version_id and ol.relation='supports' and ot.record_id=t.record_id)) e),'[]'::jsonb)) item from page q),
 counts as (select state,count(*) n from latest group by state)
 select jsonb_build_object('cutoff',c,'observed_at',obs,'counts',
  '{"pending":0,"in_progress":0,"paused":0,"completed":0,"cancelled":0}'::jsonb||coalesce((select jsonb_object_agg(state,n) from counts),'{}'::jsonb),
  'items',coalesce((select jsonb_agg(item order by record_id) from items),'[]'::jsonb),
  'next_cursor',case when not p_all and (select count(*) from page)=p_limit then (select record_id from page order by record_id desc limit 1) end) into result;
 return result;
end $$;
create or replace function okb_private.read_progress(p_cutoff bigint, p_observed_at timestamptz, p_cursor uuid, p_limit integer, p_scope_id uuid)
returns jsonb language sql stable security definer set search_path=pg_catalog as $$
 select okb_private.progress_of(p_cutoff,p_observed_at,p_cursor,p_limit,p_scope_id,false)
$$;
reset role;
revoke create on schema okb_private from okb_identity;
revoke all on function okb_private.progress_of(bigint,timestamptz,uuid,integer,uuid,boolean) from public, anon, authenticated;
grant execute on function okb_private.progress_of(bigint,timestamptz,uuid,integer,uuid,boolean) to okb_owner, okb_reader;

-- The activities in a scope, as okb_get_progress gives them, read in one query.
set role okb_owner;
create or replace function okb_task.activities(p_scope_id uuid) returns jsonb
language sql stable security definer set search_path=pg_catalog as $$
 select okb_private.progress_of(null,null,null,null,p_scope_id,true)->'items'
$$;
reset role;
revoke all on function okb_task.activities(uuid) from public, anon;
grant execute on function okb_task.activities(uuid) to authenticated;

-- A move's preview reads each enabled actor's read grants once, as a set, in place of two grant checks for each
-- actor and record.
grant create on schema okb_private to okb_identity;
set role okb_identity;
-- What a move of p_records to p_to would do: the records, their scope, each link between one of
-- them and a record outside them, each record the move refuses and why, and each enabled actor
-- who would lose or gain read access to them, from each actor's read grants, read once. Every list is sorted, so two answers compare equal.
create or replace function okb_private.move_facts(p_records uuid[], p_to uuid) returns jsonb
language sql stable security definer set search_path=pg_catalog as $$
 with recs as (
  select r.record_id,r.kind,r.scope_id,r.deleted_at,
   (select v.title from okb.record_version v where v.record_id=r.record_id order by v.change_no desc limit 1) title
  from okb.record r where r.record_id=any(p_records)),
 mine as (select v.version_id,v.record_id from okb.record_version v where v.record_id in (select record_id from recs)),
 outside as (
  select distinct m.record_id,ov.record_id linked_record_id,l.relation,
   case when l.source_version_id=m.version_id then 'links_to' else 'linked_from' end direction
  from mine m join okb.version_link l on m.version_id in (l.source_version_id,l.target_version_id)
  join okb.record_version ov on ov.version_id=case when l.source_version_id=m.version_id then l.target_version_id else l.source_version_id end
  where ov.record_id not in (select record_id from recs)),
 refused as (
  select record_id,'The record was deleted' reason from recs where deleted_at is not null
  union all
  select record_id,'The record holds a glossary term or a record kind of the data dictionary' from recs
   where exists(select 1 from okb.glossary_term g where g.record_id=recs.record_id) or exists(select 1 from okb.dictionary_table d where d.record_id=recs.record_id)
  union all
  select record_id,'A live grant or an unused approval names the record: '||string_agg(z.authorisation_id::text,', ' order by z.authorisation_id)
  from recs join okb.authorisation z using(record_id)
  where z.revoked_at is null and (z.expires_at is null or z.expires_at>clock_timestamp())
   and z.consumed_version_id is null and z.consumed_deletion_id is null
  group by record_id),
 grants as materialized (
  select a.actor_id,a.display_name,g.scope_id,g.record_kinds,g.record_id,g.own_records
  from okb.actor a cross join lateral okb_private.read_grants(a.actor_id) g
  where a.enabled and (g.scope_id=p_to or g.scope_id in (select scope_id from recs))),
 access as (
  select a.actor_id,a.display_name,r.record_id,
   exists(select 1 from grants g where g.actor_id=a.actor_id and g.scope_id=r.scope_id and (g.record_kinds is null or r.kind=any(g.record_kinds))
    and (g.record_id is null or g.record_id=r.record_id) and (not g.own_records or okb_private.is_own_record(a.actor_id,r.record_id))) before,
   exists(select 1 from grants g where g.actor_id=a.actor_id and g.scope_id=p_to and (g.record_kinds is null or r.kind=any(g.record_kinds))
    and (g.record_id is null or g.record_id=r.record_id) and (not g.own_records or okb_private.is_own_record(a.actor_id,r.record_id))) after
  from (select distinct actor_id,display_name from grants) a cross join recs r)
 select jsonb_build_object(
  'from_scope_id',case when (select count(distinct scope_id) from recs)=1 then (select min(scope_id::text) from recs)::uuid end,
  'from_scope_name',case when (select count(distinct scope_id) from recs)=1 then okb_private.scope_name((select min(scope_id::text) from recs)::uuid) end,
  'to_scope_name',okb_private.scope_name(p_to),
  'records',coalesce((select jsonb_agg(jsonb_build_object('record_id',record_id,'kind',kind,'title',title) order by record_id) from recs),'[]'::jsonb),
  'outside_links',coalesce((select jsonb_agg(jsonb_build_object('record_id',o.record_id,'linked_record_id',o.linked_record_id,
     'linked_title',(select v.title from okb.record_version v where v.record_id=o.linked_record_id order by v.change_no desc limit 1),
     'linked_scope_name',(select okb_private.scope_name(x.scope_id) from okb.record x where x.record_id=o.linked_record_id),
     'relation',o.relation,'direction',o.direction) order by o.record_id,o.linked_record_id,o.relation,o.direction) from outside o),'[]'::jsonb),
  'refused',coalesce((select jsonb_agg(jsonb_build_object('record_id',record_id,'reason',reason) order by record_id,reason) from refused),'[]'::jsonb),
  'losing_access',coalesce((select jsonb_agg(x order by x->>'actor_id') from (select jsonb_build_object('actor_id',actor_id,'name',display_name,
     'record_ids',jsonb_agg(record_id order by record_id)) x from access where before and not after group by actor_id,display_name) q),'[]'::jsonb),
  'gaining_access',coalesce((select jsonb_agg(x order by x->>'actor_id') from (select jsonb_build_object('actor_id',actor_id,'name',display_name,
     'record_ids',jsonb_agg(record_id order by record_id)) x from access where after and not before group by actor_id,display_name) q),'[]'::jsonb))
$$;
reset role;
revoke create on schema okb_private from okb_identity;

-- ===================================================================

-- ===================================================================
-- 8ac. A routine's version in force. Upgrades 0013-routine-in-force and 0016-routine-in-force-later-links.
-- ===================================================================
grant create on schema okb to okb_reader;
set role okb_reader;
-- Each routine of the model p_model that is in force, or the one p_routine names by its id, its name, or both, in any
-- case. A routine is a routine or route_group node of a version; a version with neither is one routine, named by the
-- version's title. An approval is a version of a decision record, made, with its decision text and decided_on set,
-- that links to a version of the model with supports. It approves the routine its title names as ", routine <id>
-- <name>,", or, when its title names no routine of that version, every routine of it. The approval is the version whose
-- save set the decision text, as OKB asks decide for that save alone, with its own title, decided_on and supports links. A
-- link saved first, with okb_link while the question is undecided, is carried into that save. It counts while the
-- record's latest version still holds that decision text. A later save of the decision, by anyone, that relinks, retitles
-- or clears decided_on changes nothing: only a new made decision moves the version in force. A request for changes links with
-- describes, and approves nothing. The routine's version in force is the one its newest approval supports: the latest
-- decided_on, then the latest save. The answer is null when the actor may not read the model, and names each routine's
-- version, the change_no okb_get_record takes as p_cutoff to read it, its approval and who made it, and how many newer
-- versions of the model wait for their own approval.
create or replace function okb.okb_routine_in_force(p_model uuid, p_routine text default null) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare m okb.record; latest okb.record_version; result jsonb;
begin
 perform okb_private.read_actor();
 select * into m from okb.record where record_id=p_model and kind='model' and deleted_at is null;
 if not found then return null; end if;
 select * into latest from okb.record_version where record_id=p_model order by change_no desc limit 1;
 if not found then return null; end if;
 with versions as (
  select v.version_id,v.version_number,v.change_no,v.title,v.payload from okb.record_version v where v.record_id=p_model),
 grouped as (
  select v.version_id,coalesce(n->'attributes'->>'reference','') ref,n->>'label' label,n->>'type' rtype,coalesce(n->'attributes'->>'plugin','') plugin
  from versions v cross join lateral jsonb_array_elements(case when jsonb_typeof(v.payload->'graph'->'nodes')='array' then v.payload->'graph'->'nodes' else '[]'::jsonb end) n
  where n->>'type' in ('routine','route_group')),
 routines as (
  select g.*,btrim(case when g.ref='' then g.label else g.ref||' '||g.label end) rname from grouped g
  union all
  select v.version_id,'',v.title,'model','',v.title from versions v where not exists(select 1 from grouped g where g.version_id=v.version_id)),
 latest_decisions as (
  select distinct on (d.record_id) d.* from okb.record_version d join okb.record dr on dr.record_id=d.record_id
  where dr.kind='decision' and dr.deleted_at is null and dr.scope_id=m.scope_id
  order by d.record_id,d.change_no desc),
 made as (
  select distinct on (d.record_id) d.* from okb.record_version d join latest_decisions ld on ld.record_id=d.record_id
  left join okb.record_version prev on prev.version_id=d.previous_version_id
  where (prev.version_id is null or prev.payload->'decision' is distinct from d.payload->'decision')
   and d.payload->>'decision'<>'' and d.payload->'decided_on'<>'null'::jsonb and ld.payload->'decision'=d.payload->'decision'
  order by d.record_id,d.change_no desc),
 decisions as (
  select md.record_id,md.version_id,md.title,md.change_no,md.executor_actor_id,md.payload from made md),
 approvals as (
  select r.rname,r.ref,r.label,r.rtype,r.plugin,v.version_id,v.version_number,v.change_no version_change_no,v.payload->>'model_kind' model_kind,
   d.record_id decision_id,d.version_id decision_version_id,d.title decision_title,d.payload->>'decided_on' decided_on,d.change_no decision_change_no,
   d.executor_actor_id decided_by
  from decisions d join okb.version_link l on l.source_version_id=d.version_id and l.relation='supports'
  join versions v on v.version_id=l.target_version_id
  join routines r on r.version_id=v.version_id
  where d.payload->>'decision'<>'' and d.payload->'decided_on'<>'null'::jsonb
   and (strpos(lower(d.title||','),lower(', routine '||r.rname||','))>0
    or not exists(select 1 from routines o where o.version_id=v.version_id and o.rtype<>'model'
     and strpos(lower(d.title||','),lower(', routine '||o.rname||','))>0))),
 in_force as (
  select distinct on (lower(a.rname)) a.* from approvals a
  where p_routine is null or lower(btrim(p_routine)) in (lower(a.rname),lower(a.ref),lower(a.label))
  order by lower(a.rname),a.decided_on desc,a.decision_change_no desc)
 select jsonb_build_object('model_id',m.record_id,'scope_id',m.scope_id,'title',latest.title,
  'latest_version_id',latest.version_id,'latest_version_number',latest.version_number,
  'routines',coalesce(jsonb_agg(jsonb_build_object(
   'routine',jsonb_build_object('reference',f.ref,'name',f.label,'type',f.rtype,'plugin',f.plugin),
   'version_id',f.version_id,'version_number',f.version_number,'change_no',f.version_change_no,'model_kind',f.model_kind,
   'approval',jsonb_build_object('record_id',f.decision_id,'version_id',f.decision_version_id,'title',f.decision_title,
    'decided_on',f.decided_on,'decided_by',f.decided_by,'decided_by_name',okb_private.actor_name(f.decided_by)),
   'newer_versions',(select count(*) from versions n where n.version_number>f.version_number))
   order by f.ref='',f.ref,lower(f.label)),'[]'::jsonb))
 into result from in_force f;
 return result;
end $$;
reset role;
revoke create on schema okb from okb_reader;
revoke all on function okb.okb_routine_in_force(uuid,text) from public, anon;
grant execute on function okb.okb_routine_in_force(uuid,text) to authenticated;
notify pgrst, 'reload schema';

-- ===================================================================
-- 8ad. Shared logins, with each password in Vault. Upgrade 0014-shared-logins.
-- ===================================================================
set role okb_owner;
-- Each shared login. The password is the Vault secret secret_id, and the password before the last change
-- previous_secret_id. A service and username are one login, in any case.
create table if not exists okb_private.shared_login (
 login_id uuid primary key default gen_random_uuid(),
 scope_id uuid not null references okb.scope(scope_id),
 service text not null check (btrim(service)<>'' and length(service)<=200),
 web_address text check (web_address ~ '^https?://[^[:space:]]+$' and length(web_address)<=2000),
 username text not null check (btrim(username)<>'' and length(username)<=320),
 notes text check (length(notes)<=2000),
 secret_id uuid not null unique,
 previous_secret_id uuid unique,
 password_changed_at timestamptz not null default clock_timestamp(),
 previous_changed_at timestamptz,
 added_at timestamptz not null default clock_timestamp(),
 added_by uuid not null references okb.actor(actor_id),
 changed_at timestamptz not null default clock_timestamp(),
 changed_by uuid not null references okb.actor(actor_id)
);
create unique index if not exists shared_login_service_username on okb_private.shared_login(lower(btrim(service)),lower(btrim(username)));
create index if not exists shared_login_scope_idx on okb_private.shared_login(scope_id);
create index if not exists shared_login_added_by_idx on okb_private.shared_login(added_by);
create index if not exists shared_login_changed_by_idx on okb_private.shared_login(changed_by);
alter table okb_private.shared_login enable row level security;
revoke all on okb_private.shared_login from public, anon, authenticated;

-- Each add, change, removal and opening of a shared login, for the audit log. It holds no password: fields names each
-- field a change made, password among them.
create table if not exists okb_private.shared_login_event (
 event_id bigint generated always as identity primary key,
 at timestamptz not null default clock_timestamp(),
 actor_id uuid not null references okb.actor(actor_id),
 login_id uuid not null,
 scope_id uuid not null,
 event text not null check (event in ('login_added','login_changed','login_removed','login_opened')),
 service text not null,
 username text not null,
 fields text[] not null default '{}'
);
create index if not exists shared_login_event_at_idx on okb_private.shared_login_event(at);
create index if not exists shared_login_event_actor_idx on okb_private.shared_login_event(actor_id);
alter table okb_private.shared_login_event enable row level security;
revoke all on okb_private.shared_login_event from public, anon, authenticated;
grant select, insert, update, delete on okb_private.shared_login to okb_writer;
grant select on okb_private.shared_login to okb_reader;
grant select, insert on okb_private.shared_login_event to okb_writer;
grant select on okb_private.shared_login_event to okb_reader;
reset role;

-- Vault, as the postgres login, which alone of OKB's logins reaches it. Each function takes only a shared login's
-- secret: a new one, one a login holds, or one no login holds any longer. okb_writer alone runs them.
create or replace function okb_private.login_secret_new(p_password text) returns uuid
language plpgsql volatile security definer set search_path=pg_catalog as $$
begin
 return vault.create_secret(p_password, null, 'A shared login''s password in OKB');
end $$;

create or replace function okb_private.login_secret_read(p_secret_id uuid) returns text
language sql stable security definer set search_path=pg_catalog as $$
 select s.decrypted_secret from vault.decrypted_secrets s
 where s.id=p_secret_id and exists(select 1 from okb_private.shared_login l where l.secret_id=p_secret_id or l.previous_secret_id=p_secret_id)
$$;

create or replace function okb_private.login_secret_drop(p_secret_id uuid) returns void
language sql volatile security definer set search_path=pg_catalog as $$
 delete from vault.secrets s where s.id=p_secret_id and s.description='A shared login''s password in OKB'
  and not exists(select 1 from okb_private.shared_login l where l.secret_id=p_secret_id or l.previous_secret_id=p_secret_id)
$$;
revoke all on function okb_private.login_secret_new(text), okb_private.login_secret_read(uuid), okb_private.login_secret_drop(uuid)
 from public, anon, authenticated, service_role;
grant execute on function okb_private.login_secret_new(text), okb_private.login_secret_read(uuid), okb_private.login_secret_drop(uuid)
 to okb_writer;

-- A shared login as OKB gives it, without its password.
grant create on schema okb_private to okb_reader;
set role okb_reader;
create or replace function okb_private.login_json(l okb_private.shared_login) returns jsonb
language sql stable set search_path=pg_catalog as $$
 select jsonb_build_object('login_id',l.login_id,'scope_id',l.scope_id,'scope_name',okb_private.scope_name(l.scope_id),
  'service',l.service,'web_address',l.web_address,'username',l.username,'notes',l.notes,
  'password_changed_at',l.password_changed_at,'has_previous',l.previous_secret_id is not null,
  'changed_at',l.changed_at,'changed_by_name',okb_private.actor_name(l.changed_by))
$$;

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

revoke all on function okb_private.login_json(okb_private.shared_login), okb_private.opens_logins_for(uuid,uuid),
 okb_private.opens_logins(uuid) from public, anon, authenticated;
grant execute on function okb_private.login_json(okb_private.shared_login), okb_private.opens_logins_for(uuid,uuid),
 okb_private.opens_logins(uuid) to okb_writer, okb_reader;

-- Who reads which shared logins and their events: the functions that change them, each one, and a reader the logins of
-- the scopes whose logins the actor opens.
drop policy if exists shared_login_writer_all on okb_private.shared_login;
create policy shared_login_writer_all on okb_private.shared_login for all to okb_writer using (true) with check (true);
drop policy if exists shared_login_reader_read on okb_private.shared_login;
create policy shared_login_reader_read on okb_private.shared_login for select to okb_reader using (okb_private.opens_logins(scope_id));
drop policy if exists shared_login_event_writer_all on okb_private.shared_login_event;
create policy shared_login_event_writer_all on okb_private.shared_login_event for all to okb_writer using (true) with check (true);
drop policy if exists shared_login_event_reader_read on okb_private.shared_login_event;
create policy shared_login_event_reader_read on okb_private.shared_login_event for select to okb_reader using (okb_private.opens_logins(scope_id));

-- The logins the actor opens, without passwords, those whose service, username or web address holds p_search alone
-- when it is given.
grant create on schema okb to okb_reader;
set role okb_reader;
create or replace function okb.okb_find_logins(p_search text default null) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare a okb.actor;
begin
 a:=okb_private.read_actor();
 return jsonb_build_object('administrator',a.authority_class='administrator','logins',coalesce((
  select jsonb_agg(okb_private.login_json(l) order by lower(l.service),lower(l.username))
  from okb_private.shared_login l
  where okb_private.opens_logins(l.scope_id)
   and (nullif(btrim(p_search),'') is null or strpos(lower(concat_ws(' ',l.service,l.username,l.web_address)),lower(btrim(p_search)))>0)),'[]'::jsonb));
end $$;
reset role;
revoke create on schema okb from okb_reader;
revoke create on schema okb_private from okb_reader;
revoke all on function okb.okb_find_logins(text) from public, anon;
grant execute on function okb.okb_find_logins(text) to authenticated;

-- The bodies of the functions that change shared logins. A refusal names no value given, so no password reaches the
-- refusal log.
grant create on schema okb_private to okb_writer;
set role okb_writer;
create or replace function okb_private.save_login(p_login uuid, p_scope text, p_service text, p_web_address text,
 p_username text, p_notes text, p_password text) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog set "TimeZone" to 'UTC' as $$
declare a okb.actor; l okb_private.shared_login; was okb_private.shared_login; sid uuid; s text:=lower(btrim(coalesce(p_scope,'')));
 fields text[]:='{}'; old_secret uuid;
begin
 perform okb_private.lock_writes(); a:=okb_private.current_actor();
 if a.actor_kind<>'human' or a.authority_class<>'administrator' then
  raise exception 'Only a person who is an administrator adds or changes a shared login' using errcode='42501'; end if;
 if p_password is not null and (p_password='' or length(p_password)>256) then
  raise exception 'A password holds 1 to 256 characters' using errcode='22023'; end if;
 if s<>'' then
  if s ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
   select scope_id into sid from okb.scope where scope_id=s::uuid and enabled and not is_private;
  else
   select min(scope_id::text)::uuid into sid from okb.scope where (code=s or lower(btrim(display_name))=s) and enabled and not is_private having count(*)=1;
  end if;
  if sid is null then raise exception 'That scope is not one an administrator keeps a shared login in. Name an enabled scope that is not private, by its id, code or name' using errcode='22023'; end if;
 end if;
 if p_login is null then
  -- A new login.
  if sid is null or btrim(coalesce(p_service,''))='' or btrim(coalesce(p_username,''))='' or p_password is null then
   raise exception 'A new shared login needs its scope, service, username and password' using errcode='22023'; end if;
  insert into okb_private.shared_login(scope_id,service,web_address,username,notes,secret_id,added_by,changed_by)
  values(sid,btrim(p_service),nullif(btrim(p_web_address),''),btrim(p_username),nullif(btrim(p_notes),''),
   okb_private.login_secret_new(p_password),a.actor_id,a.actor_id)
  returning * into l;
  insert into okb_private.shared_login_event(actor_id,login_id,scope_id,event,service,username)
  values(a.actor_id,l.login_id,l.scope_id,'login_added',l.service,l.username);
  return jsonb_build_object('saved','added','login',okb_private.login_json(l));
 end if;
 -- A change: each field given replaces the one held, an empty web address or notes clears it, and a new password
 -- moves the one held to the previous password, and deletes the one before it.
 select * into was from okb_private.shared_login where login_id=p_login for update;
 if not found then raise exception 'No shared login has that login_id' using errcode='22023'; end if;
 l:=was;
 if sid is not null then l.scope_id:=sid; end if;
 if p_service is not null then
  if btrim(p_service)='' then raise exception 'A shared login keeps a service' using errcode='22023'; end if;
  l.service:=btrim(p_service); end if;
 if p_username is not null then
  if btrim(p_username)='' then raise exception 'A shared login keeps a username' using errcode='22023'; end if;
  l.username:=btrim(p_username); end if;
 if p_web_address is not null then l.web_address:=nullif(btrim(p_web_address),''); end if;
 if p_notes is not null then l.notes:=nullif(btrim(p_notes),''); end if;
 fields:=array_remove(array[
  case when l.scope_id is distinct from was.scope_id then 'scope' end,
  case when l.service is distinct from was.service then 'service' end,
  case when l.web_address is distinct from was.web_address then 'web_address' end,
  case when l.username is distinct from was.username then 'username' end,
  case when l.notes is distinct from was.notes then 'notes' end,
  case when p_password is not null then 'password' end],null);
 if cardinality(fields)=0 then return jsonb_build_object('saved','unchanged','login',okb_private.login_json(was)); end if;
 if p_password is not null then
  old_secret:=was.previous_secret_id;
  l.previous_secret_id:=was.secret_id; l.previous_changed_at:=was.password_changed_at;
  l.secret_id:=okb_private.login_secret_new(p_password); l.password_changed_at:=clock_timestamp();
 end if;
 l.changed_at:=clock_timestamp(); l.changed_by:=a.actor_id;
 update okb_private.shared_login x set scope_id=l.scope_id,service=l.service,web_address=l.web_address,username=l.username,notes=l.notes,
  secret_id=l.secret_id,previous_secret_id=l.previous_secret_id,password_changed_at=l.password_changed_at,previous_changed_at=l.previous_changed_at,
  changed_at=l.changed_at,changed_by=l.changed_by
 where x.login_id=l.login_id returning * into l;
 if old_secret is not null then perform okb_private.login_secret_drop(old_secret); end if;
 insert into okb_private.shared_login_event(actor_id,login_id,scope_id,event,service,username,fields)
 values(a.actor_id,l.login_id,l.scope_id,'login_changed',l.service,l.username,fields);
 return jsonb_build_object('saved','changed','fields',to_jsonb(fields),'login',okb_private.login_json(l));
end $$;

create or replace function okb_private.remove_login(p_login uuid) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare a okb.actor; l okb_private.shared_login;
begin
 perform okb_private.lock_writes(); a:=okb_private.current_actor();
 if a.actor_kind<>'human' or a.authority_class<>'administrator' then
  raise exception 'Only a person who is an administrator removes a shared login' using errcode='42501'; end if;
 delete from okb_private.shared_login where login_id=p_login returning * into l;
 if not found then raise exception 'No shared login has that login_id' using errcode='22023'; end if;
 perform okb_private.login_secret_drop(l.secret_id);
 if l.previous_secret_id is not null then perform okb_private.login_secret_drop(l.previous_secret_id); end if;
 insert into okb_private.shared_login_event(actor_id,login_id,scope_id,event,service,username)
 values(a.actor_id,l.login_id,l.scope_id,'login_removed',l.service,l.username);
 return jsonb_build_object('removed',true,'login_id',l.login_id,'service',l.service,'username',l.username);
end $$;

-- The login named by its id, or by its service where one login the actor opens has it.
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
reset role;
revoke all on function okb_private.save_login(uuid,text,text,text,text,text,text), okb_private.remove_login(uuid),
 okb_private.login_named_for(uuid,text), okb_private.open_login_for(uuid,text,timestamptz) from public, anon, authenticated;
grant execute on function okb_private.login_named_for(uuid,text) to okb_writer;
grant usage on schema okb_private to service_role;
grant execute on function okb_private.open_login_for(uuid,text,timestamptz) to service_role;

-- The functions a person calls. A permission refusal is logged, and given as {"refused": true, "problem": ...}.
-- okb_save_login and okb_open_login are volatile, so the Data API takes them only as a POST, with the password in the
-- body.
grant create on schema okb to okb_writer;
set role okb_writer;
create or replace function okb.okb_save_login(p_login uuid default null, p_scope text default null, p_service text default null,
 p_web_address text default null, p_username text default null, p_notes text default null, p_password text default null) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare m text; c text;
begin
 return okb_private.save_login(p_login,p_scope,p_service,p_web_address,p_username,p_notes,p_password);
exception
 when insufficient_privilege then
  get stacked diagnostics m=message_text, c=pg_exception_context;
  if split_part(c,E'\n',1) not like '%at RAISE' then raise; end if;
  return okb_private.log_refusal('okb_save_login',m,null,null,null);
 when unique_violation then
  raise exception 'A shared login already has that service and username' using errcode='23505';
 when check_violation then
  raise exception 'A shared login''s service holds up to 200 characters, its username up to 320, its notes up to 2,000, and its web address starts http:// or https://' using errcode='23514';
end $$;

create or replace function okb.okb_remove_login(p_login uuid) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare m text; c text;
begin
 return okb_private.remove_login(p_login);
exception when insufficient_privilege then
 get stacked diagnostics m=message_text, c=pg_exception_context;
 if split_part(c,E'\n',1) not like '%at RAISE' then raise; end if;
 return okb_private.log_refusal('okb_remove_login',m,null,null,null);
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
revoke all on function okb.okb_save_login(uuid,text,text,text,text,text,text), okb.okb_remove_login(uuid), okb.okb_open_login(text) from public, anon;
grant execute on function okb.okb_save_login(uuid,text,text,text,text,text,text), okb.okb_remove_login(uuid), okb.okb_open_login(text) to authenticated;

-- A scope that holds a shared login is not deleted: the login is removed, or moved to another scope, first.
-- Otherwise a scope that holds no record is deleted, with its grants and bucket.
create or replace function okb_private.delete_scope(p_scope uuid, p_executor uuid, p_reason text) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare s okb.scope; n bigint; k bigint; g jsonb; logins text;
begin
 select * into s from okb.scope where scope_id=p_scope for update;
 select count(*), count(*) filter (where deleted_at is not null) into n, k from okb.record where scope_id=p_scope;
 if n>0 then
  raise exception 'The scope % holds % records, % of them deleted; a scope is deleted only when it holds none',s.display_name,n,k using errcode='23503';
 end if;
 select string_agg(l.service||' ('||l.username||')',', ' order by lower(l.service),lower(l.username)) into logins
 from okb_private.shared_login l where l.scope_id=p_scope;
 if logins is not null then
  raise exception 'The scope % holds the shared login %; a scope is deleted only when it holds none',s.display_name,logins using errcode='23503';
 end if;
 select coalesce(jsonb_agg(jsonb_build_object('authorisation_id',z.authorisation_id,'mode',z.mode,
   'executor',okb_private.actor_name(z.executor_actor_id),'accountable_human',okb_private.actor_name(z.accountable_human_id),
   'allowed_actions',z.allowed_actions,'record_kinds',z.record_kinds,'issued_at',z.issued_at,'revoked_at',z.revoked_at) order by z.issued_at,z.authorisation_id),'[]'::jsonb)
  into g from okb.authorisation z where z.scope_id=p_scope;
 perform set_config('okb.deleting_scope',p_scope::text,true);
 insert into okb.scope_deletion(scope_id,code,display_name,description,grants_removed,deleted_by_actor_id,reason,is_private)
 values (s.scope_id,s.code,s.display_name,s.description,g,p_executor,p_reason,s.is_private);
 delete from okb.authorisation where scope_id=p_scope;
 perform okb_storage.delete_scope_bucket(s.code);
 delete from okb.scope where scope_id=p_scope;
 perform set_config('okb.deleting_scope','',true);
 return jsonb_build_object('scope_id',s.scope_id,'code',s.code,'name',s.display_name,'description',s.description,
  'grants_removed',jsonb_array_length(g),'deleted_at',clock_timestamp(),
  'deleted_by',okb_private.actor_name(p_executor),'reason',p_reason);
end $$;

-- The audit log gives each add, change, removal and opening of a shared login, without its password, to an
-- administrator and to each person who opens the login's scope's logins.
grant create on schema okb to okb_reader;
set role okb_reader;
-- What happened from p_from until p_to, newest first, as far as the caller may read. Each item
-- names its time, event, scope, actor and subject, with the ids that lead to the full entry. A
-- private scope's handing on is scope_handed_on, and an administrator sees no description of a
-- deleted private scope, nor its grants, unless they deleted it. A refused change is change_refused,
-- for the refused actor, an administrator, and a private scope's owner, with the scope only for a
-- reader who can see it. A change to an access template is access_template_changed. A scope's making
-- is scope_created, with the reason it was added. A change of the second factor is second_factor_set,
-- for administrators. Each batch graph-reader sent and closed is graph_batch_sent and graph_batch_saved, for
-- administrators. Each add, change, removal and opening of a shared login is login_added, login_changed,
-- login_removed and login_opened, without its password, for administrators and each person who opens the
-- login's scope's logins.
create or replace function okb.okb_get_audit(p_from timestamptz, p_to timestamptz, p_cursor text default null, p_limit integer default 100)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog as $$
declare a okb.actor; c_at bigint; c_key text; result jsonb;
begin
 a:=okb_private.read_actor();
 if p_limit is null or p_limit not between 1 and 100 then raise exception 'Limit must be 1 through 100' using errcode='22023'; end if;
 if p_from is null or p_to is null or p_from>=p_to then raise exception 'A period needs a start before its end' using errcode='22023'; end if;
 if p_cursor is not null then
  if p_cursor !~ '^[0-9]+/[a-z]:[0-9a-f-]+$' then raise exception 'Invalid audit cursor' using errcode='22023'; end if;
  c_at:=split_part(p_cursor,'/',1)::bigint; c_key:=split_part(p_cursor,'/',2);
 end if;
 with readable as materialized (select okb_private.readable_records() record_id),
 events as (
  (select * from (
  select v.recorded_at at,'v:'||v.version_id::text k,'record_saved' event,r.scope_id,v.executor_actor_id actor_id,v.title subject,v.change_reason reason,
   jsonb_build_object('record_id',v.record_id,'kind',r.kind,'version_id',v.version_id,'version_number',v.version_number,
    'authorisation_id',v.authorisation_id,'accountable_human_id',v.accountable_human_id,'accountable_human_name',okb_private.actor_name(v.accountable_human_id)) details
  from okb_private.audit_versions(p_from,p_to) v cross join lateral (select v.kind,v.scope_id) r) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select d.deleted_at,'d:'||d.deletion_id::text,'record_deleted',d.scope_id,d.executor_actor_id,d.kind,d.reason,
   jsonb_build_object('record_id',d.record_id,'kind',d.kind,'deletion_id',d.deletion_id,'authorisation_id',d.authorisation_id,
    'accountable_human_id',d.accountable_human_id,'accountable_human_name',okb_private.actor_name(d.accountable_human_id),
    'approved_by_actor_id',z.issued_by_actor_id,'approved_by_name',okb_private.actor_name(z.issued_by_actor_id),'content_sha256',d.content_sha256)
  from okb_private.audit_deletions(p_from,p_to) d left join okb.authorisation z on z.authorisation_id=d.authorisation_id) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select m.moved_at,'m:'||m.move_id::text,'record_moved',m.to_scope_id,m.executor_actor_id,
   coalesce(case when m.record_id in (select x.record_id from readable x) then
    (select v.title from okb.record_version v where v.record_id=m.record_id order by v.change_no desc limit 1) end,m.kind),m.reason,
   jsonb_build_object('record_id',m.record_id,'kind',m.kind,'move_id',m.move_id,'request_id',m.request_id,
    'from_scope_id',m.from_scope_id,'from_scope_name',okb_private.scope_name(m.from_scope_id),
    'to_scope_id',m.to_scope_id,'to_scope_name',okb_private.scope_name(m.to_scope_id))
   ||case when a.authority_class='administrator' then jsonb_build_object('losing_access',m.losing_access,'gaining_access',m.gaining_access) else '{}'::jsonb end
  from okb_private.audit_moves(p_from,p_to) m) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select c.at,'c:'||lpad(c.event_id::text,19,'0'),case c.field when 'owner_actor_id' then 'scope_handed_on'
    when 'is_private' then case when c.new_value='true' then 'sessions_made_private' else 'sessions_made_ordinary' end else 'scope_renamed' end,c.scope_id,c.changed_by_actor_id,
   case c.field when 'owner_actor_id' then okb_private.actor_name(c.new_value::uuid) when 'is_private' then okb_private.scope_name(c.scope_id) else c.new_value end,c.reason,
   jsonb_build_object('field',c.field,'old_value',c.old_value,'new_value',c.new_value)
   ||case when c.field='owner_actor_id' then jsonb_build_object('old_owner_name',okb_private.actor_name(c.old_value::uuid),
    'new_owner_name',okb_private.actor_name(c.new_value::uuid)) else '{}'::jsonb end
  from okb.scope_change c where c.at>=p_from and c.at<p_to) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select s.created_at,'o:'||s.scope_id::text,'scope_created',s.scope_id,s.created_by,s.display_name,coalesce(s.created_reason,'Made at setup'),
   jsonb_build_object('code',s.code,'description',s.description,'is_private',s.is_private,'owner_name',okb_private.actor_name(s.owner_actor_id))
  from okb.scope s where s.created_at>=p_from and s.created_at<p_to) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select x.at,'x:'||lpad(x.event_id::text,19,'0'),'scope_deleted',null::uuid,x.deleted_by_actor_id,x.display_name,x.reason,
   jsonb_build_object('deleted_scope_id',x.scope_id,'code',x.code,'is_private',x.is_private,
    'description',case when x.is_private and x.deleted_by_actor_id<>a.actor_id then null else x.description end,
    'grants_removed',case when x.is_private and x.deleted_by_actor_id<>a.actor_id then null else x.grants_removed end)
  from okb.scope_deletion x where x.at>=p_from and x.at<p_to) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select z.issued_at,'g:'||z.authorisation_id::text,case when z.mode='explicit_approval' then 'approval_given' else 'grant_issued' end,z.scope_id,z.issued_by_actor_id,
   okb_private.actor_name(z.executor_actor_id),z.reason,
   jsonb_build_object('authorisation_id',z.authorisation_id,'executor_actor_id',z.executor_actor_id,'allowed_actions',z.allowed_actions,
    'record_kinds',z.record_kinds,'record_id',z.record_id,'own_records',z.own_records,'expires_at',z.expires_at)
  from okb.authorisation z where z.issued_at>=p_from and z.issued_at<p_to) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select z.revoked_at,'r:'||z.authorisation_id::text,'grant_revoked',z.scope_id,z.revoked_by_actor_id,
   okb_private.actor_name(z.executor_actor_id),z.revocation_reason,
   jsonb_build_object('authorisation_id',z.authorisation_id,'executor_actor_id',z.executor_actor_id,'allowed_actions',z.allowed_actions,'record_kinds',z.record_kinds)
  from okb.authorisation z where z.revoked_at>=p_from and z.revoked_at<p_to) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select c.changed_at,'a:'||c.change_id::text,case when c.old_value is null then 'actor_created' else 'actor_changed' end,null::uuid,c.changed_by_actor_id,
   okb_private.actor_name(c.actor_id),null::text,
   jsonb_build_object('changed_actor_id',c.actor_id)||case when c.old_value is null then '{}'::jsonb
    else jsonb_build_object('field',c.field,'old_value',c.old_value,'new_value',c.new_value) end
  from okb.actor_change c where c.changed_at>=p_from and c.changed_at<p_to and (c.old_value is not null or c.field='actor_id')) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select f.at,'f:'||lpad(f.event_id::text,19,'0'),'file_'||f.event,f.scope_id,f.actor_id,f.name,null::text,
   jsonb_build_object('object_id',f.object_id,'previous_name',f.previous_name,'attributed_by',f.attributed_by,'login',f.login)
  from okb.file_event f where f.at>=p_from and f.at<p_to) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select s.at,'s:'||lpad(s.event_id::text,19,'0'),s.event,null::uuid,s.actor_id,okb_private.actor_name(s.actor_id),null::text,
   jsonb_build_object('session_id',s.session_id,'auth_user_id',s.auth_user_id,'user_agent',s.user_agent,'ip',s.ip)
  from okb.sign_in_event s where s.at>=p_from and s.at<p_to) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select n.at,'n:'||lpad(n.event_id::text,19,'0'),'change_refused',
   case when a.authority_class='administrator' or okb_private.can_see_scope(n.scope_id) or okb_private.scope_owner(n.scope_id)=a.actor_id then n.scope_id end,
   n.actor_id,n.problem,null::text,
   jsonb_build_object('function',n.function_name,'kind',n.kind,'record_id',n.record_id,'problem',n.problem,'auth_user_id',n.auth_user_id)
  from okb.refusal_event n where n.at>=p_from and n.at<p_to) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select t.at,'t:'||lpad(t.event_id::text,19,'0'),'access_template_changed',null::uuid,t.changed_by_actor_id,t.code,t.reason,
   jsonb_build_object('code',t.code,'old_grants',t.old_value->'grants','new_grants',t.new_value->'grants',
    'old_description',t.old_value->>'description','new_description',t.new_value->>'description',
    'old_authority_class',t.old_value->>'authority_class','new_authority_class',t.new_value->>'authority_class')
  from okb.access_template_change t where t.at>=p_from and t.at<p_to) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select q2.at,'h:'||lpad(q2.event_id::text,19,'0'),'second_factor_set',null::uuid,q2.changed_by_actor_id,q2.new_value,q2.reason,
   jsonb_build_object('old_value',q2.old_value,'new_value',q2.new_value)
  from okb.sign_in_setting_change q2 where q2.at>=p_from and q2.at<p_to and a.authority_class='administrator') b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select g.at,g.k,g.event,null::uuid,g.actor_id,g.subject,null::text,g.details
  from okb_private.graph_batch_events(p_from,p_to) g where a.authority_class='administrator') b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select sl.at,'i:'||lpad(sl.event_id::text,19,'0'),sl.event,sl.scope_id,sl.actor_id,sl.service,null::text,
   jsonb_build_object('login_id',sl.login_id,'service',sl.service,'username',sl.username,'fields',to_jsonb(sl.fields))
  from okb_private.shared_login_event sl where sl.at>=p_from and sl.at<p_to
   and (a.authority_class='administrator' or okb_private.opens_logins(sl.scope_id))) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)),
 keyed as (select e.*,(extract(epoch from e.at)*1000000)::bigint micros from events e),
 page as (select * from keyed where p_cursor is null or (micros,k)<(c_at,c_key) order by micros desc,k desc limit p_limit)
 select jsonb_build_object(
  'items',coalesce(jsonb_agg(jsonb_build_object('at',p.at,'event',p.event,'scope_id',p.scope_id,'scope_name',okb_private.scope_name(p.scope_id),
    'actor_id',p.actor_id,'actor_name',okb_private.actor_name(p.actor_id),'subject',p.subject,'reason',p.reason)||p.details order by p.micros desc,p.k desc),'[]'::jsonb),
  'next_cursor',case when count(*)=p_limit then (array_agg(p.micros::text||'/'||p.k order by p.micros,p.k))[1] end) into result
 from page p;
 return result;
end $$;
reset role;
revoke create on schema okb from okb_reader;
revoke all on function okb.okb_get_audit(timestamptz,timestamptz,text,integer) from public, anon;
grant execute on function okb.okb_get_audit(timestamptz,timestamptz,text,integer) to authenticated;
notify pgrst, 'reload schema';

-- ===================================================================
-- 8ae. Big Puffin's system connectors. Upgrade 0017-connectors.
-- ===================================================================
-- Big Puffin's connectors to the systems a business already runs, Shopify, Mintsoft, VLS, Farfill and Slack, run in Big
-- Puffin's connector Worker and nowhere in this project. The project keeps what is the business's own: each account's
-- keys, as ciphertext only the Worker can open, the log of every call, each write's idempotency claim, and the status
-- posts VLS sends. The Worker writes them as the signed-in person, through the functions below, and keeps nothing.
set role okb_owner;
-- One row for each account a connector acts in: its keys, sealed by the Worker with AES-256-GCM under a key only the
-- Worker can make, as base64, and the nonce it was sealed with. check_hash is, for an account that takes status posts,
-- the Worker's keyed hash of the login the posts sign in with, so okb_vls_status_save can check a post without the login.
create table if not exists okb_private.connector_secret (
 connector text not null check (connector ~ '^[a-z][a-z0-9-]{1,30}$'),
 account text not null check (account ~ '^[a-z0-9][a-z0-9_-]{0,30}$'),
 ciphertext text not null check (ciphertext ~ '^[A-Za-z0-9+/]+={0,2}$' and length(ciphertext)<=16000),
 nonce text not null check (nonce ~ '^[A-Za-z0-9+/]{16}$'),
 check_hash text check (check_hash ~ '^[0-9a-f]{64}$'),
 set_by uuid not null references okb.actor(actor_id),
 set_at timestamptz not null default clock_timestamp(),
 primary key (connector, account)
);
alter table okb_private.connector_secret enable row level security;
revoke all on okb_private.connector_secret from public, anon, authenticated;

-- One row for each call of a connector. answer is the call's answer with every secret replaced. It never holds a key,
-- a password or a token.
create table if not exists okb_private.connector_call (
 call_id bigint generated always as identity primary key,
 at timestamptz not null default clock_timestamp(),
 connector text not null check (connector ~ '^[a-z][a-z0-9-]{1,30}$'),
 account text check (account ~ '^[a-z0-9][a-z0-9_-]{0,30}$'),
 action text not null check (action ~ '^[a-z][a-z0-9_]{1,40}$'),
 actor_id uuid references okb.actor(actor_id),
 record_id uuid,
 idempotency_key text check (length(idempotency_key) between 1 and 200),
 input_sha256 text check (input_sha256 ~ '^[0-9a-f]{64}$'),
 outcome text not null check (outcome in ('done','preview','refused','failed','uncertain')),
 system_status integer,
 answer jsonb check (length(answer::text)<=8000),
 problem text check (length(problem)<=2000)
);
create index if not exists connector_call_record_idx on okb_private.connector_call(record_id, at);
create index if not exists connector_call_actor_idx on okb_private.connector_call(actor_id);
alter table okb_private.connector_call enable row level security;
revoke all on okb_private.connector_call from public, anon, authenticated;

-- One row for each write's idempotency key: running while the Worker sends it, then done with its answer, or uncertain
-- when the system gave no answer. A refused or failed write frees its key. A key running for over five minutes is
-- uncertain, since a Worker's call to a system ends within that time.
create table if not exists okb_private.connector_claim (
 connector text not null check (connector ~ '^[a-z][a-z0-9-]{1,30}$'),
 account text not null check (account ~ '^[a-z0-9][a-z0-9_-]{0,30}$'),
 action text not null check (action ~ '^[a-z][a-z0-9_]{1,40}$'),
 idempotency_key text not null check (length(idempotency_key) between 1 and 200),
 input_sha256 text not null check (input_sha256 ~ '^[0-9a-f]{64}$'),
 actor_id uuid not null references okb.actor(actor_id),
 record_id uuid not null,
 state text not null check (state in ('running','done','uncertain')),
 answer jsonb check (length(answer::text)<=8000),
 system_status integer,
 claimed_at timestamptz not null default clock_timestamp(),
 finished_at timestamptz,
 primary key (connector, account, action, idempotency_key)
);
alter table okb_private.connector_claim enable row level security;
revoke all on okb_private.connector_claim from public, anon, authenticated;

-- Each status post VLS sends to the Worker, as it came, for the account its address names.
create table if not exists okb_private.vls_status (
 status_id bigint generated always as identity primary key,
 received_at timestamptz not null default clock_timestamp(),
 account text not null check (account ~ '^[a-z0-9][a-z0-9_-]{0,30}$'),
 order_id bigint not null check (order_id>0),
 order_no text not null check (btrim(order_no)<>'' and length(order_no)<=100),
 status text not null check (btrim(status)<>'' and length(status)<=40),
 status_timestamp text check (length(status_timestamp)<=40),
 lines jsonb not null check (jsonb_typeof(lines)='array'),
 post jsonb not null
);
create index if not exists vls_status_order_idx on okb_private.vls_status(account, order_id, received_at);
alter table okb_private.vls_status enable row level security;
revoke all on okb_private.vls_status from public, anon, authenticated;
grant select, insert, update on okb_private.connector_secret to okb_writer;
grant select on okb_private.connector_secret to okb_reader;
grant select, insert on okb_private.connector_call to okb_writer;
grant select on okb_private.connector_call to okb_reader;
grant select, insert, update, delete on okb_private.connector_claim to okb_writer;
grant select, insert on okb_private.vls_status to okb_writer;
grant select on okb_private.vls_status to okb_reader;
reset role;

drop policy if exists connector_secret_writer_all on okb_private.connector_secret;
create policy connector_secret_writer_all on okb_private.connector_secret for all to okb_writer using (true) with check (true);
drop policy if exists connector_secret_reader_read on okb_private.connector_secret;
create policy connector_secret_reader_read on okb_private.connector_secret for select to okb_reader using (true);
drop policy if exists connector_call_writer_all on okb_private.connector_call;
create policy connector_call_writer_all on okb_private.connector_call for all to okb_writer using (true) with check (true);
-- The reader sees a call only through okb_connector_calls, which checks the record first.
drop policy if exists connector_call_reader_read on okb_private.connector_call;
create policy connector_call_reader_read on okb_private.connector_call for select to okb_reader using (okb_private.can_read_record(record_id));
drop policy if exists connector_claim_writer_all on okb_private.connector_claim;
create policy connector_claim_writer_all on okb_private.connector_claim for all to okb_writer using (true) with check (true);
drop policy if exists vls_status_writer_all on okb_private.vls_status;
create policy vls_status_writer_all on okb_private.vls_status for all to okb_writer using (true) with check (true);
drop policy if exists vls_status_reader_read on okb_private.vls_status;
create policy vls_status_reader_read on okb_private.vls_status for select to okb_reader using (true);

-- The reads, as any enabled person of the business: an account's ciphertext, a record's calls, and the latest status
-- post VLS sent for an order.
grant create on schema okb to okb_reader;
set role okb_reader;
-- An account's sealed keys, for the Worker to open for one call, or null when the account is not connected. Only
-- ciphertext leaves the project: the Worker alone holds the key that opens it.
create or replace function okb.okb_connector_secret_get(p_connector text, p_account text) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare a okb.actor;
begin
 a:=okb_private.read_actor();
 return (select jsonb_build_object('connector',s.connector,'account',s.account,'ciphertext',s.ciphertext,'nonce',s.nonce,
  'set_at',s.set_at,'set_by',okb_private.actor_name(s.set_by))
  from okb_private.connector_secret s where s.connector=lower(btrim(coalesce(p_connector,''))) and s.account=lower(btrim(coalesce(p_account,''))));
end $$;

-- The calls logged against a record, newest first, for a person who may read the record, and none for anyone else.
create or replace function okb.okb_connector_calls(p_record_id uuid) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare a okb.actor;
begin
 a:=okb_private.read_actor();
 if p_record_id is null or not okb_private.can_read_record(p_record_id) then return '[]'::jsonb; end if;
 return coalesce((select jsonb_agg(jsonb_build_object('at',c.at,'connector',c.connector,'account',c.account,'action',c.action,
  'actor_id',c.actor_id,'actor_name',okb_private.actor_name(c.actor_id),'idempotency_key',c.idempotency_key,'outcome',c.outcome,
  'system_status',c.system_status,'answer',c.answer,'problem',c.problem) order by c.at desc,c.call_id desc)
  from okb_private.connector_call c where c.record_id=p_record_id),'[]'::jsonb);
end $$;

-- The latest status post VLS sent for one receiving order of one account, or null.
create or replace function okb.okb_vls_status(p_account text, p_order_id bigint) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare a okb.actor;
begin
 a:=okb_private.read_actor();
 return (select jsonb_build_object('status',v.status,'order_no',v.order_no,'status_timestamp',v.status_timestamp,'lines',v.lines,'received_at',v.received_at)
  from okb_private.vls_status v where v.account=lower(btrim(coalesce(p_account,''))) and v.order_id=p_order_id
  order by v.received_at desc,v.status_id desc limit 1);
end $$;
reset role;
revoke create on schema okb from okb_reader;
revoke all on function okb.okb_connector_secret_get(text,text), okb.okb_connector_calls(uuid), okb.okb_vls_status(text,bigint) from public, anon;
grant execute on function okb.okb_connector_secret_get(text,text), okb.okb_connector_calls(uuid), okb.okb_vls_status(text,bigint) to authenticated;

-- The writes. Each is the Worker's, made as the signed-in person.
grant create on schema okb to okb_writer;
set role okb_writer;
-- Keeps an account's sealed keys, replacing any it held, and its login hash when one is given. Only a person who is an
-- administrator connects an account.
create or replace function okb.okb_connector_secret_save(p_connector text, p_account text, p_ciphertext text, p_nonce text,
 p_check_hash text default null) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare a okb.actor; c text:=lower(btrim(coalesce(p_connector,''))); n text:=lower(btrim(coalesce(p_account,''))); at timestamptz;
begin
 a:=okb_private.current_actor();
 if a.actor_kind<>'human' or a.authority_class<>'administrator' then
  raise exception 'Only a person who is an administrator connects an account' using errcode='42501'; end if;
 insert into okb_private.connector_secret(connector,account,ciphertext,nonce,check_hash,set_by)
 values(c,n,p_ciphertext,p_nonce,p_check_hash,a.actor_id)
 on conflict (connector,account) do update set ciphertext=excluded.ciphertext, nonce=excluded.nonce,
  check_hash=coalesce(excluded.check_hash,connector_secret.check_hash), set_by=excluded.set_by, set_at=clock_timestamp()
 returning set_at into at;
 return jsonb_build_object('connector',c,'account',n,'set_at',at);
exception when check_violation then
 raise exception 'A connector''s account is named in lower-case letters, numbers, - and _, and its keys are the Worker''s sealed text' using errcode='23514';
end $$;

-- Claims a write's idempotency key for the person, before the Worker sends the write. It gives claimed, or the key's
-- earlier call: done, with its answer, running, or uncertain, or other_input when the key was claimed for other input.
-- The write is for a record the person may read.
create or replace function okb.okb_connector_claim(p_connector text, p_account text, p_action text, p_idempotency_key text,
 p_input_sha256 text, p_record_id uuid) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare a okb.actor; c okb_private.connector_claim;
begin
 a:=okb_private.current_actor();
 if p_record_id is null or not okb_private.can_read_record(p_record_id) then
  raise exception 'No record with that record_id is readable with your sign-in' using errcode='42501'; end if;
 insert into okb_private.connector_claim(connector,account,action,idempotency_key,input_sha256,actor_id,record_id,state)
 values(p_connector,p_account,p_action,p_idempotency_key,p_input_sha256,a.actor_id,p_record_id,'running')
 on conflict do nothing;
 if found then return jsonb_build_object('claimed',true); end if;
 select * into c from okb_private.connector_claim where connector=p_connector and account=p_account and action=p_action
  and idempotency_key=p_idempotency_key for update;
 -- A key is the person's own, for one record: another person's, or one claimed for another record or input, never
 -- answers or blocks this write, and is refused as other input.
 if c.input_sha256<>p_input_sha256 or c.actor_id<>a.actor_id or c.record_id<>p_record_id then return jsonb_build_object('other_input',true); end if;
 if c.state='running' and c.claimed_at<clock_timestamp()-interval '5 minutes' then
  update okb_private.connector_claim set state='uncertain', finished_at=clock_timestamp()
  where connector=p_connector and account=p_account and action=p_action and idempotency_key=p_idempotency_key;
  c.state:='uncertain';
 end if;
 return jsonb_build_object('earlier',c.state,'answer',c.answer,'system_status',c.system_status);
exception when check_violation then
 raise exception 'An idempotency key holds 1 to 200 characters, and the input''s hash is a SHA-256' using errcode='23514';
end $$;

-- Writes one call's row to the log, as the person, and closes its key's claim: done keeps the answer for a repeat,
-- uncertain keeps the key from being sent again, and refused or failed frees it. Gives the row's id.
create or replace function okb.okb_connector_log(p_connector text, p_account text, p_action text, p_record_id uuid,
 p_idempotency_key text, p_input_sha256 text, p_outcome text, p_system_status integer, p_answer jsonb, p_problem text) returns bigint
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare a okb.actor; id bigint;
begin
 a:=okb_private.current_actor();
 if p_record_id is not null and not okb_private.can_read_record(p_record_id) then
  raise exception 'No record with that record_id is readable with your sign-in' using errcode='42501'; end if;
 insert into okb_private.connector_call(connector,account,action,actor_id,record_id,idempotency_key,input_sha256,outcome,system_status,answer,problem)
 values(p_connector,p_account,p_action,a.actor_id,p_record_id,p_idempotency_key,p_input_sha256,p_outcome,p_system_status,p_answer,left(p_problem,2000))
 returning call_id into id;
 if p_idempotency_key is not null then
  if p_outcome in ('done','uncertain') then
   update okb_private.connector_claim set state=p_outcome, answer=case when p_outcome='done' then p_answer end,
    system_status=p_system_status, finished_at=clock_timestamp()
   where connector=p_connector and account=p_account and action=p_action and idempotency_key=p_idempotency_key
    and state='running' and actor_id=a.actor_id;
  elsif p_outcome in ('refused','failed') then
   delete from okb_private.connector_claim where connector=p_connector and account=p_account and action=p_action
    and idempotency_key=p_idempotency_key and state='running' and actor_id=a.actor_id;
  end if;
 end if;
 return id;
exception when check_violation then
 raise exception 'A connector''s call names its connector, account and action in lower-case, and its answer holds up to 8,000 characters' using errcode='23514';
end $$;

-- Keeps one status post VLS sent for an account, once the Worker's keyed hash of the post's login matches the one the
-- account's connecting kept. VLS signs in with no person's sign-in, so this is the one connector function the
-- publishable key alone may call, and it refuses any other sender.
create or replace function okb.okb_vls_status_save(p_account text, p_login_hash text, p_post jsonb) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare n text:=lower(btrim(coalesce(p_account,''))); kept text; id bigint; order_id bigint; order_no text; status text;
begin
 select s.check_hash into kept from okb_private.connector_secret s where s.connector='vls' and s.account=n;
 if kept is null or p_login_hash is null or kept<>p_login_hash then
  raise exception 'Sign in with the webhook''s username and password' using errcode='42501'; end if;
 if jsonb_typeof(p_post)<>'object' or jsonb_typeof(p_post->'orderId')<>'number' or (p_post->>'orderId')!~'^[0-9]+$'
  or jsonb_typeof(p_post->'orderNo')<>'string' or jsonb_typeof(p_post->'status')<>'string' or jsonb_typeof(p_post->'lineItems')<>'array'
  or exists(select 1 from jsonb_array_elements(case jsonb_typeof(p_post->'lineItems') when 'array' then p_post->'lineItems' else '[]' end) l where jsonb_typeof(l)<>'object') then
  raise exception 'A status post has orderId, orderNo, status and lineItems, a list of line items' using errcode='22023'; end if;
 order_id:=(p_post->>'orderId')::bigint; order_no:=btrim(p_post->>'orderNo'); status:=btrim(p_post->>'status');
 insert into okb_private.vls_status(account,order_id,order_no,status,status_timestamp,lines,post)
 values(n,order_id,order_no,status,case jsonb_typeof(p_post->'statusTimestamp') when 'string' then left(p_post->>'statusTimestamp',40) end,p_post->'lineItems',p_post)
 returning status_id into id;
 return jsonb_build_object('status_id',id);
exception when check_violation or numeric_value_out_of_range then
 raise exception 'A status post''s orderId is above nought, its orderNo holds up to 100 characters and its status up to 40' using errcode='22023';
end $$;
reset role;
revoke create on schema okb from okb_writer;
revoke all on function okb.okb_connector_secret_save(text,text,text,text,text), okb.okb_connector_claim(text,text,text,text,text,uuid),
 okb.okb_connector_log(text,text,text,uuid,text,text,text,integer,jsonb,text), okb.okb_vls_status_save(text,text,jsonb) from public, anon;
grant execute on function okb.okb_connector_secret_save(text,text,text,text,text), okb.okb_connector_claim(text,text,text,text,text,uuid),
 okb.okb_connector_log(text,text,text,uuid,text,text,text,integer,jsonb,text) to authenticated;
-- The one function the publishable key alone reaches: anon may use the okb schema for it, and executes nothing else there.
grant usage on schema okb to anon;
grant execute on function okb.okb_vls_status_save(text,text,jsonb) to authenticated;
grant execute on function okb.okb_vls_status_save(text,text,jsonb) to anon;
notify pgrst, 'reload schema';

-- ===================================================================

-- ===================================================================
-- 8af. Big Puffin's staff marked, and each signed request to open a shared login used once. Upgrade 0018-provider-actors.
-- ===================================================================
set role okb_owner;
revoke update (provider) on okb.actor from public, anon, authenticated, service_role, okb_identity, okb_writer, okb_reader;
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

-- ===================================================================
-- 8ah. Master lists each business defines. Upgrade 0020-client-master-data.
-- ===================================================================
-- Where no single system a business runs is the source of truth for its customers, suppliers or products, the business
-- keeps a master list that ties their records together. Its fields follow the business's own systems, so each business
-- proposes its own: a model record with one master_table node, one master_field node per field and one master_source node
-- per system and account the list is loaded from. A field's type is one of a closed list. okb_master_apply, the one
-- function that makes or changes a master table, runs as okb_owner, only for the version of the proposal an administrator's
-- decision approved, as okb_routine_in_force names it, and only adds: a table, its link table of each system's own IDs,
-- and columns. A field the approved version no longer holds is retired: its column and its data stay, and no read or save
-- shows it. Each table belongs to the proposal's scope, and its rows are read with a read grant there on models, made with
-- create and changed with edit, as records are. Every change to a row is kept in okb_private.master_row_version.
create schema if not exists okb_master authorization okb_owner;
revoke all on schema okb_master from public;
-- The functions below run as okb_owner, which reads the actor as every read does, and the version in force.
grant execute on function okb_private.read_actor(), okb.okb_routine_in_force(uuid,text) to okb_owner;

set role okb_owner;
-- Each master table: its proposal, the version of it applied, and its load schedule.
create table if not exists okb_private.master_table (
 table_name text primary key check (table_name ~ '^[a-z][a-z0-9_]{0,40}$' and table_name !~ '_source$'),
 scope_id uuid not null references okb.scope(scope_id),
 proposal_id uuid not null unique references okb.record(record_id),
 version_id uuid not null references okb.record_version(version_id),
 applied_at timestamptz not null default clock_timestamp(),
 applied_by uuid not null references okb.actor(actor_id),
 schedule_hours integer check (schedule_hours between 1 and 8760),
 schedule_by uuid references okb.actor(actor_id),
 next_load_at timestamptz,
 due_task_id uuid references okb.record(record_id),
 check ((schedule_hours is null) = (schedule_by is null))
);
create index if not exists master_table_scope_idx on okb_private.master_table(scope_id);
create index if not exists master_table_version_idx on okb_private.master_table(version_id);
create index if not exists master_table_applied_by_idx on okb_private.master_table(applied_by);
create index if not exists master_table_schedule_by_idx on okb_private.master_table(schedule_by);
create index if not exists master_table_due_task_idx on okb_private.master_table(due_task_id);
alter table okb_private.master_table enable row level security;
revoke all on okb_private.master_table from public, anon, authenticated;

-- Each field a master table has had: its type, whether it is required, the table a link field points to, and when it
-- was retired, if it was.
create table if not exists okb_private.master_field (
 table_name text not null references okb_private.master_table(table_name),
 field text not null check (field ~ '^[a-z][a-z0-9_]{0,62}$'),
 type text not null check (type in ('text','number','money','date','true or false','email','phone','address','link')),
 link_to text references okb_private.master_table(table_name),
 required boolean not null,
 meaning text not null check (length(btrim(meaning)) between 1 and 1000),
 added_at timestamptz not null default clock_timestamp(),
 retired_at timestamptz,
 primary key (table_name, field),
 check ((type='link') = (link_to is not null))
);
create index if not exists master_field_link_idx on okb_private.master_field(link_to);
alter table okb_private.master_field enable row level security;
revoke all on okb_private.master_field from public, anon, authenticated;

-- Every version of every master row: its fields' values as the save left them, who made it, when and why.
create table if not exists okb_private.master_row_version (
 table_name text not null references okb_private.master_table(table_name),
 master_id uuid not null,
 version_number integer not null check (version_number>0),
 row_values jsonb not null,
 changed_at timestamptz not null,
 changed_by uuid not null references okb.actor(actor_id),
 reason text check (length(reason)<=4000),
 primary key (table_name, master_id, version_number)
);
create index if not exists master_row_version_by_idx on okb_private.master_row_version(changed_by);
alter table okb_private.master_row_version enable row level security;
revoke all on okb_private.master_row_version from public, anon, authenticated;

-- Each load of a master table: who started it, when, how it ended, and its counts.
create table if not exists okb_private.master_load (
 load_id uuid primary key default gen_random_uuid(),
 table_name text not null references okb_private.master_table(table_name),
 version_id uuid not null references okb.record_version(version_id),
 started_by uuid not null references okb.actor(actor_id),
 started_at timestamptz not null default clock_timestamp(),
 ended_at timestamptz,
 outcome text check (outcome in ('done','failed')),
 problem text check (length(problem)<=2000),
 pages integer not null default 0,
 records integer not null default 0,
 linked integer not null default 0,
 created integer not null default 0,
 filled integer not null default 0,
 unchanged integer not null default 0,
 tasks integer not null default 0,
 check ((ended_at is null) = (outcome is null))
);
create index if not exists master_load_table_idx on okb_private.master_load(table_name, started_at);
create index if not exists master_load_version_idx on okb_private.master_load(version_id);
create index if not exists master_load_by_idx on okb_private.master_load(started_by);
alter table okb_private.master_load enable row level security;
revoke all on okb_private.master_load from public, anon, authenticated;

-- Each uncertain match, disagreement or value a load could not keep, once: its key is the SHA-256 of what it is about,
-- so a later load that finds the same raises no second task.
create table if not exists okb_private.master_problem (
 table_name text not null references okb_private.master_table(table_name),
 problem_key text not null check (problem_key ~ '^[0-9a-f]{64}$'),
 kind text not null check (kind in ('match','disagreement','value')),
 load_id uuid not null references okb_private.master_load(load_id),
 task_id uuid references okb.record(record_id),
 raised_at timestamptz not null default clock_timestamp(),
 primary key (table_name, problem_key)
);
create index if not exists master_problem_load_idx on okb_private.master_problem(load_id);
create index if not exists master_problem_task_idx on okb_private.master_problem(task_id);
alter table okb_private.master_problem enable row level security;
revoke all on okb_private.master_problem from public, anon, authenticated;

-- The column type each field type is kept in, or null for a type off the closed list.
create or replace function okb_private.master_column_type(p_type text) returns text
language sql immutable set search_path=pg_catalog as $$
 select case p_type when 'text' then 'text' when 'number' then 'numeric' when 'money' then 'numeric(14,2)' when 'date' then 'date'
  when 'true or false' then 'boolean' when 'email' then 'text' when 'phone' then 'text' when 'address' then 'text' when 'link' then 'uuid' end
$$;

-- What is wrong with a value for a field of a type, or null when the type takes it. A null value is taken.
create or replace function okb_private.master_value_problem(p_type text, p_value jsonb) returns text
language plpgsql immutable set search_path=pg_catalog as $$
declare s text;
begin
 if p_value is null or jsonb_typeof(p_value)='null' then return null; end if;
 s:=case when jsonb_typeof(p_value) in ('string','number') then p_value#>>'{}' end;
 case p_type
  when 'text','address' then
   if jsonb_typeof(p_value)<>'string' or length(s)>4000 then return 'is text of at most 4000 characters'; end if;
  when 'email' then
   if jsonb_typeof(p_value)<>'string' or length(s)>320 or s !~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$' then return 'is an email address'; end if;
  when 'phone' then
   if jsonb_typeof(p_value)<>'string' or s !~ '^\+?[0-9 ()./-]{3,40}$' then return 'is a phone number'; end if;
  when 'number' then
   if s is null or s !~ '^-?[0-9]{1,30}(\.[0-9]{1,20})?$' then return 'is a number'; end if;
  when 'money' then
   if s is null or s !~ '^-?[0-9]{1,12}(\.[0-9]{1,2})?$' then return 'is an amount of money, with at most two decimal places'; end if;
  when 'date' then
   if jsonb_typeof(p_value)<>'string' or s !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' then return 'is a date, as YYYY-MM-DD'; end if;
   begin
    if to_char(s::date,'YYYY-MM-DD')<>s then return 'is a date, as YYYY-MM-DD'; end if;
   exception when others then return 'is a date, as YYYY-MM-DD';
   end;
  when 'true or false' then
   if jsonb_typeof(p_value)<>'boolean' then return 'is true or false'; end if;
  when 'link' then
   if jsonb_typeof(p_value)<>'string' or s !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then return 'is the master_id of a row of the table it links to'; end if;
  else return 'has a type off the list';
 end case;
 return null;
end $$;

-- A value as a master table keeps it: text trimmed, and an email address in lower case, since one address is one person
-- whatever its case. Any other value as it is.
create or replace function okb_private.master_value(p_type text, p_value jsonb) returns jsonb
language sql immutable set search_path=pg_catalog as $$
 select case when jsonb_typeof(p_value)<>'string' then p_value when p_type='email' then to_jsonb(lower(btrim(p_value#>>'{}')))
  else to_jsonb(btrim(p_value#>>'{}')) end
$$;

-- Every rule a master proposal's payload breaks, in order, or none. It holds one master_table node, whose table is lower
-- case letters, digits and underscores, starting with a letter, not ending in _source; one master_field node per field,
-- each with a name, a type off the closed list, required true or false, a meaning, and, for a link, the table it links
-- to; and one master_source node per system and account, each naming its connector, its account, the path of the
-- record's own ID, the field that holds its email and the field it matches by, if any, whether its records start new rows, how it is
-- read, and the path of each field it gives.
create or replace function okb_task.master_proposal_problems(p_payload jsonb) returns text[]
language plpgsql immutable security definer set search_path=pg_catalog as $$
declare nodes jsonb; t jsonb; n jsonb; a jsonb; f text; out text[]:='{}'; fields text[]:='{}'; types jsonb:='{}'; k text; seen text[]:='{}';
 reserved text[]:=array['master_id','created_at','changed_at','changed_by','sources','history'];
 list text:='text, number, money, date, true or false, email, phone, address, link';
begin
 nodes:=case when jsonb_typeof(p_payload->'graph'->'nodes')='array' then p_payload->'graph'->'nodes' else '[]'::jsonb end;
 select coalesce(jsonb_agg(x),'[]'::jsonb) into t from jsonb_array_elements(nodes) x where x->>'type'='master_table';
 if jsonb_array_length(t)<>1 then return array['A master proposal holds one master_table node']; end if;
 a:=t->0->'attributes';
 if coalesce(a->>'table','') !~ '^[a-z][a-z0-9_]{0,40}$' or a->>'table' ~ '_source$' then
  out:=out||format('The table''s name, "%s", is 1 to 41 lower case letters, digits and underscores, starting with a letter and not ending in _source',coalesce(a->>'table',''));
 end if;
 if length(btrim(coalesce(a->>'meaning',''))) not between 1 and 1000 then out:=out||'The table has a meaning of 1 to 1000 characters'::text; end if;
 for n in select x from jsonb_array_elements(nodes) x where x->>'type'='master_field' loop
  a:=n->'attributes'; f:=coalesce(a->>'field','');
  if f !~ '^[a-z][a-z0-9_]{0,62}$' then out:=out||format('A field''s name, "%s", is lower case letters, digits and underscores, starting with a letter',f); continue; end if;
  if f=any(reserved) then out:=out||format('The field %s has a name every master table keeps for itself',f); continue; end if;
  if f=any(fields) then out:=out||format('The field %s is given twice',f); continue; end if;
  fields:=fields||f;
  if okb_private.master_column_type(a->>'type') is null then
   out:=out||format('The field %s has type "%s", which is not one of: %s',f,coalesce(a->>'type',''),list);
  else types:=types||jsonb_build_object(f,a->>'type');
  end if;
  if jsonb_typeof(a->'required') is distinct from 'boolean' then out:=out||format('The field %s says whether it is required, true or false',f); end if;
  if length(btrim(coalesce(a->>'meaning',''))) not between 1 and 1000 then out:=out||format('The field %s has a meaning of 1 to 1000 characters',f); end if;
  if a->>'type'='link' and coalesce(a->>'link_to','') !~ '^[a-z][a-z0-9_]{0,40}$' then out:=out||format('The link field %s names the master table it links to as link_to',f); end if;
  if a->>'type'<>'link' and a ? 'link_to' and jsonb_typeof(a->'link_to')<>'null' then out:=out||format('The field %s is not a link, so it links to no table',f); end if;
 end loop;
 if cardinality(fields)=0 then out:=out||'A master proposal holds at least one master_field node'::text; end if;
 if cardinality(fields)>200 then out:=out||'A master table has at most 200 fields'::text; end if;
 for n in select x from jsonb_array_elements(nodes) x where x->>'type'='master_source' loop
  a:=n->'attributes';
  k:=coalesce(a->>'system','')||' '||coalesce(a->>'account','');
  if coalesce(a->>'system','') !~ '^[a-z][a-z0-9-]{1,30}$' or coalesce(a->>'account','') !~ '^[a-z0-9][a-z0-9_-]{0,30}$' then
   out:=out||format('A source names its connector as system and the account as the business named it, as account: "%s"',k); continue;
  end if;
  if k=any(seen) then out:=out||format('The source %s is given twice',k); continue; end if;
  seen:=seen||k;
  if length(btrim(coalesce(a->>'id',''))) not between 1 and 200 then out:=out||format('The source %s names the path of each record''s own ID as id',k); end if;
  if jsonb_typeof(a->'creates') is distinct from 'boolean' then out:=out||format('The source %s says whether its records start new rows, creates true or false',k); end if;
  if a ? 'email' and jsonb_typeof(a->'email')<>'null' and types->>(a->>'email') is distinct from 'email' then
   out:=out||format('The source %s matches by email with the field %s, which is not an email field of the table',k,coalesce(a->>'email',''));
  end if;
  if a ? 'match' and jsonb_typeof(a->'match')<>'null' and (types->>(a->>'match') not in ('text','email','phone') or types->>(a->>'match') is null
    or jsonb_typeof(a->'fields')<>'object' or not a->'fields' ? (a->>'match')) then
   out:=out||format('The source %s matches by %s, which is not a text, email or phone field it gives',k,coalesce(a->>'match',''));
  end if;
  if jsonb_typeof(a->'read') is distinct from 'object' or length(btrim(coalesce(a->'read'->>'action',''))) not between 1 and 40
   or length(btrim(coalesce(a->'read'->>'rows',''))) not between 1 and 200 then
   out:=out||format('The source %s says how it is read: read, with the connector''s read action and the path of its rows',k);
  end if;
  if jsonb_typeof(a->'fields') is distinct from 'object' then out:=out||format('The source %s gives the path of each field it holds, as fields',k); continue; end if;
  for f in select x from jsonb_object_keys(a->'fields') x loop
   if not f=any(fields) then out:=out||format('The source %s gives %s, which is not a field of the table',k,f);
   elsif jsonb_typeof(a->'fields'->f)<>'string' or length(btrim(a->'fields'->>f)) not between 1 and 200 then out:=out||format('The source %s gives the path of %s as text',k,f);
   end if;
  end loop;
 end loop;
 return out;
end $$;

-- The current actor's right to take an action on a master table's rows in a scope: read, with a read grant there that
-- covers models and the whole scope, or create or edit, with a live grant of it there on models for the whole scope, or as
-- an administrator in a scope that is not private.
create or replace function okb_private.master_can(p_scope uuid, p_action text) returns boolean
language sql stable security definer set search_path=pg_catalog as $$
 select case when p_action='read' then exists(select 1 from okb_private.read_grants() g where g.scope_id=p_scope
   and (g.record_kinds is null or 'model'=any(g.record_kinds)) and g.record_id is null and not g.own_records)
 else exists(select 1 from okb.actor x join okb.actor h on h.actor_id=x.accountable_human_id join okb.scope s on s.scope_id=p_scope and s.enabled
   where x.auth_user_id=okb_private.request_auth_uid() and x.enabled and h.enabled and h.actor_kind='human'
    and ((x.authority_class='administrator' and not s.is_private)
     or exists(select 1 from okb.authorisation z where z.executor_actor_id=x.actor_id and z.scope_id=s.scope_id and z.mode='standing_permission'
      and z.record_id is null and not z.own_records and 'model'=any(z.record_kinds) and p_action=any(z.allowed_actions)
      and okb_private.authority_live(z.authorisation_id))))
 end
$$;

-- One version of a master row: its fields' values and the system records linked to it as they stand, who changed it,
-- when and why.
create or replace function okb_private.master_version_write(p_table text, p_master_id uuid, p_by uuid, p_at timestamptz) returns void
language plpgsql security definer set search_path=pg_catalog as $$
declare n integer; vals jsonb; links jsonb;
begin
 execute format('select to_jsonb(r) from okb_master.%I r where r.master_id=$1',p_table) into vals using p_master_id;
 if vals is null then return; end if;
 execute format('select coalesce(jsonb_agg(jsonb_build_object(''system'',s.system,''account'',s.account,''source_id'',s.source_id) order by s.system,s.account,s.source_id),''[]'')
  from okb_master.%I s where s.master_id=$1',p_table||'_source') into links using p_master_id;
 select coalesce(max(version_number),0)+1 into n from okb_private.master_row_version where table_name=p_table and master_id=p_master_id;
 insert into okb_private.master_row_version(table_name,master_id,version_number,row_values,changed_at,changed_by,reason)
 values(p_table,p_master_id,n,(vals-array['master_id','created_at','changed_at','changed_by'])||jsonb_build_object('sources',links),p_at,p_by,
  nullif(current_setting('okb.master_reason',true),''));
end $$;

-- A master table's row keeps a version each time a save writes it.
create or replace function okb_private.master_row_versioned() returns trigger
language plpgsql security definer set search_path=pg_catalog as $$
begin
 perform okb_private.master_version_write(TG_TABLE_NAME,NEW.master_id,NEW.changed_by,NEW.changed_at);
 return null;
end $$;

-- A master row keeps a version each time a system record is linked to it, with who linked it: the link table's name is
-- the master table's with _source after it.
create or replace function okb_private.master_link_versioned() returns trigger
language plpgsql security definer set search_path=pg_catalog as $$
begin
 perform okb_private.master_version_write(left(TG_TABLE_NAME,-7),NEW.master_id,NEW.linked_by,NEW.linked_at);
 return null;
end $$;

-- An index's name for one column of a master table: short, and the same for the same table and column, since a name over
-- 63 characters would be cut, and two cut alike would make one index.
create or replace function okb_private.master_index_name(p_table text, p_column text) returns text
language sql immutable set search_path=pg_catalog as $$ select 'master_'||left(md5(p_table||'.'||p_column),24)||'_idx' $$;

-- A master table's catalogue row, or an error naming the table when there is none.
create or replace function okb_private.master_table_of(p_table text) returns okb_private.master_table
language plpgsql stable security definer set search_path=pg_catalog as $$
declare t okb_private.master_table;
begin
 select * into t from okb_private.master_table where table_name=btrim(coalesce(p_table,''));
 if not found then raise exception 'There is no master table "%". A master table is made when its proposal is approved',coalesce(p_table,'') using errcode='22023'; end if;
 return t;
end $$;

-- A master table's fields that are not retired, as [{field, type, required, meaning, link_to}], in the order added.
create or replace function okb_private.master_fields(p_table text) returns jsonb
language sql stable security definer set search_path=pg_catalog as $$
 select coalesce(jsonb_agg(jsonb_build_object('field',f.field,'type',f.type,'required',f.required,'meaning',f.meaning,'link_to',f.link_to)
  order by f.added_at,f.field),'[]'::jsonb) from okb_private.master_field f where f.table_name=p_table and f.retired_at is null
$$;

-- A row as reads give it: its master_id, created_at, changed_at, changed_by and the fields not retired, with the
-- system records linked to it.
create or replace function okb_private.master_row_json(p_table text, p_row jsonb) returns jsonb
language sql stable security definer set search_path=pg_catalog as $$
 select (select coalesce(jsonb_object_agg(e.key,e.value),'{}'::jsonb) from jsonb_each(p_row) e
   where e.key in ('master_id','created_at','changed_at','changed_by')
    or exists(select 1 from okb_private.master_field f where f.table_name=p_table and f.field=e.key and f.retired_at is null))
  ||jsonb_build_object('changed_by_name',okb_private.actor_name((p_row->>'changed_by')::uuid))
$$;
reset role;

-- ---- Proposing a master list ----
set role okb_owner;
-- The proposal already saved for a master table in a scope, when the person may read it, or null.
create or replace function okb_task.master_proposal_of(p_scope uuid, p_table text) returns uuid
language sql stable security definer set search_path=pg_catalog as $$
 select r.record_id from okb.record r join okb.record_version v on v.record_id=r.record_id
 where r.scope_id=p_scope and r.kind='model' and r.deleted_at is null and v.payload->>'source_version'='okb_propose_master'
  and v.payload->'graph'->'nodes' @> jsonb_build_array(jsonb_build_object('type','master_table','label',p_table))
  and okb_private.can_read_record(r.record_id)
 order by v.change_no desc limit 1
$$;
-- A proposal for a master list, as the request okb_save_version takes: a model record titled "Master list: <table>", in
-- the scope p_scope names, the reference scope by default, with model_kind proposed_target and source_version
-- okb_propose_master. p_fields is [{field, type, required, meaning, link_to}] and p_sources is [{system, account, id,
-- email, match, creates, read, fields}], as master_proposal_problems describes. A proposal already saved for the table, in its
-- scope, is saved as its next version. Refused, naming the rule, when the payload breaks one.
create or replace function okb_task.propose_master(p_table text, p_meaning text, p_fields jsonb, p_sources jsonb, p_reason text,
 p_scope text, p_preview boolean) returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare t text:=btrim(coalesce(p_table,'')); sid uuid:=(okb_task.scope(coalesce(p_scope,'reference'))->>'scope_id')::uuid; nodes jsonb; x jsonb;
 payload jsonb; problems text[]; held uuid; latest jsonb; req jsonb;
begin
 if jsonb_typeof(coalesce(p_fields,'[]'::jsonb))<>'array' then raise exception 'The fields are a list' using errcode='22023'; end if;
 if jsonb_typeof(coalesce(p_sources,'[]'::jsonb))<>'array' then raise exception 'The sources are a list' using errcode='22023'; end if;
 nodes:=jsonb_build_array(jsonb_build_object('id','table','type','master_table','label',t,'attributes',jsonb_build_object('table',t,'meaning',btrim(coalesce(p_meaning,'')))));
 for x in select value from jsonb_array_elements(coalesce(p_fields,'[]'::jsonb)) loop
  nodes:=nodes||jsonb_build_array(jsonb_build_object('id','field:'||coalesce(btrim(x->>'field'),''),'type','master_field','label',coalesce(btrim(x->>'field'),''),
   'attributes',jsonb_strip_nulls(jsonb_build_object('field',btrim(x->>'field'),'type',btrim(x->>'type'),'required',x->'required','meaning',btrim(x->>'meaning'),
    'link_to',btrim(x->>'link_to')))));
 end loop;
 for x in select value from jsonb_array_elements(coalesce(p_sources,'[]'::jsonb)) loop
  nodes:=nodes||jsonb_build_array(jsonb_build_object('id','source:'||coalesce(x->>'system','')||':'||coalesce(x->>'account',''),'type','master_source',
   'label',coalesce(x->>'system','')||' '||coalesce(x->>'account',''),
   'attributes',jsonb_strip_nulls(jsonb_build_object('system',x->'system','account',x->'account','id',x->'id','email',x->'email','match',x->'match','creates',x->'creates',
    'read',x->'read','fields',x->'fields'))));
 end loop;
 payload:=jsonb_build_object('model_kind','proposed_target','source_version','okb_propose_master','source_status','proposed',
  'description',btrim(coalesce(p_meaning,'')),'graph',jsonb_build_object('format_version',1,'nodes',nodes,'edges','[]'::jsonb));
 problems:=okb_task.master_proposal_problems(payload);
 if cardinality(problems)>0 then raise exception '%',problems[1] using errcode='22023'; end if;
 held:=okb_task.master_proposal_of(sid,t);
 if held is null then
  req:=jsonb_build_object('request_id',gen_random_uuid(),'record_id',gen_random_uuid(),'scope_id',sid,'kind','model',
   'expected_previous_version_id',null,'title','Master list: '||t,'reason',p_reason,'payload',payload,'links','[]'::jsonb);
  return okb_task.save(req,array['create'],p_preview);
 end if;
 latest:=okb_task.latest(held);
 req:=jsonb_build_object('request_id',gen_random_uuid(),'record_id',held,'scope_id',sid,'kind','model',
  'expected_previous_version_id',latest->'version'->'version_id','title','Master list: '||t,'reason',p_reason,'payload',payload,
  'links',okb_task.request_links(latest));
 return okb_task.save(req,array['edit'],p_preview);
end $$;
reset role;

-- ---- Making a master table ----
set role okb_owner;
-- Makes or changes the master table of an approved proposal, as okb_owner, to match the version in force: the version
-- of the proposal that an administrator's decision approved, as okb_routine_in_force names it. It adds the table, its
-- link table and each new field's column, and retires each field that version no longer holds, keeping its data. A field
-- keeps its type once its table has it. Refused for a proposal the person may not read, for a person who is not an
-- administrator and holds no edit on models in its scope, for an actor whose saves each need a person's approval, for one
-- no decision approved, one an approval by anyone other than an administrator, a version that breaks a rule, and a table
-- another proposal made.
create or replace function okb_task.master_apply(p_proposal uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog as $$
declare a okb.actor; f jsonb; r jsonb; approver okb.actor; vid uuid; v okb.record_version; rec okb.record; problems text[]; t text; meaning text;
 n jsonb; fa jsonb; held okb_private.master_field; held_table okb_private.master_table; added text[]:='{}'; retired text[]:='{}'; restored text[]:='{}';
 ctype text; link text; wanted text[]:='{}';
begin
 a:=okb_private.read_actor();
 if not okb_private.can_read_record(p_proposal) then raise exception 'Scope or record unavailable' using errcode='42501'; end if;
 select * into rec from okb.record where record_id=p_proposal;
 if not (a.actor_kind='human' and a.authority_class='administrator') and not okb_private.master_can(rec.scope_id,'edit') then
  raise exception 'Making a master table needs edit on models in %, or an administrator',okb_private.scope_name(rec.scope_id) using errcode='42501';
 end if;
 if a.requires_human_approval then raise exception 'Every save by this actor needs a person''s approval. A person makes the master table' using errcode='42501'; end if;
 f:=okb.okb_routine_in_force(p_proposal);
 if f is null then raise exception 'Scope or record unavailable' using errcode='42501'; end if;
 select x into r from jsonb_array_elements(f->'routines') x order by x->'approval'->>'decided_on' desc, (x->>'version_number')::int desc limit 1;
 if r is null then raise exception 'No decision approves a version of this proposal yet, so no master table is made' using errcode='42501'; end if;
 select * into approver from okb.actor where actor_id=(r->'approval'->>'decided_by')::uuid;
 if approver.authority_class<>'administrator' or approver.actor_kind<>'human' or not approver.enabled then
  raise exception 'A master table is made only from a version an administrator approved, and % is not one',coalesce(approver.display_name,'its approver') using errcode='42501';
 end if;
 vid:=(r->>'version_id')::uuid;
 select * into v from okb.record_version where version_id=vid;
 select * into rec from okb.record where record_id=v.record_id;
 if v.payload->>'source_version' is distinct from 'okb_propose_master' then raise exception 'The version in force is not a master proposal' using errcode='22023'; end if;
 problems:=okb_task.master_proposal_problems(v.payload);
 if cardinality(problems)>0 then raise exception '%',problems[1] using errcode='22023'; end if;
 select x->'attributes'->>'table',x->'attributes'->>'meaning' into t,meaning from jsonb_array_elements(v.payload->'graph'->'nodes') x where x->>'type'='master_table';
 select * into held_table from okb_private.master_table where table_name=t;
 if found and held_table.proposal_id<>rec.record_id then raise exception 'The master table % belongs to another proposal',t using errcode='22023'; end if;
 if found and held_table.version_id=vid then
  return jsonb_build_object('table',t,'version_id',vid,'changed',false,'fields',okb_private.master_fields(t));
 end if;
 -- Each link field's table is a master table already, or this one.
 for n in select x from jsonb_array_elements(v.payload->'graph'->'nodes') x where x->>'type'='master_field' and x->'attributes'->>'type'='link' loop
  if n->'attributes'->>'link_to'<>t and not exists(select 1 from okb_private.master_table where table_name=n->'attributes'->>'link_to') then
   raise exception 'The field % links to %, which is not a master table yet',n->'attributes'->>'field',n->'attributes'->>'link_to' using errcode='22023';
  end if;
 end loop;
 if held_table.table_name is null then
  execute format('create table if not exists okb_master.%I (master_id uuid primary key default gen_random_uuid(), created_at timestamptz not null default clock_timestamp(),
   changed_at timestamptz not null default clock_timestamp(), changed_by uuid not null references okb.actor(actor_id))',t);
  execute format('create index if not exists %I on okb_master.%I(changed_by)',okb_private.master_index_name(t,'changed_by'),t);
  execute format('create table if not exists okb_master.%I (system text not null, account text not null, source_id text not null check (length(source_id) between 1 and 500),
   master_id uuid not null references okb_master.%I(master_id), source_sha256 text check (source_sha256 ~ ''^[0-9a-f]{64}$''), read_at timestamptz not null default clock_timestamp(),
   linked_by uuid not null references okb.actor(actor_id), linked_at timestamptz not null default clock_timestamp(),
   primary key (system, account, source_id))',t||'_source',t);
  execute format('create index if not exists %I on okb_master.%I(master_id)',okb_private.master_index_name(t||'_source','master_id'),t||'_source');
  execute format('create index if not exists %I on okb_master.%I(linked_by)',okb_private.master_index_name(t||'_source','linked_by'),t||'_source');
  execute format('alter table okb_master.%I enable row level security',t);
  execute format('alter table okb_master.%I enable row level security',t||'_source');
  execute format('revoke all on okb_master.%I, okb_master.%I from public, anon, authenticated',t,t||'_source');
  execute format('create trigger master_row_versioned after insert or update on okb_master.%I for each row execute function okb_private.master_row_versioned()',t);
  execute format('create trigger master_link_versioned after insert or update of master_id on okb_master.%I for each row execute function okb_private.master_link_versioned()',t||'_source');
  insert into okb_private.master_table(table_name,scope_id,proposal_id,version_id,applied_by) values(t,rec.scope_id,rec.record_id,vid,a.actor_id);
 else
  update okb_private.master_table set version_id=vid,applied_at=clock_timestamp(),applied_by=a.actor_id where table_name=t;
 end if;
 for n in select x from jsonb_array_elements(v.payload->'graph'->'nodes') x where x->>'type'='master_field' loop
  fa:=n->'attributes';
  wanted:=wanted||(fa->>'field');
  select * into held from okb_private.master_field where table_name=t and field=fa->>'field';
  if found then
   if held.type<>fa->>'type' or held.link_to is distinct from fa->>'link_to' then
    raise exception 'The field % is % already, and a field keeps its type once its table has it. Propose a field of another name',held.field,
     case when held.type='link' then 'a link to '||held.link_to else held.type end using errcode='22023';
   end if;
   if held.retired_at is not null then restored:=restored||held.field; end if;
   update okb_private.master_field set required=(fa->>'required')::boolean,meaning=btrim(fa->>'meaning'),retired_at=null where table_name=t and field=held.field;
  else
   ctype:=okb_private.master_column_type(fa->>'type');
   link:=case when fa->>'type'='link' then format(' references okb_master.%I(master_id)',fa->>'link_to') end;
   execute format('alter table okb_master.%I add column if not exists %I %s%s',t,fa->>'field',ctype,coalesce(link,''));
   if link is not null or fa->>'type'='email' or fa->>'field' in (select x->'attributes'->>'match' from jsonb_array_elements(v.payload->'graph'->'nodes') x where x->>'type'='master_source') then
    execute format('create index if not exists %I on okb_master.%I(%I)',okb_private.master_index_name(t,fa->>'field'),t,fa->>'field');
   end if;
   insert into okb_private.master_field(table_name,field,type,link_to,required,meaning) values(t,fa->>'field',fa->>'type',fa->>'link_to',(fa->>'required')::boolean,btrim(fa->>'meaning'));
   added:=added||(fa->>'field');
  end if;
 end loop;
 with gone as (update okb_private.master_field set retired_at=clock_timestamp() where table_name=t and retired_at is null and not field=any(wanted) returning field)
 select coalesce(array_agg(field order by field),'{}') into retired from gone;
 return jsonb_build_object('table',t,'scope_id',rec.scope_id,'version_id',vid,'changed',true,'added',to_jsonb(added),'retired',to_jsonb(retired),
  'restored',to_jsonb(restored),'fields',okb_private.master_fields(t));
end $$;
reset role;

-- ---- Reading and changing rows ----
set role okb_owner;
-- One page of a master table's rows, in master_id order, for a person who may read its scope: each row's fields that are
-- not retired, with the system records linked to it. p_match keeps the rows any of whose text fields holds it, in any
-- case. At most 500 rows a page, 100 by default, with next_cursor for the next.
create or replace function okb_task.master_find_rows(p_table text, p_match text, p_cursor uuid, p_limit integer) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare t okb_private.master_table; lim int:=coalesce(p_limit,100); rows jsonb; texts text[]; pat text;
begin
 perform okb_private.read_actor();
 t:=okb_private.master_table_of(p_table);
 if not okb_private.master_can(t.scope_id,'read') then raise exception 'Scope or record unavailable' using errcode='42501'; end if;
 if lim not between 1 and 500 then raise exception 'The limit is from 1 to 500' using errcode='22023'; end if;
 select coalesce(array_agg(field),'{}') into texts from okb_private.master_field where table_name=t.table_name and retired_at is null and type in ('text','email','phone','address');
 pat:=case when nullif(btrim(coalesce(p_match,'')),'') is not null then '%'||replace(replace(replace(btrim(p_match),'\','\\'),'%','\%'),'_','\_')||'%' end;
 execute format('select coalesce(jsonb_agg(okb_private.master_row_json(%L,to_jsonb(r))||jsonb_build_object(''sources'',
   (select coalesce(jsonb_agg(jsonb_build_object(''system'',s.system,''account'',s.account,''source_id'',s.source_id) order by s.system,s.account,s.source_id),''[]'')
    from okb_master.%I s where s.master_id=r.master_id)) order by r.master_id),''[]'')
  from (select * from okb_master.%I x where ($1::uuid is null or x.master_id>$1)
   and ($2::text is null or exists(select 1 from jsonb_each_text(to_jsonb(x)) e where e.key=any($3) and e.value ilike $2))
   order by x.master_id limit $4) r',t.table_name,t.table_name||'_source',t.table_name) into rows using p_cursor,pat,texts,lim+1;
 return jsonb_build_object('table',t.table_name,'scope_id',t.scope_id,'fields',okb_private.master_fields(t.table_name),
  'items',case when jsonb_array_length(rows)>lim then rows-lim else rows end,
  'next_cursor',case when jsonb_array_length(rows)>lim then rows->(lim-1)->'master_id' end);
end $$;

-- One row of a master table, for a person who may read its scope: its fields that are not retired, the system records
-- linked to it, and every version of it, newest first, with who made it and why. Null when the table has no such row.
create or replace function okb_task.master_get_row(p_table text, p_master_id uuid) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare t okb_private.master_table; row jsonb; sources jsonb;
begin
 perform okb_private.read_actor();
 t:=okb_private.master_table_of(p_table);
 if not okb_private.master_can(t.scope_id,'read') then raise exception 'Scope or record unavailable' using errcode='42501'; end if;
 execute format('select to_jsonb(r) from okb_master.%I r where r.master_id=$1',t.table_name) into row using p_master_id;
 if row is null then return null; end if;
 execute format('select coalesce(jsonb_agg(jsonb_build_object(''system'',s.system,''account'',s.account,''source_id'',s.source_id,''read_at'',s.read_at)
  order by s.system,s.account,s.source_id),''[]'') from okb_master.%I s where s.master_id=$1',t.table_name||'_source') into sources using p_master_id;
 return jsonb_build_object('table',t.table_name,'scope_id',t.scope_id,'fields',okb_private.master_fields(t.table_name),
  'row',okb_private.master_row_json(t.table_name,row),'sources',sources,
  'history',(select coalesce(jsonb_agg(jsonb_build_object('version_number',h.version_number,'changed_at',h.changed_at,'changed_by',h.changed_by,
    'changed_by_name',okb_private.actor_name(h.changed_by),'reason',h.reason,
    'values',(select coalesce(jsonb_object_agg(e.key,e.value),'{}'::jsonb) from jsonb_each(h.row_values) e
     where e.key='sources' or exists(select 1 from okb_private.master_field f where f.table_name=t.table_name and f.field=e.key and f.retired_at is null)))
   order by h.version_number desc),'[]'::jsonb) from okb_private.master_row_version h where h.table_name=t.table_name and h.master_id=p_master_id));
end $$;

-- Saves one row of a master table: a new row when p_master_id is null, with create on models in the table's scope, or a
-- change to a row, with edit there, from the version p_expected_changed_at names. p_values names fields that are not
-- retired, each with a value its type takes; a link names a row of the table it links to. A new row holds every
-- required field, and a change sets none of them to nothing. p_source, {system, account, source_id}, links a record of
-- one of the table's systems to the row, which is how a person settles a load's match. With p_preview true it saves
-- nothing and gives each field's old and new value, for the approval card. A save that changes nothing is refused.
create or replace function okb_task.master_save_row(p_table text, p_master_id uuid, p_values jsonb, p_reason text,
 p_expected_changed_at timestamptz, p_source jsonb, p_preview boolean) returns jsonb
language plpgsql security definer set search_path=pg_catalog as $$
declare a okb.actor; t okb_private.master_table; vals jsonb:=coalesce(p_values,'{}'::jsonb); k text; fld okb_private.master_field; problem text;
 cur jsonb:='{}'::jsonb; normal jsonb; changes jsonb:='[]'::jsonb; changed text[]:='{}'; id uuid:=p_master_id; there boolean; src jsonb; linked uuid;
 cols text; pcols text; n integer; at timestamptz;
begin
 a:=okb_private.read_actor();
 t:=okb_private.master_table_of(p_table);
 if jsonb_typeof(vals)<>'object' then raise exception 'The values are an object keyed by field' using errcode='22023'; end if;
 if length(btrim(coalesce(p_reason,''))) not between 1 and 4000 then raise exception 'A save gives its reason, of 1 to 4000 characters' using errcode='22023'; end if;
 if not okb_private.master_can(t.scope_id,case when p_master_id is null then 'create' else 'edit' end) then
  raise exception 'No grant of yours covers % on models in %, where the % master list is kept. An administrator can grant it',
   case when p_master_id is null then 'create' else 'edit' end,okb_private.scope_name(t.scope_id),t.table_name using errcode='42501';
 end if;
 for k in select x from jsonb_object_keys(vals) x order by 1 loop
  select * into fld from okb_private.master_field where table_name=t.table_name and field=k;
  if not found then raise exception 'The % master list has no field %',t.table_name,k using errcode='22023'; end if;
  if fld.retired_at is not null then raise exception 'The field % is retired, so no save changes it',k using errcode='22023'; end if;
  vals:=jsonb_set(vals,array[k],coalesce(okb_private.master_value(fld.type,vals->k),'null'::jsonb));
  problem:=okb_private.master_value_problem(fld.type,vals->k);
  if problem is not null then raise exception 'The field % %, and % is not',k,problem,vals->k using errcode='22023'; end if;
  if fld.type='link' and jsonb_typeof(vals->k)='string' then
   execute format('select exists(select 1 from okb_master.%I where master_id=$1)',fld.link_to) into there using (vals->>k)::uuid;
   if not there then raise exception 'The field % links to a row of %, and % is not one',k,fld.link_to,vals->k using errcode='22023'; end if;
  end if;
 end loop;
 if p_master_id is not null then
  execute format('select to_jsonb(r) from okb_master.%I r where r.master_id=$1 for update',t.table_name) into cur using p_master_id;
  if cur is null then raise exception 'The % master list has no row %',t.table_name,p_master_id using errcode='22023'; end if;
  if p_expected_changed_at is null or (cur->>'changed_at')::timestamptz<>p_expected_changed_at then
   raise exception 'This row was changed since it was read. Read it again, then save again.' using errcode='40001';
  end if;
 end if;
 execute format('select to_jsonb(jsonb_populate_record(null::okb_master.%I,$1))',t.table_name) into normal using cur||vals;
 for k in select x from jsonb_object_keys(vals) x order by 1 loop
  if coalesce(cur->k,'null'::jsonb) is distinct from coalesce(normal->k,'null'::jsonb) then
   changes:=changes||jsonb_build_array(jsonb_build_object('field',k,'old',coalesce(cur->k,'null'::jsonb),'new',coalesce(normal->k,'null'::jsonb)));
   changed:=changed||k;
  end if;
 end loop;
 for fld in select * from okb_private.master_field where table_name=t.table_name and retired_at is null and required order by field loop
  if coalesce(normal->fld.field,'null'::jsonb)='null'::jsonb and (p_master_id is null or vals ? fld.field) then
   raise exception 'The field % is required',fld.field using errcode='22023';
  end if;
 end loop;
 if p_source is not null and jsonb_typeof(p_source)<>'null' then
  src:=jsonb_build_object('system',btrim(coalesce(p_source->>'system','')),'account',btrim(coalesce(p_source->>'account','')),'source_id',btrim(coalesce(p_source->>'source_id','')));
  if length(src->>'source_id') not between 1 and 500 or not exists(select 1 from okb.record_version v, jsonb_array_elements(v.payload->'graph'->'nodes') x
    where v.version_id=t.version_id and x->>'type'='master_source' and x->'attributes'->>'system'=src->>'system' and x->'attributes'->>'account'=src->>'account') then
   raise exception 'The source is {system, account, source_id}, of a system and account the % master list is loaded from',t.table_name using errcode='22023';
  end if;
  execute format('select master_id from okb_master.%I where system=$1 and account=$2 and source_id=$3',t.table_name||'_source') into linked
   using src->>'system',src->>'account',src->>'source_id';
  if linked is not null and linked is distinct from p_master_id then
   raise exception 'That record of % % is linked to another row already, %',src->>'system',src->>'account',linked using errcode='22023';
  end if;
  if linked is not null then src:=null; end if;
 end if;
 if jsonb_array_length(changes)=0 and src is null and p_master_id is not null then raise exception 'This save changes nothing' using errcode='22023'; end if;
 if coalesce(p_preview,false) then
  return jsonb_build_object('preview',true,'table',t.table_name,'scope_id',t.scope_id,'master_id',p_master_id,'new_row',p_master_id is null,
   'expected_changed_at',p_expected_changed_at,'changes',changes,'source',src,'reason',btrim(p_reason));
 end if;
 if a.requires_human_approval then
  raise exception 'Every save by this actor needs a person''s approval. Show the preview on the approval card' using errcode='42501';
 end if;
 perform set_config('okb.master_reason',btrim(p_reason),true);
 select string_agg(format('%I',x),','),string_agg(format('p.%I',x),',') into cols,pcols from unnest(changed) x;
 if p_master_id is null then
  if cols is null then
   execute format('insert into okb_master.%I(changed_by) values($1) returning master_id',t.table_name) into id using a.actor_id;
  else
   execute format('insert into okb_master.%1$I(%2$s,changed_by) select %3$s,$2 from jsonb_populate_record(null::okb_master.%1$I,$1) p returning master_id',
    t.table_name,cols,pcols) into id using vals,a.actor_id;
  end if;
 elsif cols is not null then
  execute format('update okb_master.%1$I r set (%2$s,changed_by,changed_at)=(select %3$s,$2,clock_timestamp() from jsonb_populate_record(null::okb_master.%1$I,$1) p) where r.master_id=$3',
   t.table_name,cols,pcols) using vals,a.actor_id,p_master_id;
 end if;
 if src is not null then
  execute format('insert into okb_master.%I(system,account,source_id,master_id,linked_by) values($1,$2,$3,$4,$5)',t.table_name||'_source')
   using src->>'system',src->>'account',src->>'source_id',id,a.actor_id;
 end if;
 perform set_config('okb.master_reason','',true);
 select max(version_number) into n from okb_private.master_row_version where table_name=t.table_name and master_id=id;
 execute format('select changed_at from okb_master.%I where master_id=$1',t.table_name) into at using id;
 return jsonb_build_object('saved',true,'table',t.table_name,'master_id',id,'version_number',n,'changed_at',at,'changes',changes,'source',src);
end $$;
reset role;

-- ---- Loading from the business's systems ----
set role okb_owner;
-- A loaded record's values held against one row: each field the row lacks is filled, and each field the row holds
-- another value for is a disagreement, never overwritten. Gives {filled, disagreements: [{field, master, system}]}.
create or replace function okb_private.master_reconcile(p_table text, p_master_id uuid, p_values jsonb, p_actor uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog as $$
declare cur jsonb; normal jsonb; k text; fills text[]:='{}'; out jsonb:='[]'::jsonb; cols text; pcols text;
begin
 execute format('select to_jsonb(r) from okb_master.%I r where r.master_id=$1 for update',p_table) into cur using p_master_id;
 execute format('select to_jsonb(jsonb_populate_record(null::okb_master.%I,$1))',p_table) into normal using p_values;
 for k in select x from jsonb_object_keys(p_values) x order by 1 loop
  if coalesce(cur->k,'null'::jsonb)='null'::jsonb then fills:=fills||k;
  elsif cur->k is distinct from normal->k then
   out:=out||jsonb_build_array(jsonb_build_object('field',k,'master',cur->k,'system',normal->k));
  end if;
 end loop;
 if cardinality(fills)>0 then
  select string_agg(format('%I',x),','),string_agg(format('p.%I',x),',') into cols,pcols from unnest(fills) x;
  execute format('update okb_master.%1$I r set (%2$s,changed_by,changed_at)=(select %3$s,$2,clock_timestamp() from jsonb_populate_record(null::okb_master.%1$I,$1) p) where r.master_id=$3',
   p_table,cols,pcols) using p_values,p_actor,p_master_id;
 end if;
 return jsonb_build_object('filled',cardinality(fills)>0,'disagreements',out);
end $$;

-- A row as a task shows it, one field to a line.
create or replace function okb_private.master_lines(p_values jsonb) returns text
language sql immutable set search_path=pg_catalog as $$
 select coalesce(string_agg(format('  %s: %s',e.key,case when jsonb_typeof(e.value)='string' then e.value#>>'{}' else e.value::text end),E'\n' order by e.key),'  (no values)')
 from jsonb_each(coalesce(p_values,'{}'::jsonb)) e where e.key not in ('master_id','created_at','changed_at','changed_by','changed_by_name') and jsonb_typeof(e.value)<>'null'
$$;
reset role;

set role okb_owner;
-- Starts a load of a master table, as the person who starts it, with create and edit on models in its scope. Gives the
-- load's id and what the connector needs to read each system: the fields not retired and each source of the version
-- applied, the sources whose records start rows first, so the others find the rows they match. Refused while another
-- person's load of the table is under way. The person's own load under way, and any load that has run six hours without
-- ending, is ended as failed first.
create or replace function okb_task.master_load_start(p_table text) returns jsonb
language plpgsql security definer set search_path=pg_catalog as $$
declare a okb.actor; t okb_private.master_table; l okb_private.master_load;
begin
 a:=okb_private.read_actor();
 t:=okb_private.master_table_of(p_table);
 if a.requires_human_approval then raise exception 'Every save by this actor needs a person''s approval, and a load saves with none. A person starts it' using errcode='42501'; end if;
 if not (okb_private.master_can(t.scope_id,'create') and okb_private.master_can(t.scope_id,'edit')) then
  raise exception 'A load of the % master list needs create and edit on models in %. An administrator can grant them',t.table_name,okb_private.scope_name(t.scope_id) using errcode='42501';
 end if;
 update okb_private.master_load set ended_at=clock_timestamp(),outcome='failed',problem='It ran six hours without ending.'
  where table_name=t.table_name and ended_at is null and started_at<clock_timestamp()-interval '6 hours';
 -- The person's own load under way ends as failed: started again, it changes nothing a record read already set, and its
 -- Workflow, whose sign-in may have run out, can no longer end it itself.
 update okb_private.master_load set ended_at=clock_timestamp(),outcome='failed',problem='Started again by the person who started it.'
  where table_name=t.table_name and ended_at is null and started_by=a.actor_id;
 select * into l from okb_private.master_load where table_name=t.table_name and ended_at is null limit 1;
 if found then raise exception 'A load of the % master list is under way, started at %',t.table_name,l.started_at using errcode='22023'; end if;
 insert into okb_private.master_load(table_name,version_id,started_by) values(t.table_name,t.version_id,a.actor_id) returning * into l;
 return jsonb_build_object('load_id',l.load_id,'table',t.table_name,'scope_id',t.scope_id,'version_id',t.version_id,'fields',okb_private.master_fields(t.table_name),
  'sources',(select coalesce(jsonb_agg(x->'attributes' order by (x->'attributes'->>'creates')::boolean desc,x->'attributes'->>'system',x->'attributes'->>'account'),'[]'::jsonb)
   from okb.record_version v, jsonb_array_elements(v.payload->'graph'->'nodes') x where v.version_id=t.version_id and x->>'type'='master_source'));
end $$;

-- One page of a load: up to 500 records of one system and account, each {source_id, values}, its values keyed by the
-- table's fields as the source's mapping gave them. A record linked already whose values are as last read changes
-- nothing. A record linked already, or one whose email, or the source's match field, matches exactly one row that no record
-- of the same system and account is linked to, fills each field the row lacks, and each field the row holds another
-- value for is a disagreement. A record that matches no row starts one when its source
-- creates rows; otherwise, or when its email matches several, it is an uncertain match, with the rows whose text fields
-- hold any of its values side by side. A value its field's type does not take is kept nowhere. Each such problem is
-- given once, ever: a later load that finds it again gives nothing. The person's own load alone, and never an actor whose
-- saves each need a person's approval. Any person with create and edit there could save the same rows and links with
-- okb_save_master_row, so a page is a save in that person's name, not proof that a system gave it.
create or replace function okb_task.master_merge_page(p_load uuid, p_system text, p_account text, p_records jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog as $$
declare a okb.actor; l okb_private.master_load; t okb_private.master_table; spec jsonb; mapped jsonb; emailf text; creates boolean; texts text[];
 rec jsonb; sid text; vals jsonb; e record; problem text; h text; held uuid; oldh text; keyf text; matchf text; taken boolean; raised boolean; ids uuid[]; target uuid; got jsonb; d jsonb; cand jsonb;
 problems jsonb:='[]'::jsonb; f okb_private.master_field; c_records int:=0; c_linked int:=0; c_created int:=0; c_filled int:=0; c_unchanged int:=0;
 who text;
begin
 a:=okb_private.read_actor();
 select * into l from okb_private.master_load where load_id=p_load for update;
 if not found or l.started_by<>a.actor_id or l.ended_at is not null then raise exception 'This is not a load of yours under way' using errcode='42501'; end if;
 t:=okb_private.master_table_of(l.table_name);
 if a.requires_human_approval then raise exception 'Every save by this actor needs a person''s approval, and a load saves with none. A person starts it' using errcode='42501'; end if;
 if not (okb_private.master_can(t.scope_id,'create') and okb_private.master_can(t.scope_id,'edit')) then
  raise exception 'A load of the % master list needs create and edit on models in %',t.table_name,okb_private.scope_name(t.scope_id) using errcode='42501';
 end if;
 select x->'attributes' into spec from okb.record_version v, jsonb_array_elements(v.payload->'graph'->'nodes') x
  where v.version_id=t.version_id and x->>'type'='master_source' and x->'attributes'->>'system'=p_system and x->'attributes'->>'account'=p_account;
 if spec is null then raise exception 'The % master list is not loaded from % %',t.table_name,p_system,p_account using errcode='22023'; end if;
 if jsonb_typeof(p_records)<>'array' or jsonb_array_length(p_records)>500 then raise exception 'A page is a list of at most 500 records' using errcode='22023'; end if;
 select coalesce(jsonb_object_agg(m.field,m.type),'{}'::jsonb) into mapped from okb_private.master_field m
  where m.table_name=t.table_name and m.retired_at is null and spec->'fields' ? m.field;
 select coalesce(array_agg(m.field),'{}') into texts from okb_private.master_field m where m.table_name=t.table_name and m.retired_at is null and m.type in ('text','email','phone','address');
 emailf:=case when mapped->>(spec->>'email')='email' then spec->>'email' end;
 matchf:=case when mapped->>(spec->>'match') in ('text','email','phone') then spec->>'match' end;
 creates:=coalesce((spec->>'creates')::boolean,false);
 who:=format('%s %s',p_system,p_account);
 perform set_config('okb.master_reason',format('Loaded from %s',who),true);
 for rec in select x from jsonb_array_elements(p_records) x loop
  c_records:=c_records+1;
  sid:=btrim(coalesce(rec->>'source_id',''));
  vals:='{}'::jsonb;
  for e in select key,value from jsonb_each(case when jsonb_typeof(rec->'values')='object' then rec->'values' else '{}'::jsonb end) loop
   continue when not mapped ? e.key or jsonb_typeof(e.value)='null' or (jsonb_typeof(e.value)='string' and btrim(e.value#>>'{}')='');
   problem:=okb_private.master_value_problem(mapped->>e.key,okb_private.master_value(mapped->>e.key,e.value));
   if problem is null then
    vals:=vals||jsonb_build_object(e.key,okb_private.master_value(mapped->>e.key,e.value));
   else
    problems:=problems||jsonb_build_object('kind','value','key',concat_ws('|','value',p_system,p_account,sid,e.key,e.value::text),
     'title',left(format('Check a value from %s for the %s master list: %s of %s',who,t.table_name,e.key,coalesce(nullif(sid,''),'a record with no ID')),200),
     'description',format('The record %s in %s gives %s as %s, and the field %s. Nothing was kept of it.',coalesce(nullif(sid,''),'(no ID)'),who,e.key,e.value::text,problem),
     'completion_requirements',format('Correct the value in %s, or fill %s on the master row with okb_save_master_row.',who,e.key));
   end if;
  end loop;
  if sid='' or length(sid)>500 then
   problems:=problems||jsonb_build_object('kind','value','key',concat_ws('|','id',p_system,p_account,vals::text),
    'title',left(format('A record from %s has no ID the %s master list can link',who,t.table_name),200),
    'description',format('The record in %s has no ID at %s, so it was not loaded. It holds:%s%s',who,spec->>'id',E'\n',okb_private.master_lines(vals)),
    'completion_requirements',format('Give the record its ID in %s, or add it to the master list by hand with okb_save_master_row.',who));
   continue;
  end if;
  h:=encode(sha256(convert_to(vals::text,'UTF8')),'hex');
  held:=null; oldh:=null; target:=null;
  execute format('select master_id,source_sha256 from okb_master.%I where system=$1 and account=$2 and source_id=$3',t.table_name||'_source')
   into held,oldh using p_system,p_account,sid;
  if held is not null and oldh=h then c_unchanged:=c_unchanged+1; continue; end if;
  if held is not null then
   target:=held;
   execute format('update okb_master.%I set source_sha256=$4,read_at=clock_timestamp() where system=$1 and account=$2 and source_id=$3',t.table_name||'_source')
    using p_system,p_account,sid,h;
  else
   -- An exact match of the email, then of the source's match field, such as a SKU, to exactly one row links it. A row
   -- linked from this system and account already, or several rows, is an uncertain match.
   raised:=false;
   foreach keyf in array array_remove(array[emailf,matchf],null) loop
    continue when not vals ? keyf;
    execute format('select coalesce(array_agg(master_id order by master_id),''{}'') from okb_master.%I where %I=$1',t.table_name,keyf)
     into ids using vals->>keyf;
    if cardinality(ids)=0 then continue; end if;
    taken:=false;
    if cardinality(ids)=1 then
     execute format('select exists(select 1 from okb_master.%I where master_id=$1 and system=$2 and account=$3)',t.table_name||'_source')
      into taken using ids[1],p_system,p_account;
     if not taken then target:=ids[1]; exit; end if;
    end if;
    select coalesce(jsonb_agg(okb_private.master_row_json(t.table_name,okb_private.master_row_of(t.table_name,x))),'[]'::jsonb) into cand from unnest(ids[1:5]) x;
    problems:=problems||jsonb_build_object('kind','match','key',concat_ws('|','match',p_system,p_account,sid,vals::text),
     'title',left(format('Match a record from %s to the %s master list: %s',who,t.table_name,sid),200),
     'description',format('The record %s in %s has the %s of %s.%sThe record:%s%s%s',sid,who,keyf,
      case when taken then format('a row another record of %s is linked to',who) else format('%s rows',cardinality(ids)) end,E'\n',E'\n',okb_private.master_lines(vals),
      (select string_agg(format('%sRow %s:%s%s',E'\n',x->>'master_id',E'\n',okb_private.master_lines(x)),'') from jsonb_array_elements(cand) x)),
     'completion_requirements','Link the record to the row it is, or add it as a new row, each with okb_save_master_row and its source, or note that it is none of them.');
    raised:=true;
    exit;
   end loop;
   if raised then continue; end if;
   if target is not null then
    execute format('insert into okb_master.%I(system,account,source_id,master_id,source_sha256,linked_by) values($1,$2,$3,$4,$5,$6)',t.table_name||'_source')
     using p_system,p_account,sid,target,h,a.actor_id;
    c_linked:=c_linked+1;
   elsif creates then
    if vals='{}'::jsonb then
     execute format('insert into okb_master.%I(changed_by) values($1) returning master_id',t.table_name) into target using a.actor_id;
    else
     execute format('insert into okb_master.%1$I(%2$s,changed_by) select %3$s,$2 from jsonb_populate_record(null::okb_master.%1$I,$1) p returning master_id',t.table_name,
      (select string_agg(format('%I',x),',') from jsonb_object_keys(vals) x),(select string_agg(format('p.%I',x),',') from jsonb_object_keys(vals) x))
      into target using vals,a.actor_id;
    end if;
    execute format('insert into okb_master.%I(system,account,source_id,master_id,source_sha256,linked_by) values($1,$2,$3,$4,$5,$6)',t.table_name||'_source')
     using p_system,p_account,sid,target,h,a.actor_id;
    c_created:=c_created+1;
    for f in select * from okb_private.master_field m where m.table_name=t.table_name and m.retired_at is null and m.required and not vals ? m.field order by m.field loop
     problems:=problems||jsonb_build_object('kind','value','key',concat_ws('|','required',p_system,p_account,sid,f.field),
      'title',left(format('Fill %s on a row of the %s master list loaded from %s',f.field,t.table_name,who),200),
      'description',format('The row %s was started from the record %s in %s, which has no %s. The field is required.',target,sid,who,f.field),
      'completion_requirements',format('Fill %s on the row with okb_save_master_row, or give the record its %s in %s.',f.field,f.field,who));
    end loop;
    continue;
   else
    execute format('select coalesce(jsonb_agg(okb_private.master_row_json(%L,to_jsonb(r)) order by r.master_id),''[]'') from (select * from okb_master.%I r
      where not exists(select 1 from okb_master.%I s where s.master_id=r.master_id and s.system=$1 and s.account=$2)
       and exists(select 1 from jsonb_each_text(to_jsonb(r)) e where e.key=any($3) and $4 ? e.key and lower(btrim(e.value))=lower(btrim($4->>e.key)))
      order by r.master_id limit 5) r',t.table_name,t.table_name,t.table_name||'_source') into cand using p_system,p_account,texts,vals;
    problems:=problems||jsonb_build_object('kind','match','key',concat_ws('|','match',p_system,p_account,sid,vals::text),
     'title',left(format('Match a record from %s to the %s master list: %s',who,t.table_name,sid),200),
     'description',format('The record %s in %s matches no row by its ID or its email.%sThe record:%s%s%s',sid,who,E'\n',E'\n',okb_private.master_lines(vals),
      case when jsonb_array_length(cand)=0 then E'\nNo row shares any of its values.'
       else (select string_agg(format('%sRow %s:%s%s',E'\n',x->>'master_id',E'\n',okb_private.master_lines(x)),'') from jsonb_array_elements(cand) x) end),
     'completion_requirements','Link the record to the row it is, or add it as a new row, each with okb_save_master_row and its source, or note that it belongs on no row.');
    continue;
   end if;
  end if;
  got:=okb_private.master_reconcile(t.table_name,target,vals,a.actor_id);
  if (got->>'filled')::boolean then c_filled:=c_filled+1; end if;
  for d in select x from jsonb_array_elements(got->'disagreements') x loop
   problems:=problems||jsonb_build_object('kind','disagreement','key',concat_ws('|','disagreement',p_system,p_account,sid,d->>'field',(d->'master')::text,(d->'system')::text),
    'title',left(format('The %s master list and %s disagree on %s for %s',t.table_name,who,d->>'field',sid),200),
    'description',format('The row %s holds %s as %s. The record %s in %s gives %s. The row was not changed.',target,d->>'field',(d->'master')::text,sid,who,(d->'system')::text),
    'completion_requirements',format('Decide which is right: change the row with okb_save_master_row, or correct %s through its routine.',who));
  end loop;
 end loop;
 perform set_config('okb.master_reason','',true);
 -- Each problem once, ever.
 select coalesce(jsonb_agg(p||jsonb_build_object('key',k.key)),'[]'::jsonb) into problems from jsonb_array_elements(problems) p
  cross join lateral (select encode(sha256(convert_to(t.table_name||'|'||(p->>'key'),'UTF8')),'hex') key) k
  where not exists(select 1 from okb_private.master_problem m where m.table_name=t.table_name and m.problem_key=k.key);
 insert into okb_private.master_problem(table_name,problem_key,kind,load_id)
  select distinct on (p->>'key') t.table_name,p->>'key',p->>'kind',l.load_id from jsonb_array_elements(problems) p on conflict do nothing;
 select coalesce(jsonb_agg(p),'[]'::jsonb) into problems from (select distinct on (p->>'key') p from jsonb_array_elements(problems) p) x;
 update okb_private.master_load m set pages=m.pages+1,records=m.records+c_records,linked=m.linked+c_linked,created=m.created+c_created,filled=m.filled+c_filled,
  unchanged=m.unchanged+c_unchanged where m.load_id=l.load_id;
 return jsonb_build_object('load_id',l.load_id,'table',t.table_name,'scope_id',t.scope_id,'actor_id',a.actor_id,'records',c_records,'linked',c_linked,
  'created',c_created,'filled',c_filled,'unchanged',c_unchanged,'problems',problems);
end $$;

-- Notes the task a load raised for one of its problems.
create or replace function okb_task.master_problem_raised(p_load uuid, p_key text, p_task uuid) returns void
language plpgsql security definer set search_path=pg_catalog as $$
declare a okb.actor; l okb_private.master_load;
begin
 a:=okb_private.read_actor();
 select * into l from okb_private.master_load where load_id=p_load;
 if not found or l.started_by<>a.actor_id then raise exception 'This is not a load of yours' using errcode='42501'; end if;
 update okb_private.master_problem set task_id=p_task where table_name=l.table_name and problem_key=p_key and load_id=p_load and task_id is null;
 if found then update okb_private.master_load set tasks=tasks+1 where load_id=p_load; end if;
end $$;

-- Ends the person's own load, done or failed, with what stopped it. A load that ends done sets the table's next load,
-- when it has a schedule. Gives the load's counts.
create or replace function okb_task.master_load_end(p_load uuid, p_outcome text, p_problem text) returns jsonb
language plpgsql security definer set search_path=pg_catalog as $$
declare a okb.actor; l okb_private.master_load;
begin
 a:=okb_private.read_actor();
 if p_outcome not in ('done','failed') then raise exception 'A load ends done or failed' using errcode='22023'; end if;
 update okb_private.master_load set ended_at=clock_timestamp(),outcome=p_outcome,problem=left(nullif(btrim(coalesce(p_problem,'')),''),2000)
  where load_id=p_load and started_by=a.actor_id and ended_at is null returning * into l;
 if not found then raise exception 'This is not a load of yours under way' using errcode='42501'; end if;
 if p_outcome='done' then
  update okb_private.master_table set next_load_at=clock_timestamp()+make_interval(hours=>schedule_hours) where table_name=l.table_name and schedule_hours is not null;
 end if;
 return to_jsonb(l)||jsonb_build_object('started_by_name',okb_private.actor_name(l.started_by));
end $$;

-- The loads of a master table, newest first, for a person who may read its scope, with its schedule.
create or replace function okb_task.master_loads(p_table text, p_limit integer) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare t okb_private.master_table;
begin
 perform okb_private.read_actor();
 t:=okb_private.master_table_of(p_table);
 if not okb_private.master_can(t.scope_id,'read') then raise exception 'Scope or record unavailable' using errcode='42501'; end if;
 if coalesce(p_limit,20) not between 1 and 100 then raise exception 'The limit is from 1 to 100' using errcode='22023'; end if;
 return jsonb_build_object('table',t.table_name,'scope_id',t.scope_id,'version_id',t.version_id,'schedule_hours',t.schedule_hours,
  'schedule_by',t.schedule_by,'next_load_at',t.next_load_at,'due_task_id',t.due_task_id,
  'loads',(select coalesce(jsonb_agg(to_jsonb(l)||jsonb_build_object('started_by_name',okb_private.actor_name(l.started_by)) order by l.started_at desc),'[]'::jsonb)
   from (select * from okb_private.master_load where table_name=t.table_name order by started_at desc limit coalesce(p_limit,20)) l));
end $$;

-- One load, for the person who started it or a person who may read its table's scope: its counts, how it ended, and
-- each source of the version it loads from, as the connector reads them.
create or replace function okb_task.master_load_get(p_load uuid) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare a okb.actor; l okb_private.master_load; t okb_private.master_table;
begin
 a:=okb_private.read_actor();
 select * into l from okb_private.master_load where load_id=p_load;
 if not found then raise exception 'Scope or record unavailable' using errcode='42501'; end if;
 t:=okb_private.master_table_of(l.table_name);
 if l.started_by<>a.actor_id and not okb_private.master_can(t.scope_id,'read') then raise exception 'Scope or record unavailable' using errcode='42501'; end if;
 return to_jsonb(l)||jsonb_build_object('started_by_name',okb_private.actor_name(l.started_by),'scope_id',t.scope_id,'fields',okb_private.master_fields(t.table_name),
  'sources',(select coalesce(jsonb_agg(x->'attributes' order by (x->'attributes'->>'creates')::boolean desc,x->'attributes'->>'system',x->'attributes'->>'account'),'[]'::jsonb)
   from okb.record_version v, jsonb_array_elements(v.payload->'graph'->'nodes') x where v.version_id=l.version_id and x->>'type'='master_source'));
end $$;

-- Sets how often a master table is loaded, every p_every_hours hours, or no schedule for null, with edit on models in its
-- scope. The person who sets it is the one each due load's task is assigned to. With p_preview true it saves nothing.
create or replace function okb_task.master_schedule(p_table text, p_every_hours integer, p_reason text, p_preview boolean) returns jsonb
language plpgsql security definer set search_path=pg_catalog as $$
declare a okb.actor; t okb_private.master_table;
begin
 a:=okb_private.read_actor();
 t:=okb_private.master_table_of(p_table);
 if not okb_private.master_can(t.scope_id,'edit') then
  raise exception 'No grant of yours covers edit on models in %, where the % master list is kept',okb_private.scope_name(t.scope_id),t.table_name using errcode='42501';
 end if;
 if p_every_hours is not null and p_every_hours not between 1 and 8760 then raise exception 'A schedule is every 1 to 8760 hours' using errcode='22023'; end if;
 if length(btrim(coalesce(p_reason,''))) not between 1 and 4000 then raise exception 'A save gives its reason, of 1 to 4000 characters' using errcode='22023'; end if;
 if coalesce(p_preview,false) then
  return jsonb_build_object('preview',true,'table',t.table_name,'changes',jsonb_build_array(jsonb_build_object('field','schedule_hours','old',t.schedule_hours,'new',p_every_hours)));
 end if;
 if a.requires_human_approval then raise exception 'Every save by this actor needs a person''s approval. Show the preview on the approval card' using errcode='42501'; end if;
 update okb_private.master_table set schedule_hours=p_every_hours,schedule_by=case when p_every_hours is null then null else a.actor_id end,
  next_load_at=case when p_every_hours is null then null else clock_timestamp()+make_interval(hours=>p_every_hours) end
  where table_name=t.table_name returning * into t;
 return jsonb_build_object('table',t.table_name,'schedule_hours',t.schedule_hours,'schedule_by',t.schedule_by,'next_load_at',t.next_load_at);
end $$;

-- A row's values as a table holds them, or null.
create or replace function okb_private.master_row_of(p_table text, p_master_id uuid) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare got jsonb;
begin
 execute format('select to_jsonb(r) from okb_master.%I r where r.master_id=$1',p_table) into got using p_master_id;
 return got;
end $$;
reset role;

-- Each master table whose load is due raises one task, assigned to the person who set its schedule and saved as them, in
-- the table's scope, unless the task the last due load raised is still open. Then its next load is set a schedule on from
-- the one that fell due. Run by pg_cron each hour, as postgres. Gives what it raised.
create or replace function okb_private.master_loads_due() returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare r record; saved jsonb; out jsonb:='[]'::jsonb; open boolean;
begin
 for r in select m.*,x.auth_user_id from okb_private.master_table m join okb.actor x on x.actor_id=m.schedule_by
   where m.schedule_hours is not null and m.next_load_at<=clock_timestamp() order by m.table_name loop
  open:=r.due_task_id is not null and exists(select 1 from (select v.payload from okb.record_version v where v.record_id=r.due_task_id order by v.change_no desc limit 1) v
   where coalesce(v.payload->>'state','') not in ('completed','cancelled'));
  if not open then
   perform set_config('request.jwt.claims',jsonb_build_object('sub',r.auth_user_id,'role','authenticated')::text,true);
   execute 'set local role authenticated';
   begin
    saved:=okb.okb_add_record(r.scope_id::text,'activity',format('Load the %s master list',r.table_name),'Its schedule says a load is due.',
     jsonb_build_object('activity_kind','task','assignee_actor_id',r.schedule_by,
      'description',format('The %s master list is loaded every %s hours, and a load is due. Ask your agent to start it.',r.table_name,r.schedule_hours),
      'completion_requirements','A load of the master list has ended, as okb_master_loads shows.'));
   exception when others then saved:=jsonb_build_object('refused',true,'problem',sqlerrm);
   end;
   execute 'reset role';
   perform set_config('request.jwt.claims','',true);
   if saved->>'record_id' is not null then update okb_private.master_table set due_task_id=(saved->>'record_id')::uuid where table_name=r.table_name; end if;
   out:=out||jsonb_build_array(jsonb_build_object('table',r.table_name,'task_id',saved->'record_id','problem',saved->'problem'));
  end if;
  update okb_private.master_table set next_load_at=r.next_load_at+make_interval(hours=>r.schedule_hours*
   (floor(extract(epoch from clock_timestamp()-r.next_load_at)/(3600*r.schedule_hours))::int+1)) where table_name=r.table_name;
 end loop;
 return out;
end $$;
revoke all on function okb_private.master_loads_due() from public, anon, authenticated;

-- ---- The functions people call ----
set role okb_owner;
-- A proposal for a master list, as okb_task.propose_master saves it.
create or replace function okb.okb_propose_master(p_table text, p_meaning text, p_fields jsonb, p_sources jsonb, p_reason text,
 p_scope text default 'reference', p_preview boolean default false) returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare m text; c text;
begin
 return okb_task.propose_master(p_table,p_meaning,p_fields,p_sources,p_reason,p_scope,p_preview);
exception when insufficient_privilege then
 get stacked diagnostics m=message_text, c=pg_exception_context;
 if split_part(c,E'\n',1) not like '%at RAISE' then raise; end if;
 return okb_task.refused('okb_propose_master',m,p_scope,'model',null);
end $$;

-- Makes or changes the master table of an approved proposal, as okb_task.master_apply does.
create or replace function okb.okb_master_apply(p_proposal uuid) returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare m text; c text;
begin
 return okb_task.master_apply(p_proposal);
exception when insufficient_privilege then
 get stacked diagnostics m=message_text, c=pg_exception_context;
 if split_part(c,E'\n',1) not like '%at RAISE' then raise; end if;
 return okb_task.refused('okb_master_apply',m,null,'model',p_proposal::text);
end $$;

-- One page of a master table's rows, as okb_task.master_find_rows gives it.
create or replace function okb.okb_find_master_rows(p_table text, p_match text default null, p_cursor uuid default null, p_limit integer default 100) returns jsonb
language sql stable set search_path=pg_catalog as $$ select okb_task.master_find_rows(p_table,p_match,p_cursor,p_limit) $$;

-- One row of a master table, with its sources and history, as okb_task.master_get_row gives it.
create or replace function okb.okb_get_master_row(p_table text, p_master_id uuid) returns jsonb
language sql stable set search_path=pg_catalog as $$ select okb_task.master_get_row(p_table,p_master_id) $$;

-- Saves one row of a master table, as okb_task.master_save_row does.
create or replace function okb.okb_save_master_row(p_table text, p_master_id uuid, p_values jsonb, p_reason text,
 p_expected_changed_at timestamptz default null, p_source jsonb default null, p_preview boolean default false) returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare m text; c text;
begin
 return okb_task.master_save_row(p_table,p_master_id,p_values,p_reason,p_expected_changed_at,p_source,p_preview);
exception when insufficient_privilege then
 get stacked diagnostics m=message_text, c=pg_exception_context;
 if split_part(c,E'\n',1) not like '%at RAISE' then raise; end if;
 return okb_task.refused('okb_save_master_row',m,null,'model',null);
end $$;

-- Starts a load, as okb_task.master_load_start does.
create or replace function okb.okb_master_load_start(p_table text) returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare m text; c text;
begin
 return okb_task.master_load_start(p_table);
exception when insufficient_privilege then
 get stacked diagnostics m=message_text, c=pg_exception_context;
 if split_part(c,E'\n',1) not like '%at RAISE' then raise; end if;
 return okb_task.refused('okb_master_load_start',m,null,'model',null);
end $$;

-- One page of a load, as okb_task.master_merge_page takes it, with one task for each problem it gives, saved as the
-- person in the table's scope and assigned to them. A task that cannot be saved undoes the whole page.
create or replace function okb.okb_master_merge(p_load uuid, p_system text, p_account text, p_records jsonb) returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare got jsonb; p jsonb; saved jsonb; n int:=0; m text; c text;
begin
 got:=okb_task.master_merge_page(p_load,p_system,p_account,p_records);
 for p in select x from jsonb_array_elements(got->'problems') x loop
  saved:=okb.okb_add_record(got->>'scope_id','activity',p->>'title','A load of the master list found it.',
   jsonb_build_object('activity_kind','task','assignee_actor_id',got->'actor_id','description',p->>'description','completion_requirements',p->>'completion_requirements'));
  if saved->>'record_id' is null then
   raise exception 'The task "%" could not be saved: %',p->>'title',coalesce(saved->>'problem',saved::text) using errcode='42501';
  end if;
  perform okb_task.master_problem_raised(p_load,p->>'key',(saved->>'record_id')::uuid);
  n:=n+1;
 end loop;
 return (got-'problems'-'actor_id')||jsonb_build_object('tasks',n);
exception when insufficient_privilege then
 get stacked diagnostics m=message_text, c=pg_exception_context;
 if split_part(c,E'\n',1) not like '%at RAISE' then raise; end if;
 return okb_task.refused('okb_master_merge',m,null,'model',null);
end $$;

-- Ends a load, as okb_task.master_load_end does.
create or replace function okb.okb_master_load_end(p_load uuid, p_outcome text, p_problem text default null) returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare m text; c text;
begin
 return okb_task.master_load_end(p_load,p_outcome,p_problem);
exception when insufficient_privilege then
 get stacked diagnostics m=message_text, c=pg_exception_context;
 if split_part(c,E'\n',1) not like '%at RAISE' then raise; end if;
 return okb_task.refused('okb_master_load_end',m,null,'model',null);
end $$;

-- A master table's loads and schedule, as okb_task.master_loads gives them.
create or replace function okb.okb_master_loads(p_table text, p_limit integer default 20) returns jsonb
language sql stable set search_path=pg_catalog as $$ select okb_task.master_loads(p_table,p_limit) $$;

-- One load, as okb_task.master_load_get gives it.
create or replace function okb.okb_master_load(p_load uuid) returns jsonb
language sql stable set search_path=pg_catalog as $$ select okb_task.master_load_get(p_load) $$;

-- Sets a master table's load schedule, as okb_task.master_schedule does.
create or replace function okb.okb_master_schedule(p_table text, p_every_hours integer, p_reason text, p_preview boolean default false) returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare m text; c text;
begin
 return okb_task.master_schedule(p_table,p_every_hours,p_reason,p_preview);
exception when insufficient_privilege then
 get stacked diagnostics m=message_text, c=pg_exception_context;
 if split_part(c,E'\n',1) not like '%at RAISE' then raise; end if;
 return okb_task.refused('okb_master_schedule',m,null,'model',null);
end $$;
reset role;

revoke all on function okb_private.master_column_type(text), okb_private.master_value_problem(text,jsonb),
 okb_private.master_can(uuid,text), okb_private.master_row_versioned(), okb_private.master_table_of(text), okb_private.master_fields(text),
 okb_private.master_row_json(text,jsonb), okb_private.master_reconcile(text,uuid,jsonb,uuid), okb_private.master_lines(jsonb),
 okb_private.master_row_of(text,uuid), okb_private.master_value(text,jsonb), okb_private.master_version_write(text,uuid,uuid,timestamptz),
 okb_private.master_link_versioned(), okb_private.master_index_name(text,text) from public, anon, authenticated;
revoke all on function okb_task.master_proposal_problems(jsonb) from public, anon;
grant execute on function okb_task.master_proposal_problems(jsonb) to authenticated;
revoke all on function okb_task.master_proposal_of(uuid,text), okb_task.propose_master(text,text,jsonb,jsonb,text,text,boolean),
 okb_task.master_apply(uuid), okb_task.master_find_rows(text,text,uuid,integer), okb_task.master_get_row(text,uuid),
 okb_task.master_save_row(text,uuid,jsonb,text,timestamptz,jsonb,boolean), okb_task.master_load_start(text),
 okb_task.master_merge_page(uuid,text,text,jsonb), okb_task.master_problem_raised(uuid,text,uuid), okb_task.master_load_end(uuid,text,text),
 okb_task.master_loads(text,integer), okb_task.master_schedule(text,integer,text,boolean), okb_task.master_load_get(uuid) from public, anon;
grant execute on function okb_task.master_proposal_of(uuid,text), okb_task.propose_master(text,text,jsonb,jsonb,text,text,boolean),
 okb_task.master_apply(uuid), okb_task.master_find_rows(text,text,uuid,integer), okb_task.master_get_row(text,uuid),
 okb_task.master_save_row(text,uuid,jsonb,text,timestamptz,jsonb,boolean), okb_task.master_load_start(text),
 okb_task.master_merge_page(uuid,text,text,jsonb), okb_task.master_problem_raised(uuid,text,uuid), okb_task.master_load_end(uuid,text,text),
 okb_task.master_loads(text,integer), okb_task.master_schedule(text,integer,text,boolean), okb_task.master_load_get(uuid) to authenticated;
revoke all on function okb.okb_propose_master(text,text,jsonb,jsonb,text,text,boolean), okb.okb_master_apply(uuid),
 okb.okb_find_master_rows(text,text,uuid,integer), okb.okb_get_master_row(text,uuid),
 okb.okb_save_master_row(text,uuid,jsonb,text,timestamptz,jsonb,boolean), okb.okb_master_load_start(text),
 okb.okb_master_merge(uuid,text,text,jsonb), okb.okb_master_load_end(uuid,text,text), okb.okb_master_loads(text,integer),
 okb.okb_master_schedule(text,integer,text,boolean), okb.okb_master_load(uuid) from public, anon;
grant execute on function okb.okb_propose_master(text,text,jsonb,jsonb,text,text,boolean), okb.okb_master_apply(uuid),
 okb.okb_find_master_rows(text,text,uuid,integer), okb.okb_get_master_row(text,uuid),
 okb.okb_save_master_row(text,uuid,jsonb,text,timestamptz,jsonb,boolean), okb.okb_master_load_start(text),
 okb.okb_master_merge(uuid,text,text,jsonb), okb.okb_master_load_end(uuid,text,text), okb.okb_master_loads(text,integer),
 okb.okb_master_schedule(text,integer,text,boolean), okb.okb_master_load(uuid) to authenticated;

-- The hourly job that raises each due load's task, where pg_cron is installed, as schedule.sql installs it.
do $cron$
begin
 if exists(select 1 from pg_extension where extname='pg_cron') then
  perform cron.schedule('master-loads-due','7 * * * *','select okb_private.master_loads_due()');
 end if;
end $cron$;
notify pgrst, 'reload schema';

-- ===================================================================
-- 8ai. File search's vectors, made on the person's own computer. Upgrade 0021-embed-on-the-device.
-- ===================================================================
-- The okb command makes file search's vectors on the computer of the person signed in, with the gte-small model,
-- after the hosted worker has taken a file's text. okb_claim_embedding claims up to p_limit parts waiting for their
-- vector, of files in the scopes where the person may both open files and add or change them, as OKB's storage rules
-- decide it: a grant on the whole scope with read, and with create or edit; or every scope that is not private, for an
-- administrator. A vector changes what everyone's search finds, so reading a scope alone is not enough. p_file, a stored file's id, as upload_file gives it,
-- claims only that file's parts. A claim lasts 10 minutes. okb_record_embedding keeps one part's vector, or the reason it
-- was not made, only from the person who claimed it, while the claim holds and while they may still open its file. File search's upgrade 0007-embed-on-the-device
-- holds what they call.
create or replace function okb_private.embedding_buckets() returns text[]
language sql stable security definer set search_path=pg_catalog as $$
 select coalesce(array_agg(distinct b order by b), '{}'::text[]) from okb_storage.usable_buckets('read') b
 where b in (select okb_storage.usable_buckets('create') union select okb_storage.usable_buckets('edit'))
$$;
revoke all on function okb_private.embedding_buckets() from public, anon, authenticated;

-- Claims parts waiting for their vector, and says how many still wait that the person may make, claimed or not, as
-- waiting, and how many more wait in the scopes they only read, for someone who may add or change files there, as
-- waiting_for_others. With p_limit 0 it claims nothing. With p_file, file gives the state of that file's current content, such as waiting while
-- the hosted worker has not yet taken its text, or null for a file the person may not open or file search does not index.
create or replace function okb.okb_claim_embedding(p_limit integer default 50, p_file uuid default null) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare a okb.actor; b text[]; w jsonb; r jsonb; claimed jsonb;
begin
 a:=okb_private.read_actor();
 if p_limit is null or p_limit not between 0 and 50 then raise exception 'p_limit is 0 through 50' using errcode='22023'; end if;
 if to_regprocedure('file_search.claim_for_device(uuid,text[],integer,uuid)') is null then
  raise exception 'This project''s file search makes its vectors in a hosted function: ask Big Puffin to apply file search''s upgrade 0007-embed-on-the-device' using errcode='55000';
 end if;
 b:=okb_private.embedding_buckets();
 select coalesce(jsonb_agg(jsonb_build_object('kind',c.kind,'id',c.id,'body',c.body)),'[]'::jsonb) into claimed
 from file_search.claim_for_device(a.actor_id,b,p_limit,p_file) c;
 w:=file_search.waiting_for_device(b);
 r:=file_search.waiting_for_device(array(select okb_storage.usable_buckets('read')));
 return jsonb_build_object('claimed',claimed,'claim_minutes',10,'waiting',w,
  'waiting_for_others',jsonb_build_object('chunks',greatest(0,(r->>'chunks')::bigint-(w->>'chunks')::bigint),
   'sentences',greatest(0,(r->>'sentences')::bigint-(w->>'sentences')::bigint),
   'entities',greatest(0,(r->>'entities')::bigint-(w->>'entities')::bigint)),
  'file',case when p_file is not null then (select jsonb_build_object('state',v.state,'error',v.error)
   from file_search.file_version v join storage.objects o on o.id=v.object_id
   where v.object_id=p_file and o.bucket_id=any(b) order by v.queued_at desc limit 1) end);
end $$;
revoke all on function okb.okb_claim_embedding(integer,uuid) from public, anon;
grant execute on function okb.okb_claim_embedding(integer,uuid) to authenticated;

-- Keeps one claimed part's vector, 384 numbers as '[n,n,...]', or the reason it was not made, as p_error. p_kind is
-- chunk, sentence or entity, as the claim gave it. Refused for a part another person claimed, or whose claim is over 10
-- minutes old, or whose file the person may no longer both open and change, checked again here. recorded is false for a part that no longer waits, such as one whose file was replaced.
create or replace function okb.okb_record_embedding(p_kind text, p_id uuid, p_embedding text, p_error text default null) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare a okb.actor;
begin
 a:=okb_private.current_actor();
 if to_regprocedure('file_search.record_for_device(uuid,text[],text,uuid,text,text)') is null then
  raise exception 'This project''s file search makes its vectors in a hosted function: ask Big Puffin to apply file search''s upgrade 0007-embed-on-the-device' using errcode='55000';
 end if;
 return jsonb_build_object('kind',p_kind,'id',p_id,'recorded',file_search.record_for_device(a.actor_id,okb_private.embedding_buckets(),p_kind,p_id,p_embedding,p_error));
exception when data_exception then
 if sqlstate='22023' then raise; end if;
 raise exception 'The vector is 384 numbers, as ''[n,n,...]'': %', sqlerrm using errcode='22023';
end $$;
revoke all on function okb.okb_record_embedding(text,uuid,text,text) from public, anon;
grant execute on function okb.okb_record_embedding(text,uuid,text,text) to authenticated;
notify pgrst, 'reload schema';

-- ===================================================================
-- 8aj. Each person's own sign-in to a connector's account. Upgrade 0022-person-connector-secrets.
-- ===================================================================
-- A person may connect their own account in a workspace an administrator has connected, such as their own Slack sign-in,
-- through Big Puffin's own app. Big Puffin's connector seals the person's token with the same key as an account's keys,
-- and keeps it here, as the person, one row for each connector, account and person. Only the person's own sign-in reads
-- or changes their row, through the two functions below: no administrator, other person or Big Puffin's staff reads it
-- through the database, and no function takes another person's id. An account's keys are not deleted while any person's
-- own sign-in to it is kept: each person's token must first be revoked with the system, which only the Worker can do.
set role okb_owner;
create table if not exists okb_private.person_connector_secret (
 connector text not null check (connector ~ '^[a-z][a-z0-9-]{1,30}$'),
 account text not null check (account ~ '^[a-z0-9][a-z0-9_-]{0,30}$'),
 actor_id uuid not null references okb.actor(actor_id),
 ciphertext text not null check (ciphertext ~ '^[A-Za-z0-9+/]+={0,2}$' and length(ciphertext)<=16000),
 nonce text not null check (nonce ~ '^[A-Za-z0-9+/]{16}$'),
 identity text check (identity is null or (btrim(identity)<>'' and length(identity)<=200)),
 set_at timestamptz not null default clock_timestamp(),
 primary key (connector, account, actor_id),
 foreign key (connector, account) references okb_private.connector_secret(connector, account)
);
alter table okb_private.person_connector_secret enable row level security;
revoke all on okb_private.person_connector_secret from public, anon, authenticated;
grant select, insert, update, delete on okb_private.person_connector_secret to okb_writer;
grant select on okb_private.person_connector_secret to okb_reader;
reset role;

drop policy if exists person_connector_secret_writer_all on okb_private.person_connector_secret;
create policy person_connector_secret_writer_all on okb_private.person_connector_secret for all to okb_writer using (true) with check (true);
drop policy if exists person_connector_secret_reader_read on okb_private.person_connector_secret;
create policy person_connector_secret_reader_read on okb_private.person_connector_secret for select to okb_reader using (true);

grant create on schema okb to okb_reader;
set role okb_reader;
-- With an account, the person's own sealed token for it, for the Worker to open for one call, or null when the person
-- has not connected it. With no account, each account of the connector an administrator has connected, and whether the
-- person has connected their own sign-in to it, with no ciphertext.
create or replace function okb.okb_person_connector_secret_get(p_connector text, p_account text default null) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare a okb.actor; c text:=lower(btrim(coalesce(p_connector,''))); n text:=lower(btrim(coalesce(p_account,'')));
begin
 a:=okb_private.read_actor();
 if n='' then
  return jsonb_build_object('connector',c,'accounts',coalesce((select jsonb_agg(jsonb_build_object('account',s.account,
   'connected',p.actor_id is not null,'identity',p.identity,'set_at',p.set_at) order by s.account)
   from okb_private.connector_secret s left join okb_private.person_connector_secret p
    on p.connector=s.connector and p.account=s.account and p.actor_id=a.actor_id
   where s.connector=c),'[]'::jsonb));
 end if;
 return (select jsonb_build_object('connector',p.connector,'account',p.account,'ciphertext',p.ciphertext,'nonce',p.nonce,
  'identity',p.identity,'set_at',p.set_at)
  from okb_private.person_connector_secret p where p.connector=c and p.account=n and p.actor_id=a.actor_id);
end $$;
reset role;
revoke create on schema okb from okb_reader;
revoke all on function okb.okb_person_connector_secret_get(text,text) from public, anon;
grant execute on function okb.okb_person_connector_secret_get(text,text) to authenticated;

grant create on schema okb to okb_writer;
set role okb_writer;
-- Keeps the person's own sealed token for an account an administrator has connected, replacing the one they held, or,
-- with no ciphertext, deletes it. A person alone keeps one, and only their own.
create or replace function okb.okb_person_connector_secret_set(p_connector text, p_account text, p_ciphertext text, p_nonce text,
 p_identity text default null) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare a okb.actor; c text:=lower(btrim(coalesce(p_connector,''))); n text:=lower(btrim(coalesce(p_account,''))); at timestamptz; k integer;
begin
 a:=okb_private.current_actor();
 if a.actor_kind<>'human' then raise exception 'Only a person connects their own sign-in' using errcode='42501'; end if;
 if p_ciphertext is null then
  delete from okb_private.person_connector_secret p where p.connector=c and p.account=n and p.actor_id=a.actor_id;
  get diagnostics k = row_count;
  return jsonb_build_object('connector',c,'account',n,'connected',false,'removed',k>0);
 end if;
 if not exists(select 1 from okb_private.connector_secret s where s.connector=c and s.account=n) then
  raise exception 'No administrator has connected the % account %, so no person connects their own sign-in to it',c,n using errcode='22023'; end if;
 insert into okb_private.person_connector_secret(connector,account,actor_id,ciphertext,nonce,identity)
 values(c,n,a.actor_id,p_ciphertext,p_nonce,nullif(btrim(coalesce(p_identity,'')),''))
 on conflict (connector,account,actor_id) do update set ciphertext=excluded.ciphertext, nonce=excluded.nonce,
  identity=excluded.identity, set_at=clock_timestamp()
 returning set_at into at;
 return jsonb_build_object('connector',c,'account',n,'connected',true,'set_at',at);
exception when check_violation then
 raise exception 'A person''s sign-in is the Worker''s sealed text, and its name is 200 characters at most' using errcode='23514';
end $$;
reset role;
revoke create on schema okb from okb_writer;
revoke all on function okb.okb_person_connector_secret_set(text,text,text,text,text) from public, anon;
grant execute on function okb.okb_person_connector_secret_set(text,text,text,text,text) to authenticated;
notify pgrst, 'reload schema';

-- ===================================================================
-- 8ak. A change approved from Slack. Upgrade 0023-slack-approvals.
-- ===================================================================
-- A change to one of the business's systems runs once a person approves it, on the approval card's Yes. An agent may
-- send the approval to the approver in Slack instead. Big Puffin's connector keeps it here as a pending approval, as the
-- requester: the call, a hash of its arguments, the preview the approver is shown, and who asked whom. It is good for 72
-- hours. The connector sends it to the approver's direct message from Big Puffin's Slack app, and the approver's click
-- comes back to the connector with no sign-in to this project. So the slack-approve hosted function, which checks Big
-- Puffin's connector's signature over each request, does the three steps that need more than the requester's sign-in,
-- as service_role: it gives the connector the approver's own sealed Slack sign-in, to address the message
-- (approval_to_send), keeps where the message went (approval_sent_for), and records the approver's decision
-- (decide_approval_for), for that one approval, as that one approver, from that one Slack user. A decision never runs a
-- change: the requester's next call with the approval's id runs it, as the requester, once (okb_use_approval).
set role okb_owner;
create table if not exists okb_private.pending_approval (
 approval_id uuid primary key default gen_random_uuid(),
 requester_id uuid not null references okb.actor(actor_id),
 approver_id uuid not null references okb.actor(actor_id),
 record_id uuid not null references okb.record(record_id),
 scope_id uuid not null references okb.scope(scope_id),
 workspace text not null check (workspace ~ '^[a-z0-9][a-z0-9_-]{0,30}$'),
 call jsonb not null check (jsonb_typeof(call)='object' and length(call::text)<=20000),
 args_sha256 text not null check (args_sha256 ~ '^[0-9a-f]{64}$'),
 preview jsonb not null check (jsonb_typeof(preview)='object' and length(preview::text)<=20000),
 reason text not null check (length(btrim(reason)) between 1 and 2000),
 requested_at timestamptz not null default clock_timestamp(),
 expires_at timestamptz not null,
 state text not null default 'pending' check (state in ('pending','approved','rejected')),
 decided_at timestamptz,
 sent_at timestamptz,
 slack_user text check (slack_user ~ '^[UW][A-Z0-9]{2,30}$'),
 slack_team text check (slack_team ~ '^[TE][A-Z0-9]{2,30}$'),
 slack_channel text check (slack_channel ~ '^[CDG][A-Z0-9]{2,30}$'),
 slack_ts text check (slack_ts ~ '^[0-9]{1,12}\.[0-9]{1,8}$'),
 used_at timestamptz,
 check (approver_id<>requester_id),
 check ((state='pending')=(decided_at is null)),
 check (used_at is null or state='approved')
);
create index if not exists pending_approval_requester_idx on okb_private.pending_approval(requester_id,requested_at);
create index if not exists pending_approval_approver_idx on okb_private.pending_approval(approver_id,requested_at);
alter table okb_private.pending_approval enable row level security;
revoke all on okb_private.pending_approval from public, anon, authenticated, service_role;
grant select, insert, update on okb_private.pending_approval to okb_writer;
grant select on okb_private.pending_approval to okb_reader;

-- Each request Big Puffin's connector signed to slack-approve, by its step, its approval and the time it was signed, so
-- each is used once. A row is deleted an hour on, as slack-approve refuses a request signed more than 60 seconds before
-- it reaches it.
create table if not exists okb_private.approval_request (
 step text not null check (step in ('send','sent','decide')),
 approval_id uuid not null references okb_private.pending_approval(approval_id),
 signed_at timestamptz not null,
 used_at timestamptz not null default clock_timestamp(),
 primary key (step,approval_id,signed_at)
);
create index if not exists approval_request_signed_idx on okb_private.approval_request(signed_at);
alter table okb_private.approval_request enable row level security;
revoke all on okb_private.approval_request from public, anon, authenticated, service_role;
grant select, insert, delete on okb_private.approval_request to okb_writer;
reset role;

drop policy if exists pending_approval_writer_all on okb_private.pending_approval;
create policy pending_approval_writer_all on okb_private.pending_approval for all to okb_writer using (true) with check (true);
drop policy if exists pending_approval_reader_read on okb_private.pending_approval;
create policy pending_approval_reader_read on okb_private.pending_approval for select to okb_reader using (true);
drop policy if exists approval_request_writer_all on okb_private.approval_request;
create policy approval_request_writer_all on okb_private.approval_request for all to okb_writer using (true) with check (true);

-- The enabled person whose sign-in email is p_email, or null. Owned by postgres, the one role that reads auth's tables.
create or replace function okb_private.person_by_email(p_email text) returns uuid
language sql stable security definer set search_path=pg_catalog as $$
 select x.actor_id from okb.actor x join auth.users u on u.id=x.auth_user_id
 where lower(u.email)=lower(btrim(coalesce(p_email,''))) and btrim(coalesce(p_email,''))<>'' and x.enabled and x.actor_kind='human'
 order by x.actor_id limit 1
$$;
revoke all on function okb_private.person_by_email(text) from public, anon, authenticated, service_role;
grant execute on function okb_private.person_by_email(text) to okb_writer;

set role okb_owner;
-- One approval as the people it names read it: who asked whom, for what, and where it stands. A pending approval past
-- its time reads as expired. Owned by okb_owner, so slack-approve, with nobody's sign-in, reads the record's title.
create or replace function okb_private.approval_json(p okb_private.pending_approval) returns jsonb
language sql stable security definer set search_path=pg_catalog as $$
 select jsonb_build_object('approval_id',p.approval_id,'requester_id',p.requester_id,'requester_name',okb_private.actor_name(p.requester_id),
  'approver_id',p.approver_id,'approver_name',okb_private.actor_name(p.approver_id),'record_id',p.record_id,
  'record_title',(select v.title from okb.record_version v where v.record_id=p.record_id order by v.change_no desc limit 1),
  'scope_id',p.scope_id,'scope_name',okb_private.scope_name(p.scope_id),'workspace',p.workspace,'call',p.call,'preview',p.preview,
  'reason',p.reason,'requested_at',p.requested_at,'expires_at',p.expires_at,
  'state',case when p.state='pending' and p.expires_at<=clock_timestamp() then 'expired' else p.state end,
  'decided_at',p.decided_at,'sent',p.sent_at is not null,'used_at',p.used_at)
$$;

-- Why p_actor may not approve a change to p_record now, or null when they may, as okb_approve_change asks: an enabled
-- person who is the record's private scope's owner, or else an administrator, and who may read the record. It is asked
-- when the approval is requested, again when it is decided, and again when the change runs, so a person who has lost
-- the right since approves nothing and makes nothing run. Owned by okb_owner, as approval_json is, so slack-approve reads
-- the record and the approver with nobody's sign-in.
create or replace function okb_private.approver_refusal(p_actor uuid, p_record uuid) returns text
language plpgsql stable security definer set search_path=pg_catalog as $$
declare e okb.actor; r okb.record; own uuid;
begin
 select * into e from okb.actor where actor_id=p_actor and enabled and actor_kind='human';
 if e.actor_id is null then return 'The approver is no longer an enabled person'; end if;
 select * into r from okb.record where record_id=p_record and deleted_at is null;
 if r.record_id is null then return 'The record the change is for is no longer there'; end if;
 own:=okb_private.scope_owner(r.scope_id);
 if own is not null and e.actor_id<>own then return format('%s may not approve it: a change in a private scope is approved by its owner',e.display_name); end if;
 if own is null and e.authority_class<>'administrator' then return format('%s may not approve it: a change is approved by an administrator',e.display_name); end if;
 if not okb_private.scope_read_for(e.actor_id,r.scope_id,r.kind,r.record_id) then
  return format('%s may not read the record the change is for, so may not approve it',e.display_name); end if;
 return null;
end $$;
reset role;

grant create on schema okb to okb_writer;
grant create on schema okb_private to okb_writer;
set role okb_writer;
-- Keeps an approval for the requester to send to the approver in Slack, for one system change Big Puffin's connector
-- previewed: p_call is the call, as the approval card takes it, p_args_sha256 the connector's hash of its arguments,
-- p_preview what the preview gave, and p_workspace the Slack workspace the message goes to. The approver is the
-- enabled person whose sign-in email is p_approver_email. They must be another person who may approve a change to the
-- record, as okb_approve_change asks: its private scope's owner, or else an administrator, who may read it. They must
-- have connected their own Slack account in the workspace, and an administrator must have added Big Puffin's Slack bot
-- there. Each refusal names which. The approval is good for 72 hours.
create or replace function okb.okb_request_approval(p_approver_email text, p_workspace text, p_record_id uuid, p_call jsonb,
 p_args_sha256 text, p_preview jsonb, p_reason text) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare a okb.actor; e okb.actor; r okb.record; w text:=lower(btrim(coalesce(p_workspace,''))); no text; p okb_private.pending_approval;
begin
 perform okb_private.lock_writes(); a:=okb_private.current_actor();
 if p_reason is null or length(btrim(p_reason)) not between 1 and 2000 then raise exception 'Say why the change is asked for, in 2,000 characters at most' using errcode='22023'; end if;
 if p_call is null or jsonb_typeof(p_call)<>'object' or p_call->>'connector' is null or p_call->>'action' is null then
  raise exception 'Give the call as the approval card takes it: its connector, account, action, input, record_id and idempotency_key' using errcode='22023'; end if;
 if p_args_sha256 is null or p_args_sha256 !~ '^[0-9a-f]{64}$' or p_preview is null or jsonb_typeof(p_preview)<>'object' then
  raise exception 'An approval sent to Slack is made by Big Puffin''s connector''s request_approval alone' using errcode='22023'; end if;
 if p_record_id is null or lower(p_call->>'record_id') is distinct from p_record_id::text or not okb_private.can_read_record(p_record_id) then
  raise exception 'No record with that record_id is readable with your sign-in' using errcode='42501'; end if;
 select * into r from okb.record where record_id=p_record_id;
 select * into e from okb.actor where actor_id=okb_private.person_by_email(p_approver_email);
 if e.actor_id is null then raise exception 'No enabled person in the business signs in with the email %',btrim(coalesce(p_approver_email,'')) using errcode='22023'; end if;
 if e.actor_id=a.actor_id then raise exception 'You approve your own change on the approval card. Send it to another person' using errcode='22023'; end if;
 no:=okb_private.approver_refusal(e.actor_id,r.record_id);
 if no is not null then raise exception '%',no using errcode='42501'; end if;
 if not exists(select 1 from okb_private.connector_secret s where s.connector='slack' and s.account=w) then
  raise exception 'No administrator has connected a Slack workspace named %',w using errcode='22023'; end if;
 if not exists(select 1 from okb_private.connector_secret s where s.connector='slack-approvals' and s.account=w) then
  raise exception 'Big Puffin''s Slack bot is not added in the % workspace. An administrator adds it on the connector setup card',w using errcode='22023'; end if;
 if not exists(select 1 from okb_private.person_connector_secret s where s.connector='slack' and s.account=w and s.actor_id=e.actor_id) then
  raise exception '% has not connected their own Slack account in the % workspace. They connect it on the Slack card',e.display_name,w using errcode='22023'; end if;
 insert into okb_private.pending_approval(requester_id,approver_id,record_id,scope_id,workspace,call,args_sha256,preview,reason,expires_at)
 values(a.actor_id,e.actor_id,r.record_id,r.scope_id,w,p_call,p_args_sha256,p_preview,btrim(p_reason),clock_timestamp()+interval '72 hours')
 returning * into p;
 return okb_private.approval_json(p);
exception when check_violation then
 raise exception 'An approval''s call and preview are 20,000 characters at most each, and its workspace is a connected account''s name' using errcode='23514';
end $$;

-- Marks an approval used, for the requester alone, when it is approved, unexpired and unused, p_args_sha256 is the
-- hash of the arguments it was asked for, and its approver may still approve the change. Gives the approval, with the
-- preview its approver was shown, for the change to run once. Anything else is refused, naming why, and nothing is
-- marked.
create or replace function okb.okb_use_approval(p_approval uuid, p_args_sha256 text) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare a okb.actor; p okb_private.pending_approval; no text;
begin
 perform okb_private.lock_writes(); a:=okb_private.current_actor();
 select * into p from okb_private.pending_approval x where x.approval_id=p_approval and x.requester_id=a.actor_id for update;
 if not found then raise exception 'No approval with that approval_id is one you asked for' using errcode='42501'; end if;
 if p.state='rejected' then raise exception '% rejected this change, so it does not run. Ask again for a new approval',okb_private.actor_name(p.approver_id) using errcode='42501'; end if;
 if p.used_at is not null then raise exception 'This approved change was made already. Ask again for a new approval to make it again' using errcode='42501'; end if;
 if p.expires_at<=clock_timestamp() then raise exception 'This approval has expired. Ask again for a new approval' using errcode='42501'; end if;
 if p.state<>'approved' then raise exception '% has not approved this change yet',okb_private.actor_name(p.approver_id) using errcode='42501'; end if;
 if p_args_sha256 is distinct from p.args_sha256 then
  raise exception 'This change differs from the one % approved. Ask again for a new approval. Nothing was changed',okb_private.actor_name(p.approver_id) using errcode='42501'; end if;
 no:=okb_private.approver_refusal(p.approver_id,p.record_id);
 if no is not null then raise exception 'This approval no longer holds. %. Ask again for a new approval. Nothing was changed',no using errcode='42501'; end if;
 update okb_private.pending_approval set used_at=clock_timestamp() where approval_id=p.approval_id returning * into p;
 return okb_private.approval_json(p);
end $$;

-- The requests slack-approve takes once each: refuses a time already used for the step and the approval.
create or replace function okb_private.approval_request_once(p_step text, p_approval uuid, p_signed_at timestamptz) returns void
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare n int;
begin
 if p_approval is null or p_signed_at is null then raise exception 'Name the approval and the time the request was signed' using errcode='22023'; end if;
 delete from okb_private.approval_request where signed_at<clock_timestamp()-interval '1 hour';
 if not exists(select 1 from okb_private.pending_approval where approval_id=p_approval) then
  raise exception 'There is no such approval' using errcode='42501'; end if;
 insert into okb_private.approval_request(step,approval_id,signed_at) values(p_step,p_approval,p_signed_at) on conflict do nothing;
 get diagnostics n=row_count;
 if n=0 then raise exception 'This request about an approval was used already' using errcode='42501'; end if;
end $$;

-- For slack-approve alone, as service_role: a pending, unexpired approval not yet sent, with the approver's own sealed
-- Slack sign-in in its workspace and the sealed token of Big Puffin's Slack bot there, for Big Puffin's connector to open
-- and address the approver's direct message with. Each signed request is used once.
create or replace function okb_private.approval_to_send(p_approval uuid, p_signed_at timestamptz) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare p okb_private.pending_approval; s okb_private.person_connector_secret; b okb_private.connector_secret;
begin
 perform okb_private.approval_request_once('send',p_approval,p_signed_at);
 select * into p from okb_private.pending_approval x where x.approval_id=p_approval for update;
 if p.state<>'pending' or p.expires_at<=clock_timestamp() then raise exception 'This approval is no longer waiting' using errcode='42501'; end if;
 if p.sent_at is not null then raise exception 'This approval was sent already' using errcode='42501'; end if;
 select * into s from okb_private.person_connector_secret x where x.connector='slack' and x.account=p.workspace and x.actor_id=p.approver_id;
 select * into b from okb_private.connector_secret x where x.connector='slack-approvals' and x.account=p.workspace;
 if s.actor_id is null or b.connector is null then
  raise exception 'The approver''s Slack sign-in or Big Puffin''s Slack bot is no longer kept in the % workspace',p.workspace using errcode='42501'; end if;
 return okb_private.approval_json(p)||jsonb_build_object('sign_in',jsonb_build_object('ciphertext',s.ciphertext,'nonce',s.nonce),
  'bot',jsonb_build_object('ciphertext',b.ciphertext,'nonce',b.nonce));
end $$;

-- For slack-approve alone, as service_role: keeps the Slack user, team, direct message and post an approval was sent
-- to, once. Only that Slack user's click decides it.
create or replace function okb_private.approval_sent_for(p_approval uuid, p_slack_user text, p_slack_team text, p_channel text,
 p_ts text, p_signed_at timestamptz) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare p okb_private.pending_approval;
begin
 perform okb_private.approval_request_once('sent',p_approval,p_signed_at);
 update okb_private.pending_approval set sent_at=clock_timestamp(),slack_user=p_slack_user,slack_team=p_slack_team,slack_channel=p_channel,slack_ts=p_ts
 where approval_id=p_approval and sent_at is null and state='pending' returning * into p;
 if p.approval_id is null then raise exception 'This approval was sent already, or is no longer waiting' using errcode='42501'; end if;
 return okb_private.approval_json(p);
exception when check_violation then
 raise exception 'A Slack user, team, channel or post is named as Slack names it' using errcode='22023';
end $$;

-- For slack-approve alone, as service_role: records p_actor's decision, approved or rejected, on one pending, unexpired
-- approval addressed to them, from the Slack user and team it was sent to, and does nothing else. A decision never runs
-- the change. A second decision is refused. Gives the approval, with the sealed token of Big Puffin's Slack bot, for
-- the connector to change the message.
create or replace function okb_private.decide_approval_for(p_approval uuid, p_actor uuid, p_decision text, p_slack_user text,
 p_slack_team text, p_signed_at timestamptz) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare p okb_private.pending_approval; b okb_private.connector_secret; no text;
begin
 if p_decision is null or p_decision not in ('approved','rejected') then raise exception 'A decision is approved or rejected' using errcode='22023'; end if;
 perform okb_private.approval_request_once('decide',p_approval,p_signed_at);
 select * into p from okb_private.pending_approval x where x.approval_id=p_approval for update;
 if p.approver_id is distinct from p_actor then raise exception 'This approval is not addressed to you' using errcode='42501'; end if;
 no:=okb_private.approver_refusal(p_actor,p.record_id);
 if no is not null then raise exception '%',no using errcode='42501'; end if;
 if p.state<>'pending' then raise exception 'This approval was decided already' using errcode='42501'; end if;
 if p.expires_at<=clock_timestamp() then raise exception 'This approval has expired' using errcode='42501'; end if;
 if p.sent_at is null or p.slack_user is distinct from p_slack_user or p.slack_team is distinct from p_slack_team then
  raise exception 'Only the Slack account the approval was sent to decides it' using errcode='42501'; end if;
 update okb_private.pending_approval set state=p_decision,decided_at=clock_timestamp() where approval_id=p.approval_id returning * into p;
 select * into b from okb_private.connector_secret x where x.connector='slack-approvals' and x.account=p.workspace;
 return okb_private.approval_json(p)||jsonb_build_object('slack_channel',p.slack_channel,'slack_ts',p.slack_ts,
  'bot',case when b.connector is not null then jsonb_build_object('ciphertext',b.ciphertext,'nonce',b.nonce) end);
end $$;
reset role;
revoke create on schema okb from okb_writer;
revoke create on schema okb_private from okb_writer;
revoke all on function okb_private.approval_json(okb_private.pending_approval), okb_private.approval_request_once(text,uuid,timestamptz), okb_private.approver_refusal(uuid,uuid),
 okb_private.approval_to_send(uuid,timestamptz), okb_private.approval_sent_for(uuid,text,text,text,text,timestamptz),
 okb_private.decide_approval_for(uuid,uuid,text,text,text,timestamptz) from public, anon, authenticated, service_role;
grant execute on function okb_private.approval_json(okb_private.pending_approval) to okb_writer, okb_reader;
grant execute on function okb_private.approver_refusal(uuid,uuid) to okb_writer;
grant usage on schema okb_private to service_role;
grant execute on function okb_private.approval_to_send(uuid,timestamptz), okb_private.approval_sent_for(uuid,text,text,text,text,timestamptz),
 okb_private.decide_approval_for(uuid,uuid,text,text,text,timestamptz) to service_role;
revoke all on function okb.okb_request_approval(text,text,uuid,jsonb,text,jsonb,text), okb.okb_use_approval(uuid,text) from public, anon;
grant execute on function okb.okb_request_approval(text,text,uuid,jsonb,text,jsonb,text), okb.okb_use_approval(uuid,text) to authenticated;

grant create on schema okb to okb_reader;
set role okb_reader;
-- The approvals the signed-in person asked for, and those addressed to them, newest first, each with where it stands:
-- pending, expired, approved, rejected, and when an approved one was used. p_state keeps one of those. 100 at most.
create or replace function okb.okb_find_approvals(p_state text default null) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare a okb.actor; st text:=nullif(lower(btrim(coalesce(p_state,''))),'');
begin
 a:=okb_private.read_actor();
 if st is not null and st not in ('pending','expired','approved','rejected') then
  raise exception 'p_state is pending, expired, approved or rejected' using errcode='22023'; end if;
 return jsonb_build_object('asked',coalesce((select jsonb_agg(x.j order by x.at desc) from (
   select okb_private.approval_json(p) j,p.requested_at at from okb_private.pending_approval p where p.requester_id=a.actor_id
   and (st is null or okb_private.approval_json(p)->>'state'=st) order by p.requested_at desc limit 100) x),'[]'::jsonb),
  'to_approve',coalesce((select jsonb_agg(x.j order by x.at desc) from (
   select okb_private.approval_json(p) j,p.requested_at at from okb_private.pending_approval p where p.approver_id=a.actor_id
   and (st is null or okb_private.approval_json(p)->>'state'=st) order by p.requested_at desc limit 100) x),'[]'::jsonb));
end $$;
reset role;
revoke create on schema okb from okb_reader;
revoke all on function okb.okb_find_approvals(text) from public, anon;
grant execute on function okb.okb_find_approvals(text) to authenticated;

-- The audit log gives each approval sent to Slack: its request, as approval_requested, its decision, as
-- approval_approved or approval_rejected, and its use, as approval_used, to an administrator, to the person who asked
-- for it and to its approver. The record's title and the reason are given only to a reader of the record, or to the
-- two people.
grant create on schema okb to okb_reader;
set role okb_reader;
-- What happened from p_from until p_to, newest first, as far as the caller may read. Each item
-- names its time, event, scope, actor and subject, with the ids that lead to the full entry. A
-- private scope's handing on is scope_handed_on, and an administrator sees no description of a
-- deleted private scope, nor its grants, unless they deleted it. A refused change is change_refused,
-- for the refused actor, an administrator, and a private scope's owner, with the scope only for a
-- reader who can see it. A change to an access template is access_template_changed. A scope's making
-- is scope_created, with the reason it was added. A change of the second factor is second_factor_set,
-- for administrators. Each batch graph-reader sent and closed is graph_batch_sent and graph_batch_saved, for
-- administrators. Each add, change, removal and opening of a shared login is login_added, login_changed,
-- login_removed and login_opened, without its password, for administrators and each person who opens the
-- login's scope's logins. Each approval sent to Slack is approval_requested, approval_approved or approval_rejected, and
-- approval_used, for administrators, the person who asked for it and its approver.
create or replace function okb.okb_get_audit(p_from timestamptz, p_to timestamptz, p_cursor text default null, p_limit integer default 100)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog as $$
declare a okb.actor; c_at bigint; c_key text; result jsonb;
begin
 a:=okb_private.read_actor();
 if p_limit is null or p_limit not between 1 and 100 then raise exception 'Limit must be 1 through 100' using errcode='22023'; end if;
 if p_from is null or p_to is null or p_from>=p_to then raise exception 'A period needs a start before its end' using errcode='22023'; end if;
 if p_cursor is not null then
  if p_cursor !~ '^[0-9]+/[a-z]:[0-9a-f-]+$' then raise exception 'Invalid audit cursor' using errcode='22023'; end if;
  c_at:=split_part(p_cursor,'/',1)::bigint; c_key:=split_part(p_cursor,'/',2);
 end if;
 with readable as materialized (select okb_private.readable_records() record_id),
 events as (
  (select * from (
  select v.recorded_at at,'v:'||v.version_id::text k,'record_saved' event,r.scope_id,v.executor_actor_id actor_id,v.title subject,v.change_reason reason,
   jsonb_build_object('record_id',v.record_id,'kind',r.kind,'version_id',v.version_id,'version_number',v.version_number,
    'authorisation_id',v.authorisation_id,'accountable_human_id',v.accountable_human_id,'accountable_human_name',okb_private.actor_name(v.accountable_human_id)) details
  from okb_private.audit_versions(p_from,p_to) v cross join lateral (select v.kind,v.scope_id) r) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select d.deleted_at,'d:'||d.deletion_id::text,'record_deleted',d.scope_id,d.executor_actor_id,d.kind,d.reason,
   jsonb_build_object('record_id',d.record_id,'kind',d.kind,'deletion_id',d.deletion_id,'authorisation_id',d.authorisation_id,
    'accountable_human_id',d.accountable_human_id,'accountable_human_name',okb_private.actor_name(d.accountable_human_id),
    'approved_by_actor_id',z.issued_by_actor_id,'approved_by_name',okb_private.actor_name(z.issued_by_actor_id),'content_sha256',d.content_sha256)
  from okb_private.audit_deletions(p_from,p_to) d left join okb.authorisation z on z.authorisation_id=d.authorisation_id) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select m.moved_at,'m:'||m.move_id::text,'record_moved',m.to_scope_id,m.executor_actor_id,
   coalesce(case when m.record_id in (select x.record_id from readable x) then
    (select v.title from okb.record_version v where v.record_id=m.record_id order by v.change_no desc limit 1) end,m.kind),m.reason,
   jsonb_build_object('record_id',m.record_id,'kind',m.kind,'move_id',m.move_id,'request_id',m.request_id,
    'from_scope_id',m.from_scope_id,'from_scope_name',okb_private.scope_name(m.from_scope_id),
    'to_scope_id',m.to_scope_id,'to_scope_name',okb_private.scope_name(m.to_scope_id))
   ||case when a.authority_class='administrator' then jsonb_build_object('losing_access',m.losing_access,'gaining_access',m.gaining_access) else '{}'::jsonb end
  from okb_private.audit_moves(p_from,p_to) m) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select c.at,'c:'||lpad(c.event_id::text,19,'0'),case c.field when 'owner_actor_id' then 'scope_handed_on'
    when 'is_private' then case when c.new_value='true' then 'sessions_made_private' else 'sessions_made_ordinary' end else 'scope_renamed' end,c.scope_id,c.changed_by_actor_id,
   case c.field when 'owner_actor_id' then okb_private.actor_name(c.new_value::uuid) when 'is_private' then okb_private.scope_name(c.scope_id) else c.new_value end,c.reason,
   jsonb_build_object('field',c.field,'old_value',c.old_value,'new_value',c.new_value)
   ||case when c.field='owner_actor_id' then jsonb_build_object('old_owner_name',okb_private.actor_name(c.old_value::uuid),
    'new_owner_name',okb_private.actor_name(c.new_value::uuid)) else '{}'::jsonb end
  from okb.scope_change c where c.at>=p_from and c.at<p_to) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select s.created_at,'o:'||s.scope_id::text,'scope_created',s.scope_id,s.created_by,s.display_name,coalesce(s.created_reason,'Made at setup'),
   jsonb_build_object('code',s.code,'description',s.description,'is_private',s.is_private,'owner_name',okb_private.actor_name(s.owner_actor_id))
  from okb.scope s where s.created_at>=p_from and s.created_at<p_to) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select x.at,'x:'||lpad(x.event_id::text,19,'0'),'scope_deleted',null::uuid,x.deleted_by_actor_id,x.display_name,x.reason,
   jsonb_build_object('deleted_scope_id',x.scope_id,'code',x.code,'is_private',x.is_private,
    'description',case when x.is_private and x.deleted_by_actor_id<>a.actor_id then null else x.description end,
    'grants_removed',case when x.is_private and x.deleted_by_actor_id<>a.actor_id then null else x.grants_removed end)
  from okb.scope_deletion x where x.at>=p_from and x.at<p_to) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select z.issued_at,'g:'||z.authorisation_id::text,case when z.mode='explicit_approval' then 'approval_given' else 'grant_issued' end,z.scope_id,z.issued_by_actor_id,
   okb_private.actor_name(z.executor_actor_id),z.reason,
   jsonb_build_object('authorisation_id',z.authorisation_id,'executor_actor_id',z.executor_actor_id,'allowed_actions',z.allowed_actions,
    'record_kinds',z.record_kinds,'record_id',z.record_id,'own_records',z.own_records,'expires_at',z.expires_at)
  from okb.authorisation z where z.issued_at>=p_from and z.issued_at<p_to) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select z.revoked_at,'r:'||z.authorisation_id::text,'grant_revoked',z.scope_id,z.revoked_by_actor_id,
   okb_private.actor_name(z.executor_actor_id),z.revocation_reason,
   jsonb_build_object('authorisation_id',z.authorisation_id,'executor_actor_id',z.executor_actor_id,'allowed_actions',z.allowed_actions,'record_kinds',z.record_kinds)
  from okb.authorisation z where z.revoked_at>=p_from and z.revoked_at<p_to) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select c.changed_at,'a:'||c.change_id::text,case when c.old_value is null then 'actor_created' else 'actor_changed' end,null::uuid,c.changed_by_actor_id,
   okb_private.actor_name(c.actor_id),null::text,
   jsonb_build_object('changed_actor_id',c.actor_id)||case when c.old_value is null then '{}'::jsonb
    else jsonb_build_object('field',c.field,'old_value',c.old_value,'new_value',c.new_value) end
  from okb.actor_change c where c.changed_at>=p_from and c.changed_at<p_to and (c.old_value is not null or c.field='actor_id')) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select f.at,'f:'||lpad(f.event_id::text,19,'0'),'file_'||f.event,f.scope_id,f.actor_id,f.name,null::text,
   jsonb_build_object('object_id',f.object_id,'previous_name',f.previous_name,'attributed_by',f.attributed_by,'login',f.login)
  from okb.file_event f where f.at>=p_from and f.at<p_to) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select s.at,'s:'||lpad(s.event_id::text,19,'0'),s.event,null::uuid,s.actor_id,okb_private.actor_name(s.actor_id),null::text,
   jsonb_build_object('session_id',s.session_id,'auth_user_id',s.auth_user_id,'user_agent',s.user_agent,'ip',s.ip)
  from okb.sign_in_event s where s.at>=p_from and s.at<p_to) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select n.at,'n:'||lpad(n.event_id::text,19,'0'),'change_refused',
   case when a.authority_class='administrator' or okb_private.can_see_scope(n.scope_id) or okb_private.scope_owner(n.scope_id)=a.actor_id then n.scope_id end,
   n.actor_id,n.problem,null::text,
   jsonb_build_object('function',n.function_name,'kind',n.kind,'record_id',n.record_id,'problem',n.problem,'auth_user_id',n.auth_user_id)
  from okb.refusal_event n where n.at>=p_from and n.at<p_to) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select t.at,'t:'||lpad(t.event_id::text,19,'0'),'access_template_changed',null::uuid,t.changed_by_actor_id,t.code,t.reason,
   jsonb_build_object('code',t.code,'old_grants',t.old_value->'grants','new_grants',t.new_value->'grants',
    'old_description',t.old_value->>'description','new_description',t.new_value->>'description',
    'old_authority_class',t.old_value->>'authority_class','new_authority_class',t.new_value->>'authority_class')
  from okb.access_template_change t where t.at>=p_from and t.at<p_to) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select q2.at,'h:'||lpad(q2.event_id::text,19,'0'),'second_factor_set',null::uuid,q2.changed_by_actor_id,q2.new_value,q2.reason,
   jsonb_build_object('old_value',q2.old_value,'new_value',q2.new_value)
  from okb.sign_in_setting_change q2 where q2.at>=p_from and q2.at<p_to and a.authority_class='administrator') b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select g.at,g.k,g.event,null::uuid,g.actor_id,g.subject,null::text,g.details
  from okb_private.graph_batch_events(p_from,p_to) g where a.authority_class='administrator') b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select sl.at,'i:'||lpad(sl.event_id::text,19,'0'),sl.event,sl.scope_id,sl.actor_id,sl.service,null::text,
   jsonb_build_object('login_id',sl.login_id,'service',sl.service,'username',sl.username,'fields',to_jsonb(sl.fields))
  from okb_private.shared_login_event sl where sl.at>=p_from and sl.at<p_to
   and (a.authority_class='administrator' or okb_private.opens_logins(sl.scope_id))) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select e.at,e.k,e.event,ap.scope_id,e.actor_id,
   coalesce(case when ap.record_id in (select x.record_id from readable x) then
    (select v.title from okb.record_version v where v.record_id=ap.record_id order by v.change_no desc limit 1) end,ap.call->>'action'),
   case when ap.record_id in (select x.record_id from readable x) or a.actor_id in (ap.requester_id,ap.approver_id) then ap.reason end,
   jsonb_build_object('approval_id',ap.approval_id,'record_id',ap.record_id,'requester_id',ap.requester_id,'requester_name',okb_private.actor_name(ap.requester_id),
    'approver_id',ap.approver_id,'approver_name',okb_private.actor_name(ap.approver_id),'connector',ap.call->>'connector','account',ap.call->>'account',
    'action',ap.call->>'action','workspace',ap.workspace,'expires_at',ap.expires_at)
  from okb_private.pending_approval ap cross join lateral (values
   (ap.requested_at,'q:'||ap.approval_id::text,'approval_requested',ap.requester_id),
   (ap.decided_at,'y:'||ap.approval_id::text,'approval_'||ap.state,ap.approver_id),
   (ap.used_at,'u:'||ap.approval_id::text,'approval_used',ap.requester_id)) e(at,k,event,actor_id)
  where e.at is not null and e.at>=p_from and e.at<p_to
   and (a.authority_class='administrator' or a.actor_id in (ap.requester_id,ap.approver_id))) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)),
 keyed as (select e.*,(extract(epoch from e.at)*1000000)::bigint micros from events e),
 page as (select * from keyed where p_cursor is null or (micros,k)<(c_at,c_key) order by micros desc,k desc limit p_limit)
 select jsonb_build_object(
  'items',coalesce(jsonb_agg(jsonb_build_object('at',p.at,'event',p.event,'scope_id',p.scope_id,'scope_name',okb_private.scope_name(p.scope_id),
    'actor_id',p.actor_id,'actor_name',okb_private.actor_name(p.actor_id),'subject',p.subject,'reason',p.reason)||p.details order by p.micros desc,p.k desc),'[]'::jsonb),
  'next_cursor',case when count(*)=p_limit then (array_agg(p.micros::text||'/'||p.k order by p.micros,p.k))[1] end) into result
 from page p;
 return result;
end $$;
reset role;
revoke create on schema okb from okb_reader;
revoke all on function okb.okb_get_audit(timestamptz,timestamptz,text,integer) from public, anon;
grant execute on function okb.okb_get_audit(timestamptz,timestamptz,text,integer) to authenticated;
notify pgrst, 'reload schema';

insert into okb_private.schema_upgrade(id) values ('0001-baseline'), ('0002-administration-and-plugin-scopes'), ('0003-guides-scope'), ('0004-invitation-codes'), ('0005-set-based-lookups'), ('0006-second-factor'), ('0007-graph-reader'), ('0008-private-sessions'), ('0009-bigpuffin-template'), ('0010-save-version-check'), ('0011-cost-growth'), ('0012-waiting-for-classes'), ('0013-routine-in-force'), ('0014-shared-logins'), ('0015-own-records-set'), ('0016-routine-in-force-later-links'), ('0017-connectors'), ('0018-provider-actors'), ('0019-maintenance-access'), ('0020-client-master-data'), ('0021-embed-on-the-device'), ('0022-person-connector-secrets'), ('0023-slack-approvals');

-- ===================================================================
-- Next: bootstrap.sql creates the first administrator, the first scope
-- and each later user. tests.sql checks this setup and rolls back.
-- ===================================================================
