begin;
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
    case c.kind when 'updates' then u.body||E'\n\nOpen this update in Field Management to mark it as read.' when 'tasks' then t.data->>'notes'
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
    case c.kind when 'updates' then u.body||E'\n\nOpen this update in Field Management to mark it as read.' when 'tasks' then t.data->>'notes'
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
