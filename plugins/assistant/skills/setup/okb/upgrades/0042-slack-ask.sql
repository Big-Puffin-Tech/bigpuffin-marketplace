-- 0042-slack-ask
-- base: new
-- redeploy: slack-ask
-- Asking in Slack. A person ties their Slack user to themselves only with their own Slack sign-in, which Big Puffin's
-- connector checks against their sign-in email and keeps in okb_private.person_connector_secret as the person (upgrade
-- 0022). okb_private.slack_who gives the slack-ask hosted function, as service_role, what it needs to answer one
-- question: the sealed token of Big Puffin's bot in the workspace and, for a person, their own sealed Slack sign-in there
-- and their sign-in's user id, so slack-ask reads every record as them and the database's own grant checks decide what
-- they see. It changes nothing. The same text is in setup.sql. Safe to run twice. Run as the postgres login.

grant create on schema okb_private to okb_writer;
set role okb_writer;
-- For slack-ask alone, as service_role: the sealed token of Big Puffin's Slack bot kept as slack-approvals for the
-- account, and, with p_actor, that person's own sealed Slack sign-in for the account and their sign-in's user id, while
-- they are an enabled person. A person with no kept sign-in there, or not enabled, gets no person.
create or replace function okb_private.slack_who(p_account text, p_actor uuid default null) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare n text:=lower(btrim(coalesce(p_account,''))); b okb_private.connector_secret; s okb_private.person_connector_secret; a okb.actor;
begin
 if n !~ '^[a-z0-9][a-z0-9_-]{0,30}$' then raise exception 'Name the Slack workspace''s account' using errcode='22023'; end if;
 select * into b from okb_private.connector_secret x where x.connector='slack-approvals' and x.account=n;
 if p_actor is not null then
  select * into a from okb.actor x where x.actor_id=p_actor and x.enabled and x.actor_kind='human' and x.auth_user_id is not null;
  if a.actor_id is not null then
   select * into s from okb_private.person_connector_secret x where x.connector='slack' and x.account=n and x.actor_id=a.actor_id;
  end if;
 end if;
 return jsonb_build_object('account',n,
  'bot',case when b.connector is not null then jsonb_build_object('ciphertext',b.ciphertext,'nonce',b.nonce) end,
  'person',case when s.actor_id is not null then jsonb_build_object('actor_id',a.actor_id,'auth_user_id',a.auth_user_id,
   'sign_in',jsonb_build_object('ciphertext',s.ciphertext,'nonce',s.nonce)) end);
end $$;
reset role;
revoke create on schema okb_private from okb_writer;
revoke all on function okb_private.slack_who(text,uuid) from public, anon, authenticated, service_role;
grant usage on schema okb_private to service_role;
grant execute on function okb_private.slack_who(text,uuid) to service_role;

insert into okb_private.schema_upgrade(id) values ('0042-slack-ask') on conflict (id) do nothing;
