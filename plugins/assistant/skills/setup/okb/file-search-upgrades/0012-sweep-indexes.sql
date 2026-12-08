-- 0012-sweep-indexes: file search upgrade
-- base: new
-- Two minute-by-minute sweeps read every chunk and sentence of the project, to find almost none. expire_exhausted runs
-- every minute, from dispatch(), and fails each chunk and sentence that waits after five attempts. Their only partial
-- indexes held rows with fewer than five attempts, so each run read every chunk and sentence: about 550 MB a minute for
-- a project with two million sentences waiting. Each now has an index of the rows that wait after five attempts, which
-- is empty while nothing has failed. OKB's jobs_dispatch closes each embed job whose file has nothing left to embed,
-- and from OKB's upgrade 0038-bounded-job-sweep looks up each job's file's waiting chunks and sentences by the file.
-- Each now has an index of the rows that wait by their file. Safe to run twice. Run as postgres. Building the indexes
-- blocks writes to file_search.chunk and file_search.chunk_sentence while they build.

create index if not exists chunk_exhausted on file_search.chunk(last_attempt_at) where state='waiting' and attempts>=5;
create index if not exists sentence_exhausted on file_search.chunk_sentence(last_attempt_at) where state='waiting' and attempts>=5;
create index if not exists chunk_waiting_object on file_search.chunk(object_id) where state='waiting' and attempts<5;
create index if not exists sentence_waiting_object on file_search.chunk_sentence(object_id) where state='waiting' and attempts<5;

insert into file_search.schema_upgrade(id) values ('0012-sweep-indexes') on conflict (id) do nothing;
