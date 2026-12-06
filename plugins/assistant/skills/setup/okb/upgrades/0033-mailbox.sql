-- 0033-mailbox
-- base: e687aebc
-- redeploy: okb-mail, source-watch
-- A business's mailboxes. okb_private.mailbox holds where each mailbox is, who signs in to it, its From address, its
-- SMTP host and port, its signatures, and whether source-watch keeps it current; never its password, which the hosted
-- function okb-mail keeps in the Vault as imap_<name> once an administrator types it on the mail setup card.
-- okb_save_mailbox, okb_save_mailbox_signature, okb_list_mailboxes and okb_set_mailbox_watch are an administrator's
-- alone, and a refusal is logged. A mailbox kept current is checked every 5 minutes by source-watch, which copies only
-- new messages of its inbox and Sent folder, as rows, to the source mail_<mailbox> in the scope systems_mail_<mailbox>.
-- okb_private.mailbox_watch keeps where each check got to, and okb_private.mail_known_domain the domains the mailbox's
-- Sent folder wrote to, which the intake's phishing checks read. okb_list_watched gives each mailbox too. The schedule
-- calls source-watch's mail mode only while a mailbox is kept current. The same text is in setup.sql and schedule.sql.
-- Safe to run twice. Run as the postgres login.

-- ===================================================================
-- 8ar. Mailboxes. Upgrade 0033-mailbox.
-- ===================================================================

-- Where each mailbox is and who signs in to it, one row per mailbox. A mailbox with an SMTP host sends as well as drafts:
-- ports 587, 25 and 2525 use STARTTLS and any other port implicit TLS. watch is whether source-watch keeps it current.
create table if not exists okb_private.mailbox (
 name text primary key check (name ~ '^[a-z0-9][a-z0-9_-]{0,39}$'),
 host text not null,
 port int not null default 993 check (port between 1 and 65535),
 username text not null,
 address text check (address is null or (length(address)<=320 and address ~ '^[^@\s<>,;"]+@[^@\s<>,;"]+\.[^@\s<>,;"]+$')),
 smtp_host text,
 smtp_port int not null default 465 check (smtp_port between 1 and 65535),
 signature text,
 signature_html text check (signature_html is null or length(signature_html)<=50000),
 watch boolean not null default false,
 updated_at timestamptz not null default now()
);
revoke all on okb_private.mailbox from public, anon, authenticated;

-- Where source-watch's last check of a mailbox got to: the inbox's and the Sent folder's UIDVALIDITY and UIDNEXT, the
-- UIDNEXT a folder's history copy began at while it has messages to take, when it checked and copied, how many messages
-- it has copied, what went wrong, never a password, and since when a check holds it, so two checks never copy the same
-- messages.
create table if not exists okb_private.mailbox_watch (
 name text primary key references okb_private.mailbox(name) on delete cascade on update cascade,
 uidvalidity text check (length(uidvalidity)<=40),
 uidnext bigint check (uidnext>=0),
 history_until bigint check (history_until>=0),
 sent_uidvalidity text check (length(sent_uidvalidity)<=40),
 sent_uidnext bigint check (sent_uidnext>=0),
 sent_history_until bigint check (sent_history_until>=0),
 last_checked timestamptz,
 last_copy timestamptz,
 copied bigint not null default 0,
 last_error text check (length(last_error)<=500),
 running_since timestamptz
);
revoke all on okb_private.mailbox_watch from public, anon, authenticated;

-- The domains the person has written to from each mailbox, as its Sent folder's copies give them. A mailbox's check
-- reads them to find an inbox email suspect: a Reply-To on a domain written to is not suspect, and a From domain that
-- looks like one written to, without being it, is.
create table if not exists okb_private.mail_known_domain (
 mailbox text not null references okb_private.mailbox(name) on delete cascade on update cascade,
 domain text not null check (length(domain) between 1 and 253),
 first_seen timestamptz not null default now(),
 primary key (mailbox, domain)
);
revoke all on okb_private.mail_known_domain from public, anon, authenticated;

-- Whether the person signed in is an administrator who is a person, and not one of Big Puffin's staff: a business's
-- email is read and sent by its own people alone, as a shared login is opened by them alone, whatever authority the
-- staff's actor is given.
create or replace function okb_private.mail_administrator() returns boolean
language plpgsql stable security definer set search_path=pg_catalog as $$
declare a okb.actor;
begin
 a:=okb_private.read_actor();
 return a.actor_kind='human' and a.authority_class='administrator' and not coalesce(a.provider,false);
end $$;
revoke all on function okb_private.mail_administrator() from public, anon, authenticated;

