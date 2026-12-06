-- 0028-sources
-- base: 0ded846
-- redeploy: source-pull, source-query
-- Connected systems. A business can copy each system it connects, as Parquet files, into its own project: a person's
-- Claude or the business's own source-pull hosted function writes them in the scope the system belongs to, and the
-- scope's grants decide who reads them. A source is a model record titled "Source: <name>" in the systems scope or a
-- systems_<name> scope. okb_list_sources lists them, okb_query_scope says whether the person may read one's copies and
-- where they are, and okb_add_source_job queues their jobs. Data mapper, an application actor, saves the glossary and
-- the data dictionary it works out from the copies with okb_map_term and okb_map_dictionary, for the claimant of a
-- propose_terms job: in the reference scope, or, for a ringfenced system, in its own systems_<name> scope alone.
-- okb_save_matches keeps the records two sources hold for the same thing, each with its reason, from the claimant of a
-- match or match_judge job, and skips a pair a person split. okb_confirm_match splits or joins a pair in the person's
-- name. okb_get_same_as, okb_find_entities and okb_get_entity read them within the person's grants.
-- okb_set_source_hosted switches a source's hosted pulls on or off, every one off until an administrator keeps its key.
-- Each week the schedule queues a drift job for each source's objects, and every 15 minutes a hosted pull for each
-- source switched on. Then the fixes from the first live check: okb_query_scope and okb_get_entity are volatile, so a
-- refusal is logged and read, not a database error. A field named in camel or mixed case is kept in snake case, with
-- the name it was given as given_as. A term renamed in a ringfenced scope keeps its old name among its other names, and
-- known_term finds it by that name. When a propose_terms job is done, okb_finish_job queues a match job by itself, for
-- the objects with a name, an email address or a phone number. A person's Same as keeps the labels Data mapper gave,
-- Not the same leaves a key alone with the split, not the match, as its reason, and deleting a source record ends its
-- keys' matches. okb_get_history takes null for its cursor and its size. A source's deletion ends
-- its keys' matches at once, whatever other source has its name, and a key left alone carries the ending; the matches of
-- sources already gone end once. A term saved under a new name keeps the old among its other names by itself, and a
-- match job a person queues with no objects compares the scope's objects with a name, an email or a phone number. The
-- same text is in setup.sql. Safe to run
-- twice. Run as the postgres login.

-- ===================================================================
-- 8ao. Sources and their matches. Upgrade 0028-sources.
-- ===================================================================

-- The records two sources hold for the same thing. Each row says that one source's record, its key in one object, is
-- the entity entity_id, with the confidence and the reason it was joined, who saved it and, for a person's join or
-- split, who confirmed it. A row is never changed but to end it: a correction ends the row and adds a new one, so the
-- earlier one is kept. A row with no reason, or a reason with no rule, is refused.
create table if not exists okb_private.same_as (
 same_as_id uuid primary key default gen_random_uuid(),
 scope_id uuid not null references okb.scope(scope_id) on delete cascade,
 source text not null check (source ~ '^[a-z][a-z0-9_]{0,62}$'),
 object text not null check (length(object) between 1 and 200),
 key text not null check (length(key) between 1 and 500),
 entity_id uuid not null,
 label text check (length(label)<=500),
 match_values text[] not null default '{}' check (cardinality(match_values)<=20),
 confidence numeric(4,3) not null check (confidence between 0 and 1),
 reason jsonb not null check (jsonb_typeof(reason)='object' and jsonb_typeof(reason->'rule')='string' and octet_length(reason::text)<=4000),
 saved_by uuid not null references okb.actor(actor_id),
 confirmed_by uuid references okb.actor(actor_id),
 saved_at timestamptz not null default clock_timestamp(),
 ended_at timestamptz,
 ended_by uuid references okb.actor(actor_id)
);
create unique index if not exists same_as_live on okb_private.same_as(source, object, key) where ended_at is null;
create index if not exists same_as_entity on okb_private.same_as(entity_id) where ended_at is null;
create index if not exists same_as_values on okb_private.same_as using gin(match_values) where ended_at is null;
create index if not exists same_as_label on okb_private.same_as(lower(label)) where ended_at is null;
revoke all on okb_private.same_as from public, anon, authenticated;

-- The pairs a person split with "Not the same", or rejected in review: no match job, match_judge or rerun joins them
-- again. Only a person's "Same as…" lifts a ban. Each pair is kept with a before b, as text sorts them.
create table if not exists okb_private.not_same (
 not_same_id uuid primary key default gen_random_uuid(),
 a_source text not null, a_object text not null, a_key text not null,
 b_source text not null, b_object text not null, b_key text not null,
 split_by uuid not null references okb.actor(actor_id),
 split_at timestamptz not null default clock_timestamp(),
 reason text not null check (length(btrim(reason)) between 1 and 2000),
 lifted_by uuid references okb.actor(actor_id),
 lifted_at timestamptz,
 check ((a_source, a_object, a_key) < (b_source, b_object, b_key))
);
create unique index if not exists not_same_live on okb_private.not_same(a_source, a_object, a_key, b_source, b_object, b_key) where lifted_at is null;
revoke all on okb_private.not_same from public, anon, authenticated;

-- Each source whose hosted pulls an administrator switched on, and where each object's hosted pull got to. A source
-- with no row, or hosted false, has no hosted pull. record_id is the source record the administrator switched on, and
-- api each object's api as that record held it then: source-pull calls those addresses alone, so a later change to the
-- record, or another record of the same name, sends the key nowhere new until an administrator switches it on again.
create table if not exists okb_private.source_hosted (
 source text primary key check (source ~ '^[a-z][a-z0-9_]{0,62}$'),
 hosted boolean not null default false,
 record_id uuid,
 scope text,
 api jsonb not null default '{}'::jsonb check (jsonb_typeof(api)='object'),
 cursors jsonb not null default '{}'::jsonb check (jsonb_typeof(cursors)='object'),
 changed_by uuid not null references okb.actor(actor_id),
 changed_at timestamptz not null default clock_timestamp()
);
revoke all on okb_private.source_hosted from public, anon, authenticated;

-- A pull runs in a session, or in the hosted function source-pull once a source's hosted pulls are on.
insert into okb_private.job_settings(kind, hosted_on, hosted_function) values ('pull', false, 'source-pull')
 on conflict (kind) do nothing;

-- A record's links to the entities it is about: its payload's properties.source_keys, such as ["mail/contacts/c-17"].
-- Every kind of record may carry properties, an object of any keys, which connected systems use: a source's detail,
-- the entities a record is about, and what Data mapper learned.
grant create on schema okb_private to okb_writer;
set role okb_writer;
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
  perform okb_private.require_object(b,array['activity_kind','description','completion_requirements','state','baseline_start_at','baseline_finish_at','forecast_start_at','forecast_finish_at','blockers','external_references','completion_note'],array['owner_actor_id','owner_label','index','task_type','assignee_actor_id','properties']);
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
  perform okb_private.require_object(b,array['question','alternatives','decision','rationale','decided_on'],array['properties']);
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
  perform okb_private.require_object(b,array['summary','source_reference','source_date','standing','limitations'],array['file_sha256','properties']);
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
  perform okb_private.require_object(b,array['model_kind','source_version','source_status','description','graph'],array['properties']);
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
 -- Any kind may carry properties, an object of any keys: a source's detail, the entities a record is about as
 -- source_keys, and what Data mapper learned.
 if b ? 'properties' and jsonb_typeof(b->'properties') is distinct from 'object' then raise exception 'Invalid properties' using errcode='22023'; end if;
end $function$
;
reset role;
revoke create on schema okb_private from okb_writer;

set role okb_owner;
create index if not exists version_source_keys on okb.record_version using gin((payload->'properties'->'source_keys'))
 where payload->'properties' ? 'source_keys';
reset role;

-- ---- Data mapper ----

-- Data mapper's actor id, or null before its first use.
create or replace function okb_private.data_mapper_id() returns uuid
language sql stable set search_path=pg_catalog as $$
 select x.actor_id from okb.actor x
 where x.actor_kind='application' and x.auth_user_id is null and x.display_name='Data mapper' order by x.actor_id limit 1
$$;

-- Data mapper's actor id, made the first time, accountable to the first enabled administrator.
create or replace function okb_private.data_mapper() returns uuid
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare id uuid:=okb_private.data_mapper_id(); admin uuid; previous text;
begin
 if id is not null then return id; end if;
 perform pg_advisory_xact_lock(hashtextextended('okb_private.data_mapper',19483));
 id:=okb_private.data_mapper_id();
 if id is not null then return id; end if;
 select x.actor_id into admin from okb.actor x
 where x.actor_kind='human' and x.authority_class='administrator' and x.enabled order by x.actor_id limit 1;
 if admin is null then raise exception 'OKB has no administrator yet' using errcode='55000'; end if;
 previous:=current_setting('okb.provisioning_actor',true);
 perform set_config('okb.provisioning_actor',admin::text,true);
 insert into okb.actor(display_name,actor_kind,accountable_human_id,authority_class,requires_human_approval,enabled)
 values('Data mapper','application',admin,'restricted',false,true) returning actor_id into id;
 perform set_config('okb.provisioning_actor',coalesce(previous,''),true);
 return id;
end $$;

-- Data mapper's grant to read, add and change model records in the reference scope, where the glossary and the data
-- dictionary are, given by the actor's accountable administrator when it has none that is live. Returns Data mapper's id.
create or replace function okb_private.data_mapper_grant() returns uuid
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare id uuid:=okb_private.data_mapper(); admin uuid; ref uuid; previous text;
begin
 select s.scope_id into ref from okb.scope s where s.code='reference';
 if ref is null then raise exception 'OKB has no reference scope, where the glossary is kept' using errcode='55000'; end if;
 if exists (select 1 from okb.authorisation z where z.executor_actor_id=id and z.scope_id=ref and z.mode='standing_permission'
   and 'edit'=any(z.allowed_actions) and 'model'=any(z.record_kinds) and okb_private.authority_live(z.authorisation_id)) then
  return id;
 end if;
 select x.accountable_human_id into admin from okb.actor x where x.actor_id=id;
 previous:=current_setting('okb.provisioning_actor',true);
 perform set_config('okb.provisioning_actor',admin::text,true);
 perform okb_private.provision_grant(admin, gen_random_uuid(), id, ref, array['model'], null::uuid, array['read','create','edit'],
  null::timestamptz, 'Data mapper saves the glossary and the data dictionary it works out from the copies', false);
 perform set_config('okb.provisioning_actor',coalesce(previous,''),true);
 return id;
end $$;
-- Data mapper's actor id, or an error saying how to make it. OKB makes Data mapper, and its grant, as the postgres
-- login: this upgrade, or first-administrator.sql in a new project. A signed-in person's request makes no actor.
create or replace function okb_private.data_mapper_ready() returns uuid
language plpgsql stable security definer set search_path=pg_catalog as $$
declare id uuid:=okb_private.data_mapper_id();
begin
 if id is null then raise exception 'Data mapper is not set up: an administrator applies upgrade 0028-sources' using errcode='55000'; end if;
 return id;
end $$;
revoke all on function okb_private.data_mapper_id(), okb_private.data_mapper(), okb_private.data_mapper_grant(), okb_private.data_mapper_ready() from public, anon, authenticated;
grant execute on function okb_private.data_mapper_id() to okb_identity, okb_writer, okb_reader;

-- Who acts as Data mapper, for one transaction of one connection: a row is added by okb_private.act_as_data_mapper
-- for the claimant of a job, and removed when the save ends. current_actor gives Data mapper for that transaction alone.
create table if not exists okb_private.acting_as (
 backend_pid integer not null,
 xact bigint not null,
 actor_id uuid not null references okb.actor(actor_id),
 for_actor uuid not null references okb.actor(actor_id),
 job_id uuid not null,
 primary key (backend_pid, xact)
);
revoke all on okb_private.acting_as from public, anon, authenticated;
grant select on okb_private.acting_as to okb_identity, okb_reader;

grant create on schema okb_private to okb_identity;
set role okb_identity;
-- The signed-in person's actor; or Data mapper, for the rest of a transaction in which act_as_data_mapper made the
-- person, the claimant of a propose_terms job, act as it.
CREATE OR REPLACE FUNCTION okb_private.current_actor()
 RETURNS okb.actor
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a okb.actor; d okb.actor;
begin
 select x.* into a from okb.actor x join okb.actor h on h.actor_id=x.accountable_human_id
 where x.auth_user_id=okb_private.request_auth_uid() and x.enabled and h.enabled and h.actor_kind='human';
 if not found then raise exception 'No enabled OKB actor for this Auth user' using errcode='42501'; end if;
 if coalesce(current_setting('okb.acting_job',true),'')<>'' then
  select x.* into d from okb_private.acting_as w join okb.actor x on x.actor_id=w.actor_id
  join okb.actor h on h.actor_id=x.accountable_human_id
  where w.backend_pid=pg_backend_pid() and w.xact=txid_current_if_assigned() and w.for_actor=a.actor_id
   and x.enabled and h.enabled and h.actor_kind='human';
  if found then return d; end if;
 end if;
 return a;
end $function$
;
reset role;
revoke create on schema okb_private from okb_identity;

-- Makes the signed-in person act as Data mapper for the rest of the transaction, while they hold a live claim on the
-- propose_terms job p_job. Refused otherwise.
create or replace function okb_private.act_as_data_mapper(p_job uuid) returns uuid
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare a okb.actor; j okb_private.job; dm uuid;
begin
 a:=okb_private.current_actor();
 if a.actor_kind<>'human' then raise exception 'Only a person''s claim makes Data mapper save' using errcode='42501'; end if;
 select * into j from okb_private.job where job_id=p_job;
 if j.job_id is null or j.kind<>'propose_terms' or j.state<>'claimed' or j.claimed_by is distinct from a.actor_id
    or not okb_private.job_claim_holds(j.claimed_at) then
  raise exception 'Data mapper saves only for the person holding a live claim on a propose_terms job: claim it again' using errcode='42501';
 end if;
 -- A grant taken away while the claim is live stops Data mapper saving for the person at once.
 if not coalesce((select s.code from okb.scope s where s.scope_id=j.scope_id)=any(okb_private.embedding_buckets()), false) then
  raise exception 'Data mapper saves only for a person who may still read, add and change files in the job''s scope' using errcode='42501';
 end if;
 dm:=okb_private.data_mapper_ready();
 insert into okb_private.acting_as(backend_pid, xact, actor_id, for_actor, job_id) values (pg_backend_pid(), txid_current(), dm, a.actor_id, p_job)
 on conflict (backend_pid, xact) do update set actor_id=excluded.actor_id, for_actor=excluded.for_actor, job_id=excluded.job_id;
 perform set_config('okb.acting_job', p_job::text, true);
 return dm;
end $$;

-- Ends act_as_data_mapper for this transaction.
create or replace function okb_private.stop_acting() returns void
language plpgsql volatile security definer set search_path=pg_catalog as $$
begin
 delete from okb_private.acting_as where backend_pid=pg_backend_pid() and xact=txid_current_if_assigned();
 perform set_config('okb.acting_job', '', true);
end $$;

-- Whether Data mapper acts for a person's claimed job in this transaction.
create or replace function okb_private.acting_for_job() returns boolean
language sql stable security definer set search_path=pg_catalog as $$
 select coalesce(current_setting('okb.acting_job',true),'')<>'' and exists(select 1 from okb_private.acting_as w
  where w.backend_pid=pg_backend_pid() and w.xact=txid_current_if_assigned() and w.actor_id=okb_private.data_mapper_id())
$$;
revoke all on function okb_private.act_as_data_mapper(uuid), okb_private.stop_acting(), okb_private.acting_for_job() from public, anon, authenticated;
grant execute on function okb_private.act_as_data_mapper(uuid), okb_private.stop_acting(), okb_private.acting_for_job() to okb_reader;

