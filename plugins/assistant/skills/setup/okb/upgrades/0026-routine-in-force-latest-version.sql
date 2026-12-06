-- 0026-routine-in-force-latest-version
-- base: 03b08e4
-- A saved routine is in force at once. okb_routine_in_force names the model's latest version for each routine, with
-- approval null, newer_versions 0, and saved_by, saved_by_name and saved_on, for a model whose version holds a routine or a step. The earlier function, which names the version
-- a made approval supports, stays as okb_approved_version, which okb_master_apply reads, so a master table is still made
-- only from a version an administrator approved. The same text is in setup.sql. Safe to run twice. Run as the postgres login.

grant create on schema okb to okb_reader;
set role okb_reader;
-- The version of each routine of the model p_model that a made approval supports, which a master table is made from, or the one p_routine names by its id, its name, or both, in any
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
create or replace function okb.okb_approved_version(p_model uuid, p_routine text default null) returns jsonb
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
revoke all on function okb.okb_approved_version(uuid,text) from public, anon;
grant execute on function okb.okb_approved_version(uuid,text) to authenticated;
grant create on schema okb to okb_reader;
set role okb_reader;
-- Each routine of the model p_model that is in force, or the one p_routine names by its id, its name, or both, in any
-- case. A saved routine is in force at once: the version in force of every routine is the model's latest version, with
-- approval null and newer_versions 0, and saved_by and saved_on name who saved it and when. A routine is a routine or
-- route_group node of the version; a version with neither is one routine, named by the version's title, when it holds a
-- step: a start, activity, end, dead_end or gap node. A model with no step, such as a glossary term, a data dictionary
-- entry, a master list proposal or a retired routine, is no routine. The answer is null when the actor may not read the model. It names each routine's version and the change_no okb_get_record takes as
-- p_cutoff to read it. A decision record changes nothing here; okb_approved_version reads the approvals a master table
-- is made from.
create or replace function okb.okb_routine_in_force(p_model uuid, p_routine text default null) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare m okb.record; latest okb.record_version; result jsonb;
begin
 perform okb_private.read_actor();
 select * into m from okb.record where record_id=p_model and kind='model' and deleted_at is null;
 if not found then return null; end if;
 select * into latest from okb.record_version where record_id=p_model order by change_no desc limit 1;
 if not found then return null; end if;
 with grouped as (
  select coalesce(n->'attributes'->>'reference','') ref,n->>'label' label,n->>'type' rtype,coalesce(n->'attributes'->>'plugin','') plugin
  from jsonb_array_elements(case when jsonb_typeof(latest.payload->'graph'->'nodes')='array' then latest.payload->'graph'->'nodes' else '[]'::jsonb end) n
  where n->>'type' in ('routine','route_group')),
 routines as (
  select g.*,btrim(case when g.ref='' then g.label else g.ref||' '||g.label end) rname from grouped g
  union all
  select '',latest.title,'model','',latest.title where not exists(select 1 from grouped)
   and exists(select 1 from jsonb_array_elements(case when jsonb_typeof(latest.payload->'graph'->'nodes')='array' then latest.payload->'graph'->'nodes' else '[]'::jsonb end) s
    where s->>'type' in ('start','activity','end','dead_end','gap'))),
 in_force as (
  select r.* from routines r
  where p_routine is null or lower(btrim(p_routine)) in (lower(r.rname),lower(r.ref),lower(r.label)))
 select jsonb_build_object('model_id',m.record_id,'scope_id',m.scope_id,'title',latest.title,
  'latest_version_id',latest.version_id,'latest_version_number',latest.version_number,
  'routines',coalesce(jsonb_agg(jsonb_build_object(
   'routine',jsonb_build_object('reference',f.ref,'name',f.label,'type',f.rtype,'plugin',f.plugin),
   'version_id',latest.version_id,'version_number',latest.version_number,'change_no',latest.change_no,'model_kind',latest.payload->>'model_kind',
   'approval',null,'newer_versions',0,
   'saved_by',latest.accountable_human_id,'saved_by_name',okb_private.actor_name(latest.accountable_human_id),'saved_on',latest.recorded_at)
   order by f.ref='',f.ref,lower(f.label)),'[]'::jsonb))
 into result from in_force f;
 return result;
end $$;
reset role;
revoke create on schema okb from okb_reader;
revoke all on function okb.okb_routine_in_force(uuid,text) from public, anon;
grant execute on function okb.okb_routine_in_force(uuid,text) to authenticated;
grant execute on function okb.okb_approved_version(uuid,text) to okb_owner;

set role okb_owner;
-- Makes or changes the master table of an approved proposal, as okb_owner, to match the version in force: the version
-- of the proposal that an administrator's decision approved, as okb_approved_version names it. It adds the table, its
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
 f:=okb.okb_approved_version(p_proposal);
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

notify pgrst, 'reload schema';

insert into okb_private.schema_upgrade(id) values ('0026-routine-in-force-latest-version') on conflict (id) do nothing;
