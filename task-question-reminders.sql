begin;

create or replace function snag_mail.reminder_target(item_kind text,item_id text)
returns table(project_id text,recipient text)
language sql
stable
set search_path = ''
as $function$
  with item as (
    select t.project,lower(btrim(t.data->>'assignedTo')) as assignee
    from public.job_tasks t
    where item_kind='tasks' and t.id=item_id and t.data->>'status' is distinct from 'Done'
    union all
    select q.project,lower(btrim(q.data->>'askedOf'))
    from public.questions q
    where item_kind='questions' and q.id=item_id and q.data->>'status' is distinct from 'Answered'
      and q.data->>'audienceType'='internal'
  )
  select (select min(p.id) from public.projects p where p.data->>'name'=i.project having count(*)=1),
    (select min(m.email) from snag_mail.team() m
     where m.email=i.assignee or m.name=i.assignee having count(distinct m.email)=1)
  from item i;
$function$;
revoke all on function snag_mail.reminder_target(text,text) from public,anon,authenticated;

create or replace function snag_updates.queue_manual_reminder(item_kind text,item_id text)
returns text
language plpgsql
security definer
set search_path = ''
as $function$
declare
  actor uuid := auth.uid();
  actor_email text := lower(auth.jwt()->>'email');
  job text;
  target text;
begin
  if actor is null or not exists (
    select from auth.users u
    where u.id=actor and lower(u.email)=actor_email
      and split_part(actor_email,'@',2)='mitchellconstructionco.net'
      and u.email_confirmed_at is not null and not u.is_anonymous
  ) then
    raise exception 'Sign in with your verified company account.' using errcode='42501';
  end if;
  if item_kind is null or item_kind not in ('questions','tasks')
     or item_id is null or item_id !~ '^[A-Za-z0-9_-]+$' then
    raise exception 'Select a valid task or question.' using errcode='22023';
  end if;
  select t.project_id,t.recipient into job,target from snag_mail.reminder_target(item_kind,item_id) t;
  if not found then
    raise exception 'Only open tasks and open internal questions can be reminded.' using errcode='22023';
  end if;
  if target is null or job is null then
    raise exception 'Assign a teammate with a verified company email before sending a reminder.' using errcode='22023';
  end if;

  perform pg_advisory_xact_lock(hashtextextended(concat_ws(':','snag-reminder',item_kind,item_id,target),0));
  if exists (select from snag_mail.outbox q where q.kind=item_kind and q.item_id=queue_manual_reminder.item_id
      and q.recipient=target and q.event_key like 'reminder:%'
      and q.created_at>=now()-interval '5 minutes') then
    return 'already_queued';
  end if;
  insert into snag_mail.outbox(kind,item_id,project_id,recipient,event_key)
  values(item_kind,item_id,job,target,'reminder:'||gen_random_uuid()::text);
  return 'queued';
end;
$function$;
revoke all on function snag_updates.queue_manual_reminder(text,text) from public,anon,authenticated;
grant execute on function snag_updates.queue_manual_reminder(text,text) to authenticated;

create or replace function public.snag_send_reminder(item_kind text,item_id text)
returns text
language sql
security invoker
set search_path = ''
as $function$
  select snag_updates.queue_manual_reminder(item_kind,item_id);
$function$;
revoke all on function public.snag_send_reminder(text,text) from public,anon,authenticated;
grant execute on function public.snag_send_reminder(text,text) to authenticated;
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
        (q.event_key like 'reminder:%' and exists (
          select 1 from snag_mail.reminder_target(q.kind,q.item_id) target
          where target.project_id=q.project_id and target.recipient=q.recipient
        ))
        or (q.event_key not like 'reminder:%' and (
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
        (q.event_key like 'reminder:%' and exists (
          select 1 from snag_mail.reminder_target(q.kind,q.item_id) target
          where target.project_id=q.project_id and target.recipient=q.recipient
        ))
        or (q.event_key not like 'reminder:%' and (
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
    case c.kind when 'updates' then 'Read project update: '||u.title when 'tasks' then case when q.event_key like 'reminder:%' then 'Reminder: ' else '' end||(t.data->>'title')
      when 'questions' then case when q.event_key like 'reminder:%' then 'Reminder: ' else '' end||(a.data->>'question') when 'review' then r.title end,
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
    case c.kind when 'updates' then 'Read project update: '||u.title when 'tasks' then case when q.event_key like 'reminder:%' then 'Reminder: ' else '' end||(t.data->>'title')
      when 'questions' then case when q.event_key like 'reminder:%' then 'Reminder: ' else '' end||(a.data->>'question') when 'review' then r.title when 'snag' then s.data->>'description' end,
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