grant create on schema okb_task, okb to okb_reader;
set role okb_reader;
-- act_as_data_mapper and stop_acting, for the functions below, which run as the person.
create or replace function okb_task.act_as_data_mapper(p_job uuid) returns uuid
language sql volatile security definer set search_path=pg_catalog as $$ select okb_private.act_as_data_mapper(p_job) $$;
create or replace function okb_task.stop_acting() returns void
language sql volatile security definer set search_path=pg_catalog as $$ select okb_private.stop_acting() $$;

-- An administrator, or Data mapper saving for a person's claimed propose_terms job.
create or replace function okb_task.require_administrator() returns void
language plpgsql stable security definer set search_path=pg_catalog as $$
begin
 if (okb_private.read_actor()).authority_class<>'administrator' and not okb_private.acting_for_job() then
  raise exception 'Administrator authority required' using errcode='42501';
 end if;
end $$;

-- The glossary and the data dictionary, saved in Data mapper's name for the person holding a live claim on the
-- propose_terms job p_job, each as okb_save_term and okb_save_dictionary save them, in the reference scope. A job of a ringfenced system, in a systems_<name> scope, saves them in that scope
-- alone, with map_ringfenced. Each save is a new version, so a person's correction later keeps Data mapper's.
create or replace function okb.okb_map_term(p_job uuid, p_term text, p_kind text, p_definition text, p_reason text,
 p_other_names text[] default '{}', p_from_class text default null, p_to_class text default null) returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare m text; c text; r jsonb;
begin
 perform okb_task.act_as_data_mapper(p_job);
 r:=okb_task.map_ringfenced(p_job,'term',jsonb_build_object('term',p_term,'kind',p_kind,'definition',p_definition,'reason',p_reason,
  'other_names',to_jsonb(coalesce(p_other_names,'{}')),'from_class',p_from_class,'to_class',p_to_class));
 if r is null then
  r:=okb_task.save_term(p_term,p_kind,p_definition,p_reason,p_other_names,p_from_class,p_to_class,false);
 end if;
 perform okb_task.stop_acting();
 return r;
exception when insufficient_privilege then
 get stacked diagnostics m=message_text, c=pg_exception_context;
 if split_part(c,E'\n',1) not like '%at RAISE' then raise; end if;
 return okb_task.refused('okb_map_term',m,'reference','model',null);
end $$;

create or replace function okb.okb_map_dictionary(p_job uuid, p_table text, p_class text, p_meaning text, p_columns jsonb,
 p_reason text) returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare m text; c text; r jsonb;
begin
 perform okb_task.act_as_data_mapper(p_job);
 r:=okb_task.map_ringfenced(p_job,'dictionary',jsonb_build_object('table',p_table,'class',p_class,'meaning',p_meaning,'columns',p_columns,'reason',p_reason));
 if r is null then r:=okb_task.save_dictionary(p_table,p_class,p_meaning,p_columns,p_reason,false); end if;
 perform okb_task.stop_acting();
 return r;
exception when insufficient_privilege then
 get stacked diagnostics m=message_text, c=pg_exception_context;
 if split_part(c,E'\n',1) not like '%at RAISE' then raise; end if;
 return okb_task.refused('okb_map_dictionary',m,'reference','model',null);
end $$;

reset role;
revoke create on schema okb_task, okb from okb_reader;
revoke all on function okb_task.act_as_data_mapper(uuid), okb_task.stop_acting() from public, anon;
grant execute on function okb_task.act_as_data_mapper(uuid), okb_task.stop_acting() to authenticated;
revoke all on function okb.okb_map_term(uuid,text,text,text,text,text[],text,text),
 okb.okb_map_dictionary(uuid,text,text,text,jsonb,text) from public, anon;
grant execute on function okb.okb_map_term(uuid,text,text,text,text,text[],text,text),
 okb.okb_map_dictionary(uuid,text,text,text,jsonb,text) to authenticated;

-- The glossary's and the data dictionary's rows, kept as before, with two changes: Data mapper changes only what it
-- saved itself, and a ringfenced system's entries stay records in its own scope.
grant execute on function okb_private.acting_for_job() to okb_writer;
grant create on schema okb_private to okb_writer;
set role okb_writer;
create or replace function okb_private.keep_reference() returns trigger
language plpgsql security definer set search_path=pg_catalog as $$
declare src text:=new.payload->>'source_version'; n jsonb; a jsonb; old_term text; x jsonb; t text;
begin
 if src is null or src not in ('okb_save_term','okb_save_dictionary') then return null; end if;
 n:=new.payload->'graph'->'nodes'->0; a:=n->'attributes';
 -- Data mapper changes only what it saved itself: a record a person saved last stays theirs, so a job's claimant
 -- can't change it in Data mapper's name.
 if new.executor_actor_id=okb_private.data_mapper_id() then
  if exists (select 1 from okb.record_version p where p.record_id=new.record_id and p.version_id<>new.version_id)
     and (select p.executor_actor_id from okb.record_version p where p.record_id=new.record_id and p.version_id<>new.version_id
          order by p.change_no desc limit 1) is distinct from new.executor_actor_id then
   raise exception 'Data mapper changes only what it saved: a person saved this last, and only a person changes it' using errcode='42501';
  end if;
 end if;
 -- A ringfenced system's term or record kind stays a record in its systems_<name> scope, read only by those
 -- who read that scope: none of it goes into the tables everyone reads.
 if okb_private.in_ringfenced_scope(new.record_id) then return null; end if;
 if not okb_private.in_reference_scope(new.record_id) then
  raise exception 'A glossary term or a record kind is a model record in the reference scope, or a ringfenced system''s scope' using errcode='23514';
 end if;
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
reset role;
revoke create on schema okb_private from okb_writer;
revoke all on function okb_private.keep_reference() from public, anon, authenticated;
grant execute on function okb_private.keep_reference() to okb_owner;

-- ---- A ringfenced system's terms and fields ----

-- A ringfenced system's terms and record kinds stay in its own systems_<name> scope, as model records alone: none goes
-- into the glossary's or the data dictionary's tables, which everyone reads. Only those who read the scope read them,
-- through okb_get_reference. A term or field that joins a ringfenced system to
-- another one is saved there too, by a propose_terms job of the ringfenced system.

-- Whether a record is a model record in a systems_<name> scope.
create or replace function okb_private.in_ringfenced_scope(p_record uuid) returns boolean
language sql stable security definer set search_path=pg_catalog as $$
 select exists(select 1 from okb.record r join okb.scope s on s.scope_id=r.scope_id
  where r.record_id=p_record and r.kind='model' and s.code like 'systems\_%')
$$;

-- The latest version of each term and record kind kept in a systems_<name> scope, or in p_scope alone.
create or replace function okb_private.ringfenced_entries(p_scope uuid default null)
 returns table(scope_id uuid, scope text, record_id uuid, version_id uuid, src text, title text, nodes jsonb)
language sql stable security definer set search_path=pg_catalog as $$
 select s.scope_id, s.code, l.record_id, l.version_id, l.payload->>'source_version', l.title, coalesce(l.payload->'graph'->'nodes', '[]'::jsonb)
 from okb.scope s join okb.record r on r.scope_id=s.scope_id and r.kind='model' and r.deleted_at is null
 cross join lateral (select v.record_id, v.version_id, v.title, v.payload from okb.record_version v where v.record_id=r.record_id order by v.change_no desc limit 1) l
 where s.code like 'systems\_%' and (p_scope is null or s.scope_id=p_scope)
  and l.payload->>'source_version' in ('okb_save_term','okb_save_dictionary')
$$;

-- A term as the glossary or the scope p_scope holds it: {term, kind}, matched in any case, or null.
create or replace function okb_private.known_term(p_scope uuid, p_term text) returns jsonb
language sql stable security definer set search_path=pg_catalog as $$
 select coalesce(
  (select jsonb_build_object('term', g.term, 'kind', g.kind) from okb.glossary_term g where lower(g.term)=lower(btrim(coalesce(p_term,''))) limit 1),
  (select jsonb_build_object('term', e.nodes->0->'attributes'->>'term', 'kind', e.nodes->0->'attributes'->>'kind')
   from okb_private.ringfenced_entries(p_scope) e
   where e.src='okb_save_term' and lower(e.nodes->0->'attributes'->>'term')=lower(btrim(coalesce(p_term,''))) limit 1))
$$;

-- The ringfenced entries the person reads, in okb_get_reference's shapes, each with its scope: {glossary, tables,
-- columns, sources}.
create or replace function okb_private.ringfenced_reference() returns jsonb
language sql stable security definer set search_path=pg_catalog as $$
 with mine as (select e.* from okb_private.ringfenced_entries() e where okb_private.can_read_record(e.record_id))
 select jsonb_build_object(
  'glossary', (select coalesce(jsonb_agg(jsonb_build_object('term', a->>'term', 'kind', a->>'kind', 'definition', a->>'definition',
     'other_names', coalesce(a->'other_names', '[]'::jsonb), 'from_class', a->>'from_class', 'to_class', a->>'to_class',
     'record_id', m.record_id, 'version_id', m.version_id, 'scope', m.scope) order by lower(a->>'term')), '[]'::jsonb)
   from mine m cross join lateral (select m.nodes->0->'attributes' a) x where m.src='okb_save_term'),
  'tables', (select coalesce(jsonb_agg(jsonb_build_object('table', a->>'table', 'class', a->>'class', 'meaning', a->>'meaning',
     'record_id', m.record_id, 'version_id', m.version_id, 'scope', m.scope) order by a->>'table'), '[]'::jsonb)
   from mine m cross join lateral (select m.nodes->0->'attributes' a) x where m.src='okb_save_dictionary'),
  'columns', (select coalesce(jsonb_agg(jsonb_build_object('table', m.nodes->0->'attributes'->>'table', 'column', n->'attributes'->>'column',
     'type', n->'attributes'->>'type', 'required', n->'attributes'->'required', 'term', n->'attributes'->>'term', 'meaning', n->'attributes'->>'meaning',
     'scope', m.scope) order by m.nodes->0->'attributes'->>'table', n->'attributes'->>'column'), '[]'::jsonb)
   from mine m cross join lateral jsonb_array_elements(m.nodes) n where m.src='okb_save_dictionary' and n->>'type'='column'),
  'sources', (select coalesce(jsonb_agg(jsonb_build_object('table', m.nodes->0->'attributes'->>'table', 'column', n->'attributes'->>'column',
     'system', n->'attributes'->>'system', 'field', n->'attributes'->>'field', 'scope', m.scope)
     order by m.nodes->0->'attributes'->>'table', n->'attributes'->>'column'), '[]'::jsonb)
   from mine m cross join lateral jsonb_array_elements(m.nodes) n where m.src='okb_save_dictionary' and n->>'type'='source'))
$$;

-- Data mapper's grant to read, add and change model records in one scope, given by its accountable administrator when
-- it has none that is live there. Run as the postgres login: this upgrade gives it in each systems_<name> scope there
-- is, and an administrator gives it with okb_grant_permission when making a new one.
create or replace function okb_private.data_mapper_grant_in(p_scope uuid) returns uuid
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare id uuid:=okb_private.data_mapper_ready(); admin uuid; previous text;
begin
 if exists (select 1 from okb.authorisation z where z.executor_actor_id=id and z.scope_id=p_scope and z.mode='standing_permission'
   and 'edit'=any(z.allowed_actions) and 'model'=any(z.record_kinds) and okb_private.authority_live(z.authorisation_id)) then
  return id;
 end if;
 select x.accountable_human_id into admin from okb.actor x where x.actor_id=id;
 previous:=current_setting('okb.provisioning_actor',true);
 perform set_config('okb.provisioning_actor',admin::text,true);
 perform okb_private.provision_grant(admin, gen_random_uuid(), id, p_scope, array['model'], null::uuid, array['read','create','edit'],
  null::timestamptz, 'Data mapper saves a ringfenced system''s terms and fields in its own scope', false);
 perform set_config('okb.provisioning_actor',coalesce(previous,''),true);
 return id;
end $$;

-- Saves one term or record kind in Data mapper's name in the systems_<name> scope of the propose_terms job p_job, for
-- the person acting as Data mapper for it in this transaction. p_what is term or dictionary, and p_args holds what
-- okb_map_term or okb_map_dictionary take. A class, term or system
-- it names is one in the glossary or in that scope. Returns null for a job outside a systems_<name> scope, which saves
-- in the reference scope as before.
create or replace function okb_private.map_ringfenced(p_job uuid, p_what text, p_args jsonb) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare sid uuid; code text; t text; ttl text; payload jsonb; names jsonb; e jsonb; f jsonb; g jsonb; c jsonb; b jsonb; x jsonb; s jsonb;
 nodes jsonb; col text; n int:=0; rid uuid; latest jsonb; req jsonb; kind text;
