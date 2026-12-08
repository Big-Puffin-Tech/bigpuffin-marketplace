-- 0037-extract-jobs
-- base: new
-- Queues an extract device job for each file that waits for its text, so bigpuffin work reads it on the computer of a
-- person who may change files in its scope, before file search's hosted worker. Needs file search's upgrade
-- 0011-text-on-the-device. An email's item now waits for its attachments' text 30 minutes past worker_wait(), since the
-- worker reads an attachment no computer read only after that wait. The same text is in setup.sql. Safe to run twice.
-- Run as the postgres login.

-- A file that waits for its text gets an extract job, for the computer of a person who may change files in its scope,
-- as an extracted file gets an embed job. It needs file search's upgrade 0011-text-on-the-device; without it, no job is
-- added and the hosted worker reads the file as before. Once the file has waited worker_wait(), the job moves to the
-- hosted lane, where it is closed, since file search's own worker then reads the file.
insert into okb_private.job_settings(kind) values ('extract') on conflict (kind) do nothing;

-- Adds the extract job of a file version that waits for its text. A job that cannot be added never stops file search:
-- the file waits for the worker as before, and a warning names the reason.
create or replace function okb_private.file_read_jobs() returns trigger
language plpgsql security definer set search_path=pg_catalog as $$
begin
 if tg_op='UPDATE' and old.state='waiting' then return new; end if;
 if new.object_id is null or not exists (select 1 from okb.scope s where s.code=new.bucket_id)
  or to_regprocedure('file_search.claim_text_for_device(uuid,text[],integer,uuid)') is null then return new; end if;
 begin
  perform okb_private.enqueue_job('device', 'extract', new.bucket_id,
   jsonb_build_object('file', new.object_id, 'name', new.name, 'version', new.version_id), 4, 'extract:'||new.object_id, false,
   file_search.worker_wait());
 exception when others then
  raise warning 'OKB added no extract job for the file %: %', new.name, sqlerrm;
 end;
 return new;
end $$;
revoke all on function okb_private.file_read_jobs() from public, anon, authenticated;
do $$
begin
 if to_regclass('file_search.file_version') is not null then
  create or replace trigger file_read_jobs after insert or update of state on file_search.file_version
   for each row when (new.state='waiting') execute function okb_private.file_read_jobs();
 end if;
end $$;

-- Closes each extract job no computer holds once its file no longer waits for its text, or once it has moved to the
-- hosted lane, where file search's own worker reads the file. Returns how many it closed.
create or replace function okb_private.close_extract_jobs() returns integer
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare n integer;
begin
 if to_regclass('file_search.file_version') is null then return 0; end if;
 update okb_private.job j set state='done', finished_at=clock_timestamp(),
  result=jsonb_build_object('closed_by', 'okb', 'reason', case when j.lane='hosted' then 'File search''s hosted worker reads the file'
   else 'The file no longer waits for its text' end)
 where j.kind='extract' and (j.state='waiting' or (j.state='claimed' and not okb_private.job_claim_holds(j.claimed_at)))
  and (j.lane='hosted' or not exists (select 1 from file_search.file_version v
   where v.object_id=(j.payload->>'file')::uuid and v.state='waiting' and v.attempts<5));
 get diagnostics n=row_count;
 return n;
end $$;
revoke all on function okb_private.close_extract_jobs() from public, anon, authenticated;

