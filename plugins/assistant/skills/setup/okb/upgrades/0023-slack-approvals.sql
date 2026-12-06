-- 0023-slack-approvals
-- base: 341e58e
-- redeploy: slack-approve
-- A change to one of the business's systems may be approved from Slack: Big Puffin's connector keeps the request as a
-- pending approval, as the requester, with okb_request_approval, and sends it to the approver's direct message from Big
-- Puffin's Slack app through the slack-approve hosted function. The approver's click is recorded through slack-approve
-- with okb_private.decide_approval_for, which service_role alone runs, and the change runs later, as the requester, once
-- okb_use_approval finds it approved, unexpired, unused and for the same arguments. okb_find_approvals lists a person's
-- own requests and those addressed to them, and the audit log gives each request, decision and use. Deploy slack-approve
-- before applying this upgrade. The same text is in setup.sql. Safe to run twice. Run as the postgres login.

-- ===================================================================
-- 8ak. A change approved from Slack. Upgrade 0023-slack-approvals.
-- ===================================================================
-- A change to one of the business's systems runs once a person approves it, on the approval card's Yes. An agent may
-- send the approval to the approver in Slack instead. Big Puffin's connector keeps it here as a pending approval, as the
-- requester: the call, a hash of its arguments, the preview the approver is shown, and who asked whom. It is good for 72
-- hours. The connector sends it to the approver's direct message from Big Puffin's Slack app, and the approver's click
-- comes back to the connector with no sign-in to this project. So the slack-approve hosted function, which checks Big
-- Puffin's connector's signature over each request, does the three steps that need more than the requester's sign-in,
-- as service_role: it gives the connector the approver's own sealed Slack sign-in, to address the message
-- (approval_to_send), keeps where the message went (approval_sent_for), and records the approver's decision
-- (decide_approval_for), for that one approval, as that one approver, from that one Slack user. A decision never runs a
-- change: the requester's next call with the approval's id runs it, as the requester, once (okb_use_approval).
set role okb_owner;
create table if not exists okb_private.pending_approval (
 approval_id uuid primary key default gen_random_uuid(),
 requester_id uuid not null references okb.actor(actor_id),
 approver_id uuid not null references okb.actor(actor_id),
 record_id uuid not null references okb.record(record_id),
 scope_id uuid not null references okb.scope(scope_id),
 workspace text not null check (workspace ~ '^[a-z0-9][a-z0-9_-]{0,30}$'),
 call jsonb not null check (jsonb_typeof(call)='object' and length(call::text)<=20000),
 args_sha256 text not null check (args_sha256 ~ '^[0-9a-f]{64}$'),
 preview jsonb not null check (jsonb_typeof(preview)='object' and length(preview::text)<=20000),
 reason text not null check (length(btrim(reason)) between 1 and 2000),
 requested_at timestamptz not null default clock_timestamp(),
 expires_at timestamptz not null,
 state text not null default 'pending' check (state in ('pending','approved','rejected')),
 decided_at timestamptz,
 sent_at timestamptz,
 slack_user text check (slack_user ~ '^[UW][A-Z0-9]{2,30}$'),
 slack_team text check (slack_team ~ '^[TE][A-Z0-9]{2,30}$'),
 slack_channel text check (slack_channel ~ '^[CDG][A-Z0-9]{2,30}$'),
 slack_ts text check (slack_ts ~ '^[0-9]{1,12}\.[0-9]{1,8}$'),
 used_at timestamptz,
 check (approver_id<>requester_id),
 check ((state='pending')=(decided_at is null)),
 check (used_at is null or state='approved')
);
create index if not exists pending_approval_requester_idx on okb_private.pending_approval(requester_id,requested_at);
create index if not exists pending_approval_approver_idx on okb_private.pending_approval(approver_id,requested_at);
alter table okb_private.pending_approval enable row level security;
revoke all on okb_private.pending_approval from public, anon, authenticated, service_role;
grant select, insert, update on okb_private.pending_approval to okb_writer;
grant select on okb_private.pending_approval to okb_reader;

-- Each request Big Puffin's connector signed to slack-approve, by its step, its approval and the time it was signed, so
-- each is used once. A row is deleted an hour on, as slack-approve refuses a request signed more than 60 seconds before
-- it reaches it.
create table if not exists okb_private.approval_request (
 step text not null check (step in ('send','sent','decide')),
 approval_id uuid not null references okb_private.pending_approval(approval_id),
 signed_at timestamptz not null,
 used_at timestamptz not null default clock_timestamp(),
 primary key (step,approval_id,signed_at)
);
create index if not exists approval_request_signed_idx on okb_private.approval_request(signed_at);
alter table okb_private.approval_request enable row level security;
revoke all on okb_private.approval_request from public, anon, authenticated, service_role;
grant select, insert, delete on okb_private.approval_request to okb_writer;
reset role;