begin
 select j.scope_id, sc.code into sid, code from okb_private.job j join okb.scope sc on sc.scope_id=j.scope_id where j.job_id=p_job;
 if code is null or code not like 'systems\_%' then return null; end if;
 if not okb_private.acting_for_job() or not exists (select 1 from okb_private.acting_as w where w.backend_pid=pg_backend_pid()
    and w.xact=txid_current_if_assigned() and w.job_id=p_job) then
  raise exception 'Data mapper saves only for the person holding a live claim on a propose_terms job: claim it again' using errcode='42501';
 end if;
 if not exists (select 1 from okb.authorisation z where z.executor_actor_id=okb_private.data_mapper_id() and z.scope_id=sid
   and z.mode='standing_permission' and 'edit'=any(z.allowed_actions) and 'model'=any(z.record_kinds) and okb_private.authority_live(z.authorisation_id)) then
  raise exception 'Data mapper has no grant in %: an administrator gives it read, create and edit on model records there', code using errcode='42501';
 end if;
 if p_what='term' then
  t:=btrim(coalesce(p_args->>'term','')); kind:=p_args->>'kind';
  if length(t) not between 1 and 100 then raise exception 'A term is 1 to 100 characters' using errcode='22023'; end if;
  if kind is null or kind not in ('term','class','relationship') then raise exception 'A term''s kind is term, class or relationship' using errcode='22023'; end if;
  if length(btrim(coalesce(p_args->>'definition',''))) not between 1 and 1000 then raise exception 'A definition is 1 to 1000 characters' using errcode='22023'; end if;
  select coalesce(jsonb_agg(distinct btrim(v)),'[]'::jsonb) into names
  from jsonb_array_elements_text(case when jsonb_typeof(p_args->'other_names')='array' then p_args->'other_names' else '[]'::jsonb end) v
  where btrim(v)<>'' and lower(btrim(v))<>lower(t);
  if jsonb_array_length(names)>20 then raise exception 'A term has at most 20 other names' using errcode='22023'; end if;
  if kind='relationship' then
   f:=okb_private.known_term(sid, p_args->>'from_class'); g:=okb_private.known_term(sid, p_args->>'to_class');
   if f->>'kind' is distinct from 'class' or g->>'kind' is distinct from 'class' then
    raise exception 'A relationship''s ends are classes in the glossary or in %', code using errcode='23514';
   end if;
  end if;
  ttl:='Glossary: '||t;
  payload:=jsonb_build_object('model_kind','observed_current','source_version','okb_save_term','source_status','saved',
   'description',btrim(p_args->>'definition'),'graph',jsonb_build_object('format_version',1,'nodes',jsonb_build_array(jsonb_build_object(
    'id','term','type',kind,'label',t,'attributes',jsonb_build_object('term',t,'kind',kind,'definition',btrim(p_args->>'definition'),'other_names',names,
     'from_class',f->>'term','to_class',g->>'term'))),'edges','[]'::jsonb));
 elsif p_what='dictionary' then
  t:=btrim(coalesce(p_args->>'table',''));
  if t !~ '^[a-z][a-z0-9_]{0,62}$' then raise exception 'A record kind''s name is lower case letters, digits and underscores, starting with a letter' using errcode='22023'; end if;
  if length(btrim(coalesce(p_args->>'meaning',''))) not between 1 and 1000 then raise exception 'A record kind''s meaning is 1 to 1000 characters' using errcode='22023'; end if;
  c:=okb_private.known_term(sid, p_args->>'class');
  if c->>'kind' is distinct from 'class' then
   raise exception 'A record kind needs its class, and "%" is not a class in the glossary or in %',coalesce(btrim(p_args->>'class'),''),code using errcode='23514';
  end if;
  if jsonb_typeof(coalesce(p_args->'columns','[]'::jsonb))<>'array' or jsonb_array_length(coalesce(p_args->'columns','[]'::jsonb))>200 then
   raise exception 'The fields are a list of at most 200' using errcode='22023';
  end if;
  nodes:=jsonb_build_array(jsonb_build_object('id','table','type','table','label',t,
   'attributes',jsonb_build_object('table',t,'class',c->>'term','meaning',btrim(p_args->>'meaning'))));
  for x in select value from jsonb_array_elements(coalesce(p_args->'columns','[]'::jsonb)) loop
   col:=btrim(coalesce(x->>'column',''));
   if col !~ '^[a-z][a-z0-9_]{0,62}$' then raise exception 'A field''s name is lower case letters, digits and underscores, starting with a letter: "%"',col using errcode='22023'; end if;
   if nodes @> jsonb_build_array(jsonb_build_object('id','column:'||col)) then raise exception 'The field % is given twice',col using errcode='22023'; end if;
   if length(btrim(coalesce(x->>'type',''))) not between 1 and 40 then raise exception 'The field % has a type of 1 to 40 characters',col using errcode='22023'; end if;
   if jsonb_typeof(x->'required') is distinct from 'boolean' then raise exception 'The field % says whether it is required, true or false',col using errcode='22023'; end if;
   if length(btrim(coalesce(x->>'meaning',''))) not between 1 and 1000 then raise exception 'The field % has a meaning of 1 to 1000 characters',col using errcode='22023'; end if;
   e:=case when coalesce(btrim(x->>'term'),'')<>'' then okb_private.known_term(sid, x->>'term') end;
   if coalesce(btrim(x->>'term'),'')<>'' and e is null then
    raise exception 'The field % holds "%", which is not in the glossary or in %',col,btrim(x->>'term'),code using errcode='23514';
   end if;
   nodes:=nodes||jsonb_build_array(jsonb_build_object('id','column:'||col,'type','column','label',col,'attributes',jsonb_build_object(
    'column',col,'type',btrim(x->>'type'),'required',x->'required','term',e->>'term','meaning',btrim(x->>'meaning'))));
   for s in select value from jsonb_array_elements(case when jsonb_typeof(x->'sources')='array' then x->'sources' else '[]'::jsonb end) loop
    e:=okb_private.known_term(sid, s->>'system');
    if e is null then raise exception 'The field % comes from "%", which is not in the glossary or in %',col,coalesce(btrim(s->>'system'),''),code using errcode='23514'; end if;
    if length(btrim(coalesce(s->>'field',''))) not between 1 and 200 then raise exception 'The field % names its field in % in 1 to 200 characters',col,e->>'term' using errcode='22023'; end if;
    n:=n+1;
    nodes:=nodes||jsonb_build_array(jsonb_build_object('id','source:'||n,'type','source','label',btrim(s->>'field'),'attributes',jsonb_build_object(
     'column',col,'system',e->>'term','field',btrim(s->>'field'))));
   end loop;
  end loop;
  ttl:='Data dictionary: '||t;
  payload:=jsonb_build_object('model_kind','observed_current','source_version','okb_save_dictionary','source_status','saved',
   'description',btrim(p_args->>'meaning'),'graph',jsonb_build_object('format_version',1,'nodes',nodes,'edges','[]'::jsonb));
 else
  raise exception 'Data mapper saves a term or a dictionary entry' using errcode='22023';
 end if;
 select e2.record_id into rid from okb_private.ringfenced_entries(sid) e2 where lower(e2.title)=lower(ttl) order by e2.record_id limit 1;
 if rid is null then
  req:=jsonb_build_object('request_id',gen_random_uuid(),'record_id',gen_random_uuid(),'scope_id',sid,'kind','model',
   'expected_previous_version_id',null,'title',ttl,'reason',p_args->>'reason','payload',payload,'links','[]'::jsonb);
  return okb_task.save(req,array['create'],false);
 end if;
 latest:=okb_task.latest(rid);
 req:=jsonb_build_object('request_id',gen_random_uuid(),'record_id',rid,'scope_id',sid,'kind','model',
  'expected_previous_version_id',latest->'version'->'version_id','title',ttl,'reason',p_args->>'reason','payload',payload,
  'links',okb_task.request_links(latest));
 return okb_task.save(req,array['edit'],false);
end $$;
revoke all on function okb_private.in_ringfenced_scope(uuid), okb_private.ringfenced_entries(uuid), okb_private.known_term(uuid,text),
 okb_private.ringfenced_reference(), okb_private.data_mapper_grant_in(uuid), okb_private.map_ringfenced(uuid,text,jsonb) from public, anon, authenticated;
grant execute on function okb_private.in_ringfenced_scope(uuid) to okb_writer;
grant execute on function okb_private.ringfenced_reference(), okb_private.map_ringfenced(uuid,text,jsonb) to okb_reader;

grant create on schema okb_task, okb to okb_reader;
set role okb_reader;
-- map_ringfenced, for okb_map_term and okb_map_dictionary, which run as the person.
create or replace function okb_task.map_ringfenced(p_job uuid, p_what text, p_args jsonb) returns jsonb
language sql volatile security definer set search_path=pg_catalog as $$ select okb_private.map_ringfenced(p_job, p_what, p_args) $$;

-- The glossary or the data dictionary, as before, with the entries of each ringfenced system whose scope the person
-- reads, each with its scope. A person who doesn't read a systems_<name> scope sees none of its terms or fields.
create or replace function okb.okb_get_reference(p_part text) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare rf jsonb;
begin
 perform okb_private.read_actor();
 if p_part is null or p_part not in ('glossary','dictionary') then
  raise exception 'Name the glossary or the dictionary' using errcode='22023';
 end if;
 if not okb_private.can_read_scope(okb_private.reference_scope()) then raise exception 'Scope or record unavailable' using errcode='42501'; end if;
 rf:=okb_private.ringfenced_reference();
 if p_part='glossary' then
  return jsonb_build_object('part','glossary','rows',(select coalesce(jsonb_agg(jsonb_build_object('term',term,'kind',kind,'definition',definition,
    'other_names',to_jsonb(other_names),'from_class',from_class,'to_class',to_class,'record_id',record_id,'version_id',version_id)
    order by lower(term)),'[]'::jsonb) from okb.glossary_term)||(rf->'glossary'));
 end if;
 return jsonb_build_object('part','dictionary',
  'tables',(select coalesce(jsonb_agg(jsonb_build_object('table',table_name,'class',class_term,'meaning',meaning,'record_id',record_id,'version_id',version_id)
    order by table_name),'[]'::jsonb) from okb.dictionary_table)||(rf->'tables'),
  'columns',(select coalesce(jsonb_agg(jsonb_build_object('table',table_name,'column',column_name,'type',type,'required',required,'term',term,'meaning',meaning)
    order by table_name,column_name),'[]'::jsonb) from okb.dictionary_column)||(rf->'columns'),
  'sources',(select coalesce(jsonb_agg(jsonb_build_object('table',table_name,'column',column_name,'system',system,'field',field)
    order by table_name,column_name,system),'[]'::jsonb) from okb.dictionary_source)||(rf->'sources'));
end $$;
reset role;
revoke create on schema okb_task, okb from okb_reader;
revoke all on function okb_task.map_ringfenced(uuid,text,jsonb) from public, anon;
grant execute on function okb_task.map_ringfenced(uuid,text,jsonb) to authenticated;

-- ---- Sources ----

-- Every source: the latest version of each model record titled "Source: <name>" in the systems scope or a
-- systems_<name> scope, with its name, its scope and its payload's properties: name, system, via and objects.
create or replace function okb_private.sources() returns table(source text, record_id uuid, scope_id uuid, scope text, title text, detail jsonb)
language sql stable security definer set search_path=pg_catalog as $$
 select coalesce(nullif(lower(btrim(l.payload->'properties'->>'name')),''), lower(btrim(substr(l.title, 9)))), l.record_id, s.scope_id, s.code, l.title,
  coalesce(l.payload->'properties', '{}'::jsonb)
 from okb.scope s join okb.record r on r.scope_id=s.scope_id and r.kind='model' and r.deleted_at is null
 cross join lateral (select v.title, v.payload, v.record_id from okb.record_version v where v.record_id=r.record_id order by v.change_no desc limit 1) l
 where s.enabled and (s.code='systems' or s.code like 'systems\_%') and l.title like 'Source: %'
$$;

-- One source, by its name, or null when no record or more than one holds that name. A second record with a source's
-- name, in any scope, makes the name stand for neither until one is renamed, so it never takes the first one's place.
create or replace function okb_private.source_of(p_source text) returns jsonb
language sql stable security definer set search_path=pg_catalog as $$
 select case when count(*)=1 then (array_agg(jsonb_build_object('source', s.source, 'record_id', s.record_id, 'scope_id', s.scope_id,
  'scope', s.scope, 'title', s.title, 'detail', s.detail)))[1] end
 from okb_private.sources() s where s.source=lower(btrim(coalesce(p_source,'')))
$$;

-- Whether an object's api is one source-pull calls: an https:// address with nothing before its host, on a named host
-- on the internet (not an IP address, localhost or a name a local network keeps), and the key sent as a bearer token,
-- in a header that isn't one the request itself needs, or as a query parameter.
create or replace function okb_private.api_holds(p jsonb) returns boolean
language sql immutable set search_path=pg_catalog as $$
 select coalesce(jsonb_typeof(p)='object'
  and coalesce(p->>'url','') ~ '^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?(/[^[:space:]#]*)?$'
  and rtrim(lower(substring(p->>'url' from '^https://([A-Za-z0-9.-]+)')), '.') ~ '^[a-z0-9-]+(\.[a-z0-9-]+)*\.[a-z][a-z0-9-]*$'
  and rtrim(lower(substring(p->>'url' from '^https://([A-Za-z0-9.-]+)')), '.') !~ '(^|\.)(localhost|local|localdomain|internal|intranet|lan|home|corp|private|arpa)$'
  and coalesce(p->>'auth','bearer') ~ '^(bearer|header:[A-Za-z][A-Za-z0-9-]{0,63}|query:[A-Za-z_][A-Za-z0-9_.-]{0,63})$'
  and lower(coalesce(p->>'auth','bearer')) not in ('header:host','header:cookie','header:content-length','header:content-type',
   'header:transfer-encoding','header:connection','header:proxy-authorization')
  and coalesce(p->>'cursor_param','cursor') ~ '^[A-Za-z_][A-Za-z0-9_.-]{0,63}$', false)
$$;

-- A source's objects' apis, by object name, as okb_set_source_hosted keeps them, and that map's SHA-256 in hex, which
-- the sources card shows the administrator and gives back, so hosted pulls go on only for the apis they saw.
create or replace function okb_private.source_api(p_detail jsonb) returns jsonb
language sql immutable set search_path=pg_catalog as $$
 select coalesce(jsonb_object_agg(o->>'name', o->'api'), '{}'::jsonb)
 from jsonb_array_elements(case when jsonb_typeof(p_detail->'objects')='array' then p_detail->'objects' else '[]'::jsonb end) o
 where o ? 'api' and coalesce(btrim(o->>'name'),'')<>''
$$;
create or replace function okb_private.source_api_sha(p_detail jsonb) returns text
language sql immutable set search_path=pg_catalog as $$
 select encode(sha256(convert_to(okb_private.source_api(p_detail)::text, 'UTF8')), 'hex')
$$;

-- A source as a person reads it: where its copies are, its objects and whether its hosted pulls are on.
create or replace function okb_private.source_json(p_source text, p_scope text, p_record uuid, p_detail jsonb) returns jsonb
language sql stable security definer set search_path=pg_catalog as $$
 select jsonb_build_object('source', p_source, 'system', coalesce(p_detail->>'system', p_source), 'via', p_detail->>'via',
  'scope', p_scope, 'bucket', p_scope, 'folder', 'sources/'||p_source||'/', 'record_id', p_record,
  'ringfenced', p_scope<>'systems', 'hosted', coalesce((select h.hosted from okb_private.source_hosted h where h.source=p_source), false),
  'objects', coalesce(p_detail->'objects', '[]'::jsonb), 'api_sha', okb_private.source_api_sha(p_detail),
  'last_copy', (select max(o->>'last_copy') from jsonb_array_elements(case when jsonb_typeof(p_detail->'objects')='array' then p_detail->'objects' else '[]'::jsonb end) o))
$$;
revoke all on function okb_private.sources(), okb_private.source_of(text), okb_private.source_json(text,text,uuid,jsonb),
 okb_private.api_holds(jsonb), okb_private.source_api(jsonb), okb_private.source_api_sha(jsonb) from public, anon, authenticated;

-- The sources in the scopes the person reads.
create or replace function okb.okb_list_sources() returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare readable text[];
begin
 perform okb_private.read_actor();
 readable:=array(select okb_storage.usable_buckets('read'));
 return jsonb_build_object('items', coalesce((select jsonb_agg(okb_private.source_json(s.source, s.scope, s.record_id, s.detail) order by s.source)
  from okb_private.sources() s where s.scope=any(readable)), '[]'::jsonb));
end $$;

-- Whether the person may read a source's copies, and where they are: its bucket and folder, its objects, and the date
-- of its last copy. A person who may not read its scope is refused, and the refusal logged, before any file is opened.
create or replace function okb.okb_query_scope(p_source text) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare s jsonb;
begin
 perform okb_private.read_actor();
 s:=okb_private.source_of(p_source);
 if s is null or not ((s->>'scope')=any(array(select okb_storage.usable_buckets('read')))) then
  return okb_private.log_refusal('okb_query_scope', 'Refused: no source by that name is in a scope you may read', s->>'scope', 'model', null);
 end if;
 return okb_private.source_json(s->>'source', s->>'scope', (s->>'record_id')::uuid, s->'detail');
end $$;

-- The lane each kind of source job runs in.
create or replace function okb_private.source_job_lane(p_kind text) returns text
language sql immutable set search_path=pg_catalog as $$
 select case when p_kind in ('pull','propose_terms','match_judge','review','query') then 'session'
  when p_kind in ('profile','match','drift') then 'device' end
$$;

