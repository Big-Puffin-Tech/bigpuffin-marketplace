-- 0035-mail-request
-- base: 581770c7
-- redeploy: okb-mail
-- okb-mail runs a mailbox change, a send, a reply, a draft sent or replaced, a move to Trash, a signature set, an
-- attachment saved, a mailbox set up or its watch switched, only when Big Puffin's connector signed the request, and runs each signed
-- request once. okb_private.mail_request keeps each signed time okb-mail has used, by the person's actor, for an hour.
-- Until this upgrade is applied, okb-mail refuses every change and names it. The same text is in setup.sql. Safe to run
-- twice. Run as the postgres login.

-- Each mailbox change Big Puffin's connector signed for okb-mail, by the person's actor and the time it was signed, so
-- okb-mail runs each signed request once. okb-mail inserts the row before the change runs, and a time already used for
-- the actor is refused. A row is deleted an hour on, as okb-mail refuses a request signed more than 60 seconds before it
-- reaches it.
set role okb_owner;
create table if not exists okb_private.mail_request (
 actor_id uuid not null references okb.actor(actor_id),
 signed_at timestamptz not null,
 used_at timestamptz not null default clock_timestamp(),
 primary key (actor_id, signed_at)
);
create index if not exists mail_request_signed_idx on okb_private.mail_request(signed_at);
alter table okb_private.mail_request enable row level security;
revoke all on okb_private.mail_request from public, anon, authenticated, service_role;
grant select, insert, delete on okb_private.mail_request to okb_writer;
drop policy if exists mail_request_writer_all on okb_private.mail_request;
create policy mail_request_writer_all on okb_private.mail_request for all to okb_writer using (true) with check (true);
reset role;

insert into okb_private.schema_upgrade(id) values ('0035-mail-request') on conflict (id) do nothing;