create or replace function okb_private.jobs_dispatch() returns integer
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare address text; secret text; k record; called integer:=0;
begin
 update okb_private.job set lane='hosted', state='waiting'
 where lane='device' and fallback_after is not null and created_at+fallback_after<clock_timestamp() and attempts<5
  and (state='waiting' or (state='claimed' and not okb_private.job_claim_holds(claimed_at)));
 update okb_private.job set state='failed', finished_at=clock_timestamp(), error=coalesce(error, 'No answer after five attempts')
 where state='claimed' and attempts>=5 and not okb_private.job_claim_holds(claimed_at);
 perform okb_private.close_extract_jobs();
 perform okb_private.close_embed_jobs();
 perform okb_private.close_connections_jobs();
 perform okb_private.end_lapsed_claims();
 perform okb_private.release_items();
 for k in select s.kind, s.hosted_function from okb_private.job_settings s
  where s.hosted_on and s.hosted_function is not null
   and exists (select 1 from okb_private.job j where j.lane='hosted' and j.kind=s.kind and j.state='waiting')
  order by s.kind loop
  if address is null then
   select decrypted_secret into address from vault.decrypted_secrets where name='file_search_project_url';
   select decrypted_secret into secret from vault.decrypted_secrets where name='okb_jobs_secret';
   if address is null or secret is null then
    raise exception 'The project address or the jobs secret is missing from Vault: run schedule.sql' using errcode='55000';
   end if;
  end if;
  perform net.http_post(url:=address||'/functions/v1/'||k.hosted_function, body:=jsonb_build_object('kind', k.kind),
   headers:=jsonb_build_object('Content-Type','application/json','Authorization','Bearer '||secret), timeout_milliseconds:=150000);
  called:=called+1;
 end loop;
 return called;
end $$;
revoke all on function okb_private.jobs_dispatch() from public, anon, authenticated;

-- Releases each item that has waited 30 minutes past file search's worker_wait() for its attachments' text, since a
-- file waits that long for a person's computer before the hosted worker reads it, and queues triage for those not
-- history. Each attachment still being read is marked skipped, as reading, in place of its path.
-- Moves each triage job no one has claimed to the hosted lane while the business keeps its Anthropic API key, and to a
-- session while it does not. Returns how many items it released.
create or replace function okb_private.release_items() returns integer
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare n integer; ready jsonb; s record; want text:=case when okb_private.graph_reader_on() then 'hosted' else 'session' end;
begin
 with released as (
  update okb_private.new_item i set released_at=now(),
   attachments=coalesce((select jsonb_agg(case when e ? 'path' and not exists (select 1 from file_search.file_version v
     where v.bucket_id=c.code and v.name=e->>'path' and v.state in ('extracted','no_text','unsupported','failed'))
    then (e-'path')||jsonb_build_object('skipped', 'reading') else e end order by x.at)
    from jsonb_array_elements(i.attachments) with ordinality x(e, at)), '[]'::jsonb)
  from okb.scope c where c.scope_id=i.scope_id and i.released_at is null
   and i.copied_at<now()-interval '30 minutes'-file_search.worker_wait()
  returning i.item_id, i.scope_id, i.history, i.triage),
 counted as (select count(*) as n from released),
 by_scope as (select r.scope_id, jsonb_agg(r.item_id order by r.item_id) as items from released r
  where not r.history and r.triage is null group by r.scope_id)
 select c.n, coalesce((select jsonb_object_agg(b.scope_id, b.items) from by_scope b), '{}'::jsonb) into n, ready from counted c;
 for s in select key, value from jsonb_each(ready) loop
  perform okb_private.queue_triage(s.key::uuid, array(select jsonb_array_elements_text(s.value)::uuid));
 end loop;
 update okb_private.job set lane=want where kind='triage' and state='waiting' and lane<>want;
 return n;
end $$;
revoke all on function okb_private.release_items() from public, anon, authenticated;

-- Each file already waiting for its text gets its extract job, waiting worker_wait() from now.
do $$
begin
 if to_regclass('file_search.file_version') is not null
  and to_regprocedure('file_search.claim_text_for_device(uuid,text[],integer,uuid)') is not null then
  perform okb_private.enqueue_job('device', 'extract', v.bucket_id,
   jsonb_build_object('file', v.object_id, 'name', v.name, 'version', v.version_id), 4, 'extract:'||v.object_id, false,
   file_search.worker_wait())
  from file_search.file_version v
  where v.state='waiting' and v.attempts<5 and v.object_id is not null and exists (select 1 from okb.scope s where s.code=v.bucket_id);
 end if;
end $$;

insert into okb_private.schema_upgrade(id) values ('0037-extract-jobs') on conflict (id) do nothing;