-- Queues a job for a source: pull, propose_terms, match_judge, review and query in a session; profile, match and drift
-- on a person's computer. Only a person who may open and change files in the source's scope queues one. A pull,
-- profile, propose_terms or drift job for an object that already waits is not queued twice. A pull is always a
-- session's: only the schedule queues a hosted pull, for a source whose hosted pulls are on.
create or replace function okb.okb_add_source_job(p_source text, p_kind text, p_payload jsonb default '{}'::jsonb, p_object text default null) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare s jsonb; lane text:=okb_private.source_job_lane(p_kind); id uuid; dedupe text; field text; kept jsonb; dropped integer:=0;
begin
 perform okb_private.current_actor();
 if lane is null then raise exception 'A source''s job is pull, profile, propose_terms, match, match_judge, review, drift or query' using errcode='22023'; end if;
 if p_payload is not null and jsonb_typeof(p_payload)<>'object' then raise exception 'A job''s payload is a JSON object' using errcode='22023'; end if;
 if pg_column_size(p_payload)>262144 then raise exception 'A job''s payload is 256 KB at most' using errcode='22023'; end if;
 s:=okb_private.source_of(p_source);
 if s is null or not ((s->>'scope')=any(okb_private.embedding_buckets())) then
  return okb_private.log_refusal('okb_add_source_job', 'Refused: no source by that name is in a scope where you may change files', s->>'scope', 'model', null);
 end if;
 -- A match job that names no objects compares the scope's objects with a name, an email address or a phone number, as
 -- the match job queued by itself does. With fewer than two such objects there is nothing to match, and it is refused.
 if p_kind='match' and coalesce(jsonb_array_length(case when jsonb_typeof(p_payload->'objects')='array' then p_payload->'objects' end), 0)=0 then
  kept:=okb_private.match_objects((s->>'scope_id')::uuid);
  if coalesce(jsonb_array_length(kept), 0)<2 then
   raise exception 'Nothing in % to match yet. A match needs two objects with a field for a name, an email address or a phone number', s->>'scope'
    using errcode='22023';
  end if;
  p_payload:=coalesce(p_payload, '{}'::jsonb)||jsonb_build_object('objects', kept);
  kept:=null;
 end if;
 -- A match job's objects and a match_judge job's pairs may name other sources: each must be in a scope where the person
 -- may change files too, so nobody queues work that reads, or carries rows from, a scope that isn't theirs.
 if exists (select 1 from (
   select o->>'source' as n from jsonb_array_elements(case when jsonb_typeof(p_payload->'objects')='array' then p_payload->'objects' else '[]'::jsonb end) o
   union all
   select p->side->>'source' from jsonb_array_elements(case when jsonb_typeof(p_payload->'pairs')='array' then p_payload->'pairs' else '[]'::jsonb end) p
    cross join (values ('a'), ('b')) v(side)) x
  where not coalesce((okb_private.source_of(x.n)->>'scope')=any(okb_private.embedding_buckets()), false)) then
  return okb_private.log_refusal('okb_add_source_job', 'Refused: the job names a source in a scope where you may not change files', s->>'scope', 'model', null);
 end if;
 -- A match_judge or review job carries the rows of the records it names, and anyone who may change files in its scope
 -- may claim it. So each record it names is in a source of the job's own scope, and no row of a ringfenced scope goes
 -- into a job in a wider one.
 field:=case p_kind when 'match_judge' then 'pairs' when 'review' then 'items' end;
 if field is not null and exists (select 1 from jsonb_array_elements(case when jsonb_typeof(p_payload->field)='array' then p_payload->field else '[]'::jsonb end) p
   cross join (values ('a'), ('b')) v(side)
  where jsonb_typeof(p->side)='object' and (okb_private.source_of(p->side->>'source')->>'scope') is distinct from (s->>'scope')) then
  return okb_private.log_refusal('okb_add_source_job', 'Refused: a match_judge or review job names only records of sources in its own scope', s->>'scope', 'model', null);
 end if;
 -- A pair a person split, or one already joined, goes to no match_judge or review job, so no later run asks about it again.
 if field is not null and jsonb_typeof(p_payload->field)='array' then
  select coalesce(jsonb_agg(p.value order by p.n) filter (where not okb_private.pair_settled(p.value)), '[]'::jsonb),
   count(*) filter (where okb_private.pair_settled(p.value))
  into kept, dropped from jsonb_array_elements(p_payload->field) with ordinality p(value, n);
  if dropped>0 then
   if jsonb_array_length(kept)=0 then
    return jsonb_build_object('job_id', null, 'lane', lane, 'kind', p_kind, 'scope', s->>'scope', 'dropped', dropped);
   end if;
   p_payload:=p_payload||jsonb_build_object(field, kept);
  end if;
 end if;
 if p_kind in ('pull','profile','propose_terms','drift') then
  dedupe:=p_kind||':'||(s->>'source')||':'||coalesce(nullif(btrim(p_object),''),'*');
 end if;
 id:=okb_private.enqueue_job(lane, p_kind, s->>'scope',
  coalesce(p_payload,'{}'::jsonb)||jsonb_build_object('source', s->>'source')||case when nullif(btrim(p_object),'') is not null then jsonb_build_object('object', btrim(p_object)) else '{}'::jsonb end,
  case p_kind when 'pull' then 5 when 'review' then 3 when 'query' then 2 else 6 end, dedupe);
 return jsonb_build_object('job_id', id, 'lane', lane, 'kind', p_kind, 'scope', s->>'scope')||case when dropped>0 then jsonb_build_object('dropped', dropped) else '{}'::jsonb end;
end $$;

-- Switches a source's hosted pulls on or off. Administrators only. On needs the source's key in the Vault, kept with the
-- sources card, as source_key_<name>, and an api on each object to pull that api_holds passes. On keeps the source's
-- record and its objects' api as they are now, and source-pull calls those alone. The pull kind's hosted function is on
-- while any source's hosted pulls are.
create or replace function okb.okb_set_source_hosted(p_source text, p_on boolean, p_api_sha text default null) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare a okb.actor; s jsonb; src text; api jsonb:='{}'::jsonb; ok boolean;
begin
 a:=okb_private.current_actor();
 if a.authority_class<>'administrator' then
  return okb_private.log_refusal('okb_set_source_hosted', 'Refused: only an administrator switches hosted pulls on or off', null, null, null);
 end if;
 s:=okb_private.source_of(p_source);
 if s is null and (select count(*) from okb_private.sources() x where x.source=lower(btrim(coalesce(p_source,''))))>1 then
  raise exception 'Two sources are named %: rename one first', p_source using errcode='22023';
 end if;
 if s is null then raise exception 'No source is named %', p_source using errcode='22023'; end if;
 src:=s->>'source';
 if coalesce(p_on,false) then
  if not exists (select 1 from vault.decrypted_secrets where name='source_key_'||src) then
   raise exception 'Keep the system''s API key on the sources card first' using errcode='55000';
  end if;
  -- The card gives back the SHA-256 of the apis it showed: a call without it, or a record changed since then, is not
  -- switched on, so the key goes only to the apis the administrator saw.
  if p_api_sha is null then
   raise exception 'Turn hosted pulls on from the sources card, which shows the apis of % first', p_source using errcode='40001';
  end if;
  if p_api_sha is distinct from okb_private.source_api_sha(s->'detail') then
   raise exception 'The apis of % changed since the sources card showed them: show the card again', p_source using errcode='40001';
  end if;
  select coalesce(jsonb_object_agg(o->>'name', o->'api'), '{}'::jsonb), coalesce(bool_and(okb_private.api_holds(o->'api') and o->>'name' ~ '^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$'), false) into api, ok
  from jsonb_array_elements(case when jsonb_typeof(s->'detail'->'objects')='array' then s->'detail'->'objects' else '[]'::jsonb end) o
  where o ? 'api' and coalesce(btrim(o->>'name'),'')<>'';
  if api='{}'::jsonb then raise exception 'No object of % has an api to pull', src using errcode='22023'; end if;
  if not ok then
   raise exception 'Each api of % is an https:// address on a named internet host, with auth bearer, header:<name> or query:<name>, on an object named with letters, digits, _ . and - alone', src using errcode='22023';
  end if;
 end if;
 insert into okb_private.source_hosted(source, hosted, changed_by, record_id, scope, api)
 values (src, coalesce(p_on,false), a.actor_id, case when coalesce(p_on,false) then (s->>'record_id')::uuid end,
  case when coalesce(p_on,false) then s->>'scope' end, api)
 on conflict (source) do update set hosted=excluded.hosted, changed_by=excluded.changed_by, changed_at=clock_timestamp(),
  record_id=case when excluded.hosted then excluded.record_id else okb_private.source_hosted.record_id end,
  scope=case when excluded.hosted then excluded.scope else okb_private.source_hosted.scope end,
  api=case when excluded.hosted then excluded.api else okb_private.source_hosted.api end;
 update okb_private.job_settings set hosted_on=exists(select 1 from okb_private.source_hosted h where h.hosted), changed_at=clock_timestamp()
 where kind='pull';
 if not coalesce(p_on,false) then
  update okb_private.job set state='done', finished_at=clock_timestamp(), result=jsonb_build_object('closed_by','okb','reason','Hosted pulls were switched off')
  where kind='pull' and lane='hosted' and state='waiting' and payload->>'source'=src;
 end if;
 return jsonb_build_object('source', src, 'hosted', coalesce(p_on,false));
end $$;

-- ---- Matches ----

-- A source key as JSON: {source, object, key}, each trimmed, or an error.
create or replace function okb_private.source_key(p jsonb) returns jsonb
language plpgsql immutable set search_path=pg_catalog as $$
begin
 if p is null or jsonb_typeof(p)<>'object' or coalesce(btrim(p->>'source'),'')='' or coalesce(btrim(p->>'object'),'')='' or coalesce(p->>'key','')='' then
  raise exception 'A source key names its source, object and key' using errcode='22023';
 end if;
 return jsonb_build_object('source', lower(btrim(p->>'source')), 'object', btrim(p->>'object'), 'key', p->>'key');
end $$;

-- Whether a person split the two keys, and the ban still holds.
create or replace function okb_private.banned(a jsonb, b jsonb) returns boolean
language sql stable security definer set search_path=pg_catalog as $$
 select exists(select 1 from okb_private.not_same n
  where n.lifted_at is null and ((n.a_source, n.a_object, n.a_key, n.b_source, n.b_object, n.b_key)
   = (a->>'source', a->>'object', a->>'key', b->>'source', b->>'object', b->>'key')
   or (n.a_source, n.a_object, n.a_key, n.b_source, n.b_object, n.b_key)
   = (b->>'source', b->>'object', b->>'key', a->>'source', a->>'object', a->>'key')))
$$;

-- The live row of one source key, or null.
create or replace function okb_private.same_as_row(k jsonb) returns okb_private.same_as
language sql stable security definer set search_path=pg_catalog as $$
 select * from okb_private.same_as where source=k->>'source' and object=k->>'object' and key=k->>'key' and ended_at is null
$$;

-- Puts the key k in the entity p_entity: ends its live row, if it has one, and adds a row for it in p_entity, saved by
-- p_by, confirmed by p_confirmed, with the confidence and the reason. A key already in the entity is left as it is
-- unless p_replace. Returns whether it added a row.
create or replace function okb_private.join_entity(k jsonb, p_entity uuid, p_confidence numeric, p_reason jsonb, p_by uuid,
 p_confirmed uuid, p_replace boolean default false) returns boolean
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare r okb_private.same_as; s jsonb;
begin
 s:=okb_private.source_of(k->>'source');
 if s is null then raise exception 'No source is named %', k->>'source' using errcode='22023'; end if;
 r:=okb_private.same_as_row(k);
 if r.same_as_id is not null and r.entity_id=p_entity and not p_replace then return false; end if;
 if r.same_as_id is not null then
  update okb_private.same_as set ended_at=clock_timestamp(), ended_by=p_by where same_as_id=r.same_as_id;
 end if;
 insert into okb_private.same_as(scope_id, source, object, key, entity_id, label, match_values, confidence, reason, saved_by, confirmed_by)
 values ((s->>'scope_id')::uuid, k->>'source', k->>'object', k->>'key', p_entity, coalesce(nullif(btrim(k->>'label'),''), r.label),
  coalesce(nullif(array(select lower(btrim(v)) from jsonb_array_elements_text(case when jsonb_typeof(k->'values')='array' then k->'values' else '[]'::jsonb end) v
   where btrim(v)<>'' limit 20), '{}'), r.match_values, '{}'), p_confidence, p_reason, p_by, p_confirmed);
 return true;
end $$;

-- Moves every key of the entity p_from into p_to, each as a new row with its own confidence and reason, saved by p_by,
-- so a match that joins two entities leaves one.
create or replace function okb_private.merge_entity(p_from uuid, p_to uuid, p_by uuid) returns integer
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare n integer;
begin
 if p_from=p_to then return 0; end if;
 with ended as (update okb_private.same_as set ended_at=clock_timestamp(), ended_by=p_by where entity_id=p_from and ended_at is null returning *)
 insert into okb_private.same_as(scope_id, source, object, key, entity_id, label, match_values, confidence, reason, saved_by, confirmed_by)
 select e.scope_id, e.source, e.object, e.key, p_to, e.label, e.match_values, e.confidence, e.reason, p_by, e.confirmed_by from ended e;
 get diagnostics n=row_count;
 return n;
end $$;

-- Whether Data mapper may move every key of entity p_e for a claimant whose change scopes are p_mine: each live key is
-- in one of them, and none was placed by a person.
create or replace function okb_private.entity_movable(p_e uuid, p_mine text[]) returns boolean
language sql stable security definer set search_path=pg_catalog as $$
 select not exists(select 1 from okb_private.same_as x left join okb.scope s on s.scope_id=x.scope_id
  where x.entity_id=p_e and x.ended_at is null and (x.confirmed_by is not null or not coalesce(s.code=any(p_mine), false)))
$$;

-- Whether any key of entity p_a is banned from any key of entity p_b, or a key k from any key of entity p_b.
create or replace function okb_private.entities_banned(p_a uuid, p_b uuid, k jsonb default null) returns boolean
language sql stable security definer set search_path=pg_catalog as $$
 select exists(select 1 from okb_private.same_as x join okb_private.same_as y on y.entity_id=p_b and y.ended_at is null
  where ((p_a is not null and x.entity_id=p_a and x.ended_at is null) or (p_a is null and x.same_as_id is null))
   and okb_private.banned(jsonb_build_object('source', x.source, 'object', x.object, 'key', x.key), jsonb_build_object('source', y.source, 'object', y.object, 'key', y.key)))
 or (k is not null and exists(select 1 from okb_private.same_as y where y.entity_id=p_b and y.ended_at is null
   and okb_private.banned(k, jsonb_build_object('source', y.source, 'object', y.object, 'key', y.key))))
$$;

-- Whether a pair {a, b} of source keys is settled: a person split it, or its entities hold a split pair, or the two are
-- one entity already. A pair that doesn't name two keys is not.
create or replace function okb_private.pair_settled(p jsonb) returns boolean
language plpgsql stable security definer set search_path=pg_catalog as $$
declare ka jsonb; kb jsonb; ra okb_private.same_as; rb okb_private.same_as;
begin
 if jsonb_typeof(p->'a') is distinct from 'object' or jsonb_typeof(p->'b') is distinct from 'object' then return false; end if;
 begin
  ka:=okb_private.source_key(p->'a'); kb:=okb_private.source_key(p->'b');
 exception when invalid_parameter_value then return false;
 end;
 if okb_private.banned(ka, kb) then return true; end if;
 ra:=okb_private.same_as_row(ka); rb:=okb_private.same_as_row(kb);
 return coalesce((ra.same_as_id is not null and rb.same_as_id is not null and (ra.entity_id=rb.entity_id or okb_private.entities_banned(ra.entity_id, rb.entity_id)))
  or (ra.same_as_id is not null and rb.same_as_id is null and okb_private.entities_banned(null, ra.entity_id, kb))
  or (rb.same_as_id is not null and ra.same_as_id is null and okb_private.entities_banned(null, rb.entity_id, ka)), false);
end $$;

-- Keeps a batch of matches from the claimant of a live match or match_judge job, in Data mapper's name. p_matches is
-- [{a: {source, object, key, label, values}, b: {...}, confidence, reason}]: confidence 0.9 or above, and a reason with
-- its rule, such as {"rule": "email", "values": ["j@smith.co"]}. A match without a reason, or below 0.9, refuses the
-- batch. A pair a person split is skipped. Both sources must be in scopes where the claimant may change files.
create or replace function okb.okb_save_matches(p_job uuid, p_matches jsonb) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare a okb.actor; j okb_private.job; m jsonb; ka jsonb; kb jsonb; ra okb_private.same_as; rb okb_private.same_as;
 dm uuid; e uuid; c numeric; mine text[]; saved integer:=0; already integer:=0; banned integer:=0; held integer:=0; code text;
