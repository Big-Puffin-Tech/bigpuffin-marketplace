-- 0038-bounded-job-sweep
-- base: new
-- jobs_dispatch runs every minute and closes each extract, embed and connections job whose file has nothing left to do.
-- Each closer checked every open job of its kind against every waiting part and sentence in one statement, which the
-- planner ran as a scan and sort of the whole backlog: about 550 MB read and 7 seconds a minute for a project with two
-- million sentences waiting, to close none. Each closer now checks at most 500 open jobs a call, those checked longest
-- ago first, by swept_at, and looks up each job's file through the indexes alone, stopping at the first part that still
-- waits: each part's chunk and version are looked up one part at a time, so a file with many parts waiting is never read
-- whole. A job that waits on its file keeps its place, and is checked again once the others have been. A hosted extract
-- job, and every connections job while connections are on, close at once, as before, with no lookup. Each closer runs
-- with enable_seqscan off. The planner plans each job's lookup once for any file, and where a few files hold most of the
-- waiting sentences it can choose to scan the table and stop at the first match: that is quick for those files and reads
-- the whole table for every other job's file. Apply file
-- search's upgrade 0012-sweep-indexes first: it adds the indexes that find a file's waiting parts and sentences. The
-- same text is in setup.sql. Safe to run twice. Run as the postgres login.

alter table okb_private.job add column if not exists swept_at timestamptz;
create index if not exists job_sweep on okb_private.job(kind, swept_at nulls first, created_at) where state in ('waiting','claimed');

-- Closes each extract job no computer holds once its file no longer waits for its text, or once it has moved to the
-- hosted lane, where file search's own worker reads the file. Checks at most 500 jobs in the device lane a call. Returns
-- how many it closed.
create or replace function okb_private.close_extract_jobs() returns integer
language plpgsql volatile security definer set search_path=pg_catalog set enable_seqscan=off as $$
declare n integer; m integer;
begin
 if to_regclass('file_search.file_version') is null then return 0; end if;
 update okb_private.job j set state='done', finished_at=clock_timestamp(),
  result=jsonb_build_object('closed_by', 'okb', 'reason', 'File search''s hosted worker reads the file')
 where j.kind='extract' and j.lane='hosted' and (j.state='waiting' or (j.state='claimed' and not okb_private.job_claim_holds(j.claimed_at)));
 get diagnostics n=row_count;
 with batch as materialized (
  select j.job_id, (j.payload->>'file')::uuid as file from okb_private.job j
  where j.kind='extract' and j.state in ('waiting','claimed') and (j.state='waiting' or not okb_private.job_claim_holds(j.claimed_at))
  order by j.swept_at nulls first, j.created_at limit 500 for update skip locked),
 judged as materialized (
  select b.job_id, (select 1 from file_search.file_version v
    where v.object_id=b.file and v.state='waiting' and v.attempts<5 limit 1) is null as finished
  from batch b),
 swept as (
  update okb_private.job j set swept_at=clock_timestamp(),
   state=case when g.finished then 'done' else j.state end,
   finished_at=case when g.finished then clock_timestamp() else j.finished_at end,
   result=case when g.finished then jsonb_build_object('closed_by', 'okb', 'reason', 'The file no longer waits for its text') else j.result end
  from judged g where j.job_id=g.job_id
  returning g.finished)
 select count(*) filter (where finished) into m from swept;
 return n+m;
end $$;
revoke all on function okb_private.close_extract_jobs() from public, anon, authenticated;