drop policy if exists pending_approval_writer_all on okb_private.pending_approval;
create policy pending_approval_writer_all on okb_private.pending_approval for all to okb_writer using (true) with check (true);
drop policy if exists pending_approval_reader_read on okb_private.pending_approval;
create policy pending_approval_reader_read on okb_private.pending_approval for select to okb_reader using (true);
drop policy if exists approval_request_writer_all on okb_private.approval_request;
create policy approval_request_writer_all on okb_private.approval_request for all to okb_writer using (true) with check (true);

-- The enabled person whose sign-in email is p_email, or null. Owned by postgres, the one role that reads auth's tables.
create or replace function okb_private.person_by_email(p_email text) returns uuid
language sql stable security definer set search_path=pg_catalog as $$
 select x.actor_id from okb.actor x join auth.users u on u.id=x.auth_user_id
 where lower(u.email)=lower(btrim(coalesce(p_email,''))) and btrim(coalesce(p_email,''))<>'' and x.enabled and x.actor_kind='human'
 order by x.actor_id limit 1
$$;
revoke all on function okb_private.person_by_email(text) from public, anon, authenticated, service_role;
grant execute on function okb_private.person_by_email(text) to okb_writer;

set role okb_owner;
-- One approval as the people it names read it: who asked whom, for what, and where it stands. A pending approval past
-- its time reads as expired. Owned by okb_owner, so slack-approve, with nobody's sign-in, reads the record's title.
create or replace function okb_private.approval_json(p okb_private.pending_approval) returns jsonb
language sql stable security definer set search_path=pg_catalog as $$
 select jsonb_build_object('approval_id',p.approval_id,'requester_id',p.requester_id,'requester_name',okb_private.actor_name(p.requester_id),
  'approver_id',p.approver_id,'approver_name',okb_private.actor_name(p.approver_id),'record_id',p.record_id,
  'record_title',(select v.title from okb.record_version v where v.record_id=p.record_id order by v.change_no desc limit 1),
  'scope_id',p.scope_id,'scope_name',okb_private.scope_name(p.scope_id),'workspace',p.workspace,'call',p.call,'preview',p.preview,
  'reason',p.reason,'requested_at',p.requested_at,'expires_at',p.expires_at,
  'state',case when p.state='pending' and p.expires_at<=clock_timestamp() then 'expired' else p.state end,
  'decided_at',p.decided_at,'sent',p.sent_at is not null,'used_at',p.used_at)
$$;

-- Why p_actor may not approve a change to p_record now, or null when they may, as okb_approve_change asks: an enabled
-- person who is the record's private scope's owner, or else an administrator, and who may read the record. It is asked
-- when the approval is requested, again when it is decided, and again when the change runs, so a person who has lost
-- the right since approves nothing and makes nothing run. Owned by okb_owner, as approval_json is, so slack-approve reads
-- the record and the approver with nobody's sign-in.
create or replace function okb_private.approver_refusal(p_actor uuid, p_record uuid) returns text
language plpgsql stable security definer set search_path=pg_catalog as $$
declare e okb.actor; r okb.record; own uuid;
begin
 select * into e from okb.actor where actor_id=p_actor and enabled and actor_kind='human';
 if e.actor_id is null then return 'The approver is no longer an enabled person'; end if;
 select * into r from okb.record where record_id=p_record and deleted_at is null;
 if r.record_id is null then return 'The record the change is for is no longer there'; end if;
 own:=okb_private.scope_owner(r.scope_id);
 if own is not null and e.actor_id<>own then return format('%s may not approve it: a change in a private scope is approved by its owner',e.display_name); end if;
 if own is null and e.authority_class<>'administrator' then return format('%s may not approve it: a change is approved by an administrator',e.display_name); end if;
 if not okb_private.scope_read_for(e.actor_id,r.scope_id,r.kind,r.record_id) then
  return format('%s may not read the record the change is for, so may not approve it',e.display_name); end if;
 return null;
end $$;
reset role;