begin
 a:=okb_private.current_actor();
 select * into j from okb_private.job where job_id=p_job for update;
 select s.code into code from okb.scope s where s.scope_id=j.scope_id;
 if j.job_id is null or j.kind not in ('match','match_judge') or j.state<>'claimed' or j.claimed_by is distinct from a.actor_id
    or not okb_private.job_claim_holds(j.claimed_at) then
  return okb_private.log_refusal('okb_save_matches',
   'Refused: matches are saved only by the person holding a live claim on a match or match_judge job', code, null, null);
 end if;
 if p_matches is null or jsonb_typeof(p_matches)<>'array' or jsonb_array_length(p_matches)>500 then
  raise exception 'The matches are a list of at most 500' using errcode='22023';
 end if;
 mine:=okb_private.embedding_buckets();
 dm:=okb_private.data_mapper_ready();
 for m in select value from jsonb_array_elements(p_matches) loop
  if jsonb_typeof(m->'reason') is distinct from 'object' or jsonb_typeof(m->'reason'->'rule') is distinct from 'string' or btrim(m->'reason'->>'rule')='' then
   raise exception 'Every match carries its reason, with the rule it was made by' using errcode='23514';
  end if;
  c:=(m->>'confidence')::numeric;
  if c is null or c<0.9 or c>1 then
   raise exception 'A match is saved at 0.9 confidence or above: give one below to match_judge' using errcode='22023';
  end if;
  ka:=okb_private.source_key(m->'a')||jsonb_build_object('label', m->'a'->'label', 'values', m->'a'->'values');
  kb:=okb_private.source_key(m->'b')||jsonb_build_object('label', m->'b'->'label', 'values', m->'b'->'values');
  if not coalesce((okb_private.source_of(ka->>'source')->>'scope')=any(mine), false)
     or not coalesce((okb_private.source_of(kb->>'source')->>'scope')=any(mine), false) then
   return okb_private.log_refusal('okb_save_matches', 'Refused: a match names a source in a scope where you may not change files', code, null, null);
  end if;
  if okb_private.banned(ka, kb) then banned:=banned+1; continue; end if;
  ra:=okb_private.same_as_row(ka); rb:=okb_private.same_as_row(kb);
  if ra.same_as_id is not null and rb.same_as_id is not null and ra.entity_id=rb.entity_id then already:=already+1; continue; end if;
  -- A pair whose entities hold a split pair stays apart, and so do two entities a person placed.
  if (ra.same_as_id is not null and rb.same_as_id is not null and (okb_private.entities_banned(ra.entity_id, rb.entity_id)
      or (ra.confirmed_by is not null and rb.confirmed_by is not null)))
     or (ra.same_as_id is not null and rb.same_as_id is null and okb_private.entities_banned(null, ra.entity_id, kb))
     or (rb.same_as_id is not null and ra.same_as_id is null and okb_private.entities_banned(null, rb.entity_id, ka)) then
   banned:=banned+1; continue;
  end if;
  if ra.same_as_id is null and rb.same_as_id is null then
   e:=gen_random_uuid();
   perform okb_private.join_entity(ka, e, c, m->'reason', dm, null);
   perform okb_private.join_entity(kb, e, c, m->'reason', dm, null);
  elsif rb.same_as_id is null then
   perform okb_private.join_entity(kb, ra.entity_id, c, m->'reason', dm, null);
  elsif ra.same_as_id is null then
   perform okb_private.join_entity(ka, rb.entity_id, c, m->'reason', dm, null);
  -- Two entities join only by moving one whose every key the claimant may change and no person placed; otherwise the
  -- pair is held for a person.
  elsif okb_private.entity_movable(ra.entity_id, mine) and (rb.confirmed_by is not null or not okb_private.entity_movable(rb.entity_id, mine)) then
   perform okb_private.merge_entity(ra.entity_id, rb.entity_id, dm);
  elsif okb_private.entity_movable(rb.entity_id, mine) then
   perform okb_private.merge_entity(rb.entity_id, ra.entity_id, dm);
  else
   held:=held+1; continue;
  end if;
  saved:=saved+1;
 end loop;
 return jsonb_build_object('saved', saved, 'already', already, 'skipped_banned', banned, 'held', held);
end $$;

-- A person's "Not the same" or "Same as…", in their name. p_same false splits the two keys: the pair is banned from
-- matching again, and b leaves a's entity for one of its own. p_same true lifts any ban on the pair and puts b in a's
-- entity. Each keeps the earlier rows. The person must be able to change files in both sources' scopes.
create or replace function okb.okb_confirm_match(p_a jsonb, p_b jsonb, p_same boolean, p_reason text) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare a okb.actor; ka jsonb; kb jsonb; ra okb_private.same_as; rb okb_private.same_as; mine text[]; lo jsonb; hi jsonb; e uuid;
 why jsonb;
begin
 a:=okb_private.current_actor();
 if p_same is null then raise exception 'Say whether the two are the same' using errcode='22023'; end if;
 if length(btrim(coalesce(p_reason,''))) not between 1 and 2000 then raise exception 'Give the reason, in 1 to 2000 characters' using errcode='22023'; end if;
 ka:=okb_private.source_key(p_a); kb:=okb_private.source_key(p_b);
 if ka=kb then raise exception 'Name two different records' using errcode='22023'; end if;
 mine:=okb_private.embedding_buckets();
 if not coalesce((okb_private.source_of(ka->>'source')->>'scope')=any(mine), false)
    or not coalesce((okb_private.source_of(kb->>'source')->>'scope')=any(mine), false) then
  return okb_private.log_refusal('okb_confirm_match', 'Refused: you may change matches only between sources in scopes where you may change files', null, null, null);
 end if;
 if (ka->>'source', ka->>'object', ka->>'key') < (kb->>'source', kb->>'object', kb->>'key') then lo:=ka; hi:=kb; else lo:=kb; hi:=ka; end if;
 ra:=okb_private.same_as_row(ka); rb:=okb_private.same_as_row(kb);
 why:=jsonb_build_object('rule', case when p_same then 'person' else 'split' end, 'by', a.display_name, 'text', btrim(p_reason));
 if p_same then
  update okb_private.not_same set lifted_at=clock_timestamp(), lifted_by=a.actor_id
  where lifted_at is null and (a_source, a_object, a_key, b_source, b_object, b_key)=(lo->>'source', lo->>'object', lo->>'key', hi->>'source', hi->>'object', hi->>'key');
  e:=coalesce(ra.entity_id, rb.entity_id, gen_random_uuid());
  if ra.same_as_id is null then perform okb_private.join_entity(ka, e, 1, why, a.actor_id, a.actor_id); end if;
  perform okb_private.join_entity(kb, e, 1, why, a.actor_id, a.actor_id, true);
 else
  insert into okb_private.not_same(a_source, a_object, a_key, b_source, b_object, b_key, split_by, reason)
  values (lo->>'source', lo->>'object', lo->>'key', hi->>'source', hi->>'object', hi->>'key', a.actor_id, btrim(p_reason))
  on conflict (a_source, a_object, a_key, b_source, b_object, b_key) where lifted_at is null do nothing;
  if ra.same_as_id is not null and rb.same_as_id is not null and ra.entity_id=rb.entity_id then
   perform okb_private.join_entity(kb, gen_random_uuid(), 1, why, a.actor_id, a.actor_id, true);
  end if;
 end if;
 return jsonb_build_object('same', p_same, 'a', okb_private.same_as_json(okb_private.same_as_row(ka)),
  'b', okb_private.same_as_json(okb_private.same_as_row(kb)));
end $$;

-- One match as a person reads it.
create or replace function okb_private.same_as_json(r okb_private.same_as) returns jsonb
language sql stable security definer set search_path=pg_catalog as $$
 select case when r.same_as_id is null then null else jsonb_build_object('entity', r.entity_id, 'source', r.source, 'object', r.object, 'key', r.key,
  'label', r.label, 'confidence', r.confidence, 'reason', r.reason, 'saved_by', okb_private.actor_name(r.saved_by),
  'confirmed_by', okb_private.actor_name(r.confirmed_by), 'saved_at', r.saved_at) end
$$;

-- The keys of one entity in the scopes the person reads, oldest first.
create or replace function okb_private.entity_keys(p_entity uuid) returns jsonb
language sql stable security definer set search_path=pg_catalog as $$
 select coalesce(jsonb_agg(okb_private.same_as_json(r) order by r.saved_at, r.source, r.object, r.key), '[]'::jsonb)
 from okb_private.same_as r join okb.scope s on s.scope_id=r.scope_id
 where r.entity_id=p_entity and r.ended_at is null and s.code=any(array(select okb_storage.usable_buckets('read')))
$$;

-- Looks up a source key: its entity, and every key of that entity, each with its confidence and reason, in the scopes
-- the person reads. entity is null for a key no match holds, or one in a scope the person can't read.
create or replace function okb.okb_get_same_as(p_source text, p_object text, p_key text) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare r okb_private.same_as;
begin
 perform okb_private.read_actor();
 r:=okb_private.same_as_row(okb_private.source_key(jsonb_build_object('source', p_source, 'object', p_object, 'key', p_key)));
 if r.same_as_id is null or not exists (select 1 from okb.scope s where s.scope_id=r.scope_id and s.code=any(array(select okb_storage.usable_buckets('read')))) then
  return jsonb_build_object('entity', null, 'keys', '[]'::jsonb);
 end if;
 return jsonb_build_object('entity', r.entity_id, 'keys', okb_private.entity_keys(r.entity_id));
end $$;

-- The entities a person may read that fit p_words: a source key written source/object/key, an email address or
-- phone number one of its records holds, or words of a name as a source gives it. At most 20.
create or replace function okb.okb_find_entities(p_words text) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare w text:=btrim(coalesce(p_words,'')); readable text[];
begin
 perform okb_private.read_actor();
 if length(w) not between 1 and 500 then raise exception 'Give a key, an email address or words of a name' using errcode='22023'; end if;
 readable:=array(select okb_storage.usable_buckets('read'));
 return jsonb_build_object('items', coalesce((select jsonb_agg(x order by x->>'label') from (
  select distinct on (r.entity_id) jsonb_build_object('entity', r.entity_id, 'label', r.label, 'source', r.source, 'object', r.object, 'key', r.key) x
  from okb_private.same_as r join okb.scope s on s.scope_id=r.scope_id
  where r.ended_at is null and s.code=any(readable)
   and ((r.source||'/'||r.object||'/'||r.key)=w or r.match_values @> array[lower(w)]
    or (w !~ '[@/]' and not exists (select 1 from regexp_split_to_table(lower(w), '\s+') t where t<>'' and position(t in lower(coalesce(r.label,'')))=0)))
  order by r.entity_id, r.saved_at limit 20) q), '[]'::jsonb));
end $$;

-- Everything OKB holds about one entity, within the person's grants: its keys, each with its source, confidence and
-- reason, and the latest version of each record the person reads whose properties.source_keys name one of them.
create or replace function okb.okb_get_entity(p_entity uuid) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare keys jsonb; names jsonb;
begin
 perform okb_private.read_actor();
 if p_entity is null then raise exception 'Name the entity' using errcode='22023'; end if;
 keys:=okb_private.entity_keys(p_entity);
 if jsonb_array_length(keys)=0 then
  return okb_private.log_refusal('okb_get_entity', 'Refused: no entity by that id is in a scope you may read', null, null, null);
 end if;
 select coalesce(jsonb_agg(k->>'source'||'/'||(k->>'object')||'/'||(k->>'key')), '[]'::jsonb) into names from jsonb_array_elements(keys) k;
 return jsonb_build_object('entity', p_entity, 'keys', keys,
  'sources', (select coalesce(jsonb_agg(distinct okb_private.source_json(s.source, s.scope, s.record_id, s.detail)), '[]'::jsonb)
   from okb_private.sources() s where s.source in (select k->>'source' from jsonb_array_elements(keys) k)
    and s.scope=any(array(select okb_storage.usable_buckets('read')))),
  'records', coalesce((select jsonb_agg(jsonb_build_object('record_id', v.record_id, 'title', v.title, 'kind', r.kind,
    'scope_name', okb_private.scope_name(r.scope_id), 'recorded_at', v.recorded_at) order by v.recorded_at desc)
   from okb.record_version v join okb.record r on r.record_id=v.record_id
   where v.payload->'properties' ? 'source_keys' and (v.payload->'properties'->'source_keys') ?| array(select jsonb_array_elements_text(names))
    and r.deleted_at is null and v.change_no=(select max(x.change_no) from okb.record_version x where x.record_id=v.record_id)
    and okb_private.can_read_record(r.record_id)), '[]'::jsonb));
end $$;

-- What Data mapper saved in its latest runs, from the result of each propose_terms job done in the last 30 days in the
-- scopes the person reads, and how many items wait for a person, by kind, in the review jobs that wait.
create or replace function okb.okb_source_report() returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare readable text[];
begin
 perform okb_private.read_actor();
 readable:=array(select okb_storage.usable_buckets('read'));
 return jsonb_build_object(
  'runs', coalesce((select jsonb_agg(x.r order by x.at desc) from (select j.finished_at at, (j.result->'report')||jsonb_build_object('finished_at', j.finished_at) r
   from okb_private.job j join okb.scope s on s.scope_id=j.scope_id
   where j.kind='propose_terms' and j.state='done' and j.result ? 'report' and j.finished_at>clock_timestamp()-interval '30 days' and s.code=any(readable)
   order by j.finished_at desc limit 5) x), '[]'::jsonb),
  'waiting', coalesce((select jsonb_object_agg(k, n) from (select coalesce(i->>'kind','item') k, count(*) n
   from okb_private.job j join okb.scope s on s.scope_id=j.scope_id
   cross join lateral jsonb_array_elements(case when jsonb_typeof(j.payload->'items')='array' then j.payload->'items' else '[]'::jsonb end) i
   where j.kind='review' and j.state in ('waiting','claimed') and s.code=any(readable) group by 1) w), '{}'::jsonb));
end $$;

revoke all on function okb_private.source_job_lane(text), okb_private.source_key(jsonb), okb_private.banned(jsonb,jsonb),
 okb_private.same_as_row(jsonb), okb_private.join_entity(jsonb,uuid,numeric,jsonb,uuid,uuid,boolean),
 okb_private.merge_entity(uuid,uuid,uuid), okb_private.entity_movable(uuid,text[]), okb_private.entities_banned(uuid,uuid,jsonb), okb_private.pair_settled(jsonb),
 okb_private.same_as_json(okb_private.same_as), okb_private.entity_keys(uuid) from public, anon, authenticated;
revoke all on function okb.okb_list_sources(), okb.okb_query_scope(text), okb.okb_add_source_job(text,text,jsonb,text),
 okb.okb_set_source_hosted(text,boolean,text), okb.okb_save_matches(uuid,jsonb), okb.okb_confirm_match(jsonb,jsonb,boolean,text),
 okb.okb_get_same_as(text,text,text), okb.okb_find_entities(text), okb.okb_get_entity(uuid), okb.okb_source_report()
 from public, anon;
grant execute on function okb.okb_list_sources(), okb.okb_query_scope(text), okb.okb_add_source_job(text,text,jsonb,text),
 okb.okb_set_source_hosted(text,boolean,text), okb.okb_save_matches(uuid,jsonb), okb.okb_confirm_match(jsonb,jsonb,boolean,text),
 okb.okb_get_same_as(text,text,text), okb.okb_find_entities(text), okb.okb_get_entity(uuid), okb.okb_source_report()
 to authenticated;

-- ---- The schedule's source jobs, and the hosted lane ----

-- Every 15 minutes: a hosted pull for each object an administrator switched on, of each source whose record is still
-- there, unless one waits. Returns how many it queued.
create or replace function okb_private.sources_dispatch() returns integer
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare s record; o text; n integer:=0;
begin
 for s in select h.source, h.api, x.scope from okb_private.source_hosted h join okb_private.sources() x on x.record_id=h.record_id where h.hosted loop
  for o in select key from jsonb_each(s.api) loop
   perform okb_private.enqueue_job('hosted', 'pull', s.scope, jsonb_build_object('source', s.source, 'object', o), 5,
    'pull:hosted:'||s.source||':'||o);
   n:=n+1;
  end loop;
 end loop;
 return n;
end $$;

