-- 0020-client-master-data
-- base: d4bf6f9
-- Master lists each business defines: a customer, supplier or product list that ties together the records its systems
-- hold under different codes. A proposal is a model record, saved with okb_propose_master, with one node per field and
-- one per system it is loaded from. Once an administrator's decision approves a version of it, okb_master_apply makes or
-- changes its table in okb_master, adding tables and columns only, and marking a field the approved version drops as
-- retired, with its data kept. okb_find_master_rows, okb_get_master_row and okb_save_master_row read and change rows
-- under the grants of the table's scope, each change kept as a version with who made it. A load, started from the agent
-- and run by Big Puffin's connector, reads each system page by page and gives each page to okb_master_merge, which links
-- each record that matches a row by its ID or its email exactly and raises one task for each other match or
-- disagreement. okb_master_schedule keeps a table's schedule, and okb_private.master_loads_due, run each hour by pg_cron,
-- raises the task that says a load is due. The same text is in setup.sql. Safe to run twice. Run as the postgres login.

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

insert into okb_private.schema_upgrade(id) values ('0020-client-master-data') on conflict (id) do nothing;
