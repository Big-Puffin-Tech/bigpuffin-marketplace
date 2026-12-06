-- 0008-claim-index-and-worker-wait: file search upgrade
-- base: 68449fb
-- redeploy: file-search-worker
-- A claim of chunks walks an index of the waiting chunks in its own order, chunk_claim, and a computer's claim of
-- sentences sentence_claim, and stops at its limit, checking each row's file as it goes, instead of reading every
-- waiting row and sorting them.
-- The worker's embed job comes back for the parts no computer made: it takes a chunk once its file's text was taken
-- longer than worker_settings.worker_wait ago, an hour, and a sentence once its chunk's vector was made that long ago.
-- It never takes a row a person's computer holds. Entities' vectors stay on the computers. dispatch calls the embed job
-- while such a row waits. Building the indexes blocks writes to file_search.chunk and file_search.chunk_sentence while
-- they build. Safe to run twice. Run as postgres.

create index if not exists chunk_claim on file_search.chunk(chunk_id) where state='waiting' and attempts<5;
create index if not exists sentence_claim on file_search.chunk_sentence(chunk_id, ordinal) where state='waiting' and attempts<5;

-- How long a chunk or sentence waits for a person's computer before the worker's embed job takes it.
create table if not exists file_search.worker_settings (
 only_row boolean primary key default true check (only_row),
 worker_wait interval not null default interval '1 hour' check (worker_wait>=interval '0')
);
insert into file_search.worker_settings default values on conflict (only_row) do nothing;
revoke all on file_search.worker_settings from public, anon, authenticated;
create or replace function file_search.worker_wait() returns interval
language sql stable set search_path=pg_catalog as $$
 select coalesce((select s.worker_wait from file_search.worker_settings s), interval '1 hour')
$$;
revoke all on function file_search.worker_wait() from public, anon, authenticated;

-- The chunks and sentences the worker's embed job may take now: tried fewer than five times, not in the last five
-- minutes, held by no person's computer, and past the wait.
create or replace view file_search.claimable_chunk with (security_invoker=true) as
 select w.* from file_search.chunk w join file_search.file_version v on v.version_id=w.version_id
 where w.state='waiting' and v.state not in ('retired','purged') and w.attempts<5
  and (w.last_attempt_at is null or w.last_attempt_at<clock_timestamp()-interval '5 minutes')
  and (w.claimed_at is null or w.claimed_at<clock_timestamp()-interval '10 minutes')
  and coalesce(v.finished_at, '-infinity')<clock_timestamp()-file_search.worker_wait();
revoke all on file_search.claimable_chunk from public, anon, authenticated;
create or replace view file_search.claimable_sentence with (security_invoker=true) as
 select w.* from file_search.chunk_sentence w join file_search.chunk c on c.chunk_id=w.chunk_id
 join file_search.file_version v on v.version_id=c.version_id
 where w.state='waiting' and c.state='embedded' and v.state not in ('retired','purged') and w.attempts<5
  and (w.last_attempt_at is null or w.last_attempt_at<clock_timestamp()-interval '5 minutes')
  and (w.claimed_at is null or w.claimed_at<clock_timestamp()-interval '10 minutes')
  and coalesce(c.embedded_at, '-infinity')<clock_timestamp()-file_search.worker_wait();
revoke all on file_search.claimable_sentence from public, anon, authenticated;

-- The embed job's claim of chunks, in chunk_claim's order.
create or replace function file_search.claim_chunks(p_limit integer, p_call bigint default null)
returns table(chunk_id uuid, body text)
language sql volatile set search_path=pg_catalog as $$
 with picked as materialized (
  select w.chunk_id from file_search.chunk w
  where w.state='waiting' and w.attempts<5
   and (w.last_attempt_at is null or w.last_attempt_at<clock_timestamp()-interval '5 minutes')
   and (w.claimed_at is null or w.claimed_at<clock_timestamp()-interval '10 minutes')
   and exists (select 1 from file_search.file_version v
    where v.version_id=w.version_id and v.state not in ('retired','purged')
     and coalesce(v.finished_at, '-infinity')<clock_timestamp()-file_search.worker_wait())
  order by w.chunk_id limit greatest(1, least(p_limit, 50)) for update of w skip locked),
 claimed as (
  update file_search.chunk c set attempts=c.attempts+1, last_attempt_at=clock_timestamp()
  from picked p where c.chunk_id=p.chunk_id
  returning c.chunk_id, c.version_id, c.object_id, c.body),
 noted as (
  insert into file_search.worker_claim(call_id, version_id, chunk_id, object_id)
  select p_call, c.version_id, c.chunk_id, c.object_id from claimed c where p_call is not null)
 select c.chunk_id, c.body from claimed c