-- What source-pull needs for one hosted pull: the scope of the record an administrator switched on, the object's api as
-- it was then, and the object's date and key fields as the record holds them now. Null when the pull isn't switched on.
create or replace function okb_private.hosted_source(p_source text, p_object text) returns jsonb
language sql stable security definer set search_path=pg_catalog as $$
 select jsonb_build_object('source', h.source, 'scope', x.scope, 'system', coalesce(x.detail->>'system', h.source), 'api', h.api->p_object,
  'date', l.o->>'date', 'key', l.o->>'key')
 from okb_private.source_hosted h join okb_private.sources() x on x.record_id=h.record_id
 left join lateral (select value as o from jsonb_array_elements(case when jsonb_typeof(x.detail->'objects')='array' then x.detail->'objects' else '[]'::jsonb end)
  where value->>'name'=p_object limit 1) l on true
 where h.source=p_source and h.hosted and h.api ? p_object and x.scope=h.scope
$$;

-- Each week: a drift job for each object of each source, for a person's computer. Returns how many it queued.
create or replace function okb_private.drift_dispatch() returns integer
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare s record; o jsonb; n integer:=0;
begin
 for s in select * from okb_private.sources() loop
  for o in select value from jsonb_array_elements(case when jsonb_typeof(s.detail->'objects')='array' then s.detail->'objects' else '[]'::jsonb end) loop
   perform okb_private.enqueue_job('device', 'drift', s.scope, jsonb_build_object('source', s.source, 'object', o->>'name'), 7,
    'drift:'||s.source||':'||(o->>'name'));
   n:=n+1;
  end loop;
 end loop;
 return n;
end $$;

-- The hosted function source-pull's side of the queue, run with its own database login: it claims one waiting hosted
-- job of the kind for 10 minutes, in Data mapper's name, with its source's hosted cursor, and finishes it, keeping the
-- object's new cursor. Nobody signed in calls these.
create or replace function okb_private.claim_hosted_job(p_kind text) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare j okb_private.job; dm uuid:=okb_private.data_mapper_ready();
begin
 with picked as materialized (
  select w.job_id from okb_private.job w where w.lane='hosted' and w.kind=p_kind and w.attempts<5
   and (w.state='waiting' or (w.state='claimed' and not okb_private.job_claim_holds(w.claimed_at)))
   and (w.kind<>'pull' or exists (select 1 from okb_private.source_hosted h where h.source=w.payload->>'source' and h.hosted))
  order by w.priority, w.created_at limit 1 for update of w skip locked)
 update okb_private.job u set state='claimed', attempts=u.attempts+1, claimed_by=dm, claimed_at=clock_timestamp()
 from picked p where u.job_id=p.job_id returning u.* into j;
 if j.job_id is null then return jsonb_build_object('job', null); end if;
 perform okb_private.end_lapsed_claims(j.job_id);
 insert into okb_private.job_claim(job_id, claimed_by, claimed_at) values (j.job_id, dm, j.claimed_at);
 return jsonb_build_object('job', okb_private.job_json(j), 'cursor',
  (select h.cursors->(j.payload->>'object') from okb_private.source_hosted h where h.source=j.payload->>'source'));
end $$;

create or replace function okb_private.finish_hosted_job(p_job uuid, p_result jsonb, p_error text default null) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare j okb_private.job; dm uuid:=okb_private.data_mapper_ready();
begin
 select * into j from okb_private.job where job_id=p_job and lane='hosted' and state='claimed' and claimed_by=dm for update;
 if j.job_id is null then raise exception 'That hosted job is not claimed' using errcode='55000'; end if;
 if p_error is null then
  update okb_private.job set state='done', result=coalesce(p_result,'{}'::jsonb), error=null, finished_at=clock_timestamp() where job_id=p_job returning * into j;
  if j.kind='pull' and p_result ? 'cursor' then
   update okb_private.source_hosted set cursors=cursors||jsonb_build_object(j.payload->>'object', p_result->'cursor') where source=j.payload->>'source';
  end if;
 else
  update okb_private.job set result=p_result, error=left(p_error, 2000),
   state=case when attempts>=5 then 'failed' else 'claimed' end, finished_at=case when attempts>=5 then clock_timestamp() end
  where job_id=p_job returning * into j;
 end if;
 update okb_private.job_claim set ended_at=clock_timestamp(), outcome=case when p_error is null then 'done' else 'error' end, error=left(p_error, 2000)
 where claim_id=(select c.claim_id from okb_private.job_claim c where c.job_id=p_job and c.claimed_by=dm and c.ended_at is null order by c.claimed_at desc limit 1);
 return jsonb_build_object('job', okb_private.job_json(j));
end $$;
revoke all on function okb_private.hosted_source(text,text) from public, anon, authenticated;
revoke all on function okb_private.sources_dispatch(), okb_private.drift_dispatch(), okb_private.claim_hosted_job(text),
 okb_private.finish_hosted_job(uuid,jsonb,text) from public, anon, authenticated;

-- ---- Fixes from the first live check ----

grant create on schema okb_task, okb to okb_reader;
set role okb_reader;
CREATE OR REPLACE FUNCTION okb.okb_get_history(p_record_id uuid, p_cutoff bigint DEFAULT NULL::bigint, p_cursor bigint DEFAULT 0, p_limit integer DEFAULT 100)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare c bigint; result jsonb;
begin
 c:=okb_private.read_cutoff(p_cutoff);
 -- The first page may give null for its cursor and its size, as a call that leaves them out does.
 p_cursor:=coalesce(p_cursor,0); p_limit:=coalesce(p_limit,100);
 if p_limit not between 1 and 100 or p_cursor<0 or p_cursor>c then raise exception 'Invalid history page' using errcode='22023'; end if;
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
 nodes jsonb; payload jsonb; req jsonb; latest jsonb; col text; n int:=0; raw text; given jsonb:='{}';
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
  -- A field's name is kept in snake case, such as html_link for htmlLink, with the name it was given as given_as.
  raw:=btrim(coalesce(x->>'column',''));
  col:=lower(btrim(regexp_replace(regexp_replace(regexp_replace(raw,'([A-Z]+)([A-Z][a-z])','\1_\2','g'),'([a-z0-9])([A-Z])','\1_\2','g'),'[^A-Za-z0-9]+','_','g'),'_'));
  if col !~ '^[a-z][a-z0-9_]{0,62}$' then raise exception 'A field''s name is letters, digits and underscores, starting with a letter: "%"',raw using errcode='22023'; end if;
  if given ? col then
   if given->>col<>raw then raise exception 'The fields "%" and "%" are both % in the dictionary: give one of them another name',given->>col,raw,col using errcode='22023'; end if;
   raise exception 'The field % is given twice',col using errcode='22023';
  end if;
  given:=given||jsonb_build_object(col,raw);
  if length(btrim(coalesce(x->>'type',''))) not between 1 and 40 then raise exception 'The field % has a type of 1 to 40 characters',col using errcode='22023'; end if;
  if jsonb_typeof(x->'required') is distinct from 'boolean' then raise exception 'The field % says whether it is required, true or false',col using errcode='22023'; end if;
  if length(btrim(coalesce(x->>'meaning',''))) not between 1 and 1000 then raise exception 'The field % has a meaning of 1 to 1000 characters',col using errcode='22023'; end if;
  e:=case when coalesce(btrim(x->>'term'),'')<>'' then okb_task.glossary_entry(x->>'term') end;
  if coalesce(btrim(x->>'term'),'')<>'' and e is null then
   raise exception 'The field % holds "%", which is not in the glossary',col,btrim(x->>'term') using errcode='23514';
  end if;
  nodes:=nodes||jsonb_build_array(jsonb_build_object('id','column:'||col,'type','column','label',col,'attributes',jsonb_build_object(
   'column',col,'type',btrim(x->>'type'),'required',x->'required','term',e->>'term','meaning',btrim(x->>'meaning'))
   ||case when raw<>col then jsonb_build_object('given_as',raw) else '{}'::jsonb end));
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

reset role;
revoke create on schema okb_task, okb from okb_reader;
-- Ends a claimed job: with p_error null, done, keeping p_result; with p_error, the reason it failed. A job that failed
-- stays claimed until its claim's 10 minutes are up, then waits for anyone, and fails for good on its fifth attempt.
-- Refused, and logged, for a job another person claimed, one whose claim is over 10 minutes old, or one in a scope where
-- the person may no longer open and change files. The job keeps who ran it, when they claimed it and when it ended.
create or replace function okb.okb_finish_job(p_job uuid, p_result jsonb default null, p_error text default null) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare a okb.actor; j okb_private.job; code text;
begin
 a:=okb_private.current_actor();
 if p_job is null then raise exception 'Name the job, as its claim gave it' using errcode='22023'; end if;
 if p_result is not null and jsonb_typeof(p_result)<>'object' then raise exception 'A job''s result is a JSON object' using errcode='22023'; end if;
 if pg_column_size(p_result)>65536 then raise exception 'A job''s result is 64 KB at most' using errcode='22023'; end if;
 select * into j from okb_private.job where job_id=p_job for update;
 select s.code into code from okb.scope s where s.scope_id=j.scope_id;
 if j.job_id is null or j.state<>'claimed' or j.claimed_by is distinct from a.actor_id or not okb_private.job_claim_holds(j.claimed_at) then
  return okb_private.log_refusal('okb_finish_job',
   'Refused: this job is not claimed by you, or its claim is over 10 minutes old. Claim it again', code, null, null);
 end if;
 if not (code=any(okb_private.embedding_buckets())) then
  return okb_private.log_refusal('okb_finish_job', 'Refused: you may no longer run jobs in the scope this job is in', code, null, null);
 end if;
 if p_error is null then
  update okb_private.job set state='done', result=coalesce(p_result, '{}'::jsonb), error=null, finished_at=clock_timestamp()
  where job_id=p_job returning * into j;
  -- Data mapper's terms for an object with a name, an email address or a phone number start matching by themselves.
  if j.kind='propose_terms' then perform okb_private.queue_match(j); end if;
 else
  update okb_private.job set result=p_result, error=left(p_error, 2000),
   state=case when attempts>=5 then 'failed' else 'claimed' end, finished_at=case when attempts>=5 then clock_timestamp() end
  where job_id=p_job returning * into j;
 end if;
 update okb_private.job_claim set ended_at=clock_timestamp(), outcome=case when p_error is null then 'done' else 'error' end,
  error=left(p_error, 2000)
 where claim_id=(select c.claim_id from okb_private.job_claim c where c.job_id=p_job and c.claimed_by=a.actor_id and c.ended_at is null
  order by c.claimed_at desc limit 1);
 return jsonb_build_object('job', okb_private.job_json(j));
end $$;

-- A ringfenced term's other names: those its record gives, and each name an earlier version of the record gave the
-- term, so a term saved under a new name keeps its old one and the fields that name it follow the rename.
create or replace function okb_private.term_names(p_record uuid, p_term text, p_given jsonb) returns jsonb
language sql stable security definer set search_path=pg_catalog as $$
 select coalesce(jsonb_agg(n order by n), '[]'::jsonb) from (
  select distinct n from (
   select v as n from jsonb_array_elements_text(case when jsonb_typeof(p_given)='array' then p_given else '[]'::jsonb end) v
   union all
   select x.payload->'graph'->'nodes'->0->'attributes'->>'term' from okb.record_version x where x.record_id=p_record) a
  where nullif(btrim(n),'') is not null and lower(n)<>lower(coalesce(p_term,''))) b
$$;
revoke all on function okb_private.term_names(uuid,text,jsonb) from public, anon, authenticated;

-- A term as the glossary or the scope p_scope holds it: {term, kind}, matched in any case, or null. A name no term has
-- finds the term that holds it among its other names, such as a term renamed since.
create or replace function okb_private.known_term(p_scope uuid, p_term text) returns jsonb
language sql stable security definer set search_path=pg_catalog as $$
 select coalesce(
  (select jsonb_build_object('term', g.term, 'kind', g.kind) from okb.glossary_term g where lower(g.term)=lower(btrim(coalesce(p_term,''))) limit 1),
  (select jsonb_build_object('term', e.nodes->0->'attributes'->>'term', 'kind', e.nodes->0->'attributes'->>'kind')
   from okb_private.ringfenced_entries(p_scope) e
   where e.src='okb_save_term' and lower(e.nodes->0->'attributes'->>'term')=lower(btrim(coalesce(p_term,''))) limit 1),
  (select jsonb_build_object('term', g.term, 'kind', g.kind) from okb.glossary_term g
   where exists (select 1 from unnest(g.other_names) o where lower(o)=lower(btrim(coalesce(p_term,'')))) order by g.term limit 1),
  (select jsonb_build_object('term', e.nodes->0->'attributes'->>'term', 'kind', e.nodes->0->'attributes'->>'kind')
   from okb_private.ringfenced_entries(p_scope) e
   where e.src='okb_save_term' and exists (select 1 from jsonb_array_elements_text(okb_private.term_names(e.record_id,
     e.nodes->0->'attributes'->>'term', e.nodes->0->'attributes'->'other_names')) o where lower(o)=lower(btrim(coalesce(p_term,''))))
   order by e.nodes->0->'attributes'->>'term' limit 1))
$$;

-- A term as the glossary or the scope p_scope names it now: one renamed since keeps its old name among its other
-- names, so a field that names the old one gives the new one. A term neither holds stays as it is.
create or replace function okb_private.term_now(p_scope uuid, p_term text) returns text
language sql stable security definer set search_path=pg_catalog as $$
 select case when nullif(btrim(coalesce(p_term,'')),'') is null then p_term else coalesce(okb_private.known_term(p_scope, p_term)->>'term', p_term) end
$$;

revoke all on function okb_private.term_now(uuid,text) from public, anon, authenticated;

-- The ringfenced entries the person reads, in okb_get_reference's shapes, each with its scope: {glossary, tables,
-- columns, sources}.
create or replace function okb_private.ringfenced_reference() returns jsonb
language sql stable security definer set search_path=pg_catalog as $$
 with mine as (select e.* from okb_private.ringfenced_entries() e where okb_private.can_read_record(e.record_id))
 select jsonb_build_object(
  'glossary', (select coalesce(jsonb_agg(jsonb_build_object('term', a->>'term', 'kind', a->>'kind', 'definition', a->>'definition',
     'other_names', okb_private.term_names(m.record_id, a->>'term', a->'other_names'), 'from_class', a->>'from_class', 'to_class', a->>'to_class',
     'record_id', m.record_id, 'version_id', m.version_id, 'scope', m.scope) order by lower(a->>'term')), '[]'::jsonb)
   from mine m cross join lateral (select m.nodes->0->'attributes' a) x where m.src='okb_save_term'),
  'tables', (select coalesce(jsonb_agg(jsonb_build_object('table', a->>'table', 'class', a->>'class', 'meaning', a->>'meaning',
     'record_id', m.record_id, 'version_id', m.version_id, 'scope', m.scope) order by a->>'table'), '[]'::jsonb)
   from mine m cross join lateral (select m.nodes->0->'attributes' a) x where m.src='okb_save_dictionary'),
  'columns', (select coalesce(jsonb_agg(jsonb_build_object('table', m.nodes->0->'attributes'->>'table', 'column', n->'attributes'->>'column',
     'type', n->'attributes'->>'type', 'required', n->'attributes'->'required', 'term', okb_private.term_now(m.scope_id, n->'attributes'->>'term'),
     'meaning', n->'attributes'->>'meaning',
     'scope', m.scope) order by m.nodes->0->'attributes'->>'table', n->'attributes'->>'column'), '[]'::jsonb)
   from mine m cross join lateral jsonb_array_elements(m.nodes) n where m.src='okb_save_dictionary' and n->>'type'='column'),
  'sources', (select coalesce(jsonb_agg(jsonb_build_object('table', m.nodes->0->'attributes'->>'table', 'column', n->'attributes'->>'column',
     'system', n->'attributes'->>'system', 'field', n->'attributes'->>'field', 'scope', m.scope)
     order by m.nodes->0->'attributes'->>'table', n->'attributes'->>'column'), '[]'::jsonb)
   from mine m cross join lateral jsonb_array_elements(m.nodes) n where m.src='okb_save_dictionary' and n->>'type'='source'))
