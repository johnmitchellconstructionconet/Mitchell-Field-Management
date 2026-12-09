begin;

create table if not exists public.snag_live_signals (
  topic text primary key,
  version bigint not null default 1
);
alter table public.snag_live_signals enable row level security;
revoke all on public.snag_live_signals from public, anon, authenticated;
grant select on public.snag_live_signals to authenticated;
create policy snag_company_live_signals on public.snag_live_signals for select to authenticated
using (
  (select auth.uid()) is not null
  and split_part(lower((select auth.jwt())->>'email'),'@',2)='mitchellconstructionco.net'
  and coalesce(((select auth.jwt())->>'is_anonymous')::boolean,false)=false
);
do $publication$
begin
  if not exists(select from pg_publication_tables
    where pubname='supabase_realtime' and schemaname='public' and tablename='snag_live_signals') then
    alter publication supabase_realtime add table public.snag_live_signals;
  end if;
end;
$publication$;

create table if not exists snag_updates.notification_reads (
  notification_id uuid primary key references snag_mail.outbox(id) on delete cascade,
  read_at timestamptz not null default now()
);
revoke all on snag_updates.notification_reads from public,anon,authenticated;
alter table snag_updates.notification_reads enable row level security;
create index if not exists snag_mail_outbox_recipient_recent
  on snag_mail.outbox (recipient,created_at desc,id desc);

create or replace function snag_updates.signal_change()
returns trigger language plpgsql security definer set search_path = ''
as $function$
begin
  insert into public.snag_live_signals as signal(topic) values(tg_argv[0])
  on conflict(topic) do update set version=signal.version+1;
  return null;
end;
$function$;
revoke all on function snag_updates.signal_change() from public,anon,authenticated;

do $triggers$
declare row record;
begin
  for row in select * from (values
    ('public','projects','projects','insert or update or delete'),
    ('public','tasks','snags','insert or update or delete'),
    ('public','job_tasks','tasks','insert or update or delete'),
    ('public','questions','questions','insert or update or delete'),
    ('public','scope_items','scope','insert or update or delete'),
    ('public','scope_changes','scope','insert or update or delete'),
    ('public','spec_categories','categories','insert or update or delete'),
    ('public','spec_files','field','insert or update or delete'),
    ('public','plan_versions','field','insert or update or delete'),
    ('public','plan_markups','field','insert or update or delete'),
    ('public','completed_field_markups','field','insert or update or delete'),
    ('public','companies','companies','insert or update or delete'),
    ('public','app_settings','settings','insert or update or delete'),
    ('snag_review_private','revisions','review','insert or update or delete'),
    ('snag_updates','posts','updates','insert or update or delete'),
    ('snag_updates','readers','updates','insert or update or delete'),
    ('snag_mail','outbox','notifications','insert or delete'),
    ('snag_updates','notification_reads','notifications','insert or delete')
  ) as sources(schema_name,table_name,topic,events)
  loop
    execute format('create or replace trigger snag_live_signal after %s on %I.%I for each statement execute function snag_updates.signal_change(%L)',
      row.events,row.schema_name,row.table_name,row.topic);
  end loop;
end;
$triggers$;

create or replace function snag_updates.notifications(action text, request jsonb)
returns jsonb language plpgsql security definer set search_path = ''
as $function$
declare
  viewer uuid := auth.uid();
  viewer_email text := lower(auth.jwt()->>'email');
begin
  if viewer is null or not exists (
    select from auth.users u where u.id=viewer and lower(u.email)=viewer_email
      and split_part(viewer_email,'@',2)='mitchellconstructionco.net'
      and u.email_confirmed_at is not null and not u.is_anonymous
  ) then raise exception 'Sign in with your verified company account.' using errcode='42501'; end if;

  if action='read' or action='read_all' then
    insert into snag_updates.notification_reads(notification_id)
    select q.id from snag_mail.outbox q where q.recipient=viewer_email
      and (action='read_all' or q.id=(request->>'id')::uuid)
    on conflict (notification_id) do nothing;
    return 'true'::jsonb;
  elsif action='list' then
    return jsonb_build_object(
      'unread',(select count(*) from snag_mail.outbox q
        join public.projects p on p.id=q.project_id
        where q.recipient=viewer_email and not exists (
          select from snag_updates.notification_reads r where r.notification_id=q.id)),
      'items',coalesce((
        select jsonb_agg(to_jsonb(item) order by item.created_at desc,item.id desc)
        from (
          select q.id,q.kind,q.project_id,p.data->>'name' as project_name,q.item_id,q.created_at,
            r.read_at is not null as read,
            case when q.event_key like 'reminder:%' then 'reminder' else q.event_type end as activity,
            coalesce(t.data->>'title',t.data->>'description',a.data->>'question',snag.data->>'description',
              rev.title,post.title) as title,
            left(coalesce(q.event_message,t.data->>'notes',post.body),220) as excerpt,
            q.event_author as author
          from (select * from snag_mail.outbox o where o.recipient=viewer_email order by o.created_at desc,o.id desc limit 50) q
          join public.projects p on p.id=q.project_id
          left join snag_updates.notification_reads r on r.notification_id=q.id
          left join public.job_tasks t on q.kind='tasks' and t.id=q.item_id
          left join public.questions a on q.kind='questions' and a.id=q.item_id
          left join public.tasks snag on q.kind='snag' and snag.id=q.item_id
          left join snag_review_private.revisions rev on q.kind='review' and rev.package_id::text=q.item_id and rev.revision=q.revision
          left join snag_updates.posts post on q.kind='updates' and 'update_'||post.id::text=q.item_id and post.project_id=q.project_id
        ) item
      ),'[]'::jsonb)
    );
  end if;
  raise exception 'Unknown notification action.' using errcode='22023';
end;
$function$;
revoke all on function snag_updates.notifications(text,jsonb) from public,anon,authenticated;
grant execute on function snag_updates.notifications(text,jsonb) to authenticated;

create or replace function public.snag_notifications(action text,request jsonb)
returns jsonb language sql security invoker set search_path = ''
as $function$
  select snag_updates.notifications(action,request);
$function$;
revoke all on function public.snag_notifications(text,jsonb) from public,anon,authenticated;
grant execute on function public.snag_notifications(text,jsonb) to authenticated;

commit;
