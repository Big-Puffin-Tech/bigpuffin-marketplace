-- 0011-text-on-the-device: file search upgrade
-- base: 2a99cd86
-- A file's text is read on the computer of a person signed in first, as its vectors are made. claim_text_for_device
-- claims up to 20 waiting files of at most 50 MB in the buckets a person may change files in, for 10 minutes, and
-- record_text_for_device keeps what that computer read, from the claimant alone, through record_file_text. Each version
-- records who read it, in read_by: device or worker. The worker's claim_files, and so has_work('extract'), takes a file
-- only once it has waited worker_wait(), an hour unless worker_settings sets another, and never one a computer's claim
-- of the last 10 minutes holds. waiting_text_for_device counts the files that wait in a person's buckets, stopping at
-- 10,000. Safe to run twice. Run as postgres.

alter table file_search.file_version
 add column if not exists claimed_by uuid,
 add column if not exists claimed_at timestamptz,
 add column if not exists read_by text check (read_by in ('device','worker')),
 add column if not exists device_claims smallint not null default 0;
create index if not exists file_version_claim on file_search.file_version(queued_at, version_id) where state='waiting' and attempts<5;

-- The files the worker's extract job may take now: waiting past the wait, not tried in the last five minutes, and held
-- by no computer's claim of the last 10 minutes. has_work('extract') reads it.
create or replace view file_search.claimable_file with (security_invoker=true) as
 select w.* from file_search.file_version w
 where w.state='waiting' and w.attempts<5
  and (w.last_attempt_at is null or w.last_attempt_at<clock_timestamp()-interval '5 minutes')
  and (w.claimed_at is null or w.claimed_at<clock_timestamp()-interval '10 minutes')
  and w.queued_at<clock_timestamp()-file_search.worker_wait();
revoke all on file_search.claimable_file from public, anon, authenticated;

-- A version whose file is gone, or which a newer content has replaced, is retired unread. Both claims call it first.
create or replace function file_search.retire_unreadable() returns void
language sql volatile set search_path=pg_catalog as $$
 update file_search.file_version v set state='retired', finished_at=clock_timestamp(), error='The file is no longer in storage'
 where v.state='waiting' and not exists(select 1 from storage.objects o where o.id=v.object_id);
 update file_search.file_version v set state='retired', finished_at=clock_timestamp(), error='A newer content replaced it'
 where v.state='waiting' and exists(select 1 from file_search.file_version n
  where n.object_id=v.object_id and n.queued_at>v.queued_at and n.state not in ('retired','purged'));
$$;

-- The worker's claim of files to read, taking only a file that has waited worker_wait() for a computer and that no
-- computer's claim of the last 10 minutes holds.
create or replace function file_search.claim_files(p_limit integer, p_call bigint default null)
returns table(version_id uuid, bucket_id text, name text)
language plpgsql volatile set search_path=pg_catalog as $$
#variable_conflict use_column
begin
 perform file_search.retire_unreadable();
 -- The rows are picked once, in a materialized step, then updated: a LIMIT ... SKIP LOCKED subquery inside the
 -- UPDATE can be planned to run again for each row, each run skipping the rows already locked and taking more.
 -- The conditions are on the locked row itself, so a row another worker claimed after this one began is
 -- checked again as it now stands, and skipped.
 return query
 with picked as materialized (
  select w.version_id from file_search.file_version w
  where w.state='waiting' and w.attempts<5
   and (w.last_attempt_at is null or w.last_attempt_at<clock_timestamp()-interval '5 minutes')
   and (w.claimed_at is null or w.claimed_at<clock_timestamp()-interval '10 minutes')
   and w.queued_at<clock_timestamp()-file_search.worker_wait()
  order by w.queued_at limit greatest(1, least(p_limit, 20)) for update skip locked),
 claimed as (
  update file_search.file_version f set attempts=f.attempts+1, last_attempt_at=clock_timestamp()
  from picked p, storage.objects o
  where f.version_id=p.version_id and o.id=f.object_id
  returning f.version_id, f.object_id, o.bucket_id, o.name),
 noted as (
  insert into file_search.worker_claim(call_id, version_id, object_id)
  select p_call, c.version_id, c.object_id from claimed c where p_call is not null)
 select c.version_id, c.bucket_id, c.name from claimed c;
