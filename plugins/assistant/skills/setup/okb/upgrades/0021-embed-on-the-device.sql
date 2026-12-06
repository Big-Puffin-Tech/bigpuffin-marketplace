-- 0021-embed-on-the-device
-- base: 9423c34
-- File search's vectors are made on the person's own computer, by the okb command: okb_claim_embedding claims parts of
-- files in the scopes where the person may open files and add or change them, for 10 minutes, and okb_record_embedding keeps a part's vector
-- only from the person who claimed it, while the claim holds. They call what file search's upgrade
-- 0007-embed-on-the-device adds, and say to apply it until it is there. The same text is in setup.sql. Safe to run
-- twice. Run as the postgres login.

-- ===================================================================
-- 8ai. File search's vectors, made on the person's own computer. Upgrade 0021-embed-on-the-device.
-- ===================================================================
-- The okb command makes file search's vectors on the computer of the person signed in, with the gte-small model,
-- after the hosted worker has taken a file's text. okb_claim_embedding claims up to p_limit parts waiting for their
-- vector, of files in the scopes where the person may both open files and add or change them, as OKB's storage rules
-- decide it: a grant on the whole scope with read, and with create or edit; or every scope that is not private, for an
-- administrator. A vector changes what everyone's search finds, so reading a scope alone is not enough. p_file, a stored file's id, as upload_file gives it,
-- claims only that file's parts. A claim lasts 10 minutes. okb_record_embedding keeps one part's vector, or the reason it
-- was not made, only from the person who claimed it, while the claim holds and while they may still open its file. File search's upgrade 0007-embed-on-the-device
-- holds what they call.
create or replace function okb_private.embedding_buckets() returns text[]
language sql stable security definer set search_path=pg_catalog as $$
 select coalesce(array_agg(distinct b order by b), '{}'::text[]) from okb_storage.usable_buckets('read') b
 where b in (select okb_storage.usable_buckets('create') union select okb_storage.usable_buckets('edit'))
$$;
revoke all on function okb_private.embedding_buckets() from public, anon, authenticated;

-- Claims parts waiting for their vector, and says how many still wait that the person may make, claimed or not, as
-- waiting, and how many more wait in the scopes they only read, for someone who may add or change files there, as
-- waiting_for_others. With p_limit 0 it claims nothing. With p_file, file gives the state of that file's current content, such as waiting while
-- the hosted worker has not yet taken its text, or null for a file the person may not open or file search does not index.
create or replace function okb.okb_claim_embedding(p_limit integer default 50, p_file uuid default null) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare a okb.actor; b text[]; w jsonb; r jsonb; claimed jsonb;
begin
 a:=okb_private.read_actor();
 if p_limit is null or p_limit not between 0 and 50 then raise exception 'p_limit is 0 through 50' using errcode='22023'; end if;
 if to_regprocedure('file_search.claim_for_device(uuid,text[],integer,uuid)') is null then
  raise exception 'This project''s file search makes its vectors in a hosted function: ask Big Puffin to apply file search''s upgrade 0007-embed-on-the-device' using errcode='55000';
 end if;
 b:=okb_private.embedding_buckets();
 select coalesce(jsonb_agg(jsonb_build_object('kind',c.kind,'id',c.id,'body',c.body)),'[]'::jsonb) into claimed
 from file_search.claim_for_device(a.actor_id,b,p_limit,p_file) c;
 w:=file_search.waiting_for_device(b);
 r:=file_search.waiting_for_device(array(select okb_storage.usable_buckets('read')));
 return jsonb_build_object('claimed',claimed,'claim_minutes',10,'waiting',w,
  'waiting_for_others',jsonb_build_object('chunks',greatest(0,(r->>'chunks')::bigint-(w->>'chunks')::bigint),
   'sentences',greatest(0,(r->>'sentences')::bigint-(w->>'sentences')::bigint),
   'entities',greatest(0,(r->>'entities')::bigint-(w->>'entities')::bigint)),
  'file',case when p_file is not null then (select jsonb_build_object('state',v.state,'error',v.error)
   from file_search.file_version v join storage.objects o on o.id=v.object_id
   where v.object_id=p_file and o.bucket_id=any(b) order by v.queued_at desc limit 1) end);
end $$;
revoke all on function okb.okb_claim_embedding(integer,uuid) from public, anon;
grant execute on function okb.okb_claim_embedding(integer,uuid) to authenticated;

-- Keeps one claimed part's vector, 384 numbers as '[n,n,...]', or the reason it was not made, as p_error. p_kind is
-- chunk, sentence or entity, as the claim gave it. Refused for a part another person claimed, or whose claim is over 10
-- minutes old, or whose file the person may no longer both open and change, checked again here. recorded is false for a part that no longer waits, such as one whose file was replaced.
create or replace function okb.okb_record_embedding(p_kind text, p_id uuid, p_embedding text, p_error text default null) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog as $$
declare a okb.actor;
begin
 a:=okb_private.current_actor();
 if to_regprocedure('file_search.record_for_device(uuid,text[],text,uuid,text,text)') is null then
  raise exception 'This project''s file search makes its vectors in a hosted function: ask Big Puffin to apply file search''s upgrade 0007-embed-on-the-device' using errcode='55000';
 end if;
 return jsonb_build_object('kind',p_kind,'id',p_id,'recorded',file_search.record_for_device(a.actor_id,okb_private.embedding_buckets(),p_kind,p_id,p_embedding,p_error));
exception when data_exception then
 if sqlstate='22023' then raise; end if;
 raise exception 'The vector is 384 numbers, as ''[n,n,...]'': %', sqlerrm using errcode='22023';
end $$;
revoke all on function okb.okb_record_embedding(text,uuid,text,text) from public, anon;
grant execute on function okb.okb_record_embedding(text,uuid,text,text) to authenticated;
notify pgrst, 'reload schema';

insert into okb_private.schema_upgrade(id) values ('0021-embed-on-the-device') on conflict (id) do nothing;