$$;

-- The embed job's claim of sentences, those never tried first, a chunk's together, from the index of waiting sentences,
-- once their chunk's vector has waited out the wait. It takes sentences in that order while their lengths add up to no more than p_chars, and
-- always one. It locks the next sentences no other claim holds before it adds up their lengths.
create or replace function file_search.claim_sentences(p_limit integer, p_chars integer)
returns table(sentence_id uuid, body text)
language sql volatile set search_path=pg_catalog as $$
 with locked as materialized (
  select w.sentence_id, w.body, w.last_attempt_at, w.chunk_id, w.ordinal
  from file_search.chunk_sentence w
  where w.state='waiting' and w.attempts<5
   and (w.last_attempt_at is null or w.last_attempt_at<clock_timestamp()-interval '5 minutes')
   and (w.claimed_at is null or w.claimed_at<clock_timestamp()-interval '10 minutes')
   and exists (select 1 from file_search.chunk c where c.chunk_id=w.chunk_id and c.state='embedded'
    and coalesce(c.embedded_at, '-infinity')<clock_timestamp()-file_search.worker_wait())
  order by w.last_attempt_at nulls first, w.chunk_id, w.ordinal limit greatest(1, least(p_limit, 50))
  for update of w skip locked),
 picked as materialized (
  select l.sentence_id from (select l.sentence_id, row_number() over k as n, sum(length(l.body)) over k as total
   from locked l
   window k as (order by l.last_attempt_at nulls first, l.chunk_id, l.ordinal rows between unbounded preceding and current row)) l
  where l.n=1 or l.total<=p_chars)
 update file_search.chunk_sentence s set attempts=s.attempts+1, last_attempt_at=clock_timestamp()
 from picked p where s.sentence_id=p.sentence_id
 returning s.sentence_id, s.body
$$;

