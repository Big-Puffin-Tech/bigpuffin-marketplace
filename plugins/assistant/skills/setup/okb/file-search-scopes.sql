-- OKB: index every scope's bucket for file search.
-- Run once, after setup.sql and file-search.sql, as postgres.
-- File search then covers each scope's files, and OKB's storage rules decide who finds them.
-- The plugins scope holds the business's plugin releases, as does any scope whose code starts plugins_.
-- File search leaves them all out.
-- A search across every scope ranks the reference scope's files apart, returned as reference_hits,
-- and leaves out each person's sessions scope, whose code starts sessions_, searched only by name.

-- The scopes that exist now, with the files already in their buckets.
select file_search.index_bucket(code) from okb.scope where code<>'plugins' and not starts_with(code, 'plugins_');
update file_search.indexed_bucket set ranked_apart=(bucket_id='reference'), searched_by_default=not starts_with(bucket_id, 'sessions_')
where bucket_id in (select code from okb.scope);

-- Each scope created later, with its bucket. Owned by postgres, like the bucket trigger.
create function okb_storage.index_scope_bucket() returns trigger
language plpgsql security definer set search_path=pg_catalog as $$
begin
 if new.code<>'plugins' and not starts_with(new.code, 'plugins_') then
  perform file_search.index_bucket(new.code);
  update file_search.indexed_bucket set ranked_apart=(new.code='reference'), searched_by_default=not starts_with(new.code, 'sessions_')
  where bucket_id=new.code;
 end if;
 return new;
end $$;
revoke all on function okb_storage.index_scope_bucket() from public, anon, authenticated;
create trigger scope_file_search after insert on okb.scope
 for each row execute function okb_storage.index_scope_bucket();

-- Each file whose text file search takes gets its jobs, as okb_private.file_text_jobs says: an embed job for a
-- person's computer, and, while the graph reader is off, a connections job for a Claude Code session.
create or replace trigger file_text_jobs after update of state on file_search.file_version
 for each row when (new.state='extracted' and old.state is distinct from 'extracted') execute function okb_private.file_text_jobs();

-- Each file that waits for its text gets an extract job, as okb_private.file_read_jobs says, for a person's computer to
-- read it before file search's hosted worker.
create or replace trigger file_read_jobs after insert or update of state on file_search.file_version
 for each row when (new.state='waiting') execute function okb_private.file_read_jobs();

-- Each file whose text file search takes is a new item, as okb_private.file_new_items says, and each saved attachment
-- whose text it takes, or cannot, brings its email nearer to triage.
create or replace trigger file_new_items after update of state on file_search.file_version
 for each row when (old.state='waiting' and new.state in ('extracted','no_text','unsupported','failed')) execute function okb_private.file_new_items();
