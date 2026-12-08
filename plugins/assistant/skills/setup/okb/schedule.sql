-- File search: the schedule that keeps files and chunks moving.
-- Run once, after file-search.sql and after the file-search-worker and file-search hosted
-- functions are deployed, in the SQL Editor as postgres (or through execute_sql).
-- Replace <project reference> first: the 20-character code in the project's web address.

create extension if not exists pg_net with schema extensions;
create extension if not exists pg_cron;

-- The worker secret, which only the database and file-search-worker read, and the project's address.
select vault.create_secret(replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''), 'file_search_worker_secret',
 'Shared secret the schedule sends to the file-search-worker hosted function');
select vault.create_secret('https://<project reference>.supabase.co', 'file_search_project_url',
 'The project''s own address, for the schedule''s calls to its hosted functions');

-- Every minute, fail exhausted rows and call file-search-worker while a file waits for its text, and while a part or a
-- sentence has waited longer than file_search.worker_settings' worker_wait, an hour, for the computer of a person signed
-- in to make its vector with bigpuffin embed. Entities' vectors are made on the computers alone, so it calls no graph job.
select cron.schedule('file-search-work', '* * * * *', 'select file_search.dispatch()');

-- Every minute, the running counts' changes a minute old folded into each file's tally, at most 10,000 a run.
select cron.schedule('file-search-tally', '* * * * *', 'select file_search.settle_work()');

-- The graph reader's secret, which only the database and graph-reader read, and its schedule: every 15 minutes,
-- call graph-reader while a batch is open, or, once the business's own Anthropic API key is in the Vault, while a part
-- waits and the month's cost is under the cap. Until an administrator sets that key, the call does nothing.
select vault.create_secret(replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''), 'graph_reader_secret',
 'Shared secret the schedule sends to the graph-reader hosted function')
where not exists (select 1 from vault.decrypted_secrets where name = 'graph_reader_secret');
select cron.schedule('graph-reader', '*/15 * * * *', 'select okb_private.graph_reader_dispatch()');

-- Each hour, each master list whose load is due raises its task, assigned to the person who set its schedule
-- (setup.sql's section 8ah).
select cron.schedule('master-loads-due', '7 * * * *', 'select okb_private.master_loads_due()');

-- The job queue's secret, which only the database and the hosted functions that run jobs read, and its schedule:
-- every minute, move a device job that waited too long to the hosted lane, close the jobs with nothing left to do, and
-- call the hosted function of each job kind switched on (setup.sql's section 8an). Every kind is off until then.
select vault.create_secret(replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''), 'okb_jobs_secret',
 'Shared secret the schedule sends to the hosted functions that run jobs')
where not exists (select 1 from vault.decrypted_secrets where name = 'okb_jobs_secret');
select cron.schedule('okb-jobs', '* * * * *', 'select okb_private.jobs_dispatch()');

-- Connected systems (setup.sql's section 8ao): every 15 minutes a hosted pull for each source an administrator switched
-- on, which queues none while every source is off, and each Sunday at 3am a drift job for each source's objects.
select cron.schedule('okb-sources', '*/15 * * * *', 'select okb_private.sources_dispatch()');
select cron.schedule('okb-drift', '0 3 * * 0', 'select okb_private.drift_dispatch()');

-- Keeping the business's own systems current (setup.sql's section 8ap): every 15 minutes a fetch of each calendar feed an
-- administrator keeps on the sources card, which calls source-watch only while there is one.
select cron.schedule('okb-watch-calendar', '*/15 * * * *', 'select okb_private.watch_dispatch(''calendar'')');

-- Mailboxes (setup.sql's section 8ar): every 5 minutes a check of each mailbox an administrator keeps current on the
-- mail setup card, which calls source-watch only while there is one.
select cron.schedule('okb-watch-mail', '*/5 * * * *', 'select okb_private.watch_dispatch(''mail'')');

-- Check: the jobs, and the secrets by name. The secrets' values are never shown.
select jobname, schedule, active from cron.job where jobname in ('file-search-tally', 'file-search-work', 'graph-reader', 'master-loads-due', 'okb-jobs', 'okb-sources', 'okb-drift', 'okb-watch-calendar', 'okb-watch-mail') order by jobname;
select name from vault.decrypted_secrets where name in ('file_search_worker_secret', 'file_search_project_url', 'graph_reader_secret', 'okb_jobs_secret') order by name;