grant create on schema okb to okb_writer;
grant create on schema okb_private to okb_writer;
set role okb_writer;
-- Keeps an approval for the requester to send to the approver in Slack, for one system change Big Puffin's connector
-- previewed: p_call is the call, as the approval card takes it, p_args_sha256 the connector's hash of its arguments,
-- p_preview what the preview gave, and p_workspace the Slack workspace the message goes to. The approver is the
-- enabled person whose sign-in email is p_approver_email. They must be another person who may approve a change to the
-- record, as okb_approve_change asks: its private scope's owner, or else an administrator, who may read it. They must
-- have connected their own Slack account in the workspace, and an administrator must have added Big Puffin's Slack bot
-- there. Each refusal names which. The approval is good for 72 hours.
create or replace function okb.okb_request_approval(p_approver_email text, p_workspace text, p_record_id uuid, p_call jsonb,
 p_args_sha256 text, p_preview jsonb, p_reason text) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare a okb.actor; e okb.actor; r okb.record; w text:=lower(btrim(coalesce(p_workspace,''))); no text; p okb_private.pending_approval;
begin
 perform okb_private.lock_writes(); a:=okb_private.current_actor();
 if p_reason is null or length(btrim(p_reason)) not between 1 and 2000 then raise exception 'Say why the change is asked for, in 2,000 characters at most' using errcode='22023'; end if;
 if p_call is null or jsonb_typeof(p_call)<>'object' or p_call->>'connector' is null or p_call->>'action' is null then
  raise exception 'Give the call as the approval card takes it: its connector, account, action, input, record_id and idempotency_key' using errcode='22023'; end if;
 if p_args_sha256 is null or p_args_sha256 !~ '^[0-9a-f]{64}$' or p_preview is null or jsonb_typeof(p_preview)<>'object' then
  raise exception 'An approval sent to Slack is made by Big Puffin''s connector''s request_approval alone' using errcode='22023'; end if;
 if p_record_id is null or lower(p_call->>'record_id') is distinct from p_record_id::text or not okb_private.can_read_record(p_record_id) then
  raise exception 'No record with that record_id is readable with your sign-in' using errcode='42501'; end if;
 select * into r from okb.record where record_id=p_record_id;
 select * into e from okb.actor where actor_id=okb_private.person_by_email(p_approver_email);
 if e.actor_id is null then raise exception 'No enabled person in the business signs in with the email %',btrim(coalesce(p_approver_email,'')) using errcode='22023'; end if;
 if e.actor_id=a.actor_id then raise exception 'You approve your own change on the approval card. Send it to another person' using errcode='22023'; end if;
 no:=okb_private.approver_refusal(e.actor_id,r.record_id);
 if no is not null then raise exception '%',no using errcode='42501'; end if;
 if not exists(select 1 from okb_private.connector_secret s where s.connector='slack' and s.account=w) then
  raise exception 'No administrator has connected a Slack workspace named %',w using errcode='22023'; end if;
 if not exists(select 1 from okb_private.connector_secret s where s.connector='slack-approvals' and s.account=w) then
  raise exception 'Big Puffin''s Slack bot is not added in the % workspace. An administrator adds it on the connector setup card',w using errcode='22023'; end if;
 if not exists(select 1 from okb_private.person_connector_secret s where s.connector='slack' and s.account=w and s.actor_id=e.actor_id) then
  raise exception '% has not connected their own Slack account in the % workspace. They connect it on the Slack card',e.display_name,w using errcode='22023'; end if;
 insert into okb_private.pending_approval(requester_id,approver_id,record_id,scope_id,workspace,call,args_sha256,preview,reason,expires_at)
 values(a.actor_id,e.actor_id,r.record_id,r.scope_id,w,p_call,p_args_sha256,p_preview,btrim(p_reason),clock_timestamp()+interval '72 hours')
 returning * into p;
 return okb_private.approval_json(p);
exception when check_violation then
 raise exception 'An approval''s call and preview are 20,000 characters at most each, and its workspace is a connected account''s name' using errcode='23514';
end $$;

-- Marks an approval used, for the requester alone, when it is approved, unexpired and unused, p_args_sha256 is the
-- hash of the arguments it was asked for, and its approver may still approve the change. Gives the approval, with the
-- preview its approver was shown, for the change to run once. Anything else is refused, naming why, and nothing is
-- marked.
create or replace function okb.okb_use_approval(p_approval uuid, p_args_sha256 text) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare a okb.actor; p okb_private.pending_approval; no text;
begin
 perform okb_private.lock_writes(); a:=okb_private.current_actor();
 select * into p from okb_private.pending_approval x where x.approval_id=p_approval and x.requester_id=a.actor_id for update;
 if not found then raise exception 'No approval with that approval_id is one you asked for' using errcode='42501'; end if;
 if p.state='rejected' then raise exception '% rejected this change, so it does not run. Ask again for a new approval',okb_private.actor_name(p.approver_id) using errcode='42501'; end if;
 if p.used_at is not null then raise exception 'This approved change was made already. Ask again for a new approval to make it again' using errcode='42501'; end if;
 if p.expires_at<=clock_timestamp() then raise exception 'This approval has expired. Ask again for a new approval' using errcode='42501'; end if;
 if p.state<>'approved' then raise exception '% has not approved this change yet',okb_private.actor_name(p.approver_id) using errcode='42501'; end if;
 if p_args_sha256 is distinct from p.args_sha256 then
  raise exception 'This change differs from the one % approved. Ask again for a new approval. Nothing was changed',okb_private.actor_name(p.approver_id) using errcode='42501'; end if;
 no:=okb_private.approver_refusal(p.approver_id,p.record_id);
 if no is not null then raise exception 'This approval no longer holds. %. Ask again for a new approval. Nothing was changed',no using errcode='42501'; end if;
 update okb_private.pending_approval set used_at=clock_timestamp() where approval_id=p.approval_id returning * into p;
 return okb_private.approval_json(p);
