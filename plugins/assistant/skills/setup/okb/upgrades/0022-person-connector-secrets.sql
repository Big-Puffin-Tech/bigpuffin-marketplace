-- 0022-person-connector-secrets
-- base: 1011c0e
-- Each person's own sign-in to a connector's account, such as their own Slack sign-in through Big Puffin's own app:
-- okb_private.person_connector_secret keeps it sealed by Big Puffin's connector, one row for each connector, account and
-- person, and okb_person_connector_secret_get and okb_person_connector_secret_set read and change the calling person's own
-- row alone. The same text is in setup.sql. Safe to run twice. Run as the postgres login.

-- ===================================================================
-- 8aj. Each person's own sign-in to a connector's account. Upgrade 0022-person-connector-secrets.
-- ===================================================================
-- A person may connect their own account in a workspace an administrator has connected, such as their own Slack sign-in,
-- through Big Puffin's own app. Big Puffin's connector seals the person's token with the same key as an account's keys,
-- and keeps it here, as the person, one row for each connector, account and person. Only the person's own sign-in reads
-- or changes their row, through the two functions below: no administrator, other person or Big Puffin's staff reads it
-- through the database, and no function takes another person's id. An account's keys are not deleted while any person's
-- own sign-in to it is kept: each person's token must first be revoked with the system, which only the Worker can do.
set role okb_owner;
create table if not exists okb_private.person_connector_secret (
 connector text not null check (connector ~ '^[a-z][a-z0-9-]{1,30}$'),
 account text not null check (account ~ '^[a-z0-9][a-z0-9_-]{0,30}$'),
 actor_id uuid not null references okb.actor(actor_id),
 ciphertext text not null check (ciphertext ~ '^[A-Za-z0-9+/]+={0,2}$' and length(ciphertext)<=16000),
 nonce text not null check (nonce ~ '^[A-Za-z0-9+/]{16}$'),
 identity text check (identity is null or (btrim(identity)<>'' and length(identity)<=200)),
 set_at timestamptz not null default clock_timestamp(),
 primary key (connector, account, actor_id),
 foreign key (connector, account) references okb_private.connector_secret(connector, account)
);
alter table okb_private.person_connector_secret enable row level security;
revoke all on okb_private.person_connector_secret from public, anon, authenticated;
grant select, insert, update, delete on okb_private.person_connector_secret to okb_writer;
grant select on okb_private.person_connector_secret to okb_reader;
reset role;

drop policy if exists person_connector_secret_writer_all on okb_private.person_connector_secret;
create policy person_connector_secret_writer_all on okb_private.person_connector_secret for all to okb_writer using (true) with check (true);
drop policy if exists person_connector_secret_reader_read on okb_private.person_connector_secret;
create policy person_connector_secret_reader_read on okb_private.person_connector_secret for select to okb_reader using (true);

grant create on schema okb to okb_reader;
set role okb_reader;
-- With an account, the person's own sealed token for it, for the Worker to open for one call, or null when the person
-- has not connected it. With no account, each account of the connector an administrator has connected, and whether the
-- person has connected their own sign-in to it, with no ciphertext.
create or replace function okb.okb_person_connector_secret_get(p_connector text, p_account text default null) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare a okb.actor; c text:=lower(btrim(coalesce(p_connector,''))); n text:=lower(btrim(coalesce(p_account,'')));
begin
 a:=okb_private.read_actor();
 if n='' then
  return jsonb_build_object('connector',c,'accounts',coalesce((select jsonb_agg(jsonb_build_object('account',s.account,
   'connected',p.actor_id is not null,'identity',p.identity,'set_at',p.set_at) order by s.account)
   from okb_private.connector_secret s left join okb_private.person_connector_secret p
    on p.connector=s.connector and p.account=s.account and p.actor_id=a.actor_id
   where s.connector=c),'[]'::jsonb));
 end if;
 return (select jsonb_build_object('connector',p.connector,'account',p.account,'ciphertext',p.ciphertext,'nonce',p.nonce,
  'identity',p.identity,'set_at',p.set_at)
  from okb_private.person_connector_secret p where p.connector=c and p.account=n and p.actor_id=a.actor_id);
end $$;
reset role;
revoke create on schema okb from okb_reader;
revoke all on function okb.okb_person_connector_secret_get(text,text) from public, anon;
grant execute on function okb.okb_person_connector_secret_get(text,text) to authenticated;

grant create on schema okb to okb_writer;
set role okb_writer;
-- Keeps the person's own sealed token for an account an administrator has connected, replacing the one they held, or,
-- with no ciphertext, deletes it. A person alone keeps one, and only their own.
create or replace function okb.okb_person_connector_secret_set(p_connector text, p_account text, p_ciphertext text, p_nonce text,
 p_identity text default null) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare a okb.actor; c text:=lower(btrim(coalesce(p_connector,''))); n text:=lower(btrim(coalesce(p_account,''))); at timestamptz; k integer;
begin
 a:=okb_private.current_actor();
 if a.actor_kind<>'human' then raise exception 'Only a person connects their own sign-in' using errcode='42501'; end if;
 if p_ciphertext is null then
  delete from okb_private.person_connector_secret p where p.connector=c and p.account=n and p.actor_id=a.actor_id;
  get diagnostics k = row_count;
  return jsonb_build_object('connector',c,'account',n,'connected',false,'removed',k>0);
 end if;
 if not exists(select 1 from okb_private.connector_secret s where s.connector=c and s.account=n) then
  raise exception 'No administrator has connected the % account %, so no person connects their own sign-in to it',c,n using errcode='22023'; end if;
 insert into okb_private.person_connector_secret(connector,account,actor_id,ciphertext,nonce,identity)
 values(c,n,a.actor_id,p_ciphertext,p_nonce,nullif(btrim(coalesce(p_identity,'')),''))
 on conflict (connector,account,actor_id) do update set ciphertext=excluded.ciphertext, nonce=excluded.nonce,
  identity=excluded.identity, set_at=clock_timestamp()
 returning set_at into at;
 return jsonb_build_object('connector',c,'account',n,'connected',true,'set_at',at);
exception when check_violation then
 raise exception 'A person''s sign-in is the Worker''s sealed text, and its name is 200 characters at most' using errcode='23514';
end $$;
reset role;
revoke create on schema okb from okb_writer;
revoke all on function okb.okb_person_connector_secret_set(text,text,text,text,text) from public, anon;
grant execute on function okb.okb_person_connector_secret_set(text,text,text,text,text) to authenticated;
notify pgrst, 'reload schema';

insert into okb_private.schema_upgrade(id) values ('0022-person-connector-secrets') on conflict (id) do nothing;
