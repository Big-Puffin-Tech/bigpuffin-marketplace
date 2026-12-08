-- 0014-sentence-held: file search upgrade
-- base: new
-- A sentence keeps held, true while its part is superseded, withheld or failed, which triggers on file_search.chunk and
-- file_search.chunk_sentence keep. file_search.work_counts then counts the sentences waiting for their vectors from
-- sentence_work_waiting alone, which leaves held sentences out, in place of reading each waiting sentence's part: over
-- 100,000 waiting sentences that read took most of okb_work_status's time. The same text is in file-search.sql. Safe
-- to run twice. Run as postgres.
-- Building sentence_work_waiting again blocks writes to file_search.chunk_sentence while it builds.

-- A sentence is held while its part is superseded, withheld or failed: no claim takes it, and work_counts leaves it
-- out. held keeps that on the sentence itself, so the waiting sentences are counted from an index that holds only
-- those not held, never by reading each sentence's part. A waiting sentence's part is never retired, since a part and
-- its waiting sentences are retired together. Upgrade 0014-sentence-held.
alter table file_search.chunk_sentence add column if not exists held boolean not null default false;
-- A part's sentences follow it: held while it is superseded, withheld or failed, and not held again when it is not.
-- It runs as its owner, since the functions that supersede, withhold or fail a part run as other roles.
create or replace function file_search.sentence_held() returns trigger
language plpgsql security definer set search_path=pg_catalog as $$
begin
 update file_search.chunk_sentence set held=(new.superseded or new.withheld or new.state='failed')
 where chunk_id=new.chunk_id and held is distinct from (new.superseded or new.withheld or new.state='failed');
 return null;
end $$;
drop trigger if exists sentence_held on file_search.chunk;
create trigger sentence_held after update of superseded, withheld, state on file_search.chunk
 for each row when ((old.superseded or old.withheld or old.state='failed') is distinct from (new.superseded or new.withheld or new.state='failed'))
 execute function file_search.sentence_held();
-- A sentence made for a part already held is held from the start.
create or replace function file_search.sentence_held_at_insert() returns trigger
language plpgsql security definer set search_path=pg_catalog as $$
begin
 new.held:=coalesce((select c.superseded or c.withheld or c.state='failed' from file_search.chunk c where c.chunk_id=new.chunk_id), false);
 return new;
end $$;
drop trigger if exists sentence_held_at_insert on file_search.chunk_sentence;
create trigger sentence_held_at_insert before insert on file_search.chunk_sentence
 for each row execute function file_search.sentence_held_at_insert();
revoke all on function file_search.sentence_held(), file_search.sentence_held_at_insert() from public, anon, authenticated;
-- The sentences of parts already held are held. This runs once both triggers are made: making the trigger on
-- file_search.chunk waits for each change to a part under way and holds off the next until the upgrade ends, so no
-- part is superseded, withheld or failed between this and the trigger without its sentences following it.
update file_search.chunk_sentence w set held=true from file_search.chunk c
where c.chunk_id=w.chunk_id and not w.held and (c.superseded or c.withheld or c.state='failed');
drop index if exists file_search.sentence_work_waiting;
create index sentence_work_waiting on file_search.chunk_sentence(object_id) include (claimed_at, claimed_by)
 where state='waiting' and attempts<5 and not held;
-- The view of the sentences a claim may take selects every column, so it is made again to hold held, as a project
-- upgraded from an earlier build holds it.
create or replace view file_search.claimable_sentence with (security_invoker=true) as
 select w.* from file_search.chunk_sentence w join file_search.chunk c on c.chunk_id=w.chunk_id
 join file_search.file_version v on v.version_id=c.version_id
 where w.state='waiting' and c.state='embedded' and not c.superseded and not c.withheld and v.state not in ('retired','purged') and w.attempts<5
  and (w.last_attempt_at is null or w.last_attempt_at<clock_timestamp()-interval '5 minutes')
  and (w.claimed_at is null or w.claimed_at<clock_timestamp()-interval '10 minutes')
  and coalesce(c.embedded_at, '-infinity')<clock_timestamp()-file_search.worker_wait();
revoke all on file_search.claimable_sentence from public, anon, authenticated;

-- What waits and what was done in the last hour, in p_buckets: files waiting for their text, parts and sentences
-- waiting for their vectors, and, in p_graph_buckets, parts of each file's latest content waiting for their
-- connections, none saved and none failed. Each waiting count gives the files it touches, and whether a computer
-- holds a claim on it now, as claimed_by_you for p_actor and claimed_by_others for anyone else. A count is a number
-- alone, never a file's name. A sentence waits only while its part is not held, which the sentence's own held keeps,
-- so the count reads sentence_work_waiting alone, never each sentence's part. Upgrade 0014-sentence-held. A count of what was done finds each row's file by its id, never in an array of every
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
  where w.object_id=any(files) and w.state='waiting' and w.attempts<5 and not w.held limit cap+1) x;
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

insert into file_search.schema_upgrade(id) values ('0014-sentence-held') on conflict (id) do nothing;