end $$;

-- The requests slack-approve takes once each: refuses a time already used for the step and the approval.
create or replace function okb_private.approval_request_once(p_step text, p_approval uuid, p_signed_at timestamptz) returns void
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare n int;
begin
 if p_approval is null or p_signed_at is null then raise exception 'Name the approval and the time the request was signed' using errcode='22023'; end if;
 delete from okb_private.approval_request where signed_at<clock_timestamp()-interval '1 hour';
 if not exists(select 1 from okb_private.pending_approval where approval_id=p_approval) then
  raise exception 'There is no such approval' using errcode='42501'; end if;
 insert into okb_private.approval_request(step,approval_id,signed_at) values(p_step,p_approval,p_signed_at) on conflict do nothing;
 get diagnostics n=row_count;
 if n=0 then raise exception 'This request about an approval was used already' using errcode='42501'; end if;
end $$;

-- For slack-approve alone, as service_role: a pending, unexpired approval not yet sent, with the approver's own sealed
-- Slack sign-in in its workspace and the sealed token of Big Puffin's Slack bot there, for Big Puffin's connector to open
-- and address the approver's direct message with. Each signed request is used once.
create or replace function okb_private.approval_to_send(p_approval uuid, p_signed_at timestamptz) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare p okb_private.pending_approval; s okb_private.person_connector_secret; b okb_private.connector_secret;
begin
 perform okb_private.approval_request_once('send',p_approval,p_signed_at);
 select * into p from okb_private.pending_approval x where x.approval_id=p_approval for update;
 if p.state<>'pending' or p.expires_at<=clock_timestamp() then raise exception 'This approval is no longer waiting' using errcode='42501'; end if;
 if p.sent_at is not null then raise exception 'This approval was sent already' using errcode='42501'; end if;
 select * into s from okb_private.person_connector_secret x where x.connector='slack' and x.account=p.workspace and x.actor_id=p.approver_id;
 select * into b from okb_private.connector_secret x where x.connector='slack-approvals' and x.account=p.workspace;
 if s.actor_id is null or b.connector is null then
  raise exception 'The approver''s Slack sign-in or Big Puffin''s Slack bot is no longer kept in the % workspace',p.workspace using errcode='42501'; end if;
 return okb_private.approval_json(p)||jsonb_build_object('sign_in',jsonb_build_object('ciphertext',s.ciphertext,'nonce',s.nonce),
  'bot',jsonb_build_object('ciphertext',b.ciphertext,'nonce',b.nonce));
end $$;

-- For slack-approve alone, as service_role: keeps the Slack user, team, direct message and post an approval was sent
-- to, once. Only that Slack user's click decides it.
create or replace function okb_private.approval_sent_for(p_approval uuid, p_slack_user text, p_slack_team text, p_channel text,
 p_ts text, p_signed_at timestamptz) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare p okb_private.pending_approval;
begin
 perform okb_private.approval_request_once('sent',p_approval,p_signed_at);
 update okb_private.pending_approval set sent_at=clock_timestamp(),slack_user=p_slack_user,slack_team=p_slack_team,slack_channel=p_channel,slack_ts=p_ts
 where approval_id=p_approval and sent_at is null and state='pending' returning * into p;
 if p.approval_id is null then raise exception 'This approval was sent already, or is no longer waiting' using errcode='42501'; end if;
 return okb_private.approval_json(p);
exception when check_violation then
 raise exception 'A Slack user, team, channel or post is named as Slack names it' using errcode='22023';
end $$;

-- For slack-approve alone, as service_role: records p_actor's decision, approved or rejected, on one pending, unexpired
-- approval addressed to them, from the Slack user and team it was sent to, and does nothing else. A decision never runs
-- the change. A second decision is refused. Gives the approval, with the sealed token of Big Puffin's Slack bot, for
-- the connector to change the message.
create or replace function okb_private.decide_approval_for(p_approval uuid, p_actor uuid, p_decision text, p_slack_user text,
 p_slack_team text, p_signed_at timestamptz) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare p okb_private.pending_approval; b okb_private.connector_secret; no text;
