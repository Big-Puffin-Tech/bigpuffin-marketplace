-- 0029-keep-current
-- base: 3da7257
-- redeploy: source-watch, source-alert
-- A business's own systems kept current while its people work. A source that sends alerts, such as GitHub, Linear or
-- Fireflies, calls the hosted function source-alert, which checks the alert's signature with the source's signing
-- secret from the Vault and records only the source and the time in okb_private.source_change. okb_changed_sources
-- gives the sources changed since their last fetch, in scopes the person reads, and okb_clear_change marks one fetched,
-- for a person who may change files in its scope. A calendar's private feed address, typed on the sources card, is kept
-- in the Vault, and the hosted function source-watch fetches it every 15 minutes and copies its events, as rows, to the
-- source calendar_<label>, only when the feed changed. okb_list_watched gives an administrator each feed and each
-- source that sends alerts, never an address or a secret. The schedule calls source-watch only while a feed is kept.
-- The same text is in setup.sql and schedule.sql. Safe to run twice. Run as the postgres login.

-- ===================================================================
-- 8ap. Keeping a business's own systems current. Upgrade 0029-keep-current.
-- ===================================================================

-- Each source an alert said changed, and when, and when the change was last marked fetched. An alert keeps nothing
-- else: not its body, not who sent it.
create table if not exists okb_private.source_change (
 source text primary key check (source ~ '^[a-z][a-z0-9_]{0,62}$'),
 changed_at timestamptz not null,
 cleared_at timestamptz
);
revoke all on okb_private.source_change from public, anon, authenticated;

-- Each source that sends alerts, the kind of signature its alerts carry, and its signing secret's id in the Vault, where
-- the secret is kept as source_alert_<source>.
create table if not exists okb_private.source_alert (
 source text primary key check (source ~ '^[a-z][a-z0-9_]{0,62}$'),
 kind text not null check (kind in ('github','linear','fireflies')),
 secret_id uuid not null,
 changed_by uuid not null references okb.actor(actor_id),
 changed_at timestamptz not null default clock_timestamp()
);
revoke all on okb_private.source_alert from public, anon, authenticated;

-- Each calendar feed kept on the sources card: its label, the source its events are copied to, the scope that source
-- was saved in, and its address's id in the Vault, where the address is kept as calendar_feed_<label>. The rest is
-- what the last fetch learned: the feed's ETag and Last-Modified, which the next fetch sends back, the SHA-256 of its
-- body, and when it was checked and copied, how many events it held, and what went wrong, never the address.
create table if not exists okb_private.calendar_feed (
 label text primary key check (label ~ '^[a-z][a-z0-9_]{0,39}$'),
 source text not null unique check (source='calendar_'||label),
 scope text not null check (scope ~ '^systems(_[a-z0-9_]{1,55})?$'),
 secret_id uuid not null,
 etag text check (length(etag)<=1000),
 last_modified text check (length(last_modified)<=100),
 sha256 text check (sha256 ~ '^[0-9a-f]{64}$'),
 last_checked timestamptz,
 last_copy timestamptz,
 events integer,
 last_error text check (length(last_error)<=500),
 changed_by uuid not null references okb.actor(actor_id),
 changed_at timestamptz not null default clock_timestamp()
);
revoke all on okb_private.calendar_feed from public, anon, authenticated;

-- The sources an alert said changed since their last fetch, in the scopes the person reads, the oldest change first.
-- A source with no record in such a scope is left out.
create or replace function okb.okb_changed_sources() returns table(source text, changed_at timestamptz)
language plpgsql stable security definer set search_path=pg_catalog as $$
#variable_conflict use_column
declare readable text[];
begin
 perform okb_private.read_actor();
 readable:=array(select okb_storage.usable_buckets('read'));
 return query select c.source, c.changed_at from okb_private.source_change c
  where c.changed_at>coalesce(c.cleared_at,'-infinity'::timestamptz)
   and exists (select 1 from okb_private.sources() s where s.source=c.source and s.scope=any(readable))
  order by c.changed_at, c.source;
end $$;

-- Marks a source's change fetched, once what changed is saved, up to p_seen: the changed_at okb_changed_sources gave
-- when the fetch began, to the millisecond, as a client gives it. An alert that arrived after that lists the source
-- again. Only a person who may change files in the source's scope marks one; a refusal is logged.
create or replace function okb.okb_clear_change(p_source text, p_seen timestamptz default null) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare s jsonb; c okb_private.source_change;
begin
 perform okb_private.current_actor();
 s:=okb_private.source_of(p_source);
 if s is null or not ((s->>'scope')=any(array(select okb_storage.usable_buckets('edit')))) then
  return okb_private.log_refusal('okb_clear_change', 'Refused: no source by that name is in a scope where you may change files', s->>'scope', 'model', null);
 end if;
 update okb_private.source_change set cleared_at=greatest(coalesce(cleared_at,'-infinity'::timestamptz), least(coalesce(p_seen + interval '1 millisecond', now()), now()))
  where source=s->>'source' returning * into c;
 return jsonb_build_object('source', s->>'source', 'cleared', c.source is not null, 'changed_at', c.changed_at, 'cleared_at', c.cleared_at);
