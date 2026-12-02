-- Child copies use the ordinary private PDF lifecycle, with a separate input
-- contract and a snapshot that never reads the answer table.
alter table public.worksheet_jobs add column child_copy boolean not null default false;
alter table public.worksheet_jobs add constraint worksheet_child_config check (
  not child_copy or config @> '{"child_copy":true,"include_questions":true,"include_answers":false,"include_explanations":false,"pinyin_mode":"word_to_pinyin"}'::jsonb
);

-- The existing per-owner daily allowance spans both entry points and siblings.
create function public.enforce_worksheet_owner_limit() returns trigger
language plpgsql security definer set search_path='' as $$
begin
  perform pg_advisory_xact_lock(hashtextextended('worksheet-owner:'||new.owner_id::text,0));
  if (select count(*) from public.worksheet_jobs where owner_id=new.owner_id
      and created_at>now()-interval '1 day')>=50 then
    raise exception '今日组卷已达50次，请明日再试';
  end if;
  return new;
end $$;
revoke all on function public.enforce_worksheet_owner_limit() from public,anon,authenticated,service_role;
create trigger worksheet_owner_limit before insert on public.worksheet_jobs
  for each row when (auth.role()='authenticated') execute function public.enforce_worksheet_owner_limit();

create function public.request_child_worksheet(target_child_id uuid, question_ids uuid[], request_id uuid)
returns uuid language plpgsql security definer set search_path='' as $$
declare family uuid; existing public.worksheet_jobs; written integer;
begin
  select c.family_id into family from public.children c where c.id=target_child_id
    and public.is_family_member(c.family_id)
    and not exists(select 1 from public.child_deletion_tombstones t where t.child_id=c.id);
  if family is null then raise exception '无法访问孩子练习卷' using errcode='42501'; end if;
  if request_id is null or array_ndims(question_ids) is distinct from 1
    or cardinality(question_ids) not between 1 and 100 or array_position(question_ids,null) is not null
    or cardinality(question_ids)<>(select count(distinct id) from unnest(question_ids) id) then
    raise exception '请选择1至100道不重复的题目';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('worksheet:'||request_id::text,0));
  select * into existing from public.worksheet_jobs where id=request_id;
  if found then
    if not existing.child_copy or existing.owner_id<>auth.uid() or existing.child_id<>target_child_id
      or existing.question_ids<>question_ids then raise exception '组卷标识已用于其他内容'; end if;
    return request_id;
  end if;
  perform pg_advisory_xact_lock(hashtextextended('review:'||target_child_id::text,0));
  insert into public.worksheet_jobs(id,family_id,child_id,owner_id,config,question_ids,pdf_path,child_copy)
    values(request_id,family,target_child_id,auth.uid(),
      '{"title":"我的练习卷","orientation":"portrait","margin_mm":12,"blank_lines":3,"repeats":1,"grid":"both","pinyin_mode":"word_to_pinyin","include_questions":true,"include_answers":false,"include_explanations":false,"child_copy":true}',
      question_ids,family::text||'/'||request_id::text||'/worksheet.pdf',true);
  insert into public.worksheet_items(worksheet_id,sequence,question_id,prompt,subject,review_kind,
      pronunciation_context,question_version,accepted_answers,explanation)
    select request_id,ids.sequence,w.id,w.final_text,w.subject,w.review_kind,
      w.pronunciation_context,w.content_version,'{}'::text[],''
    from unnest(question_ids) with ordinality ids(id,sequence)
    join public.wrong_questions w on w.id=ids.id and w.child_id=target_child_id and not w.deleting;
  get diagnostics written = row_count;
  if written<>cardinality(question_ids) then raise exception '题目不属于当前孩子或已经移除'; end if;
  insert into public.audit_logs(family_id,actor_user_id,action,target_type,target_id,details)
    values(family,auth.uid(),'worksheet.child_request','worksheet',request_id::text,jsonb_build_object('count',written));
  return request_id;
end $$;

-- The caller supplies the selected child. A shared family login has no separate
-- child principal. Bind reads to both that profile and the authenticated creator.
create function public.read_child_worksheet(target_child_id uuid, target_worksheet_id uuid)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare result jsonb;
begin
  select jsonb_build_object('id',j.id,'child_id',j.child_id,'family_id',j.family_id,'status',j.status,'progress',j.progress,
    'pages',j.pages,'byte_size',j.byte_size,'sha256',j.sha256,'expires_at',j.expires_at,'error_code',j.error_code)
    into result from public.worksheet_jobs j
    where j.id=target_worksheet_id and j.child_id=target_child_id and j.child_copy and j.owner_id=auth.uid()
    and public.is_family_member(j.family_id) and j.status not in ('deleted','deleting') and j.expires_at>now()
    and not exists(select 1 from public.child_deletion_tombstones t where t.child_id=j.child_id)
    and not exists(select 1 from unnest(j.question_ids) source(id)
      left join public.wrong_questions w on w.id=source.id and w.child_id=j.child_id where w.id is null or w.deleting);
  if result is null then raise exception '无法访问孩子练习卷' using errcode='42501'; end if;
  return result;
end $$;
revoke all on function public.request_child_worksheet(uuid,uuid[],uuid),public.read_child_worksheet(uuid,uuid)
  from public,anon,authenticated,service_role;
grant execute on function public.request_child_worksheet(uuid,uuid[],uuid),public.read_child_worksheet(uuid,uuid) to authenticated;

-- Hold the same row lock through the scope check and the existing worker claim.
-- Only the Edge worker supplies the verified user's id and receives the lease.
create function public.claim_child_worksheet_job(target_child_id uuid,target_worksheet_id uuid,requesting_user_id uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
begin
  if coalesce(auth.role(),'')<>'service_role' then raise exception 'Trusted PDF worker required' using errcode='42501'; end if;
  perform 1 from public.worksheet_jobs j where j.id=target_worksheet_id and j.child_id=target_child_id
    and j.child_copy and j.owner_id=requesting_user_id and public.family_member_is_active(j.family_id,requesting_user_id)
    and j.expires_at>now() and j.status not in ('deleted','deleting')
    and not exists(select 1 from public.child_deletion_tombstones t where t.child_id=j.child_id)
    and not exists(select 1 from unnest(j.question_ids) source(id)
      left join public.wrong_questions w on w.id=source.id and w.child_id=j.child_id where w.id is null or w.deleting)
    for update of j;
  if not found then raise exception '无法访问孩子练习卷' using errcode='42501'; end if;
  return public.claim_worksheet(target_worksheet_id);
end $$;
revoke all on function public.claim_child_worksheet_job(uuid,uuid,uuid) from public,anon,authenticated,service_role;
grant execute on function public.claim_child_worksheet_job(uuid,uuid,uuid) to service_role;
