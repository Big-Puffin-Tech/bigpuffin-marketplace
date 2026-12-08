-- 0013-work-counts: file search upgrade
-- base: new
-- file_search.work_counts counts, for okb_work_status, the files waiting for their text, the parts and sentences
-- waiting for their vectors and the parts waiting for their connections, with what each did in the last hour, from
-- indexes that hold only the rows each counts, stopping at 100,000. A part keeps graph_read, true once
-- chunk_extraction holds it, which a trigger on chunk_extraction keeps, so the connections count reads the parts that
-- still wait, never every version. Each part already read is marked. The same text is in file-search.sql. Safe to run
-- twice. Run as postgres.
-- Building the indexes blocks writes to file_search.file_version, file_search.chunk, file_search.chunk_sentence and
-- file_search.chunk_extraction while they build.

alter table file_search.chunk add column if not exists graph_read boolean not null default false;
update file_search.chunk c set graph_read=true
where not c.graph_read and exists (select 1 from file_search.chunk_extraction x where x.chunk_id=c.chunk_id);

-- How much of file search's work waits, and how much was done in the last hour, in the buckets named, for
-- okb_work_status. Upgrade 0013-work-counts. Each count starts from an index that holds only the rows it counts, and
-- stops at 100,000, with at_least true when it stopped there, so a call takes as long as its capped counts, never a
-- read of the whole backlog. A part waits for its connections until chunk_extraction holds it: graph_read keeps that
-- on the part itself, so the count reads the parts that still wait through chunk_graph_waiting, in place of
-- graph_waiting's scan of every version.
create index if not exists file_version_work_waiting on file_search.file_version(bucket_id) include (claimed_at, claimed_by)
 where state='waiting' and attempts<5;
create index if not exists file_version_work_done on file_search.file_version(finished_at) include (bucket_id)
 where state in ('extracted','no_text','unsupported');
create index if not exists chunk_work_waiting on file_search.chunk(object_id) include (claimed_at, claimed_by)
 where state='waiting' and attempts<5 and not superseded and not withheld;
create index if not exists chunk_work_done on file_search.chunk(embedded_at) include (object_id) where state='embedded';
create index if not exists sentence_work_waiting on file_search.chunk_sentence(object_id) include (chunk_id, claimed_at, claimed_by)
 where state='waiting' and attempts<5;
create index if not exists sentence_work_done on file_search.chunk_sentence(embedded_at) include (object_id) where state='embedded';
create index if not exists chunk_graph_waiting on file_search.chunk(version_id) include (chunk_id)
 where not graph_read and not superseded and not withheld;
create index if not exists chunk_extraction_saved on file_search.chunk_extraction(saved_at) include (object_id);

-- The view of the parts a claim may take selects every column, so it is made again to hold graph_read, as a new build
-- holds it. Upgrade 0013-work-counts.
create or replace view file_search.claimable_chunk with (security_invoker=true) as
 select w.* from file_search.chunk w join file_search.file_version v on v.version_id=w.version_id
 where w.state='waiting' and not w.superseded and not w.withheld and v.state not in ('retired','purged') and w.attempts<5
  and (w.last_attempt_at is null or w.last_attempt_at<clock_timestamp()-interval '5 minutes')
  and (w.claimed_at is null or w.claimed_at<clock_timestamp()-interval '10 minutes')
  and coalesce(v.finished_at, '-infinity')<clock_timestamp()-file_search.worker_wait();
revoke all on file_search.claimable_chunk from public, anon, authenticated;

-- A part's graph_read follows chunk_extraction: true once its entities and relations are saved, false again while a
-- replacement takes them away.
create or replace function file_search.chunk_graph_read() returns trigger
language plpgsql set search_path=pg_catalog as $$
begin
 if tg_op='INSERT' then
  update file_search.chunk set graph_read=true where chunk_id=new.chunk_id and not graph_read;
 else
  update file_search.chunk set graph_read=false where chunk_id=old.chunk_id and graph_read;
 end if;
 return null;
end $$;
revoke all on function file_search.chunk_graph_read() from public, anon, authenticated;
drop trigger if exists chunk_graph_read on file_search.chunk_extraction;
create trigger chunk_graph_read after insert or delete on file_search.chunk_extraction
 for each row execute function file_search.chunk_graph_read();

-- What waits and what was done in the last hour, in p_buckets: files waiting for their text, parts and sentences
-- waiting for their vectors, and, in p_graph_buckets, parts of each file's latest content waiting for their
-- connections, none saved and none failed. Each waiting count gives the files it touches, and whether a computer
-- holds a claim on it now, as claimed_by_you for p_actor and claimed_by_others for anyone else. A count is a number
-- alone, never a file's name. A count of what was done finds each row's file by its id, never in an array of every
-- file, which a generic plan searches row by row. Each count runs with enable_seqscan and enable_bitmapscan off: where one file holds most of
-- what waits, the planner would judge a scan that stops at the cap, or a bitmap of every waiting part, cheaper than
-- reading the index alone, and read half the table or more.
create or replace function file_search.work_counts(p_buckets text[], p_graph_buckets text[] default null, p_actor uuid default null)
returns jsonb language plpgsql stable set search_path=pg_catalog set enable_seqscan=off set enable_bitmapscan=off as $$
declare cap constant integer:=100000; since timestamptz:=clock_timestamp()-interval '1 hour';
 held timestamptz:=clock_timestamp()-interval '10 minutes'; b text[]:=coalesce(p_buckets,'{}');
 gb text[]:=coalesce(p_graph_buckets,p_buckets,'{}'); files uuid[]; gfiles uuid[];
 n bigint; f bigint; d bigint; you boolean; other boolean; t jsonb; ch jsonb; se jsonb; gr jsonb;