end $$;
revoke all on function okb.okb_changed_sources(), okb.okb_clear_change(text,timestamptz) from public, anon;
grant execute on function okb.okb_changed_sources(), okb.okb_clear_change(text,timestamptz) to authenticated;

-- What the sources card shows an administrator: each calendar feed and each source that sends alerts, with where its
-- last check got to. Never an address or a secret.
create or replace function okb.okb_list_watched() returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare a okb.actor;
begin
 a:=okb_private.read_actor();
 if a.actor_kind is distinct from 'human' or a.authority_class is distinct from 'administrator' then
  raise exception 'Only an administrator lists what Big Puffin keeps current' using errcode='42501';
 end if;
 return jsonb_build_object(
  'feeds', coalesce((select jsonb_agg(jsonb_build_object('label', f.label, 'source', f.source, 'scope', f.scope, 'last_checked', f.last_checked,
    'last_copy', f.last_copy, 'events', f.events, 'last_error', f.last_error) order by f.label) from okb_private.calendar_feed f), '[]'::jsonb),
  'alerts', coalesce((select jsonb_agg(jsonb_build_object('source', x.source, 'kind', x.kind, 'changed_at', x.changed_at,
    'last_alert', (select c.changed_at from okb_private.source_change c where c.source=x.source)) order by x.source)
   from okb_private.source_alert x), '[]'::jsonb));
end $$;
revoke all on function okb.okb_list_watched() from public, anon;
grant execute on function okb.okb_list_watched() to authenticated;

-- ---- The hosted functions' side, run with their own database login. Nobody signed in calls these. ----

-- Whether an actor is an administrator who is a person and may act now.
create or replace function okb_private.watch_administrator(p_actor uuid) returns boolean
language sql stable security definer set search_path=pg_catalog as $$
 select exists (select 1 from okb.actor a join okb.actor h on h.actor_id=a.accountable_human_id
  where a.actor_id=p_actor and a.enabled and a.authority_class='administrator' and a.actor_kind='human' and h.enabled)
$$;

-- Keeps one secret in the Vault by its name, adding it or changing its value, and gives its id.
create or replace function okb_private.keep_watch_secret(p_name text, p_value text, p_description text) returns uuid
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare id uuid;
begin
 perform pg_advisory_xact_lock(hashtextextended(p_name, 19483));
 select s.id into id from vault.secrets s where s.name=p_name;
 if id is null then id:=vault.create_secret(p_value, p_name, p_description);
 else perform vault.update_secret(id, p_value); end if;
 return id;
end $$;

-- Keeps a calendar feed's address in the Vault, for an administrator, with the source its events go to and that
-- source's scope. A new address forgets what the last fetch learned, so the next fetch copies the feed whole.
create or replace function okb_private.keep_calendar_feed(p_label text, p_address text, p_scope text, p_by uuid) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare l text:=lower(btrim(coalesce(p_label,''))); id uuid;
begin
 if not okb_private.watch_administrator(p_by) then raise exception 'Only an administrator keeps a calendar feed' using errcode='42501'; end if;
 if l !~ '^[a-z][a-z0-9_]{0,39}$' then
  raise exception 'A feed''s label is lowercase letters, digits and _, at most 40, starting with a letter' using errcode='22023';
 end if;
 if coalesce(p_address,'') !~ '^https://[^[:space:]]+$' or length(p_address)>2000 then
  raise exception 'A calendar''s address starts with https://' using errcode='22023';
 end if;
 id:=okb_private.keep_watch_secret('calendar_feed_'||l, p_address, 'The private address of the calendar feed '||l||', kept from the sources card');
 insert into okb_private.calendar_feed(label, source, scope, secret_id, changed_by) values (l, 'calendar_'||l, p_scope, id, p_by)
 on conflict (label) do update set scope=excluded.scope, secret_id=excluded.secret_id, etag=null, last_modified=null, sha256=null,
  last_error=null, changed_by=excluded.changed_by, changed_at=clock_timestamp();
 return jsonb_build_object('label', l, 'source', 'calendar_'||l, 'scope', p_scope);
end $$;

-- Removes a calendar feed and its address, for an administrator. Its copies stay. True when there was one.
create or replace function okb_private.drop_calendar_feed(p_label text, p_by uuid) returns boolean
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare l text:=lower(btrim(coalesce(p_label,''))); gone boolean;
begin
 if not okb_private.watch_administrator(p_by) then raise exception 'Only an administrator removes a calendar feed' using errcode='42501'; end if;
 delete from okb_private.calendar_feed where label=l;
 gone:=found;
 delete from vault.secrets where name='calendar_feed_'||l;
 return gone;