-- Closes each embed job that no computer holds once nothing of its file waits for a vector: file search's worker made
-- them, or the file was replaced. Checks at most 500 jobs a call. Returns how many it closed.
create or replace function okb_private.close_embed_jobs() returns integer
language plpgsql volatile security definer set search_path=pg_catalog set enable_seqscan=off as $$
declare n integer;
begin
 if to_regclass('file_search.chunk_sentence') is null then return 0; end if;
 with batch as materialized (
  select j.job_id, (j.payload->>'file')::uuid as file from okb_private.job j
  where j.kind='embed' and j.state in ('waiting','claimed') and (j.state='waiting' or not okb_private.job_claim_holds(j.claimed_at))
  order by j.swept_at nulls first, j.created_at limit 500 for update skip locked),
 judged as materialized (
  select b.job_id,
   (select 1 from file_search.chunk c where c.object_id=b.file and c.state='waiting' and c.attempts<5
     and (select v.state from file_search.file_version v where v.version_id=c.version_id) not in ('retired','purged') limit 1) is null
   and (select 1 from file_search.chunk_sentence w where w.object_id=b.file and w.state='waiting' and w.attempts<5
     and (select c.state not in ('waiting','embedded') or v.state in ('retired','purged') from file_search.chunk c
      join file_search.file_version v on v.version_id=c.version_id where c.chunk_id=w.chunk_id) is false limit 1) is null as finished
  from batch b),
 swept as (
  update okb_private.job j set swept_at=clock_timestamp(),
   state=case when g.finished then 'done' else j.state end,
   finished_at=case when g.finished then clock_timestamp() else j.finished_at end,
   result=case when g.finished then jsonb_build_object('closed_by', 'okb', 'reason', 'Nothing of the file waits for a vector') else j.result end
  from judged g where j.job_id=g.job_id
  returning g.finished)
 select count(*) filter (where finished) into n from swept;
 return n;
end $$;
revoke all on function okb_private.close_embed_jobs() from public, anon, authenticated;

-- Closes each connections job no session holds once connections are on, since OKB then reads the file itself, or
-- once no part of its file waits to be read. Checks at most 500 jobs a call while connections are off. Returns how many
-- it closed.
create or replace function okb_private.close_connections_jobs() returns integer
language plpgsql volatile security definer set search_path=pg_catalog set enable_seqscan=off as $$
declare n integer;
begin
 if to_regclass('file_search.chunk_extraction') is null or to_regclass('file_search.chunk_extraction_attempt') is null then return 0; end if;
 if okb_private.graph_reader_on() then
  update okb_private.job j set state='done', finished_at=clock_timestamp(),
   result=jsonb_build_object('closed_by', 'okb', 'reason', 'Connections are on, so OKB reads the file itself')
  where j.kind='connections' and j.lane='session'
   and (j.state='waiting' or (j.state='claimed' and not okb_private.job_claim_holds(j.claimed_at)));
  get diagnostics n=row_count;
  return n;
 end if;
 with batch as materialized (
  select j.job_id, (j.payload->>'file')::uuid as file from okb_private.job j
  where j.kind='connections' and j.lane='session' and j.state in ('waiting','claimed')
   and (j.state='waiting' or not okb_private.job_claim_holds(j.claimed_at))
  order by j.swept_at nulls first, j.created_at limit 500 for update skip locked),
 judged as materialized (
  select b.job_id, (select 1 from file_search.file_version v join file_search.chunk c on c.version_id=v.version_id
    where v.object_id=b.file and v.state='extracted'
     and not exists (select 1 from file_search.chunk_extraction x where x.chunk_id=c.chunk_id)
     and not exists (select 1 from file_search.chunk_extraction_attempt t where t.chunk_id=c.chunk_id and t.state='failed')
    limit 1) is null as finished
  from batch b),
 swept as (
  update okb_private.job j set swept_at=clock_timestamp(),
   state=case when g.finished then 'done' else j.state end,
   finished_at=case when g.finished then clock_timestamp() else j.finished_at end,
   result=case when g.finished then jsonb_build_object('closed_by', 'okb', 'reason', 'No part of the file waits to be read') else j.result end
  from judged g where j.job_id=g.job_id
  returning g.finished)
 select count(*) filter (where finished) into n from swept;
 return n;
end $$;
revoke all on function okb_private.close_connections_jobs() from public, anon, authenticated;

insert into okb_private.schema_upgrade(id) values ('0038-bounded-job-sweep') on conflict (id) do nothing;
