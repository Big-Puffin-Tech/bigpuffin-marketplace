-- 0007-embed-on-the-device: file search upgrade
-- base: 9423c34
-- redeploy: file-search-worker, file-search
-- Vectors are made on the computers of the people signed in, by the okb command, and the schedule no longer asks
-- file-search-worker to make them, so its embed and graph jobs stop: dispatch asks only for text. A chunk, a sentence and
-- an entity each keep who claimed them for their vector, and when. claim_for_device takes waiting rows of the buckets a
-- person may open for that person, for 10 minutes; record_for_device keeps a row's vector or error only from the person
-- who claimed it while the claim holds; waiting_for_device counts the rows still waiting. expire_exhausted leaves a row
-- whose claim holds. The okb functions that call them are in OKB's upgrade 0021-embed-on-the-device. Safe to run twice.
-- Run as postgres.

alter table file_search.chunk add column if not exists claimed_by uuid, add column if not exists claimed_at timestamptz;
alter table file_search.chunk_sentence add column if not exists claimed_by uuid, add column if not exists claimed_at timestamptz;
alter table file_search.entity add column if not exists claimed_by uuid, add column if not exists claimed_at timestamptz;

-- The views of rows a claim may take, which list each row's columns, list the new ones too.
create or replace view file_search.claimable_chunk with (security_invoker=true) as
 select w.* from file_search.chunk w join file_search.file_version v on v.version_id=w.version_id
 where w.state='waiting' and v.state not in ('retired','purged') and w.attempts<5
  and (w.last_attempt_at is null or w.last_attempt_at<clock_timestamp()-interval '5 minutes');
create or replace view file_search.claimable_entity with (security_invoker=true) as
 select w.* from file_search.entity w
 where w.state='waiting' and w.attempts<5
  and (w.last_attempt_at is null or w.last_attempt_at<clock_timestamp()-interval '5 minutes');
create or replace view file_search.claimable_sentence with (security_invoker=true) as
 select w.* from file_search.chunk_sentence w join file_search.chunk c on c.chunk_id=w.chunk_id
 join file_search.file_version v on v.version_id=c.version_id
 where w.state='waiting' and c.state='embedded' and v.state not in ('retired','purged') and w.attempts<5
  and (w.last_attempt_at is null or w.last_attempt_at<clock_timestamp()-interval '5 minutes');

create or replace function file_search.expire_exhausted() returns integer
language plpgsql volatile set search_path=pg_catalog as $$
declare files integer; chunks integer; entities integer; sentences integer;
begin
 update file_search.file_version set state='failed', finished_at=clock_timestamp(),
  error=coalesce(error, 'No answer after five attempts'||file_search.last_problem(version_id, null))
 where state='waiting' and attempts>=5 and last_attempt_at<clock_timestamp()-interval '5 minutes';
 get diagnostics files=row_count;
 -- A chunk, sentence or entity a person's computer holds keeps its claim's 10 minutes first.
 update file_search.chunk set state='failed', error=coalesce(error, 'No answer after five attempts'||file_search.last_problem(version_id, chunk_id))
 where state='waiting' and attempts>=5 and last_attempt_at<clock_timestamp()-interval '5 minutes'
  and (claimed_at is null or claimed_at<clock_timestamp()-interval '10 minutes');
 get diagnostics chunks=row_count;
 update file_search.entity set state='failed', error=coalesce(error, 'No answer after five attempts')
 where state='waiting' and attempts>=5 and last_attempt_at<clock_timestamp()-interval '5 minutes'
  and (claimed_at is null or claimed_at<clock_timestamp()-interval '10 minutes');
 get diagnostics entities=row_count;
 update file_search.chunk_sentence set state='failed', error=coalesce(error, 'No answer after five attempts')
 where state='waiting' and attempts>=5 and last_attempt_at<clock_timestamp()-interval '5 minutes'
  and (claimed_at is null or claimed_at<clock_timestamp()-interval '10 minutes');
 get diagnostics sentences=row_count;
 return files+chunks+entities+sentences;
end $$;

-- Called every minute by the schedule schedule.sql sets up. Records the worker's answers, fails
-- exhausted rows, then asks the worker to take text while a file waits and no run is already at
-- work on it. Vectors are made on the computers of the people signed in, by the okb command, so the
-- schedule asks for no embed or graph run. net and vault are Supabase's own, so this runs only once
-- schedule.sql has run.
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
 return calls;