$$;

-- Saves one term or record kind in Data mapper's name in the systems_<name> scope of the propose_terms job p_job, for
-- the person acting as Data mapper for it in this transaction. p_what is term or dictionary, and p_args holds what
-- okb_map_term or okb_map_dictionary take. A class, term or system
-- it names is one in the glossary or in that scope. Returns null for a job outside a systems_<name> scope, which saves
-- in the reference scope as before.
create or replace function okb_private.map_ringfenced(p_job uuid, p_what text, p_args jsonb) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare sid uuid; code text; t text; ttl text; payload jsonb; names jsonb; e jsonb; f jsonb; g jsonb; c jsonb; b jsonb; x jsonb; s jsonb;
 nodes jsonb; col text; n int:=0; rid uuid; latest jsonb; req jsonb; kind text; raw text; given jsonb:='{}';
begin
 select j.scope_id, sc.code into sid, code from okb_private.job j join okb.scope sc on sc.scope_id=j.scope_id where j.job_id=p_job;
 if code is null or code not like 'systems\_%' then return null; end if;
 if not okb_private.acting_for_job() or not exists (select 1 from okb_private.acting_as w where w.backend_pid=pg_backend_pid()
    and w.xact=txid_current_if_assigned() and w.job_id=p_job) then
  raise exception 'Data mapper saves only for the person holding a live claim on a propose_terms job: claim it again' using errcode='42501';
 end if;
 if not exists (select 1 from okb.authorisation z where z.executor_actor_id=okb_private.data_mapper_id() and z.scope_id=sid
   and z.mode='standing_permission' and 'edit'=any(z.allowed_actions) and 'model'=any(z.record_kinds) and okb_private.authority_live(z.authorisation_id)) then
  raise exception 'Data mapper has no grant in %: an administrator gives it read, create and edit on model records there', code using errcode='42501';
 end if;
 if p_what='term' then
  t:=btrim(coalesce(p_args->>'term','')); kind:=p_args->>'kind';
  if length(t) not between 1 and 100 then raise exception 'A term is 1 to 100 characters' using errcode='22023'; end if;
  if kind is null or kind not in ('term','class','relationship') then raise exception 'A term''s kind is term, class or relationship' using errcode='22023'; end if;
  if length(btrim(coalesce(p_args->>'definition',''))) not between 1 and 1000 then raise exception 'A definition is 1 to 1000 characters' using errcode='22023'; end if;
  select coalesce(jsonb_agg(distinct btrim(v)),'[]'::jsonb) into names
  from jsonb_array_elements_text(case when jsonb_typeof(p_args->'other_names')='array' then p_args->'other_names' else '[]'::jsonb end) v
  where btrim(v)<>'' and lower(btrim(v))<>lower(t);
  if jsonb_array_length(names)>20 then raise exception 'A term has at most 20 other names' using errcode='22023'; end if;
  if kind='relationship' then
   f:=okb_private.known_term(sid, p_args->>'from_class'); g:=okb_private.known_term(sid, p_args->>'to_class');
   if f->>'kind' is distinct from 'class' or g->>'kind' is distinct from 'class' then
    raise exception 'A relationship''s ends are classes in the glossary or in %', code using errcode='23514';
   end if;
  end if;
  ttl:='Glossary: '||t;
  payload:=jsonb_build_object('model_kind','observed_current','source_version','okb_save_term','source_status','saved',
   'description',btrim(p_args->>'definition'),'graph',jsonb_build_object('format_version',1,'nodes',jsonb_build_array(jsonb_build_object(
    'id','term','type',kind,'label',t,'attributes',jsonb_build_object('term',t,'kind',kind,'definition',btrim(p_args->>'definition'),'other_names',names,
     'from_class',f->>'term','to_class',g->>'term'))),'edges','[]'::jsonb));
 elsif p_what='dictionary' then
  t:=btrim(coalesce(p_args->>'table',''));
  if t !~ '^[a-z][a-z0-9_]{0,62}$' then raise exception 'A record kind''s name is lower case letters, digits and underscores, starting with a letter' using errcode='22023'; end if;
  if length(btrim(coalesce(p_args->>'meaning',''))) not between 1 and 1000 then raise exception 'A record kind''s meaning is 1 to 1000 characters' using errcode='22023'; end if;
  c:=okb_private.known_term(sid, p_args->>'class');
  if c->>'kind' is distinct from 'class' then
   raise exception 'A record kind needs its class, and "%" is not a class in the glossary or in %',coalesce(btrim(p_args->>'class'),''),code using errcode='23514';
  end if;
  if jsonb_typeof(coalesce(p_args->'columns','[]'::jsonb))<>'array' or jsonb_array_length(coalesce(p_args->'columns','[]'::jsonb))>200 then
   raise exception 'The fields are a list of at most 200' using errcode='22023';
  end if;
  nodes:=jsonb_build_array(jsonb_build_object('id','table','type','table','label',t,
   'attributes',jsonb_build_object('table',t,'class',c->>'term','meaning',btrim(p_args->>'meaning'))));
  for x in select value from jsonb_array_elements(coalesce(p_args->'columns','[]'::jsonb)) loop
   -- A field's name is kept in snake case, such as html_link for htmlLink, with the name it was given as given_as.
   raw:=btrim(coalesce(x->>'column',''));
   col:=lower(btrim(regexp_replace(regexp_replace(regexp_replace(raw,'([A-Z]+)([A-Z][a-z])','\1_\2','g'),'([a-z0-9])([A-Z])','\1_\2','g'),'[^A-Za-z0-9]+','_','g'),'_'));
   if col !~ '^[a-z][a-z0-9_]{0,62}$' then raise exception 'A field''s name is letters, digits and underscores, starting with a letter: "%"',raw using errcode='22023'; end if;
   if given ? col then
    if given->>col<>raw then raise exception 'The fields "%" and "%" are both % in the dictionary: give one of them another name',given->>col,raw,col using errcode='22023'; end if;
    raise exception 'The field % is given twice',col using errcode='22023';
   end if;
   given:=given||jsonb_build_object(col,raw);
   if length(btrim(coalesce(x->>'type',''))) not between 1 and 40 then raise exception 'The field % has a type of 1 to 40 characters',col using errcode='22023'; end if;
   if jsonb_typeof(x->'required') is distinct from 'boolean' then raise exception 'The field % says whether it is required, true or false',col using errcode='22023'; end if;
   if length(btrim(coalesce(x->>'meaning',''))) not between 1 and 1000 then raise exception 'The field % has a meaning of 1 to 1000 characters',col using errcode='22023'; end if;
   e:=case when coalesce(btrim(x->>'term'),'')<>'' then okb_private.known_term(sid, x->>'term') end;
   if coalesce(btrim(x->>'term'),'')<>'' and e is null then
    raise exception 'The field % holds "%", which is not in the glossary or in %',col,btrim(x->>'term'),code using errcode='23514';
   end if;
   nodes:=nodes||jsonb_build_array(jsonb_build_object('id','column:'||col,'type','column','label',col,'attributes',jsonb_build_object(
    'column',col,'type',btrim(x->>'type'),'required',x->'required','term',e->>'term','meaning',btrim(x->>'meaning'))
    ||case when raw<>col then jsonb_build_object('given_as',raw) else '{}'::jsonb end));
   for s in select value from jsonb_array_elements(case when jsonb_typeof(x->'sources')='array' then x->'sources' else '[]'::jsonb end) loop
    e:=okb_private.known_term(sid, s->>'system');
    if e is null then raise exception 'The field % comes from "%", which is not in the glossary or in %',col,coalesce(btrim(s->>'system'),''),code using errcode='23514'; end if;
    if length(btrim(coalesce(s->>'field',''))) not between 1 and 200 then raise exception 'The field % names its field in % in 1 to 200 characters',col,e->>'term' using errcode='22023'; end if;
    n:=n+1;
    nodes:=nodes||jsonb_build_array(jsonb_build_object('id','source:'||n,'type','source','label',btrim(s->>'field'),'attributes',jsonb_build_object(
     'column',col,'system',e->>'term','field',btrim(s->>'field'))));
   end loop;
  end loop;
  ttl:='Data dictionary: '||t;
  payload:=jsonb_build_object('model_kind','observed_current','source_version','okb_save_dictionary','source_status','saved',
   'description',btrim(p_args->>'meaning'),'graph',jsonb_build_object('format_version',1,'nodes',nodes,'edges','[]'::jsonb));
 else
  raise exception 'Data mapper saves a term or a dictionary entry' using errcode='22023';
 end if;
 select e2.record_id into rid from okb_private.ringfenced_entries(sid) e2 where lower(e2.title)=lower(ttl) order by e2.record_id limit 1;
 if rid is null then
  req:=jsonb_build_object('request_id',gen_random_uuid(),'record_id',gen_random_uuid(),'scope_id',sid,'kind','model',
   'expected_previous_version_id',null,'title',ttl,'reason',p_args->>'reason','payload',payload,'links','[]'::jsonb);
  return okb_task.save(req,array['create'],false);
 end if;
 latest:=okb_task.latest(rid);
 req:=jsonb_build_object('request_id',gen_random_uuid(),'record_id',rid,'scope_id',sid,'kind','model',
  'expected_previous_version_id',latest->'version'->'version_id','title',ttl,'reason',p_args->>'reason','payload',payload,
  'links',okb_task.request_links(latest));
 return okb_task.save(req,array['edit'],false);
end $$;

-- Whether the person may read a source's copies, and where they are: its bucket and folder, its objects, and the date
-- of its last copy. A person who may not read its scope is refused, and the refusal logged, before any file is opened.
create or replace function okb.okb_query_scope(p_source text) returns jsonb
language plpgsql security definer set search_path=pg_catalog as $$
declare s jsonb;
begin
 perform okb_private.read_actor();
 s:=okb_private.source_of(p_source);
 if s is null or not ((s->>'scope')=any(array(select okb_storage.usable_buckets('read')))) then
  return okb_private.log_refusal('okb_query_scope', 'Refused: no source by that name is in a scope you may read', s->>'scope', 'model', null);
 end if;
 return okb_private.source_json(s->>'source', s->>'scope', (s->>'record_id')::uuid, s->'detail');
end $$;

-- The fields of one record kind of the data dictionary, as the reference scope or the systems_<name> scope p_scope
-- holds it: each field's name, its term as the glossary names it now, and its name in the source: the one its sources
-- give, or else the name it was given as, when it was kept in snake case.
create or replace function okb_private.dictionary_fields(p_scope uuid, p_table text)
 returns table(column_name text, term text, field text)
language sql stable security definer set search_path=pg_catalog as $$
 select c.column_name, okb_private.term_now(p_scope, c.term), coalesce(
  (select d.field from okb.dictionary_source d where d.table_name=c.table_name and d.column_name=c.column_name order by d.system limit 1),
  (select n->'attributes'->>'given_as' from okb.record_version v cross join lateral jsonb_array_elements(v.payload->'graph'->'nodes') n
   where v.version_id=c.version_id and n->>'id'='column:'||c.column_name))
 from okb.dictionary_column c where c.table_name=p_table
 union all
 select n->'attributes'->>'column', okb_private.term_now(p_scope, n->'attributes'->>'term'), coalesce(
  (select x->'attributes'->>'field' from jsonb_array_elements(e.nodes) x
   where x->>'type'='source' and x->'attributes'->>'column'=n->'attributes'->>'column' order by x->'attributes'->>'system' limit 1),
  n->'attributes'->>'given_as')
 from okb_private.ringfenced_entries(p_scope) e cross join lateral jsonb_array_elements(e.nodes) n
 where e.src='okb_save_dictionary' and e.nodes->0->'attributes'->>'table'=p_table and n->>'type'='column'
$$;

-- The objects a match job in the scope p_scope compares, from the sources in that scope alone, so a job names no object
-- or field of a scope its claimants may not read: each object whose record kind in the data dictionary, named
-- <source>_<object>, has a field for a name, an email address or a phone number. A name two sources share stands for
-- neither. Each is {source, object, key, fields}, fields giving each of those fields' names in the source.
create or replace function okb_private.match_objects(p_scope uuid) returns jsonb
language sql stable security definer set search_path=pg_catalog as $$
 select coalesce(jsonb_agg(jsonb_build_object('source', x.source, 'object', x.object, 'key', x.key, 'fields', x.fields) order by x.source, x.object), '[]'::jsonb)
 from (
  select s.source, o->>'name' as object, o->>'key' as key,
   (select jsonb_object_agg(r.role, r.field) from (
     select distinct on (v.role) v.role, coalesce(f.field, f.column_name) as field
     from okb_private.dictionary_fields(s.scope_id,
       lower(btrim(regexp_replace(regexp_replace(regexp_replace(s.source||'_'||(o->>'name'),'([A-Z]+)([A-Z][a-z])','\1_\2','g'),'([a-z0-9])([A-Z])','\1_\2','g'),'[^A-Za-z0-9]+','_','g'),'_'))) f
     cross join lateral (select case
       when lower(coalesce(f.term,'')||' '||f.column_name) ~ '(^|[^a-z])e[-_ ]?mail' then 'email'
       when lower(coalesce(f.term,'')||' '||f.column_name) ~ '(^|[^a-z])(phone|mobile|telephone)([^a-z]|$)' then 'phone'
       when lower(f.column_name) ~ '^(full_|display_|contact_|customer_|supplier_|person_)?name$'
         or lower(coalesce(f.term,'')) ~ '^(full |display |contact |customer |supplier |person )?name$' then 'name' end as role) v
     where v.role is not null order by v.role, f.column_name) r) as fields
  from okb_private.sources() s
  cross join lateral jsonb_array_elements(case when jsonb_typeof(s.detail->'objects')='array' then s.detail->'objects' else '[]'::jsonb end) o
  where s.scope_id=p_scope and coalesce(o->>'name','')<>'' and coalesce(o->>'key','')<>''
   and okb_private.source_of(s.source) is not null) x
 where x.fields is not null
$$;

-- Queues a match job by itself when Data mapper finishes the terms of an object the match job compares, so long as
-- there is another object in the same scope to compare it with. A match across scopes is queued by a person. One match
-- job queued this way waits at a time in a scope: a later one takes the waiting job's place, with the objects as they
-- are now. While one runs, it compares the objects as they were when it was queued, so another waits after it.
create or replace function okb_private.queue_match(j okb_private.job) returns uuid
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare objs jsonb:=okb_private.match_objects(j.scope_id); code text; id uuid; p jsonb;
begin
 if jsonb_array_length(objs)<2 or not exists (select 1 from jsonb_array_elements(objs) o where o->>'source'=j.payload->>'source'
   and (j.payload->>'object' is null or o->>'object'=j.payload->>'object')) then
  return null;
 end if;
 select s.code into code from okb.scope s where s.scope_id=j.scope_id;
 p:=jsonb_build_object('source', j.payload->>'source', 'objects', objs, 'after', j.job_id);
 select x.job_id into id from okb_private.job x where x.dedupe_key in ('match:'||code, 'match:'||code||':next') and x.state='waiting'
 order by x.created_at limit 1 for update;
 if id is not null then
  update okb_private.job set payload=p where job_id=id;
  return id;
 end if;
 return okb_private.enqueue_job('device', 'match', code, p, 6, case when exists (select 1 from okb_private.job x
  where x.dedupe_key='match:'||code and x.state='claimed') then 'match:'||code||':next' else 'match:'||code end);
end $$;

revoke all on function okb_private.dictionary_fields(uuid,text), okb_private.match_objects(uuid), okb_private.queue_match(okb_private.job)
 from public, anon, authenticated;

