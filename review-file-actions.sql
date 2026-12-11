begin;
CREATE OR REPLACE FUNCTION snag_review_private.run(action text, request jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare
  actor text;
  job_id text := request->>'project_id';
  job_name text;
  pkg uuid;
  item snag_review_private.revisions;
  file jsonb;
  previous_file jsonb;
  issued_files jsonb;
  inputs jsonb;
  assembled jsonb := '[]'::jsonb;
  note text := btrim(coalesce(request->>'note',''));
  next_status text;
  slot integer := 0;
  plan_count integer := 0;
  uploaded_bytes bigint := 0;
  field_id text;
  field_data jsonb;
  plan_number integer;
  release_choices jsonb;
  release_choice jsonb;
  release_routes jsonb := '[]'::jsonb;
  field_kind text;
  field_categories text[];
  target_slot integer;
  edited_file jsonb;
  patch jsonb;
  file_label text;
  field_slot text;
  now_ms bigint := floor(extract(epoch from clock_timestamp()) * 1000);
begin
  -- Use the signed authentication email and the caller's existing table permissions.
  actor := lower(auth.jwt()->>'email');
  if actor is null or split_part(actor,'@',2) <> 'mitchellconstructionco.net'
     or coalesce((auth.jwt()->>'is_anonymous')::boolean,false) or auth.uid() is null then
    raise exception 'Document Review requires a Mitchell company account.' using errcode = '42501';
  end if;
  select p.data->>'name' into job_name from public.projects p where p.id = job_id;
  if coalesce(job_name,'') = '' or job_id = '__company_directory__' then
    raise exception 'This job could not be found.';
  end if;

  if action in ('list','trash') then
    return coalesce((select jsonb_agg(snag_review_private.summary(latest) order by latest.updated_at desc)
      from (select distinct on (p.package_id) p.* from snag_review_private.revisions p
            where p.project_id = job_id order by p.package_id, p.revision desc) latest
      where (latest.deleted_at is not null) = (action = 'trash')), '[]'::jsonb);
  end if;

  pkg := (request->>'package_id')::uuid;
  if pkg is null then raise exception 'A package ID is required.'; end if;
  if action in ('history','file') and (
    select p.deleted_at is not null from snag_review_private.revisions p
    where p.project_id=job_id and p.package_id=pkg order by p.revision desc limit 1
  ) then
    raise exception 'This package is in Recently Deleted. Restore it before opening its files.';
  end if;
  if action = 'history' then
    return coalesce((select jsonb_agg(snag_review_private.summary(p) order by p.revision desc)
      from snag_review_private.revisions p where p.project_id=job_id and p.package_id=pkg), '[]'::jsonb);
  end if;
  if action = 'file' then
    select p.files -> ((request->>'slot')::integer) into file
      from snag_review_private.revisions p where p.project_id=job_id and p.package_id=pkg
        and p.revision=(request->>'revision')::integer and (request->>'slot')::integer >= 0;
    if file is null then raise exception 'This file could not be found.'; end if;
    return file;
  end if;

  -- Serialize actions on a job, including plan numbering across different packages.
  perform pg_advisory_xact_lock(hashtextextended('snag-review:' || job_id,0));
  select p.* into item from snag_review_private.revisions p
    where p.project_id=job_id and p.package_id=pkg order by p.revision desc limit 1;
  if item.deleted_at is not null and action not in ('delete','restore') then
    raise exception 'This package is in Recently Deleted. Restore it before updating it.';
  end if;
  if item.package_id is not null and item.revision=(request->>'revision')::integer
    and ((action='delete' and item.deleted_at is not null) or (action='restore' and item.deleted_at is null)) then
    return snag_review_private.summary(item);
  end if;
  if action = 'submit' and item.revision = 1 and request->>'revision' = '0' then
    return snag_review_private.summary(item);
  end if;
  if action = 'release' and item.status = 'released' and item.revision = (request->>'revision')::integer then
    return snag_review_private.summary(item);
  end if;
  if coalesce(item.revision,0) <> coalesce((request->>'revision')::integer,-1)
     or coalesce(item.seq,0) <> coalesce((request->>'seq')::integer,-1) then
    raise exception 'This package changed. Refresh Document Review and try again.';
  end if;
  if char_length(note) > 4000 then raise exception 'Keep review notes under 4,001 characters.'; end if;

  if action = 'submit' then
    if item.status is not null and item.status not in ('changes_requested','released','reviewed') then
      raise exception 'Request changes before submitting another revision.';
    end if;
    inputs := request->'files';
    if jsonb_typeof(inputs) is distinct from 'array' or jsonb_array_length(inputs) not between 1 and 20 then
      raise exception 'Add between 1 and 20 files.';
    end if;
    if jsonb_array_length(inputs) < coalesce(jsonb_array_length(item.files),0) then
      raise exception 'Carry forward or replace each file from the previous revision.';
    end if;
    if char_length(btrim(coalesce(request->>'title',''))) not between 1 and 160
       or char_length(coalesce(request->>'reviewer','')) > 200 then
      raise exception 'Enter a package name and a valid reviewer.';
    end if;

    for file in select value from jsonb_array_elements(inputs) loop
      previous_file := item.files -> slot;
      if file = '{"keep": true}'::jsonb and previous_file is not null then
        file := previous_file;
      else
        if jsonb_typeof(file) is distinct from 'object'
           or char_length(coalesce(file->>'fileName','')) not between 1 and 255
           or coalesce(file->>'kind','') not in ('plan','drawing','spec','document')
           or coalesce(file->>'fileType','') !~ '^[a-zA-Z0-9.+-]+/[a-zA-Z0-9.+-]+$'
           or coalesce(file->>'dataUrl','') not like 'data:' || (file->>'fileType') || ';base64,%'
           or char_length(coalesce(file->>'dataUrl','')) <= char_length(file->>'fileType') + 13 then
          raise exception 'One of the files is invalid. Pick it again.';
        end if;
        uploaded_bytes := uploaded_bytes + char_length(file->>'dataUrl');
        field_categories := case when file->>'kind'='plan' then array[]::text[] else snag_review_private.field_categories(file) end;
        if previous_file is not null and (
          file->>'kind' is distinct from previous_file->>'kind'
          or (file->>'kind'<>'plan' and not (field_categories @> snag_review_private.field_categories(previous_file)
             and field_categories <@ snag_review_private.field_categories(previous_file)))
        ) then raise exception 'A revised file must keep its original destinations.'; end if;
        file := jsonb_build_object('kind',file->>'kind','categoryId',field_categories[1],'categoryIds',field_categories,
          'fileName',file->>'fileName','fileType',file->>'fileType','dataUrl',file->>'dataUrl');
        if previous_file ? 'fieldSlot' then
          file := file || jsonb_build_object('fieldSlot',previous_file->>'fieldSlot');
        elsif previous_file is null and item.package_id is not null then
          file := file || jsonb_build_object('fieldSlot',gen_random_uuid()::text);
        end if;
      end if;
      if file->>'kind' = 'plan' then
        plan_count := plan_count + 1;
        if file->>'fileType' <> 'application/pdf' or split_part(file->>'dataUrl', ',', 2) not like 'JVBERi0%' then
          raise exception 'A full plan set must be a PDF.';
        end if;
      else
        field_categories := snag_review_private.field_categories(file);
        if cardinality(field_categories)=0 or (select count(*) from public.spec_categories c
          where c.project=job_name and c.id=any(field_categories))<>cardinality(field_categories) then
          raise exception 'Choose at least one valid field category for each file.';
        end if;
      end if;
      assembled := assembled || jsonb_build_array(file);
      slot := slot + 1;
    end loop;
    if plan_count > 1 then raise exception 'Use a single PDF for the full plan set.'; end if;
    if uploaded_bytes = 0 then raise exception 'Add at least one new or revised file.'; end if;
    if uploaded_bytes > 34954000 then raise exception 'Keep new files under 25 MB total per submission.'; end if;

    insert into snag_review_private.revisions
      (package_id, revision, project_id, title, reviewer, due_on, status, files, history)
      values (pkg, coalesce(item.revision,0)+1, job_id, btrim(request->>'title'),
        btrim(coalesce(request->>'reviewer','')), nullif(request->>'due_on','')::date,
        'in_review', assembled,
        jsonb_build_array(jsonb_build_object('action','submitted','by',actor,'at',now_ms,'note',note)))
      returning * into item;
    return snag_review_private.summary(item);
  end if;

  if item.package_id is null then raise exception 'This package could not be found.'; end if;
  if action in ('edit_file','delete_file') then
    target_slot := (request->>'slot')::integer;
    if target_slot is null or target_slot < 0 or target_slot >= jsonb_array_length(item.files) then
      raise exception 'This file is no longer available.';
    end if;
    edited_file := item.files -> target_slot;
    file_label := edited_file->>'fileName';
    if action='delete_file' and jsonb_array_length(item.files)=1 then
      update snag_review_private.revisions p
        set deleted_at=now(),seq=p.seq+1,updated_at=now(),
          history=p.history||jsonb_build_array(jsonb_build_object('action','delete','by',actor,'at',now_ms,'note','Last file removed: '||file_label))
        where p.project_id=job_id and p.package_id=pkg and p.revision=item.revision returning * into item;
      return snag_review_private.summary(item);
    end if;
    if action='edit_file' then
      patch := request->'file';
      if jsonb_typeof(patch) is distinct from 'object'
         or char_length(btrim(coalesce(patch->>'fileName',''))) not between 1 and 255
         or coalesce(patch->>'kind','') not in ('plan','drawing','spec','document') then
        raise exception 'Enter a file name and type.';
      end if;
      if patch ? 'dataUrl' then
        if coalesce(patch->>'fileType','') !~ '^[a-zA-Z0-9.+-]+/[a-zA-Z0-9.+-]+$'
           or coalesce(patch->>'dataUrl','') not like 'data:'||(patch->>'fileType')||';base64,%'
           or char_length(coalesce(patch->>'dataUrl','')) <= char_length(patch->>'fileType')+13
           or char_length(coalesce(patch->>'dataUrl','')) > 34954000 then
          raise exception 'Choose a valid replacement file under 25 MB.';
        end if;
        edited_file := edited_file||jsonb_build_object('dataUrl',patch->>'dataUrl','fileType',patch->>'fileType');
      end if;
      field_categories := case when patch->>'kind'='plan' then array[]::text[] else snag_review_private.field_categories(patch) end;
      if patch->>'kind'='plan' then
        if edited_file->>'fileType'<>'application/pdf' or split_part(edited_file->>'dataUrl',',',2) not like 'JVBERi0%' then
          raise exception 'A full plan set must be a PDF.';
        end if;
        if exists (select from jsonb_array_elements(item.files) with ordinality f(value,pos)
          where f.pos<>target_slot+1 and f.value->>'kind'='plan') then
          raise exception 'Use a single PDF for the full plan set.';
        end if;
      elsif cardinality(field_categories)=0 or (select count(*) from public.spec_categories c
        where c.project=job_name and c.id=any(field_categories))<>cardinality(field_categories) then
        raise exception 'Choose at least one valid field category.';
      end if;
      edited_file := edited_file||jsonb_build_object('fileName',btrim(patch->>'fileName'),'kind',patch->>'kind',
        'categoryId',field_categories[1],'categoryIds',field_categories);
    end if;
    select jsonb_agg(
      (case when pos=target_slot+1 then edited_file else value end)||
        jsonb_build_object('fieldSlot',coalesce(value->>'fieldSlot',(pos-1)::text))
      order by pos) into assembled
      from jsonb_array_elements(item.files) with ordinality entries(value,pos)
      where action<>'delete_file' or pos<>target_slot+1;

    insert into snag_review_private.revisions
      (package_id,revision,project_id,title,reviewer,due_on,status,files,history)
      values(pkg,item.revision+1,job_id,item.title,item.reviewer,item.due_on,'in_review',assembled,
        jsonb_build_array(jsonb_build_object('action',action,'by',actor,'at',now_ms,'note',file_label)))
      returning * into item;
    return snag_review_private.summary(item);
  end if;
  next_status := item.status;
  case action
    when 'delete','restore' then
      update snag_review_private.revisions p
        set deleted_at=case when action='delete' then now() else null end,seq=p.seq+1,updated_at=now(),
          history=p.history || jsonb_build_array(jsonb_build_object('action',action,'by',actor,'at',now_ms,'note',''))
        where p.project_id=job_id and p.package_id=pkg and p.revision=item.revision
        returning * into item;
      return snag_review_private.summary(item);
    when 'reviewed' then
      if item.status not in ('in_review','approved') then
        raise exception 'Only a package in review or approved can be marked reviewed.';
      end if;
      next_status := 'reviewed';
    when 'reopen' then
      if item.status <> 'reviewed' then raise exception 'Only a reviewed package can be reopened.'; end if;
      next_status := 'in_review';
    when 'comment' then
      if item.status in ('released','reviewed') then raise exception 'Open a review before adding a comment.'; end if;
      if note = '' then raise exception 'Enter a comment.'; end if;
    when 'changes' then
      if item.status not in ('in_review','approved') then raise exception 'This revision is already awaiting changes.'; end if;
      if note = '' then raise exception 'Describe the changes needed.'; end if;
      next_status := 'changes_requested';
    when 'approve' then
      if item.status <> 'in_review' then raise exception 'Only a revision in review can be approved.'; end if;
      next_status := 'approved';
    when 'release' then
      if item.status <> 'approved' then raise exception 'Approve this revision before releasing it.'; end if;
      if exists (select 1 from public.projects p where p.id <> job_id and p.data->>'name'=job_name) then
        raise exception 'Two jobs share this name. Give each job a unique name before releasing field files.';
      end if;
      release_choices := request->'destinations';
      if request ? 'destinations' then
        if jsonb_typeof(release_choices) is distinct from 'array' then
          raise exception 'Choose a destination for every file.';
        end if;
        if jsonb_array_length(release_choices) <> jsonb_array_length(item.files) then
          raise exception 'Choose a destination for every file.';
        end if;
      end if;
      select p.files into issued_files from snag_review_private.revisions p
        where p.package_id=pkg and p.project_id=job_id and p.status='released' and p.revision < item.revision
        order by p.revision desc limit 1;
      for file in select value from jsonb_array_elements(item.files) loop
        release_choice := release_choices -> slot;
        if release_choices is not null and jsonb_typeof(release_choice) is distinct from 'object' then
          raise exception 'Choose a destination for every file.';
        end if;
        if file->>'kind'='plan' then
          field_kind := 'plan';
          field_categories := array[]::text[];
          if release_choice is not null and release_choice->>'kind' is distinct from 'plan' then
            raise exception 'Full plan sets must go to Full Plans.';
          end if;
        elsif release_choice is null then
          field_kind := case when file->>'kind'='drawing' then 'drawing' else 'spec' end;
          field_categories := snag_review_private.field_categories(file);
        else
          field_kind := coalesce(release_choice->>'kind','');
          field_categories := snag_review_private.field_categories(release_choice);
          if field_kind not in ('spec','drawing') then
            raise exception 'Choose Specs or Drawings for every file.';
          end if;
        end if;
        release_routes := release_routes || jsonb_build_array(jsonb_build_object('kind',field_kind,'categoryId',field_categories[1],'categoryIds',field_categories));
        field_slot := coalesce(file->>'fieldSlot',slot::text);
        if field_kind='plan' and exists (
          select from jsonb_array_elements(issued_files) with ordinality old_file(value,pos)
          where coalesce(old_file.value->>'fieldSlot',(old_file.pos-1)::text)=field_slot
            and old_file.value->>'kind'='plan'
            and old_file.value->>'dataUrl'=file->>'dataUrl'
            and old_file.value->>'fileName'=file->>'fileName'
        ) then
          slot := slot + 1;
          continue;
        end if;
        -- Build field data from allowed fields only. Review notes and reviewer details remain private.
        field_data := jsonb_build_object('project',job_name,'fileName',file->>'fileName',
          'fileType',file->>'fileType','dataUrl',file->>'dataUrl','uploadedAt',now_ms,
          'title',file->>'fileName','packageTitle',item.title,'fieldRevision',item.revision);
        if field_kind = 'plan' then
          select coalesce(max((v.data->>'versionNumber')::integer),0)+1 into plan_number
            from public.plan_versions v where v.project=job_name
              and v.data->>'versionNumber' ~ '^[0-9]{1,9}$';
          field_id := 'review-' || pkg || '-r' || item.revision || '-' || slot;
          insert into public.plan_versions(id,project,data) values (field_id, job_name,
            field_data || jsonb_build_object('id',field_id,'versionNumber',plan_number));
        else
          if cardinality(field_categories)=0 or (select count(*) from public.spec_categories c
            where c.project=job_name and c.id=any(field_categories))<>cardinality(field_categories) then
            raise exception 'Choose at least one existing destination category for every file.';
          end if;
          field_id := 'review-' || pkg || '-' || field_slot;
          insert into public.spec_files as existing(id,project,data) values (field_id, job_name, field_data ||
            jsonb_build_object('id',field_id,'categoryId',field_categories[1],'categoryIds',field_categories,'roomTags','[]'::jsonb,'tag',field_kind))
            on conflict(id) do update set project=excluded.project,data=excluded.data || jsonb_build_object(
              'roomTags',coalesce(existing.data->'roomTags','[]'::jsonb),
              'title',case when nullif(existing.data->>'title','') is not null
                and existing.data->>'title' is distinct from existing.data->>'fileName'
                then existing.data->>'title' else excluded.data->>'title' end
            ),updated_at=now();
        end if;
        slot := slot + 1;
      end loop;
      next_status := 'released';
    else raise exception 'Unsupported review action.';
  end case;

  update snag_review_private.revisions p set status=next_status,seq=p.seq+1,updated_at=now(),
    history=p.history || jsonb_build_array(jsonb_build_object('action',action,'by',actor,'at',now_ms,'note',note) ||
      case when action='release' then jsonb_build_object('destinations',release_routes) else '{}'::jsonb end)
    where p.package_id=pkg and p.revision=item.revision returning * into item;
  return snag_review_private.summary(item);
end
$function$;
commit;