end $$;

-- Each vector is made on the computer of a person signed in, by the okb command, never by a hosted function. A claim
-- takes waiting rows of the buckets the person may open, for that person, for 10 minutes: the chunks of each file's
-- current content, then the sentences of chunks that have their vector, then the entities a chunk of those buckets
-- names. With p_object, it takes only that file's chunks and sentences. Each claim counts an attempt, and a row tried
-- five times fails. A row whose claim is older than 10 minutes waits again, for anyone who may open its file. Only the
-- project's own functions call these, after finding the buckets the person may open under its storage rules.
-- An entity is shared by every file that names it, so it is claimed only by a person who may open each of those files
-- that is still stored; one named in files no one person may open all of waits, found by its words, and
-- waiting_for_device counts it apart.
create or replace function file_search.entity_claimable(p_entity uuid, p_buckets text[]) returns boolean
language sql stable set search_path=pg_catalog as $$
 select exists(select 1 from file_search.entity_source s join storage.objects o on o.id=s.object_id
   where s.entity_id=p_entity and o.bucket_id=any(p_buckets))
  and not exists(select 1 from file_search.entity_source s join storage.objects o on o.id=s.object_id
   where s.entity_id=p_entity and not o.bucket_id=any(p_buckets))
$$;

create or replace function file_search.claim_for_device(p_claimant uuid, p_buckets text[], p_limit integer, p_object uuid default null)
returns table(kind text, id uuid, body text)
language plpgsql volatile set search_path=pg_catalog as $$
declare n integer:=greatest(0, least(coalesce(p_limit, 50), 50)); got integer;
begin
 if p_claimant is null then raise exception 'A claim names who claims it' using errcode='22023'; end if;
 if n=0 or coalesce(cardinality(p_buckets), 0)=0 then return; end if;
 return query
 with picked as materialized (
  select w.chunk_id from file_search.chunk w join file_search.file_version v on v.version_id=w.version_id
  join storage.objects o on o.id=w.object_id
  where w.state='waiting' and v.state not in ('retired','purged') and w.attempts<5
   and (w.claimed_at is null or w.claimed_at<clock_timestamp()-interval '10 minutes')
   and o.bucket_id=any(p_buckets) and (p_object is null or w.object_id=p_object)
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
  select w.sentence_id from file_search.chunk_sentence w join file_search.chunk c on c.chunk_id=w.chunk_id
  join storage.objects o on o.id=w.object_id
  where w.state='waiting' and c.state='embedded' and w.attempts<5
   and (w.claimed_at is null or w.claimed_at<clock_timestamp()-interval '10 minutes')
   and o.bucket_id=any(p_buckets) and (p_object is null or w.object_id=p_object)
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

-- One row's vector, as '[n,n,...]', or its error, from the person who claimed it, while the claim holds and while its
-- file is still in the buckets p_buckets names, the ones the person may make vectors for now. Any other person's, one whose claim is
-- older than 10 minutes, and one whose file is not in those buckets, are refused, and so is a vector that is not of
-- unit length, as gte-small's normalised vectors are. The row keeps who made its vector, and when, in claimed_by and
-- claimed_at, so a wrong one can be traced and made again. Returns false for a row claimed by the person that no longer
-- waits, such as one whose file was replaced. An error leaves the row claimed, so it waits 10 minutes before anyone tries
-- it again, and fails it on its fifth attempt.
create or replace function file_search.record_for_device(p_claimant uuid, p_buckets text[], p_kind text, p_id uuid, p_embedding text, p_error text)
returns boolean language plpgsql volatile set search_path=pg_catalog as $$
declare who uuid; at timestamptz; st text; obj uuid; opens boolean;
begin
 if p_kind not in ('chunk','sentence','entity') then
  raise exception 'The kind is chunk, sentence or entity, as the claim gave it' using errcode='22023'; end if;
 if (p_embedding is null)=(p_error is null) then
  raise exception 'Give the vector or the error, not both' using errcode='22023'; end if;
 if p_kind='chunk' then select claimed_by, claimed_at, state, object_id into who, at, st, obj from file_search.chunk where chunk_id=p_id for update;
 elsif p_kind='sentence' then select claimed_by, claimed_at, state, object_id into who, at, st, obj from file_search.chunk_sentence where sentence_id=p_id for update;
 else select claimed_by, claimed_at, state into who, at, st from file_search.entity where entity_id=p_id for update;
 end if;
 if who is distinct from p_claimant or at<clock_timestamp()-interval '10 minutes' then
  raise exception 'Refused: this % is not claimed by you, or its claim is over 10 minutes old. Claim it again', p_kind using errcode='42501'; end if;
 opens:=case when p_kind='entity' then file_search.entity_claimable(p_id, p_buckets)
  else exists(select 1 from storage.objects o where o.id=obj and o.bucket_id=any(coalesce(p_buckets, '{}'))) end;
 if not opens then
  raise exception 'Refused: you may no longer make vectors for the file this % is part of', p_kind using errcode='42501'; end if;
 if st<>'waiting' then return false; end if;
 if p_embedding is not null and abs(extensions.vector_norm(p_embedding::extensions.vector)-1)>0.001 then
  raise exception 'The vector is not of unit length, as gte-small makes it with normalising' using errcode='22023'; end if;
 if p_kind='chunk' then
  if p_embedding is not null then
   update file_search.chunk set embedding=p_embedding::extensions.vector, state='embedded', embedded_at=clock_timestamp(), error=null where chunk_id=p_id;
  else
   update file_search.chunk set error=left(p_error, 2000), state=case when attempts>=5 then 'failed' else 'waiting' end where chunk_id=p_id;
  end if;
 elsif p_kind='sentence' then
  if p_embedding is not null then
   update file_search.chunk_sentence set embedding=p_embedding::extensions.vector, state='embedded', embedded_at=clock_timestamp(), error=null where sentence_id=p_id;
  else
   update file_search.chunk_sentence set error=left(p_error, 2000), state=case when attempts>=5 then 'failed' else 'waiting' end where sentence_id=p_id;
  end if;
 else
  if p_embedding is not null then
   update file_search.entity set embedding=p_embedding::extensions.vector, state='embedded', embedded_at=clock_timestamp(), error=null where entity_id=p_id;
  else
   update file_search.entity set error=left(p_error, 2000), state=case when attempts>=5 then 'failed' else 'waiting' end where entity_id=p_id;
  end if;
 end if;
 return true;
end $$;

-- How many rows of the buckets wait for their vector, claimed or not: chunks; sentences, of chunks that wait or have
-- their vector, since a failed chunk's sentences are never claimed; and entities the person may claim. entities_shared
-- counts the waiting entities their files name that are also named in files they may not open, which they cannot claim.
create or replace function file_search.waiting_for_device(p_buckets text[]) returns jsonb
language sql stable set search_path=pg_catalog as $$
 select jsonb_build_object(
  'chunks', (select count(*) from file_search.chunk w join file_search.file_version v on v.version_id=w.version_id
   join storage.objects o on o.id=w.object_id
   where w.state='waiting' and v.state not in ('retired','purged') and w.attempts<5 and o.bucket_id=any(p_buckets)),
  'sentences', (select count(*) from file_search.chunk_sentence w join file_search.chunk c on c.chunk_id=w.chunk_id
   join storage.objects o on o.id=w.object_id
   where w.state='waiting' and w.attempts<5 and c.state in ('waiting','embedded') and o.bucket_id=any(p_buckets)),
  'entities', (select count(*) from file_search.entity w where w.state='waiting' and w.attempts<5
   and file_search.entity_claimable(w.entity_id, p_buckets)),
  'entities_shared', (select count(*) from file_search.entity w where w.state='waiting' and w.attempts<5
   and exists(select 1 from file_search.entity_source s join storage.objects o on o.id=s.object_id
    where s.entity_id=w.entity_id and o.bucket_id=any(p_buckets))
   and not file_search.entity_claimable(w.entity_id, p_buckets)))
$$;
revoke all on function file_search.entity_claimable(uuid,text[]), file_search.claim_for_device(uuid,text[],integer,uuid),
 file_search.record_for_device(uuid,text[],text,uuid,text,text),
 file_search.waiting_for_device(text[]) from public, anon, authenticated;

insert into file_search.schema_upgrade(id) values ('0007-embed-on-the-device') on conflict (id) do nothing;