-- The label Data mapper gave a source key: from its latest row, ended or not, or else from the latest match_judge or
-- review job that names it. Null when neither gives one.
create or replace function okb_private.key_label(k jsonb) returns text
language sql stable security definer set search_path=pg_catalog as $$
 select coalesce(
  (select m.label from okb_private.same_as m where m.source=k->>'source' and m.object=k->>'object' and m.key=k->>'key' and m.label is not null
   order by m.saved_at desc limit 1),
  (select nullif(btrim(p->v.side->>'label'),'') from okb_private.job j
   cross join lateral jsonb_array_elements(case when jsonb_typeof(j.payload->(case j.kind when 'review' then 'items' else 'pairs' end))='array'
    then j.payload->(case j.kind when 'review' then 'items' else 'pairs' end) else '[]'::jsonb end) p
   cross join (values ('a'), ('b')) v(side)
   where j.kind in ('match_judge','review') and jsonb_typeof(p->v.side)='object' and lower(btrim(p->v.side->>'source'))=k->>'source'
    and btrim(p->v.side->>'object')=k->>'object' and p->v.side->>'key'=k->>'key' and nullif(btrim(p->v.side->>'label'),'') is not null
   order by j.created_at desc limit 1))
$$;

-- Puts the key k in the entity p_entity: ends its live row, if it has one, and adds a row for it in p_entity, saved by
-- p_by, confirmed by p_confirmed, with the confidence and the reason. A key already in the entity is left as it is
-- unless p_replace. Returns whether it added a row.
create or replace function okb_private.join_entity(k jsonb, p_entity uuid, p_confidence numeric, p_reason jsonb, p_by uuid,
 p_confirmed uuid, p_replace boolean default false) returns boolean
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare r okb_private.same_as; s jsonb;
begin
 s:=okb_private.source_of(k->>'source');
 if s is null then raise exception 'No source is named %', k->>'source' using errcode='22023'; end if;
 r:=okb_private.same_as_row(k);
 if r.same_as_id is not null and r.entity_id=p_entity and not p_replace then return false; end if;
 if r.same_as_id is not null then
  update okb_private.same_as set ended_at=clock_timestamp(), ended_by=p_by where same_as_id=r.same_as_id;
 end if;
 insert into okb_private.same_as(scope_id, source, object, key, entity_id, label, match_values, confidence, reason, saved_by, confirmed_by)
 values ((s->>'scope_id')::uuid, k->>'source', k->>'object', k->>'key', p_entity, coalesce(nullif(btrim(k->>'label'),''), r.label, okb_private.key_label(k)),
  coalesce(nullif(array(select lower(btrim(v)) from jsonb_array_elements_text(case when jsonb_typeof(k->'values')='array' then k->'values' else '[]'::jsonb end) v
   where btrim(v)<>'' limit 20), '{}'), r.match_values, '{}'), p_confidence, p_reason, p_by, p_confirmed);
 return true;
end $$;

-- A person's "Not the same" or "Same as…", in their name. p_same false splits the two keys: the pair is banned from
-- matching again, and b leaves a's entity for one of its own. p_same true lifts any ban on the pair and puts b in a's
-- entity. Each keeps the earlier rows. The person must be able to change files in both sources' scopes.
create or replace function okb.okb_confirm_match(p_a jsonb, p_b jsonb, p_same boolean, p_reason text) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare a okb.actor; ka jsonb; kb jsonb; ra okb_private.same_as; rb okb_private.same_as; mine text[]; lo jsonb; hi jsonb; e uuid;
 why jsonb;
begin
 a:=okb_private.current_actor();
 if p_same is null then raise exception 'Say whether the two are the same' using errcode='22023'; end if;
 if length(btrim(coalesce(p_reason,''))) not between 1 and 2000 then raise exception 'Give the reason, in 1 to 2000 characters' using errcode='22023'; end if;
 ka:=okb_private.source_key(p_a); kb:=okb_private.source_key(p_b);
 if ka=kb then raise exception 'Name two different records' using errcode='22023'; end if;
 mine:=okb_private.embedding_buckets();
 if not coalesce((okb_private.source_of(ka->>'source')->>'scope')=any(mine), false)
    or not coalesce((okb_private.source_of(kb->>'source')->>'scope')=any(mine), false) then
  return okb_private.log_refusal('okb_confirm_match', 'Refused: you may change matches only between sources in scopes where you may change files', null, null, null);
 end if;
 if (ka->>'source', ka->>'object', ka->>'key') < (kb->>'source', kb->>'object', kb->>'key') then lo:=ka; hi:=kb; else lo:=kb; hi:=ka; end if;
 ra:=okb_private.same_as_row(ka); rb:=okb_private.same_as_row(kb);
 why:=jsonb_build_object('rule', case when p_same then 'person' else 'split' end, 'by', a.display_name, 'text', btrim(p_reason));
 if p_same then
  update okb_private.not_same set lifted_at=clock_timestamp(), lifted_by=a.actor_id
  where lifted_at is null and (a_source, a_object, a_key, b_source, b_object, b_key)=(lo->>'source', lo->>'object', lo->>'key', hi->>'source', hi->>'object', hi->>'key');
  e:=coalesce(ra.entity_id, rb.entity_id, gen_random_uuid());
  -- A key that carries a split, left on its own before, takes the person's reason too.
  if ra.same_as_id is null or ra.reason->>'rule'='split' then perform okb_private.join_entity(ka, e, 1, why, a.actor_id, a.actor_id, true); end if;
  perform okb_private.join_entity(kb, e, 1, why, a.actor_id, a.actor_id, true);
 else
  insert into okb_private.not_same(a_source, a_object, a_key, b_source, b_object, b_key, split_by, reason)
  values (lo->>'source', lo->>'object', lo->>'key', hi->>'source', hi->>'object', hi->>'key', a.actor_id, btrim(p_reason))
  on conflict (a_source, a_object, a_key, b_source, b_object, b_key) where lifted_at is null do nothing;
  if ra.same_as_id is not null and rb.same_as_id is not null and ra.entity_id=rb.entity_id then
   perform okb_private.join_entity(kb, gen_random_uuid(), 1, why, a.actor_id, a.actor_id, true);
   -- A key left on its own in the entity keeps no match reason: it carries the split instead.
   if (select count(*) from okb_private.same_as r where r.entity_id=ra.entity_id and r.ended_at is null)=1 then
    select r.* into rb from okb_private.same_as r where r.entity_id=ra.entity_id and r.ended_at is null;
    perform okb_private.join_entity(jsonb_build_object('source', rb.source, 'object', rb.object, 'key', rb.key), ra.entity_id, 1, why, a.actor_id, a.actor_id, true);
   end if;
  end if;
 end if;
 return jsonb_build_object('same', p_same, 'a', okb_private.same_as_json(okb_private.same_as_row(ka)),
  'b', okb_private.same_as_json(okb_private.same_as_row(kb)));
end $$;

-- Ends the live matches of one source's keys in one scope, kept as ended rows. A key each ending leaves alone in its
-- entity keeps no match reason: it carries the ending instead, as a key a split leaves alone carries the split.
create or replace function okb_private.end_matches_of(p_scope uuid, p_source text, p_by uuid) returns integer
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare n integer; ents uuid[]; r okb_private.same_as;
begin
 with ended as (update okb_private.same_as m set ended_at=clock_timestamp(), ended_by=p_by
  where m.scope_id=p_scope and m.source=p_source and m.ended_at is null returning m.entity_id)
 select count(*), array_agg(distinct entity_id) into n, ents from ended;
 for r in select x.* from okb_private.same_as x where x.entity_id=any(coalesce(ents, '{}')) and x.ended_at is null
   and (select count(*) from okb_private.same_as y where y.entity_id=x.entity_id and y.ended_at is null)=1 loop
  update okb_private.same_as set ended_at=clock_timestamp(), ended_by=p_by where same_as_id=r.same_as_id;
  insert into okb_private.same_as(scope_id, source, object, key, entity_id, label, match_values, confidence, reason, saved_by, confirmed_by)
  values (r.scope_id, r.source, r.object, r.key, r.entity_id, r.label, r.match_values, 1,
   jsonb_build_object('rule', 'ended', 'source', p_source), coalesce(p_by, r.saved_by), r.confirmed_by);
 end loop;
 return n;
end $$;

-- A source record deleted ends the matches of its keys, whether or not a source of that name is left, so a later source
-- with the name never takes them over.
create or replace function okb_private.end_source_matches() returns trigger
language plpgsql security definer set search_path=pg_catalog as $$
declare who uuid; name text;
begin
 if old.deleted_at is not null or new.deleted_at is null or new.kind<>'model' then return null; end if;
 select coalesce(nullif(lower(btrim(v.payload->'properties'->>'name')),''), lower(btrim(substr(v.title, 9)))) into name
 from okb.record_version v where v.record_id=new.record_id order by v.change_no desc limit 1;
 if name is null or not exists (select 1 from okb.record_version v where v.record_id=new.record_id and v.title like 'Source: %') then return null; end if;
 begin who:=(okb_private.current_actor()).actor_id; exception when others then who:=null; end;
 perform okb_private.end_matches_of(new.scope_id, name, who);
 return null;
end $$;

-- A deletion empties a record's versions before it marks the record deleted, so the source's name is read from its
-- latest version as that is emptied.
create or replace function okb_private.end_source_matches_emptied() returns trigger
language plpgsql security definer set search_path=pg_catalog as $$
declare who uuid; sid uuid;
begin
 if old.title not like 'Source: %' or new.title=old.title
    or old.change_no<>(select max(v.change_no) from okb.record_version v where v.record_id=old.record_id) then return null; end if;
 select r.scope_id into sid from okb.record r join okb.scope s on s.scope_id=r.scope_id
 where r.record_id=old.record_id and r.kind='model' and (s.code='systems' or s.code like 'systems\_%');
 if sid is null then return null; end if;
 begin who:=(okb_private.current_actor()).actor_id; exception when others then who:=null; end;
 perform okb_private.end_matches_of(sid, coalesce(nullif(lower(btrim(old.payload->'properties'->>'name')),''), lower(btrim(substr(old.title, 9)))), who);
 return null;
end $$;

revoke all on function okb_private.key_label(jsonb), okb_private.end_source_matches(), okb_private.end_matches_of(uuid,text,uuid), okb_private.end_source_matches_emptied() from public, anon, authenticated;

-- Once: the matches of each source no longer there are ended, as a deletion now ends them. A source in a scope that is
-- switched off is still there, so its matches stay.
select okb_private.end_matches_of(m.scope_id, m.source, null)
from (select distinct scope_id, source from okb_private.same_as where ended_at is null) m
where not exists (select 1 from okb.record r
 cross join lateral (select v.title, v.payload from okb.record_version v where v.record_id=r.record_id order by v.change_no desc limit 1) l
 where r.scope_id=m.scope_id and r.kind='model' and r.deleted_at is null and l.title like 'Source: %'
  and coalesce(nullif(lower(btrim(l.payload->'properties'->>'name')),''), lower(btrim(substr(l.title, 9))))=m.source);
grant execute on function okb_private.end_source_matches(), okb_private.end_source_matches_emptied() to okb_owner;
set role okb_owner;
create or replace trigger source_matches_deleted after update of deleted_at on okb.record
 for each row execute function okb_private.end_source_matches();
create or replace trigger source_matches_emptied after update of title on okb.record_version
 for each row execute function okb_private.end_source_matches_emptied();
reset role;

-- Everything OKB holds about one entity, within the person's grants: its keys, each with its source, confidence and
-- reason, and the latest version of each record the person reads whose properties.source_keys name one of them.
create or replace function okb.okb_get_entity(p_entity uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog as $$
declare keys jsonb; names jsonb;
begin
 perform okb_private.read_actor();
 if p_entity is null then raise exception 'Name the entity' using errcode='22023'; end if;
 keys:=okb_private.entity_keys(p_entity);
 if jsonb_array_length(keys)=0 then
  return okb_private.log_refusal('okb_get_entity', 'Refused: no entity by that id is in a scope you may read', null, null, null);
 end if;
 select coalesce(jsonb_agg(k->>'source'||'/'||(k->>'object')||'/'||(k->>'key')), '[]'::jsonb) into names from jsonb_array_elements(keys) k;
 return jsonb_build_object('entity', p_entity, 'keys', keys,
  'sources', (select coalesce(jsonb_agg(distinct okb_private.source_json(s.source, s.scope, s.record_id, s.detail)), '[]'::jsonb)
   from okb_private.sources() s where s.source in (select k->>'source' from jsonb_array_elements(keys) k)
    and s.scope=any(array(select okb_storage.usable_buckets('read')))),
  'records', coalesce((select jsonb_agg(jsonb_build_object('record_id', v.record_id, 'title', v.title, 'kind', r.kind,
    'scope_name', okb_private.scope_name(r.scope_id), 'recorded_at', v.recorded_at) order by v.recorded_at desc)
   from okb.record_version v join okb.record r on r.record_id=v.record_id
   where v.payload->'properties' ? 'source_keys' and (v.payload->'properties'->'source_keys') ?| array(select jsonb_array_elements_text(names))
    and r.deleted_at is null and v.change_no=(select max(x.change_no) from okb.record_version x where x.record_id=v.record_id)
    and okb_private.can_read_record(r.record_id)), '[]'::jsonb));
end $$;

-- What Data mapper saved in its latest runs, from the result of each propose_terms job done in the last 30 days in the
-- scopes the person reads, and how many items wait for a person, by kind, in the review jobs that wait. matched is when
-- matching last ran, with how many pairs it joined, and match_waiting whether a match job waits for a computer.
create or replace function okb.okb_source_report() returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare readable text[];
begin
 perform okb_private.read_actor();
 readable:=array(select okb_storage.usable_buckets('read'));
 return jsonb_build_object(
  'runs', coalesce((select jsonb_agg(x.r order by x.at desc) from (select j.finished_at at, (j.result->'report')||jsonb_build_object('finished_at', j.finished_at) r
   from okb_private.job j join okb.scope s on s.scope_id=j.scope_id
   where j.kind='propose_terms' and j.state='done' and j.result ? 'report' and j.finished_at>clock_timestamp()-interval '30 days' and s.code=any(readable)
   order by j.finished_at desc limit 5) x), '[]'::jsonb),
  'waiting', coalesce((select jsonb_object_agg(k, n) from (select coalesce(i->>'kind','item') k, count(*) n
   from okb_private.job j join okb.scope s on s.scope_id=j.scope_id
   cross join lateral jsonb_array_elements(case when jsonb_typeof(j.payload->'items')='array' then j.payload->'items' else '[]'::jsonb end) i
   where j.kind='review' and j.state in ('waiting','claimed') and s.code=any(readable) group by 1) w), '{}'::jsonb),
  'matched', (select jsonb_build_object('finished_at', j.finished_at, 'saved', coalesce((j.result->>'saved')::numeric, 0))
   from okb_private.job j join okb.scope s on s.scope_id=j.scope_id
   where j.kind='match' and j.state='done' and s.code=any(readable) order by j.finished_at desc limit 1),
  'match_waiting', exists (select 1 from okb_private.job j join okb.scope s on s.scope_id=j.scope_id
   where j.kind='match' and j.state in ('waiting','claimed') and s.code=any(readable)));
end $$;

notify pgrst, 'reload schema';

-- The schedule, as schedule.sql sets it: every 15 minutes a hosted pull for each source switched on, which queues none
-- while every source is off, and each Sunday at 3am a drift job for each source's objects.
select cron.schedule('okb-sources', '*/15 * * * *', 'select okb_private.sources_dispatch()');
select cron.schedule('okb-drift', '0 3 * * 0', 'select okb_private.drift_dispatch()');

-- Data mapper, and its grants in the reference scope and each systems_<name> scope, once OKB has its first administrator.
do $$
begin
 if exists (select 1 from okb.actor where actor_kind='human' and authority_class='administrator' and enabled)
    and exists (select 1 from okb.scope where code='reference') then
  perform okb_private.data_mapper_grant();
  perform okb_private.data_mapper_grant_in(s.scope_id) from okb.scope s where s.code like 'systems\_%' and s.enabled;
 end if;
end $$;

insert into okb_private.schema_upgrade(id) values ('0028-sources') on conflict (id) do nothing;