-- A computer's claim walks the same indexes, checking each row's file and bucket as it goes.
create or replace function file_search.claim_for_device(p_claimant uuid, p_buckets text[], p_limit integer, p_object uuid default null)
returns table(kind text, id uuid, body text)
language plpgsql volatile set search_path=pg_catalog as $$
declare n integer:=greatest(0, least(coalesce(p_limit, 50), 50)); got integer;
begin
 if p_claimant is null then raise exception 'A claim names who claims it' using errcode='22023'; end if;
 if n=0 or coalesce(cardinality(p_buckets), 0)=0 then return; end if;
 return query
 with picked as materialized (
  select w.chunk_id from file_search.chunk w
  where w.state='waiting' and w.attempts<5
   and (w.claimed_at is null or w.claimed_at<clock_timestamp()-interval '10 minutes')
   and (p_object is null or w.object_id=p_object)
   and exists (select 1 from file_search.file_version v where v.version_id=w.version_id and v.state not in ('retired','purged'))
   and exists (select 1 from storage.objects o where o.id=w.object_id and o.bucket_id=any(p_buckets))
  order by w.chunk_id limit n for update of w skip locked),
 claimed as (
  update file_search.chunk c set attempts=c.attempts+1, last_attempt_at=clock_timestamp(), claimed_by=p_claimant, claimed_at=clock_timestamp()
  from picked p where c.chunk_id=p.chunk_id
  returning c.chunk_id, c.body)
 select 'chunk'::text, c.chunk_id, c.body from claimed c;
 get diagnostics got=row_count;
 n:=n-got;
 if n=0 then return; end if;
 return query
 with picked as materialized (
  select w.sentence_id from file_search.chunk_sentence w
  where w.state='waiting' and w.attempts<5
   and (w.claimed_at is null or w.claimed_at<clock_timestamp()-interval '10 minutes')
   and (p_object is null or w.object_id=p_object)
   and exists (select 1 from file_search.chunk c where c.chunk_id=w.chunk_id and c.state='embedded')
   and exists (select 1 from storage.objects o where o.id=w.object_id and o.bucket_id=any(p_buckets))
  order by w.chunk_id, w.ordinal limit n for update of w skip locked),
 claimed as (
  update file_search.chunk_sentence s set attempts=s.attempts+1, last_attempt_at=clock_timestamp(), claimed_by=p_claimant, claimed_at=clock_timestamp()
  from picked p where s.sentence_id=p.sentence_id
  returning s.sentence_id, s.body)
 select 'sentence'::text, c.sentence_id, c.body from claimed c;
 get diagnostics got=row_count;
 n:=n-got;
 if n=0 or p_object is not null then return; end if;
 -- An entity's vector is made from its name and type alone, as a search compares them.
 return query
 with picked as materialized (
  select w.entity_id from file_search.entity w
  where w.state='waiting' and w.attempts<5
   and (w.claimed_at is null or w.claimed_at<clock_timestamp()-interval '10 minutes')
   and file_search.entity_claimable(w.entity_id, p_buckets)
  order by w.created_at, w.entity_id limit n for update of w skip locked),
 claimed as (
  update file_search.entity e set attempts=e.attempts+1, last_attempt_at=clock_timestamp(), claimed_by=p_claimant, claimed_at=clock_timestamp()
  from picked p where e.entity_id=p.entity_id
  returning e.entity_id, e.name, e.entity_type)
 select 'entity'::text, c.entity_id, c.name||' ('||c.entity_type||')' from claimed c;
end $$;

-- Whether a job has a row a claim would take now. The embed job's rows are the chunks and sentences past the wait.
create or replace function file_search.has_work(p_job text) returns boolean
language sql stable set search_path=pg_catalog as $$
 select case p_job
  when 'extract' then exists(select 1 from file_search.claimable_file)
  when 'embed' then exists(select 1 from file_search.claimable_chunk) or exists(select 1 from file_search.claimable_sentence)
  when 'graph' then exists(select 1 from file_search.claimable_entity)
  else false end
$$;

-- Called every minute by the schedule schedule.sql sets up. Records the worker's answers, fails exhausted rows, then
-- asks the worker to take text while a file waits, and to make vectors while a chunk or sentence has waited longer
-- than worker_wait for a person's computer, each while no run is already at work on it. Entities' vectors are made
-- on the computers alone, so the schedule asks for no graph run.
create or replace function file_search.dispatch() returns integer
language plpgsql volatile set search_path=pg_catalog as $$
declare address text; secret text; calls integer:=0;
begin
 perform file_search.record_worker_answers();
 perform file_search.expire_exhausted();
 select decrypted_secret into address from vault.decrypted_secrets where name='file_search_project_url';
 select decrypted_secret into secret from vault.decrypted_secrets where name='file_search_worker_secret';
 if address is null or secret is null then raise exception 'Run schedule.sql first: the project address or worker secret is missing from Vault' using errcode='55000'; end if;
 if file_search.has_work('extract') and not file_search.job_running('extract') then
  perform file_search.call_worker('extract');
  calls:=calls+1;
 end if;
 if file_search.has_work('embed') and not file_search.job_running('embed') then
  perform file_search.call_worker('embed');
  calls:=calls+1;
 end if;
 return calls;
end $$;

revoke all on function file_search.claim_chunks(integer,bigint), file_search.claim_sentences(integer,integer),
 file_search.claim_for_device(uuid,text[],integer,uuid), file_search.has_work(text), file_search.dispatch()
 from public, anon, authenticated;

insert into file_search.schema_upgrade(id) values ('0008-claim-index-and-worker-wait') on conflict (id) do nothing;