begin
 select coalesce(array_agg(o.id),'{}') into files from storage.objects o where o.bucket_id=any(b);
 select coalesce(array_agg(o.id),'{}') into gfiles from storage.objects o where o.bucket_id=any(gb) and o.bucket_id=any(b);

 select count(*), coalesce(bool_or(x.claimed_at>=held and x.claimed_by=p_actor),false),
  coalesce(bool_or(x.claimed_at>=held and x.claimed_by is distinct from p_actor),false) into n, you, other
 from (select v.claimed_at, v.claimed_by from file_search.file_version v
  where v.bucket_id=any(b) and v.state='waiting' and v.attempts<5 limit cap+1) x;
 select count(*) into d from (select 1 from file_search.file_version v
  where v.finished_at>=since and v.state in ('extracted','no_text','unsupported') and v.bucket_id=any(b) limit cap+1) x;
 t:=jsonb_build_object('waiting',least(n,cap),'files',least(n,cap),'done_last_hour',least(d,cap),
  'claimed_by_you',you,'claimed_by_others',other,'at_least',n>cap or d>cap);

 select count(*), count(distinct x.object_id), coalesce(bool_or(x.claimed_at>=held and x.claimed_by=p_actor),false),
  coalesce(bool_or(x.claimed_at>=held and x.claimed_by is distinct from p_actor),false) into n, f, you, other
 from (select c.object_id, c.claimed_at, c.claimed_by from file_search.chunk c
  where c.object_id=any(files) and c.state='waiting' and c.attempts<5 and not c.superseded and not c.withheld limit cap+1) x;
 select count(*) into d from (select 1 from file_search.chunk c
  where c.embedded_at>=since and c.state='embedded'
   and exists (select 1 from storage.objects o where o.id=c.object_id and o.bucket_id=any(b)) limit cap+1) x;
 ch:=jsonb_build_object('waiting',least(n,cap),'files',f,'done_last_hour',least(d,cap),
  'claimed_by_you',you,'claimed_by_others',other,'at_least',n>cap or d>cap);

 select count(*), count(distinct x.object_id), coalesce(bool_or(x.claimed_at>=held and x.claimed_by=p_actor),false),
  coalesce(bool_or(x.claimed_at>=held and x.claimed_by is distinct from p_actor),false) into n, f, you, other
 from (select w.object_id, w.claimed_at, w.claimed_by from file_search.chunk_sentence w
  where w.object_id=any(files) and w.state='waiting' and w.attempts<5
   and exists (select 1 from file_search.chunk c where c.chunk_id=w.chunk_id and c.state in ('waiting','embedded')
    and not c.superseded and not c.withheld) limit cap+1) x;
 select count(*) into d from (select 1 from file_search.chunk_sentence w
  where w.embedded_at>=since and w.state='embedded'
   and exists (select 1 from storage.objects o where o.id=w.object_id and o.bucket_id=any(b)) limit cap+1) x;
 se:=jsonb_build_object('waiting',least(n,cap),'files',f,'done_last_hour',least(d,cap),
  'claimed_by_you',you,'claimed_by_others',other,'at_least',n>cap or d>cap);

 select count(*), count(distinct x.object_id) into n, f
 from (select l.object_id from unnest(gfiles) g(id)
  cross join lateral (select v.version_id, v.object_id, v.state from file_search.file_version v
   where v.object_id=g.id and v.state not in ('retired','purged') order by v.queued_at desc limit 1) l
  join file_search.chunk c on c.version_id=l.version_id and not c.graph_read and not c.superseded and not c.withheld
  where l.state='extracted'
   and not exists (select 1 from file_search.chunk_extraction_attempt a where a.chunk_id=c.chunk_id and a.state='failed')
  limit cap+1) x;
 select count(*) into d from (select 1 from file_search.chunk_extraction e
  where e.saved_at>=since
   and exists (select 1 from storage.objects o where o.id=e.object_id and o.bucket_id=any(gb) and o.bucket_id=any(b)) limit cap+1) x;
 gr:=jsonb_build_object('waiting',least(n,cap),'files',f,'done_last_hour',least(d,cap),'at_least',n>cap or d>cap);

 return jsonb_build_object('text',t,'parts',ch,'sentences',se,'connections',gr,
  -- File search's hosted worker has no switch of its own: it reads each file's text, and makes each vector, that no
  -- computer took once worker_wait has passed.
  'hosted',jsonb_build_object('extract',true,'embed',true));
end $$;
revoke all on function file_search.work_counts(text[],text[],uuid) from public, anon, authenticated;

insert into file_search.schema_upgrade(id) values ('0013-work-counts') on conflict (id) do nothing;
