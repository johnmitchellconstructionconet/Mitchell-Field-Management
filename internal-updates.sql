begin;

create schema if not exists snag_updates;
revoke all on schema snag_updates from public, anon, authenticated;
grant usage on schema snag_updates to authenticated;

create table if not exists snag_updates.posts (
  id uuid primary key,
  project_id text not null references public.projects(id) on delete cascade,
  title text not null check (char_length(title) between 1 and 150),
  body text not null check (char_length(body) between 1 and 12000),
  author_id uuid not null,
  author_name text not null,
  posted_at timestamptz not null default now()
);
create index if not exists snag_internal_updates_by_project
  on snag_updates.posts (project_id, posted_at desc);

create table if not exists snag_updates.readers (
  post_id uuid not null references snag_updates.posts(id) on delete cascade,
  email text not null,
  name text not null,
  acknowledged_at timestamptz,
  primary key (post_id, email)
);
create index if not exists snag_internal_updates_pending_by_reader
  on snag_updates.readers (email, post_id) where acknowledged_at is null;

revoke all on snag_updates.posts, snag_updates.readers from public, anon, authenticated;
alter table snag_updates.posts enable row level security;
alter table snag_updates.readers enable row level security;

create or replace function snag_updates.run(action text, request jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  actor_id uuid := auth.uid();
  actor_email text := lower(auth.jwt()->>'email');
  job text := request->>'project_id';
  post uuid;
  headline text;
  content text;
  author text;
  recipients text[];
  recorded_at timestamptz;
begin
  if actor_id is null or not exists (
    select from auth.users u
    where u.id=actor_id and lower(u.email)=actor_email
      and split_part(actor_email,'@',2)='mitchellconstructionco.net'
      and u.email_confirmed_at is not null and not u.is_anonymous
  ) then
    raise exception 'Sign in with your verified company account.' using errcode='42501';
  end if;
  if not exists (select from public.projects p where p.id=job) then
    raise exception 'This project is no longer available.' using errcode='22023';
  end if;

  if action='load' then
    return jsonb_build_object(
      'roster', coalesce((
        select jsonb_agg(d order by d.name, d.email)
        from (select email,min(name) as name from snag_mail.team() group by email) d
      ),'[]'::jsonb),
      'posts', coalesce((
        select jsonb_agg(
          jsonb_build_object('id',p.id,'title',p.title,'body',p.body,'author_name',p.author_name,'posted_at',p.posted_at,
            'readers',(select jsonb_agg(to_jsonb(r)-'post_id' order by r.name,r.email)
                       from snag_updates.readers r where r.post_id=p.id))
          order by p.posted_at desc,p.id desc)
        from snag_updates.posts p where p.project_id=job
      ),'[]'::jsonb)
    );
  elsif action='pending' then
    return to_jsonb((select count(*) from snag_updates.posts p
      join snag_updates.readers r on r.post_id=p.id
      where p.project_id=job and r.email=actor_email and r.acknowledged_at is null));
  elsif action='post' then
    post := (request->>'id')::uuid;
    if exists (select from snag_updates.posts p where p.id=post and p.author_id=actor_id and p.project_id=job) then
      return to_jsonb(post);
    end if;
    headline := btrim(request->>'title');
    content := btrim(request->>'body');
    if post is null or coalesce(char_length(headline),0) not between 1 and 150
       or coalesce(char_length(content),0) not between 1 and 12000 then
      raise exception 'Enter a title and update within the field limits.' using errcode='22023';
    end if;
    if jsonb_typeof(request->'readers') is distinct from 'array' then
      raise exception 'Select at least one internal reader.' using errcode='22023';
    end if;
    select array_agg(distinct lower(btrim(e))) into recipients
      from jsonb_array_elements_text(request->'readers') e;
    if recipients is null or exists (
      select from unnest(recipients) as chosen(email)
      where chosen.email is null or not exists (select from snag_mail.team() d where d.email=chosen.email)
    ) then
      raise exception 'Select readers with verified company accounts in the team directory.' using errcode='22023';
    end if;
    select coalesce(
      (select nullif(btrim(member->>'name'),'')
       from jsonb_array_elements(
         case jsonb_typeof(value) when 'array' then value when 'string' then (value #>> '{}')::jsonb else '[]'::jsonb end
       ) member where lower(btrim(member->>'email'))=actor_email limit 1),
      actor_email
    ) into author from public.app_settings where key='teammembers';

    insert into snag_updates.posts(id,project_id,title,body,author_id,author_name)
    values(post,job,headline,content,actor_id,coalesce(author,actor_email))
    on conflict (id) do nothing;
    if not found then
      if exists (select from snag_updates.posts p where p.id=post and p.author_id=actor_id and p.project_id=job) then
        return to_jsonb(post);
      end if;
      raise exception 'This update ID is already in use.' using errcode='23505';
    end if;

    insert into snag_updates.readers(post_id,email,name)
    select post,d.email,min(d.name) from snag_mail.team() d where d.email=any(recipients) group by d.email;
    if (select count(*) from snag_updates.readers r where r.post_id=post) <> cardinality(recipients) then
      raise exception 'The team directory changed. Reload and select the readers again.' using errcode='40001';
    end if;

    insert into snag_mail.outbox(kind,item_id,revision,project_id,recipient,event_key)
    select 'updates','update_'||post::text,0,job,r.email,'' from snag_updates.readers r where r.post_id=post;
    return to_jsonb(post);
  elsif action='acknowledge' then
    post := (request->>'id')::uuid;
    update snag_updates.readers r
      set acknowledged_at=coalesce(r.acknowledged_at,now())
      from snag_updates.posts p
      where p.id=post and p.project_id=job and r.post_id=p.id and r.email=actor_email
      returning r.acknowledged_at into recorded_at;
    if not found then
      raise exception 'Only an assigned reader can acknowledge this update.' using errcode='42501';
    end if;
    return to_jsonb(recorded_at);
  end if;
  raise exception 'Unknown project update action.' using errcode='22023';
end;
$function$;

revoke all on function snag_updates.run(text,jsonb) from public,anon,authenticated;
grant execute on function snag_updates.run(text,jsonb) to authenticated;

create or replace function public.snag_internal_updates(action text, request jsonb)
returns jsonb
language sql
security invoker
set search_path = ''
as $function$
  select snag_updates.run(action,request);
$function$;

revoke all on function public.snag_internal_updates(text,jsonb) from public,anon,authenticated;
grant execute on function public.snag_internal_updates(text,jsonb) to authenticated;

-- Keep existing Gmail clients compatible. An update is delivered as a read
-- assignment, using the existing task template and a prefixed deep-link ID.
alter table snag_mail.outbox drop constraint if exists outbox_kind_check;
alter table snag_mail.outbox add constraint outbox_kind_check
  check (kind in ('tasks','questions','review','snag','updates'));

CREATE OR REPLACE FUNCTION snag_mail.claim(batch_limit integer DEFAULT 10)
 RETURNS TABLE(id uuid, lease_id uuid, kind text, item_id text, project_id text, recipient text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform snag_mail.require_sender();
  return query
  with ready as (
    select q.id
    from snag_mail.outbox q
    where q.sent_at is null and q.attempts<6
      and q.next_attempt<=now() and (q.leased_until is null or q.leased_until<now())
      and q.created_at>=now()-interval '24 hours'
      and exists(select 1 from snag_mail.team() d where d.email=q.recipient)
      and (
        (q.kind='updates' and q.event_type='assignment' and exists(
          select 1 from snag_updates.posts p join snag_updates.readers reader on reader.post_id=p.id
          where 'update_'||p.id::text=q.item_id and p.project_id=q.project_id and reader.email=q.recipient))
        or (q.kind='tasks' and exists(
          select 1 from public.job_tasks t join snag_mail.team() d on d.name=lower(btrim(t.data->>'assignedTo'))
          where t.id=q.item_id and d.email=q.recipient and t.data->>'status' is distinct from 'Done'))
        or (q.kind='questions' and exists(
          select 1 from public.questions t join snag_mail.team() d on d.name=lower(btrim(t.data->>'askedOf'))
          where t.id=q.item_id and d.email=q.recipient and t.data->>'audienceType'='internal'
            and t.data->>'status' is distinct from 'Answered'))
        or (q.kind='review' and exists(
          select 1 from snag_review_private.revisions r where r.package_id::text=q.item_id
            and r.revision=q.revision and r.status='in_review'
            and lower(btrim(r.reviewer))=q.recipient
            and not exists(select 1 from snag_review_private.revisions newer where newer.package_id=r.package_id and newer.revision>r.revision)))
      )
    order by q.next_attempt,q.created_at
    limit greatest(0,least(coalesce(batch_limit,10),20))
    for update of q skip locked
  )
  update snag_mail.outbox q set lease_id=gen_random_uuid(),leased_until=now()+interval '10 minutes',attempts=q.attempts+1
  from ready where q.id=ready.id
  returning q.id,q.lease_id,q.kind,q.item_id,q.project_id,q.recipient;
end;
$function$;

CREATE OR REPLACE FUNCTION snag_mail.claim_activity(batch_limit integer DEFAULT 10)
 RETURNS TABLE(id uuid, lease_id uuid, kind text, item_id text, project_id text, recipient text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform snag_mail.require_sender();
  return query
  with ready as (
    select q.id
    from snag_mail.outbox q
    where q.sent_at is null and q.attempts<6
      and q.next_attempt<=now() and (q.leased_until is null or q.leased_until<now())
      and q.created_at>=now()-interval '24 hours'
      and exists(select 1 from snag_mail.team() d where d.email=q.recipient)
      and (
        (q.kind='updates' and q.event_type='assignment' and exists(
          select 1 from snag_updates.posts p join snag_updates.readers reader on reader.post_id=p.id
          where 'update_'||p.id::text=q.item_id and p.project_id=q.project_id and reader.email=q.recipient))
        or (q.event_type<>'assignment' and exists(
          select 1 from public.projects p where p.id=q.project_id and (
            (q.kind='snag' and exists(select 1 from public.tasks t where t.id=q.item_id and t.project=p.data->>'name'))
            or (q.kind='tasks' and exists(select 1 from public.job_tasks t where t.id=q.item_id and t.project=p.data->>'name'))
            or (q.kind='questions' and exists(select 1 from public.questions t where t.id=q.item_id and t.project=p.data->>'name'))
          )
        ))
        or (q.event_type='assignment' and (
        (q.kind='tasks' and exists(
          select 1 from public.job_tasks t join snag_mail.team() d on d.name=lower(btrim(t.data->>'assignedTo'))
          where t.id=q.item_id and d.email=q.recipient and t.data->>'status' is distinct from 'Done'))
        or (q.kind='questions' and exists(
          select 1 from public.questions t join snag_mail.team() d on d.name=lower(btrim(t.data->>'askedOf'))
          where t.id=q.item_id and d.email=q.recipient and t.data->>'audienceType'='internal'
            and t.data->>'status' is distinct from 'Answered'))
        or (q.kind='review' and exists(
          select 1 from snag_review_private.revisions r where r.package_id::text=q.item_id
            and r.revision=q.revision and r.status='in_review' and r.deleted_at is null
            and (
              (q.event_key='team-review' and nullif(btrim(r.reviewer),'') is null)
              or (q.event_key='' and lower(btrim(r.reviewer))=q.recipient)
            )
            and not exists(select 1 from snag_review_private.revisions newer where newer.package_id=r.package_id and newer.revision>r.revision)))
        ))
      )
    order by q.next_attempt,q.created_at
    limit greatest(0,least(coalesce(batch_limit,10),20))
    for update of q skip locked
  )
  update snag_mail.outbox q set lease_id=gen_random_uuid(),leased_until=now()+interval '10 minutes',attempts=q.attempts+1
  from ready where q.id=ready.id
  returning q.id,q.lease_id,q.kind,q.item_id,q.project_id,q.recipient;
end;
$function$;

CREATE OR REPLACE FUNCTION snag_mail.claim_email(batch_limit integer DEFAULT 10)
 RETURNS TABLE(id uuid, lease_id uuid, kind text, item_id text, project_id text, recipient text, job_name text, item_text text, item_notes text, due_on text, revision integer)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform snag_mail.require_sender();
  return query
  with claimed as materialized (select * from snag_mail.claim(batch_limit))
  select c.id,c.lease_id,case when c.kind='updates' then 'tasks' else c.kind end,c.item_id,c.project_id,c.recipient,
    coalesce(nullif(btrim(p.data->>'name'),''),t.project,a.project),
    case c.kind when 'updates' then 'Read project update: '||u.title when 'tasks' then t.data->>'title'
      when 'questions' then a.data->>'question' when 'review' then r.title end,
    case c.kind when 'updates' then u.body||E'\n\nOpen Internal Updates and select “I’ve read this” to acknowledge.' when 'tasks' then t.data->>'notes'
      when 'review' then submission.note end,
    case c.kind when 'tasks' then t.data->>'dueDate'
      when 'questions' then a.data->>'dueDate' when 'review' then r.due_on::text end,
    r.revision
  from claimed c
  join snag_mail.outbox q on q.id=c.id
  left join public.projects p on p.id=c.project_id
  left join snag_updates.posts u on c.kind='updates' and 'update_'||u.id::text=c.item_id and u.project_id=c.project_id
  left join public.job_tasks t on c.kind='tasks' and t.id=c.item_id
  left join public.questions a on c.kind='questions' and a.id=c.item_id
  left join snag_review_private.revisions r on c.kind='review'
    and r.package_id::text=c.item_id and r.revision=q.revision
  left join lateral (
    select entry->>'note' as note
    from jsonb_array_elements(r.history) with ordinality as h(entry, seq)
    where entry->>'action'='submitted'
    order by seq desc
    limit 1
  ) submission on true;
end;
$function$;

CREATE OR REPLACE FUNCTION snag_mail.claim_email_activity(batch_limit integer DEFAULT 10)
 RETURNS TABLE(id uuid, lease_id uuid, kind text, item_id text, project_id text, recipient text, job_name text, item_text text, item_notes text, due_on text, revision integer, activity text, message text, author text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform snag_mail.require_sender();
  return query
  with claimed as materialized (select * from snag_mail.claim_activity(batch_limit))
  select c.id,c.lease_id,case when c.kind='updates' then 'tasks' else c.kind end,c.item_id,c.project_id,c.recipient,
    coalesce(nullif(btrim(p.data->>'name'),''),t.project,a.project,s.project),
    case c.kind when 'updates' then 'Read project update: '||u.title when 'tasks' then t.data->>'title'
      when 'questions' then a.data->>'question' when 'review' then r.title when 'snag' then s.data->>'description' end,
    case c.kind when 'updates' then u.body||E'\n\nOpen Internal Updates and select “I’ve read this” to acknowledge.' when 'tasks' then t.data->>'notes'
      when 'review' then submission.note end,
    case c.kind when 'tasks' then t.data->>'dueDate'
      when 'questions' then a.data->>'dueDate' when 'review' then r.due_on::text end,
    r.revision,q.event_type,q.event_message,q.event_author
  from claimed c
  join snag_mail.outbox q on q.id=c.id
  left join public.projects p on p.id=c.project_id
  left join public.tasks s on c.kind='snag' and s.id=c.item_id
  left join snag_updates.posts u on c.kind='updates' and 'update_'||u.id::text=c.item_id and u.project_id=c.project_id
  left join public.job_tasks t on c.kind='tasks' and t.id=c.item_id
  left join public.questions a on c.kind='questions' and a.id=c.item_id
  left join snag_review_private.revisions r on c.kind='review'
    and r.package_id::text=c.item_id and r.revision=q.revision
  left join lateral (
    select entry->>'note' as note
    from jsonb_array_elements(r.history) with ordinality as h(entry, seq)
    where entry->>'action'='submitted'
    order by seq desc
    limit 1
  ) submission on true;
end;
$function$;

commit;