begin
 if p_decision is null or p_decision not in ('approved','rejected') then raise exception 'A decision is approved or rejected' using errcode='22023'; end if;
 perform okb_private.approval_request_once('decide',p_approval,p_signed_at);
 select * into p from okb_private.pending_approval x where x.approval_id=p_approval for update;
 if p.approver_id is distinct from p_actor then raise exception 'This approval is not addressed to you' using errcode='42501'; end if;
 no:=okb_private.approver_refusal(p_actor,p.record_id);
 if no is not null then raise exception '%',no using errcode='42501'; end if;
 if p.state<>'pending' then raise exception 'This approval was decided already' using errcode='42501'; end if;
 if p.expires_at<=clock_timestamp() then raise exception 'This approval has expired' using errcode='42501'; end if;
 if p.sent_at is null or p.slack_user is distinct from p_slack_user or p.slack_team is distinct from p_slack_team then
  raise exception 'Only the Slack account the approval was sent to decides it' using errcode='42501'; end if;
 update okb_private.pending_approval set state=p_decision,decided_at=clock_timestamp() where approval_id=p.approval_id returning * into p;
 select * into b from okb_private.connector_secret x where x.connector='slack-approvals' and x.account=p.workspace;
 return okb_private.approval_json(p)||jsonb_build_object('slack_channel',p.slack_channel,'slack_ts',p.slack_ts,
  'bot',case when b.connector is not null then jsonb_build_object('ciphertext',b.ciphertext,'nonce',b.nonce) end);
end $$;
reset role;
revoke create on schema okb from okb_writer;
revoke create on schema okb_private from okb_writer;
revoke all on function okb_private.approval_json(okb_private.pending_approval), okb_private.approval_request_once(text,uuid,timestamptz), okb_private.approver_refusal(uuid,uuid),
 okb_private.approval_to_send(uuid,timestamptz), okb_private.approval_sent_for(uuid,text,text,text,text,timestamptz),
 okb_private.decide_approval_for(uuid,uuid,text,text,text,timestamptz) from public, anon, authenticated, service_role;
grant execute on function okb_private.approval_json(okb_private.pending_approval) to okb_writer, okb_reader;
grant execute on function okb_private.approver_refusal(uuid,uuid) to okb_writer;
grant usage on schema okb_private to service_role;
grant execute on function okb_private.approval_to_send(uuid,timestamptz), okb_private.approval_sent_for(uuid,text,text,text,text,timestamptz),
 okb_private.decide_approval_for(uuid,uuid,text,text,text,timestamptz) to service_role;
revoke all on function okb.okb_request_approval(text,text,uuid,jsonb,text,jsonb,text), okb.okb_use_approval(uuid,text) from public, anon;
grant execute on function okb.okb_request_approval(text,text,uuid,jsonb,text,jsonb,text), okb.okb_use_approval(uuid,text) to authenticated;

grant create on schema okb to okb_reader;
set role okb_reader;
-- The approvals the signed-in person asked for, and those addressed to them, newest first, each with where it stands:
-- pending, expired, approved, rejected, and when an approved one was used. p_state keeps one of those. 100 at most.
create or replace function okb.okb_find_approvals(p_state text default null) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare a okb.actor; st text:=nullif(lower(btrim(coalesce(p_state,''))),'');
begin
 a:=okb_private.read_actor();
 if st is not null and st not in ('pending','expired','approved','rejected') then
  raise exception 'p_state is pending, expired, approved or rejected' using errcode='22023'; end if;
 return jsonb_build_object('asked',coalesce((select jsonb_agg(x.j order by x.at desc) from (
   select okb_private.approval_json(p) j,p.requested_at at from okb_private.pending_approval p where p.requester_id=a.actor_id
   and (st is null or okb_private.approval_json(p)->>'state'=st) order by p.requested_at desc limit 100) x),'[]'::jsonb),
  'to_approve',coalesce((select jsonb_agg(x.j order by x.at desc) from (
   select okb_private.approval_json(p) j,p.requested_at at from okb_private.pending_approval p where p.approver_id=a.actor_id
   and (st is null or okb_private.approval_json(p)->>'state'=st) order by p.requested_at desc limit 100) x),'[]'::jsonb));
end $$;
reset role;
revoke create on schema okb from okb_reader;
revoke all on function okb.okb_find_approvals(text) from public, anon;
grant execute on function okb.okb_find_approvals(text) to authenticated;

