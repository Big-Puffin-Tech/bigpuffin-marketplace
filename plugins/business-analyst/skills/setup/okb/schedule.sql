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

-- Every minute, fail exhausted rows and call file-search-worker while a file waits for its text. The vectors are made on
-- the computers of the people signed in, by the okb command, so the schedule calls no embed or graph job.
select cron.schedule('file-search-work', '* * * * *', 'select file_search.dispatch()');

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

-- Check: the jobs, and the secrets by name. The secrets' values are never shown.
select jobname, schedule, active from cron.job where jobname in ('file-search-work', 'graph-reader', 'master-loads-due') order by jobname;
select name from vault.decrypted_secrets where name in ('file_search_worker_secret', 'file_search_project_url', 'graph_reader_secret') order by name;