end $$;

-- Keeps a source's signing secret in the Vault, for an administrator, with the kind of signature its alerts carry.
create or replace function okb_private.keep_alert_secret(p_source text, p_kind text, p_secret text, p_by uuid) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare s text:=lower(btrim(coalesce(p_source,''))); id uuid;
begin
 if not okb_private.watch_administrator(p_by) then raise exception 'Only an administrator keeps a signing secret' using errcode='42501'; end if;
 if s !~ '^[a-z][a-z0-9_]{0,62}$' then raise exception 'Name the source, as okb_list_sources gives it' using errcode='22023'; end if;
 if p_kind is null or p_kind not in ('github','linear','fireflies') then raise exception 'An alert''s kind is github, linear or fireflies' using errcode='22023'; end if;
 if length(coalesce(p_secret,''))<8 or length(p_secret)>1000 then raise exception 'A signing secret is 8 to 1,000 characters' using errcode='22023'; end if;
 id:=okb_private.keep_watch_secret('source_alert_'||s, p_secret, 'The secret '||s||'''s alerts are signed with, kept from the sources card');
 insert into okb_private.source_alert(source, kind, secret_id, changed_by) values (s, p_kind, id, p_by)
 on conflict (source) do update set kind=excluded.kind, secret_id=excluded.secret_id, changed_by=excluded.changed_by, changed_at=clock_timestamp();
 return jsonb_build_object('source', s, 'kind', p_kind);
end $$;

-- Removes a source's signing secret, for an administrator, so its alerts are refused. True when there was one.
create or replace function okb_private.drop_alert_secret(p_source text, p_by uuid) returns boolean
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare s text:=lower(btrim(coalesce(p_source,''))); gone boolean;
begin
 if not okb_private.watch_administrator(p_by) then raise exception 'Only an administrator removes a signing secret' using errcode='42501'; end if;
 delete from okb_private.source_alert where source=s;
 gone:=found;
 delete from vault.secrets where name='source_alert_'||s;
 return gone;
end $$;

-- What source-alert checks an alert with: the kind of signature the source's alerts carry and its signing secret, or
-- null when the source has none.
create or replace function okb_private.alert_secret(p_source text) returns jsonb
language sql stable security definer set search_path=pg_catalog as $$
 select jsonb_build_object('kind', a.kind, 'secret', s.decrypted_secret)
 from okb_private.source_alert a join vault.decrypted_secrets s on s.id=a.secret_id where a.source=p_source
$$;

-- Records that a source changed, now. When the change was last marked fetched stays as it is.
create or replace function okb_private.mark_source_changed(p_source text) returns void
language sql volatile security definer set search_path=pg_catalog as $$
 insert into okb_private.source_change(source, changed_at) values (p_source, now())
 on conflict (source) do update set changed_at=excluded.changed_at
$$;

-- Called by the schedule schedule.sql sets up: calls source-watch with the jobs secret to fetch each calendar feed, only
-- while there is one. Returns whether it called.
create or replace function okb_private.watch_dispatch(p_mode text) returns boolean
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare address text; secret text;
begin
 if p_mode is distinct from 'calendar' then raise exception 'source-watch''s mode is calendar' using errcode='22023'; end if;
 if not exists (select 1 from okb_private.calendar_feed) then return false; end if;
 select decrypted_secret into address from vault.decrypted_secrets where name='file_search_project_url';
 select decrypted_secret into secret from vault.decrypted_secrets where name='okb_jobs_secret';
 if address is null or secret is null then
  raise exception 'The project address or the jobs secret is missing from Vault: run schedule.sql' using errcode='55000';
 end if;
 perform net.http_post(url:=address||'/functions/v1/source-watch', body:=jsonb_build_object('mode', p_mode),
  headers:=jsonb_build_object('Content-Type','application/json','Authorization','Bearer '||secret), timeout_milliseconds:=150000);
 return true;
end $$;
revoke all on function okb_private.watch_administrator(uuid), okb_private.keep_watch_secret(text,text,text),
 okb_private.keep_calendar_feed(text,text,text,uuid), okb_private.drop_calendar_feed(text,uuid),
 okb_private.keep_alert_secret(text,text,text,uuid), okb_private.drop_alert_secret(text,uuid), okb_private.alert_secret(text),
 okb_private.mark_source_changed(text), okb_private.watch_dispatch(text) from public, anon, authenticated;

notify pgrst, 'reload schema';

-- The schedule, as schedule.sql sets it: every 15 minutes a fetch of each calendar feed, calling source-watch only while
-- there is one.
select cron.schedule('okb-watch-calendar', '*/15 * * * *', 'select okb_private.watch_dispatch(''calendar'')');

insert into okb_private.schema_upgrade(id) values ('0029-keep-current') on conflict (id) do nothing;