-- The audit log gives each approval sent to Slack: its request, as approval_requested, its decision, as
-- approval_approved or approval_rejected, and its use, as approval_used, to an administrator, to the person who asked
-- for it and to its approver. The record's title and the reason are given only to a reader of the record, or to the
-- two people.
grant create on schema okb to okb_reader;
set role okb_reader;
-- What happened from p_from until p_to, newest first, as far as the caller may read. Each item
-- names its time, event, scope, actor and subject, with the ids that lead to the full entry. A
-- private scope's handing on is scope_handed_on, and an administrator sees no description of a
-- deleted private scope, nor its grants, unless they deleted it. A refused change is change_refused,
-- for the refused actor, an administrator, and a private scope's owner, with the scope only for a
-- reader who can see it. A change to an access template is access_template_changed. A scope's making
-- is scope_created, with the reason it was added. A change of the second factor is second_factor_set,
-- for administrators. Each batch graph-reader sent and closed is graph_batch_sent and graph_batch_saved, for
-- administrators. Each add, change, removal and opening of a shared login is login_added, login_changed,
-- login_removed and login_opened, without its password, for administrators and each person who opens the
-- login's scope's logins. Each approval sent to Slack is approval_requested, approval_approved or approval_rejected, and
-- approval_used, for administrators, the person who asked for it and its approver.
create or replace function okb.okb_get_audit(p_from timestamptz, p_to timestamptz, p_cursor text default null, p_limit integer default 100)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog as $$
declare a okb.actor; c_at bigint; c_key text; result jsonb;
begin
 a:=okb_private.read_actor();
 if p_limit is null or p_limit not between 1 and 100 then raise exception 'Limit must be 1 through 100' using errcode='22023'; end if;
 if p_from is null or p_to is null or p_from>=p_to then raise exception 'A period needs a start before its end' using errcode='22023'; end if;
 if p_cursor is not null then
  if p_cursor !~ '^[0-9]+/[a-z]:[0-9a-f-]+$' then raise exception 'Invalid audit cursor' using errcode='22023'; end if;
  c_at:=split_part(p_cursor,'/',1)::bigint; c_key:=split_part(p_cursor,'/',2);
 end if;
 with readable as materialized (select okb_private.readable_records() record_id),
 events as (
  (select * from (
  select v.recorded_at at,'v:'||v.version_id::text k,'record_saved' event,r.scope_id,v.executor_actor_id actor_id,v.title subject,v.change_reason reason,
   jsonb_build_object('record_id',v.record_id,'kind',r.kind,'version_id',v.version_id,'version_number',v.version_number,
    'authorisation_id',v.authorisation_id,'accountable_human_id',v.accountable_human_id,'accountable_human_name',okb_private.actor_name(v.accountable_human_id)) details
  from okb_private.audit_versions(p_from,p_to) v cross join lateral (select v.kind,v.scope_id) r) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select d.deleted_at,'d:'||d.deletion_id::text,'record_deleted',d.scope_id,d.executor_actor_id,d.kind,d.reason,
   jsonb_build_object('record_id',d.record_id,'kind',d.kind,'deletion_id',d.deletion_id,'authorisation_id',d.authorisation_id,
    'accountable_human_id',d.accountable_human_id,'accountable_human_name',okb_private.actor_name(d.accountable_human_id),
    'approved_by_actor_id',z.issued_by_actor_id,'approved_by_name',okb_private.actor_name(z.issued_by_actor_id),'content_sha256',d.content_sha256)
  from okb_private.audit_deletions(p_from,p_to) d left join okb.authorisation z on z.authorisation_id=d.authorisation_id) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select m.moved_at,'m:'||m.move_id::text,'record_moved',m.to_scope_id,m.executor_actor_id,
   coalesce(case when m.record_id in (select x.record_id from readable x) then
    (select v.title from okb.record_version v where v.record_id=m.record_id order by v.change_no desc limit 1) end,m.kind),m.reason,
   jsonb_build_object('record_id',m.record_id,'kind',m.kind,'move_id',m.move_id,'request_id',m.request_id,
    'from_scope_id',m.from_scope_id,'from_scope_name',okb_private.scope_name(m.from_scope_id),
    'to_scope_id',m.to_scope_id,'to_scope_name',okb_private.scope_name(m.to_scope_id))
   ||case when a.authority_class='administrator' then jsonb_build_object('losing_access',m.losing_access,'gaining_access',m.gaining_access) else '{}'::jsonb end
  from okb_private.audit_moves(p_from,p_to) m) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select c.at,'c:'||lpad(c.event_id::text,19,'0'),case c.field when 'owner_actor_id' then 'scope_handed_on'
    when 'is_private' then case when c.new_value='true' then 'sessions_made_private' else 'sessions_made_ordinary' end else 'scope_renamed' end,c.scope_id,c.changed_by_actor_id,
   case c.field when 'owner_actor_id' then okb_private.actor_name(c.new_value::uuid) when 'is_private' then okb_private.scope_name(c.scope_id) else c.new_value end,c.reason,
   jsonb_build_object('field',c.field,'old_value',c.old_value,'new_value',c.new_value)
   ||case when c.field='owner_actor_id' then jsonb_build_object('old_owner_name',okb_private.actor_name(c.old_value::uuid),
    'new_owner_name',okb_private.actor_name(c.new_value::uuid)) else '{}'::jsonb end
  from okb.scope_change c where c.at>=p_from and c.at<p_to) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select s.created_at,'o:'||s.scope_id::text,'scope_created',s.scope_id,s.created_by,s.display_name,coalesce(s.created_reason,'Made at setup'),
   jsonb_build_object('code',s.code,'description',s.description,'is_private',s.is_private,'owner_name',okb_private.actor_name(s.owner_actor_id))
  from okb.scope s where s.created_at>=p_from and s.created_at<p_to) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select x.at,'x:'||lpad(x.event_id::text,19,'0'),'scope_deleted',null::uuid,x.deleted_by_actor_id,x.display_name,x.reason,
   jsonb_build_object('deleted_scope_id',x.scope_id,'code',x.code,'is_private',x.is_private,
    'description',case when x.is_private and x.deleted_by_actor_id<>a.actor_id then null else x.description end,
    'grants_removed',case when x.is_private and x.deleted_by_actor_id<>a.actor_id then null else x.grants_removed end)
  from okb.scope_deletion x where x.at>=p_from and x.at<p_to) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select z.issued_at,'g:'||z.authorisation_id::text,case when z.mode='explicit_approval' then 'approval_given' else 'grant_issued' end,z.scope_id,z.issued_by_actor_id,
   okb_private.actor_name(z.executor_actor_id),z.reason,
   jsonb_build_object('authorisation_id',z.authorisation_id,'executor_actor_id',z.executor_actor_id,'allowed_actions',z.allowed_actions,
    'record_kinds',z.record_kinds,'record_id',z.record_id,'own_records',z.own_records,'expires_at',z.expires_at)
  from okb.authorisation z where z.issued_at>=p_from and z.issued_at<p_to) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select z.revoked_at,'r:'||z.authorisation_id::text,'grant_revoked',z.scope_id,z.revoked_by_actor_id,
   okb_private.actor_name(z.executor_actor_id),z.revocation_reason,
   jsonb_build_object('authorisation_id',z.authorisation_id,'executor_actor_id',z.executor_actor_id,'allowed_actions',z.allowed_actions,'record_kinds',z.record_kinds)
  from okb.authorisation z where z.revoked_at>=p_from and z.revoked_at<p_to) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select c.changed_at,'a:'||c.change_id::text,case when c.old_value is null then 'actor_created' else 'actor_changed' end,null::uuid,c.changed_by_actor_id,
   okb_private.actor_name(c.actor_id),null::text,
   jsonb_build_object('changed_actor_id',c.actor_id)||case when c.old_value is null then '{}'::jsonb
    else jsonb_build_object('field',c.field,'old_value',c.old_value,'new_value',c.new_value) end
  from okb.actor_change c where c.changed_at>=p_from and c.changed_at<p_to and (c.old_value is not null or c.field='actor_id')) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select f.at,'f:'||lpad(f.event_id::text,19,'0'),'file_'||f.event,f.scope_id,f.actor_id,f.name,null::text,
   jsonb_build_object('object_id',f.object_id,'previous_name',f.previous_name,'attributed_by',f.attributed_by,'login',f.login)
  from okb.file_event f where f.at>=p_from and f.at<p_to) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select s.at,'s:'||lpad(s.event_id::text,19,'0'),s.event,null::uuid,s.actor_id,okb_private.actor_name(s.actor_id),null::text,
   jsonb_build_object('session_id',s.session_id,'auth_user_id',s.auth_user_id,'user_agent',s.user_agent,'ip',s.ip)
  from okb.sign_in_event s where s.at>=p_from and s.at<p_to) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select n.at,'n:'||lpad(n.event_id::text,19,'0'),'change_refused',
   case when a.authority_class='administrator' or okb_private.can_see_scope(n.scope_id) or okb_private.scope_owner(n.scope_id)=a.actor_id then n.scope_id end,
   n.actor_id,n.problem,null::text,
   jsonb_build_object('function',n.function_name,'kind',n.kind,'record_id',n.record_id,'problem',n.problem,'auth_user_id',n.auth_user_id)
  from okb.refusal_event n where n.at>=p_from and n.at<p_to) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select t.at,'t:'||lpad(t.event_id::text,19,'0'),'access_template_changed',null::uuid,t.changed_by_actor_id,t.code,t.reason,
   jsonb_build_object('code',t.code,'old_grants',t.old_value->'grants','new_grants',t.new_value->'grants',
    'old_description',t.old_value->>'description','new_description',t.new_value->>'description',
    'old_authority_class',t.old_value->>'authority_class','new_authority_class',t.new_value->>'authority_class')
  from okb.access_template_change t where t.at>=p_from and t.at<p_to) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select q2.at,'h:'||lpad(q2.event_id::text,19,'0'),'second_factor_set',null::uuid,q2.changed_by_actor_id,q2.new_value,q2.reason,
   jsonb_build_object('old_value',q2.old_value,'new_value',q2.new_value)
  from okb.sign_in_setting_change q2 where q2.at>=p_from and q2.at<p_to and a.authority_class='administrator') b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select g.at,g.k,g.event,null::uuid,g.actor_id,g.subject,null::text,g.details
  from okb_private.graph_batch_events(p_from,p_to) g where a.authority_class='administrator') b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select sl.at,'i:'||lpad(sl.event_id::text,19,'0'),sl.event,sl.scope_id,sl.actor_id,sl.service,null::text,
   jsonb_build_object('login_id',sl.login_id,'service',sl.service,'username',sl.username,'fields',to_jsonb(sl.fields))
  from okb_private.shared_login_event sl where sl.at>=p_from and sl.at<p_to
   and (a.authority_class='administrator' or okb_private.opens_logins(sl.scope_id))) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)
  union all
  (select * from (
  select e.at,e.k,e.event,ap.scope_id,e.actor_id,
   coalesce(case when ap.record_id in (select x.record_id from readable x) then
    (select v.title from okb.record_version v where v.record_id=ap.record_id order by v.change_no desc limit 1) end,ap.call->>'action'),
   case when ap.record_id in (select x.record_id from readable x) or a.actor_id in (ap.requester_id,ap.approver_id) then ap.reason end,
   jsonb_build_object('approval_id',ap.approval_id,'record_id',ap.record_id,'requester_id',ap.requester_id,'requester_name',okb_private.actor_name(ap.requester_id),
    'approver_id',ap.approver_id,'approver_name',okb_private.actor_name(ap.approver_id),'connector',ap.call->>'connector','account',ap.call->>'account',
    'action',ap.call->>'action','workspace',ap.workspace,'expires_at',ap.expires_at)
  from okb_private.pending_approval ap cross join lateral (values
   (ap.requested_at,'q:'||ap.approval_id::text,'approval_requested',ap.requester_id),
   (ap.decided_at,'y:'||ap.approval_id::text,'approval_'||ap.state,ap.approver_id),
   (ap.used_at,'u:'||ap.approval_id::text,'approval_used',ap.requester_id)) e(at,k,event,actor_id)
  where e.at is not null and e.at>=p_from and e.at<p_to
   and (a.authority_class='administrator' or a.actor_id in (ap.requester_id,ap.approver_id))) b(at,k,event,scope_id,actor_id,subject,reason,details)
  where p_cursor is null or ((extract(epoch from b.at)*1000000)::bigint,b.k)<(c_at,c_key) order by b.at desc,b.k desc limit p_limit)),
 keyed as (select e.*,(extract(epoch from e.at)*1000000)::bigint micros from events e),
 page as (select * from keyed where p_cursor is null or (micros,k)<(c_at,c_key) order by micros desc,k desc limit p_limit)
 select jsonb_build_object(
  'items',coalesce(jsonb_agg(jsonb_build_object('at',p.at,'event',p.event,'scope_id',p.scope_id,'scope_name',okb_private.scope_name(p.scope_id),
    'actor_id',p.actor_id,'actor_name',okb_private.actor_name(p.actor_id),'subject',p.subject,'reason',p.reason)||p.details order by p.micros desc,p.k desc),'[]'::jsonb),
  'next_cursor',case when count(*)=p_limit then (array_agg(p.micros::text||'/'||p.k order by p.micros,p.k))[1] end) into result
 from page p;
 return result;
end $$;
reset role;
revoke create on schema okb from okb_reader;
revoke all on function okb.okb_get_audit(timestamptz,timestamptz,text,integer) from public, anon;
grant execute on function okb.okb_get_audit(timestamptz,timestamptz,text,integer) to authenticated;
notify pgrst, 'reload schema';

insert into okb_private.schema_upgrade(id) values ('0023-slack-approvals') on conflict (id) do nothing;