end $$;

-- A computer's claim of up to 20 waiting files, of at most 50 MB, in the buckets p_buckets names, oldest first, for 10
-- minutes, and with p_object that file alone. A file the worker tried in the last five minutes may still be claimed:
-- whichever text is recorded first is kept. A claim uses none of the file's five attempts, so a computer that stops
-- before it records leaves the file to the next computer, or to the worker after the wait. A failure it records uses one.
-- Computers claim a file three times at most, so none holds it from the worker past half an hour; a version read again
-- starts its count again.
create or replace function file_search.claim_text_for_device(p_claimant uuid, p_buckets text[], p_limit integer, p_object uuid default null)
returns table(version_id uuid, object_id uuid, bucket_id text, name text, size bigint, mimetype text)
language plpgsql volatile set search_path=pg_catalog as $$
#variable_conflict use_column
declare n integer:=greatest(0, least(coalesce(p_limit, 5), 20));
begin
 if p_claimant is null then raise exception 'A claim names who claims it' using errcode='22023'; end if;
 if n=0 or coalesce(cardinality(p_buckets), 0)=0 then return; end if;
 perform file_search.retire_unreadable();
 return query
 with picked as materialized (
  select w.version_id from file_search.file_version w
  where w.state='waiting' and w.attempts<5
   and (w.claimed_at is null or w.claimed_at<clock_timestamp()-interval '10 minutes') and w.device_claims<3
   and (p_object is null or w.object_id=p_object)
   and exists (select 1 from storage.objects o where o.id=w.object_id and o.bucket_id=any(p_buckets)
    and coalesce((o.metadata->>'size')::bigint, 0)<=52428800)
  order by w.queued_at, w.version_id limit n for update of w skip locked),
 claimed as (
  update file_search.file_version f set claimed_by=p_claimant, claimed_at=clock_timestamp(), device_claims=f.device_claims+1
  from picked p where f.version_id=p.version_id
  returning f.version_id, f.object_id)
 select c.version_id, c.object_id, o.bucket_id, o.name, (o.metadata->>'size')::bigint, o.metadata->>'mimetype'
 from claimed c join storage.objects o on o.id=c.object_id;
end $$;

-- A file's text, read by the computer that claimed it, while the claim holds and while the file is still in the buckets
-- p_buckets names. p_outcome, p_chunks, p_error, p_sections and p_chunker are as the worker gives record_file_text, and
-- p_chunker is the computer's CHUNKER, which must be the chunker file search reads with now. Any other person's, one
-- whose claim is older than 10 minutes, and one whose file is not in those buckets, are refused, and so is text no
-- reader gives: over 100 MB, more than 50,000 chunks or sections, a chunk over 2,000 characters, a place over 500, or an
-- ordinal, or a chunk's section, that is not a number. Returns the chunks it kept, or 0 for a version that no longer waits, such as one the worker read first.
create or replace function file_search.record_text_for_device(p_claimant uuid, p_buckets text[], p_version_id uuid, p_outcome text,
 p_chunks jsonb, p_error text, p_sections jsonb, p_chunker smallint)