-- One mailbox as an administrator sees it. Never a password.
create or replace function okb_private.mailbox_json(m okb_private.mailbox) returns jsonb
language sql stable security definer set search_path=pg_catalog as $$
 select jsonb_build_object('name',m.name,'host',m.host,'port',m.port,'username',m.username,'address',m.address,'smtp_host',m.smtp_host,
  'smtp_port',m.smtp_port,'signature',m.signature,'signature_html',m.signature_html,'watch',m.watch,
  'source','mail_'||replace(m.name,'-','_'),'updated_at',m.updated_at)
$$;
revoke all on function okb_private.mailbox_json(okb_private.mailbox) from public, anon, authenticated;

-- Saves a mailbox's settings: adds it, or changes the one that has the name. Only an administrator saves one; a refusal
-- is logged. The name is lowercase letters, digits, _ and -, at most 40, and starts with a letter or digit. The From
-- address is one email address, the username when none is given. The plain-text signature is at most 2,000 characters.
-- Two mailboxes never share a source: a name that is another mailbox's with - and _ swapped is refused, since each
-- copies to mail_<name> with - made _. A change to where the mailbox is or who signs in to it, its host, port, username, SMTP host or SMTP port, removes its
-- kept password from the Vault and stops keeping it current, so a kept password is never sent to a server it was not
-- typed for: it is set up again on the mail setup card. Otherwise whether it is kept current stays as it was. Answers
-- the saved row, never a password.
create or replace function okb.okb_save_mailbox(p_name text, p_host text, p_port int, p_username text, p_address text default null,
 p_smtp_host text default null, p_smtp_port int default 465, p_signature text default null) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog set "TimeZone" to 'UTC' as $$
declare n text:=lower(btrim(coalesce(p_name,''))); h text:=lower(btrim(coalesce(p_host,''))); u text:=btrim(coalesce(p_username,''));
 e text:=nullif(btrim(coalesce(p_address,'')),''); sh text:=nullif(lower(btrim(coalesce(p_smtp_host,''))),'');
 sig text:=nullif(btrim(coalesce(p_signature,''),E' \n\r\t'),'');
 dns constant text:='^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*$'; m okb_private.mailbox;
begin
 perform okb_private.current_actor();
 if not okb_private.mail_administrator() then
  return okb_private.log_refusal('okb_save_mailbox', 'Refused: only an administrator saves a mailbox', null, null, null);
 end if;
 if n !~ '^[a-z0-9][a-z0-9_-]{0,39}$' then
  raise exception 'A mailbox name is lowercase letters, digits, _ and -, at most 40, starting with a letter or digit, as p_name' using errcode='22023';
 end if;
 if length(h)>253 or h !~ dns then raise exception 'Give the mailbox''s host as a DNS name: letters, digits and inner hyphens in dot-separated labels of at most 63, at most 253 in all, as p_host' using errcode='22023'; end if;
 if p_port is null or p_port<1 or p_port>65535 then raise exception 'The port is from 1 to 65535, as p_port' using errcode='22023'; end if;
 if u='' or length(u)>320 or u ~ '[[:cntrl:]]' then raise exception 'Give the username, at most 320 characters and no control characters, as p_username' using errcode='22023'; end if;
 e:=coalesce(e,u);
 if length(e)>320 or e !~ '^[^@\s<>,;"]+@[^@\s<>,;"]+\.[^@\s<>,;"]+$' then
  raise exception 'Give the From address as one email address, such as ann@example.com, as p_address' using errcode='22023';
 end if;
 if sh is not null and (length(sh)>253 or sh !~ dns) then
  raise exception 'Give the SMTP host as a DNS name, as p_smtp_host, or none for a mailbox that only drafts' using errcode='22023';
 end if;
 if p_smtp_port is null or p_smtp_port<1 or p_smtp_port>65535 then raise exception 'The SMTP port is from 1 to 65535, as p_smtp_port' using errcode='22023'; end if;
 if length(sig)>2000 then raise exception 'The signature is at most 2,000 characters, as p_signature' using errcode='22023'; end if;
 if exists (select 1 from okb_private.mailbox x where x.name<>n and replace(x.name,'-','_')=replace(n,'-','_')) then
  raise exception 'The mailbox name "%" copies to the same source as another mailbox''s: give it a name that differs by more than - and _', n using errcode='22023';
 end if;
 select * into m from okb_private.mailbox where name=n for update;
 if m.name is not null and (m.host, m.port, m.username, m.smtp_host, m.smtp_port) is distinct from (h, p_port, u, sh, p_smtp_port) then
  delete from vault.secrets where name='imap_'||n;
  update okb_private.mailbox set watch=false where name=n;
 end if;
 insert into okb_private.mailbox(name,host,port,username,address,smtp_host,smtp_port,signature,updated_at)
 values(n,h,p_port,u,e,sh,p_smtp_port,sig,clock_timestamp())
 on conflict (name) do update set host=excluded.host, port=excluded.port, username=excluded.username, address=excluded.address,
  smtp_host=excluded.smtp_host, smtp_port=excluded.smtp_port, signature=excluded.signature, updated_at=excluded.updated_at
 returning * into m;
 return okb_private.mailbox_json(m);