returns integer language plpgsql volatile set search_path=pg_catalog as $$
declare f file_search.file_version; n integer;
begin
 if p_chunker is distinct from file_search.current_chunker() then
  raise exception 'The text was cut by chunker %, and file search reads with chunker %: update the knowledge-base plugin', p_chunker, file_search.current_chunker() using errcode='22023'; end if;
 if p_outcome='extracted' and (jsonb_typeof(coalesce(p_chunks, 'null'))<>'array' or jsonb_typeof(coalesce(p_sections, 'null'))<>'array') then
  raise exception 'Extracted text gives its chunks and sections as lists' using errcode='22023'; end if;
 if octet_length(coalesce(p_chunks::text, ''))+octet_length(coalesce(p_sections::text, ''))>104857600
  or jsonb_array_length(coalesce(case when jsonb_typeof(p_chunks)='array' then p_chunks end, '[]'))>50000
  or jsonb_array_length(coalesce(case when jsonb_typeof(p_sections)='array' then p_sections end, '[]'))>50000
  or exists(select 1 from jsonb_array_elements(case when jsonb_typeof(p_sections)='array' then p_sections else '[]' end) x
   where length(coalesce(x->>'place', ''))>500 or jsonb_typeof(x->'ordinal')<>'number')
  or exists(select 1 from jsonb_array_elements(case when jsonb_typeof(p_chunks)='array' then p_chunks else '[]' end) x
   where length(coalesce(x->>'body', ''))>2000 or length(coalesce(x->>'place', ''))>500 or jsonb_typeof(x->'ordinal')<>'number' or jsonb_typeof(x->'section')<>'number') then
  raise exception 'This is not text the reader gives: at most 100 MB, 50,000 chunks and 50,000 sections, each chunk at most 2,000 characters, each place at most 500, with a number for each ordinal and a chunk''s section' using errcode='22023'; end if;
 select * into f from file_search.file_version where version_id=p_version_id for update;
 if f.version_id is null or f.claimed_by is distinct from p_claimant or f.claimed_at<clock_timestamp()-interval '10 minutes' then
  raise exception 'Refused: this file is not claimed by you, or its claim is over 10 minutes old. Claim it again' using errcode='42501'; end if;
 if not exists(select 1 from storage.objects o where o.id=f.object_id and o.bucket_id=any(coalesce(p_buckets, '{}'))) then
  raise exception 'Refused: you may no longer read this file for search' using errcode='42501'; end if;
 if f.state<>'waiting' then return 0; end if;
 -- A failure the computer records uses one of the file's five attempts, as the worker's claim does.
 if p_outcome='failed' then update file_search.file_version set attempts=attempts+1, last_attempt_at=clock_timestamp() where version_id=p_version_id; end if;
 n:=file_search.record_file_text(p_version_id, p_outcome, p_chunks, p_error, p_sections, p_chunker);
 update file_search.file_version set read_by='device' where version_id=p_version_id and state<>'waiting';
 return n;
end $$;

-- How many files wait to be read in the buckets p_buckets names, stopping at 10,000, with at_least true when it stopped.
create or replace function file_search.waiting_text_for_device(p_buckets text[]) returns jsonb
language plpgsql stable set search_path=pg_catalog as $$
declare cap constant integer:=10000; n integer;
begin
 select count(*) into n from (select 1 from file_search.file_version w join storage.objects o on o.id=w.object_id
  where w.state='waiting' and w.attempts<5 and w.device_claims<3 and o.bucket_id=any(coalesce(p_buckets, '{}')) limit cap+1) x;
 return jsonb_build_object('files', least(n, cap), 'at_least', n>cap);
end $$;

-- A version's text keeps who read it: the worker, unless a computer recorded it.
create or replace function file_search.mark_worker_read() returns trigger
language plpgsql set search_path=pg_catalog as $$
begin
 if new.state<>'waiting' and old.state='waiting' and new.read_by is null and new.state not in ('retired','purged') then new.read_by:='worker'; end if;
 -- A version read again, as requeue_stale makes it, waits with no reader and no claim.
 if new.state='waiting' and old.state<>'waiting' then new.read_by:=null; new.claimed_by:=null; new.claimed_at:=null; new.device_claims:=0; end if;
 return new;
end $$;
drop trigger if exists file_version_read_by on file_search.file_version;
create trigger file_version_read_by before update of state on file_search.file_version
 for each row execute function file_search.mark_worker_read();

revoke all on function file_search.retire_unreadable(), file_search.claim_files(integer,bigint),
 file_search.claim_text_for_device(uuid,text[],integer,uuid),
 file_search.record_text_for_device(uuid,text[],uuid,text,jsonb,text,jsonb,smallint),
 file_search.waiting_text_for_device(text[]), file_search.mark_worker_read() from public, anon, authenticated;

insert into file_search.schema_upgrade(id) values ('0011-text-on-the-device') on conflict (id) do nothing;