end $$;

-- Sets a mailbox's plain-text signature, its HTML signature or both, for an administrator; a refusal is logged. A part
-- given as null is kept, and a part given as an empty string, or as spaces alone, is removed. The plain-text signature is
-- at most 2,000 characters and the HTML one at most 50,000. Answers the mailbox as it is now stored.
create or replace function okb.okb_save_mailbox_signature(p_name text, p_text text default null, p_html text default null) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog set "TimeZone" to 'UTC' as $$
declare n text:=lower(btrim(coalesce(p_name,''))); t text:=btrim(p_text,E' \n\r\t'); h text:=btrim(p_html,E' \n\r\t'); m okb_private.mailbox;
begin
 perform okb_private.current_actor();
 if not okb_private.mail_administrator() then
  return okb_private.log_refusal('okb_save_mailbox_signature', 'Refused: only an administrator sets a mailbox''s signature', null, null, null);
 end if;
 if p_text is null and p_html is null then raise exception 'Give the plain-text signature as p_text, the HTML signature as p_html, or both' using errcode='22023'; end if;
 if length(t)>2000 then raise exception 'The signature is at most 2,000 characters, as p_text' using errcode='22023'; end if;
 if length(h)>50000 then raise exception 'The HTML signature is at most 50,000 characters, as p_html' using errcode='22023'; end if;
 update okb_private.mailbox set
  signature=case when p_text is null then signature else nullif(t,'') end,
  signature_html=case when p_html is null then signature_html else nullif(h,'') end,
  updated_at=clock_timestamp()
 where name=n returning * into m;
 if m.name is null then raise exception 'No mailbox is named "%"', n using errcode='22023'; end if;
 return okb_private.mailbox_json(m);
end $$;

-- Every mailbox's settings, by name, for an administrator. Never a password.
create or replace function okb.okb_list_mailboxes() returns jsonb
language plpgsql stable security definer set search_path=pg_catalog set "TimeZone" to 'UTC' as $$
begin
 if not okb_private.mail_administrator() then raise exception 'Only an administrator lists mailboxes' using errcode='42501'; end if;
 return jsonb_build_object('items',coalesce((select jsonb_agg(okb_private.mailbox_json(m) order by m.name) from okb_private.mailbox m),'[]'::jsonb));
end $$;

-- Switches source-watch's check of a mailbox on or off, for an administrator; a refusal is logged. Answers the mailbox,
-- whether it is kept current, and the source its messages are copied to. Turning it off keeps where the check got to.
create or replace function okb.okb_set_mailbox_watch(p_name text, p_on boolean) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare n text:=lower(btrim(coalesce(p_name,''))); m okb_private.mailbox;
begin
 perform okb_private.current_actor();
 if not okb_private.mail_administrator() then
  return okb_private.log_refusal('okb_set_mailbox_watch', 'Refused: only an administrator keeps a mailbox current', null, null, null);
 end if;
 update okb_private.mailbox set watch=coalesce(p_on,false) where name=n returning * into m;
 if m.name is null then raise exception 'No mailbox is named "%"', n using errcode='22023'; end if;
 return jsonb_build_object('name', m.name, 'watch', m.watch, 'source', 'mail_'||replace(m.name,'-','_'));
end $$;
revoke all on function okb.okb_save_mailbox(text,text,int,text,text,text,int,text), okb.okb_save_mailbox_signature(text,text,text),
 okb.okb_list_mailboxes(), okb.okb_set_mailbox_watch(text,boolean) from public, anon;
grant execute on function okb.okb_save_mailbox(text,text,int,text,text,text,int,text), okb.okb_save_mailbox_signature(text,text,text),
 okb.okb_list_mailboxes(), okb.okb_set_mailbox_watch(text,boolean) to authenticated;

-- What the sources card shows an administrator: each mailbox, whether it is kept current, each calendar feed and each
-- source that sends alerts, with where its last check got to. Never an address, a secret or a password.
create or replace function okb.okb_list_watched() returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare a okb.actor;
begin
 a:=okb_private.read_actor();
 if a.actor_kind is distinct from 'human' or a.authority_class is distinct from 'administrator' then
  raise exception 'Only an administrator lists what Big Puffin keeps current' using errcode='42501';
 end if;
 return jsonb_build_object(
  'mailboxes', coalesce((select jsonb_agg(jsonb_build_object('name', m.name, 'source', 'mail_'||replace(m.name,'-','_'), 'watch', m.watch,
    'last_checked', w.last_checked, 'last_copy', w.last_copy, 'copied', coalesce(w.copied,0), 'last_error', w.last_error) order by m.name)
   from okb_private.mailbox m left join okb_private.mailbox_watch w on w.name=m.name), '[]'::jsonb),
  'feeds', coalesce((select jsonb_agg(jsonb_build_object('label', f.label, 'source', f.source, 'scope', f.scope, 'last_checked', f.last_checked,
    'last_copy', f.last_copy, 'events', f.events, 'last_error', f.last_error) order by f.label) from okb_private.calendar_feed f), '[]'::jsonb),
  'alerts', coalesce((select jsonb_agg(jsonb_build_object('source', x.source, 'kind', x.kind, 'changed_at', x.changed_at,
    'last_alert', (select c.changed_at from okb_private.source_change c where c.source=x.source)) order by x.source)
   from okb_private.source_alert x), '[]'::jsonb));
end $$;

-- Called by the schedule schedule.sql sets up: calls source-watch with the jobs secret to check each mailbox kept current
-- (mode mail) or each calendar feed (mode calendar), only while there is one. Returns whether it called.
create or replace function okb_private.watch_dispatch(p_mode text) returns boolean
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare address text; secret text;
begin
 if p_mode='mail' then
  if not exists (select 1 from okb_private.mailbox where watch) then return false; end if;
 elsif p_mode='calendar' then
  if not exists (select 1 from okb_private.calendar_feed) then return false; end if;
 else
  raise exception 'source-watch''s mode is mail or calendar' using errcode='22023';
 end if;
 select decrypted_secret into address from vault.decrypted_secrets where name='file_search_project_url';
 select decrypted_secret into secret from vault.decrypted_secrets where name='okb_jobs_secret';
 if address is null or secret is null then
  raise exception 'The project address or the jobs secret is missing from Vault: run schedule.sql' using errcode='55000';
 end if;
 perform net.http_post(url:=address||'/functions/v1/source-watch', body:=jsonb_build_object('mode', p_mode),
  headers:=jsonb_build_object('Content-Type','application/json','Authorization','Bearer '||secret), timeout_milliseconds:=150000);
 return true;
end $$;
revoke all on function okb_private.watch_dispatch(text) from public, anon, authenticated;

-- A person's rows reach the intake only as a copy, as upgrade 0031 says. A mailbox's source, mail_<mailbox>, is refused
-- here as a calendar feed's is, since source-watch copies each mailbox set up in Big Puffin itself.
create or replace function okb.okb_note_new_items(p_source text, p_object text, p_items jsonb, p_history boolean default false)
returns jsonb language plpgsql volatile security definer set search_path=pg_catalog as $$
declare s jsonb;
begin
 perform okb_private.lock_writes();
 perform okb_private.current_actor();
 s:=okb_private.source_of(p_source);
 if s is null or not ((s->>'scope')=any(array(select okb_storage.usable_buckets('read'))))
  or not ((s->>'scope')=any(array(select okb_storage.usable_buckets('edit')))) then
  return okb_private.log_refusal('okb_note_new_items', 'Refused: no source by that name is in a scope where you may change files', s->>'scope', 'model', null);
 end if;
 if exists (select 1 from okb_private.calendar_feed f where f.source=s->>'source')
  or exists (select 1 from okb_private.mailbox m where 'mail_'||replace(m.name,'-','_')=s->>'source') then
  return okb_private.log_refusal('okb_note_new_items', 'Refused: OKB copies this source itself', s->>'scope', 'model', null);
 end if;
 if jsonb_typeof(coalesce(p_items, '[]'::jsonb))<>'array' or jsonb_array_length(coalesce(p_items, '[]'::jsonb))>0 then
  return okb_private.log_refusal('okb_note_new_items', 'Refused: new items come from a source''s copy', s->>'scope', 'model', null);
 end if;
 return okb_private.note_new_items(s->>'scope', s->>'source', p_object, '[]'::jsonb, p_history);
end $$;

notify pgrst, 'reload schema';

-- The schedule, as schedule.sql sets it: every 5 minutes a check of each mailbox kept current, calling source-watch only
-- while there is one.
select cron.schedule('okb-watch-mail', '*/5 * * * *', 'select okb_private.watch_dispatch(''mail'')');

insert into okb_private.schema_upgrade(id) values ('0033-mailbox') on conflict (id) do nothing;
