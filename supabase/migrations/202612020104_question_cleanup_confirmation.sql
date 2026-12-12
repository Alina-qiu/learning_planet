-- Bind interactive confirmations to the objects the parent previewed.
alter table public.cleanup_jobs add column confirmed_preview_digest text
  check (confirmed_preview_digest ~ '^[0-9a-f]{64}$');

alter function public.preview_question_cleanup(uuid,text,uuid[]) rename to question_cleanup_preview_before_binding;
revoke all on function public.question_cleanup_preview_before_binding(uuid,text,uuid[]) from public,anon,authenticated,service_role;
alter function public.request_question_cleanup(uuid,text,uuid[],uuid,text) rename to request_question_cleanup_before_binding;
revoke all on function public.request_question_cleanup_before_binding(uuid,text,uuid[],uuid,text) from public,anon,authenticated,service_role;

create function public.preview_question_cleanup(target_child_id uuid, operation text, ids uuid[] default '{}')
returns jsonb language sql stable security definer set search_path='' as $$
  with preview as materialized (
    select public.question_cleanup_preview_before_binding(target_child_id,operation,ids) as p
  ), affected as (
    select p, array(select value::uuid from jsonb_array_elements_text(p->'question_ids') order by 1) as questions,
      array(select value::uuid from jsonb_array_elements_text(p->'draft_ids') order by 1) as drafts,
      (select coalesce(jsonb_agg(f order by f->>'bucket',f->>'path'),'[]')
        from jsonb_array_elements(p->'manifest') f) as files
    from preview
  ), impact as (
    select p, jsonb_build_object(
      'version',1,'owner',auth.uid(),'child',target_child_id,'scope',operation,
      'questions',(select coalesce(jsonb_agg(jsonb_build_array(q.id,
          case when operation='questions' then q.content_version end) order by q.id),'[]')
        from public.wrong_questions q where q.id=any(questions)),
      'drafts',drafts,'files',files,
      'worksheets',(select coalesce(jsonb_agg(jsonb_build_array(w.id,w.status='running',
          case when w.status='running' then extract(epoch from w.lease_until) end) order by w.id),'[]')
        from public.worksheet_jobs w where operation='questions' and w.child_id=target_child_id
          and w.question_ids && questions and w.status<>'deleted'),
      'reviews',(select coalesce(jsonb_agg(jsonb_build_array(i.task_instance_id,i.wrong_question_id,i.question_version) order by i.task_instance_id,i.sequence),'[]')
        from public.task_review_items i where operation='questions' and i.wrong_question_id=any(questions) and not i.source_deleted),
      'unfinished',(select coalesce(jsonb_agg(jsonb_build_array(t.id,t.status,t.sync_version) order by t.id),'[]') from public.task_instances t
        where operation='questions' and t.status not in ('completed','skipped','expired','abandoned') and exists(
          select 1 from public.task_review_items i where i.task_instance_id=t.id and i.wrong_question_id=any(questions))),
      'answer_keys',(select coalesce(jsonb_agg(jsonb_build_array(k.task_id,k.question_id) order by k.task_id,k.question_id),'[]')
        from public.task_review_answer_keys k where operation='questions' and k.question_id=any(questions)),
      'milestones',(select coalesce(jsonb_agg(jsonb_build_array(m.question_id,m.question_version,m.stage)
          order by m.question_id,m.question_version,m.stage),'[]') from public.review_milestone_awards m
        where operation='questions' and m.question_id=any(questions)),
      'derived',(select coalesce(jsonb_agg(jsonb_build_array(o.question_id,o.source_question_id) order by o.question_id),'[]')
        from public.question_ai_origins o where operation='questions' and o.source_question_id=any(questions) and not o.question_id=any(questions)),
      'origins',(select coalesce(jsonb_agg(o.question_id order by o.question_id),'[]') from public.question_ai_origins o
        where operation='questions' and o.question_id=any(questions)),
      'adoptions',(select coalesce(jsonb_agg(a.request_id order by a.request_id),'[]') from public.similar_question_adoptions a
        where operation='questions' and a.question_id=any(questions)),
      'save_receipts',(select coalesce(jsonb_agg(jsonb_build_array(r.owner_id,r.request_id) order by r.owner_id,r.request_id),'[]')
        from public.manual_review_save_receipts r where operation='questions' and r.question_id=any(questions)),
      'ai_sources',(select coalesce(jsonb_agg(a.id order by a.id),'[]') from public.ai_analysis_requests a
        where operation='questions' and a.source_question_id=any(questions)),
      'exports',(select coalesce(jsonb_agg(jsonb_build_array(e.id,e.state,rows.contents) order by e.id),'[]')
        from public.child_export_jobs e cross join lateral (
          select jsonb_agg(jsonb_build_array(r.section,r.ordinal) order by r.section,r.ordinal) as contents
          from public.child_export_rows r where r.export_id=e.id
        ) rows where e.child_id=target_child_id and (e.state='ready' or rows.contents is not null)),
      'ai',(select coalesce(jsonb_agg(jsonb_build_array(a.id,a.state,a.result is not null) order by a.id),'[]') from public.ai_analysis_requests a
        where a.child_id=target_child_id and (a.state<>'discarded' or a.result is not null))
    ) as plan from affected
  )
  select p||jsonb_build_object('worksheets',jsonb_array_length(plan->'worksheets'),
    'unfinished_reviews',jsonb_array_length(plan->'unfinished'),'review_items',jsonb_array_length(plan->'reviews'),
    'exports',jsonb_array_length(plan->'exports'),'ai_requests',jsonb_array_length(plan->'ai'),
    'linked_questions',jsonb_array_length(plan->'derived'),
    'preview_digest',encode(sha256(convert_to(plan::text,'UTF8')),'hex')) from impact;
$$;
revoke all on function public.preview_question_cleanup(uuid,text,uuid[]) from public,anon,service_role;
grant execute on function public.preview_question_cleanup(uuid,text,uuid[]) to authenticated;

create function public.run_confirmed_question_cleanup(target_child_id uuid, operation text, ids uuid[], request_id uuid,
  confirmation text, expected_digest text, bound boolean) returns uuid
language plpgsql security definer set search_path='' as $$
declare family uuid; existing public.cleanup_jobs; preview jsonb; job public.cleanup_jobs; actual_files jsonb;
begin
  if request_id is null or operation is null or operation not in ('questions','originals','abandoned_ocr')
    or ids is null or array_position(ids,null) is not null
    or (operation='abandoned_ocr' and cardinality(ids)<>0)
    or confirmation is distinct from '永久删除' or (bound and (expected_digest is null or expected_digest !~ '^[0-9a-f]{64}$'))
    then raise exception '请重新预览并明确确认永久删除' using errcode='22023'; end if;
  select family_id into family from public.children where id=target_child_id;
  perform 1 from public.families where id=family for key share;
  perform public.require_parent_authorization(family);
  perform pg_advisory_xact_lock(hashtextextended('cleanup:'||target_child_id::text,0));
  select * into existing from public.cleanup_jobs where id=request_id;
  if found then
    if existing.child_id is distinct from target_child_id or existing.family_id is distinct from family
      or existing.owner_id is distinct from auth.uid() or existing.scope is distinct from operation
      or not (existing.question_ids @> ids and ids @> existing.question_ids)
      or existing.confirmed_preview_digest is distinct from expected_digest
      then raise exception '清理标识已用于其他请求' using errcode='22023'; end if;
    return existing.id;
  end if;

  -- With READ COMMITTED, taking these locks before a fresh statement also
  -- sees edits committed while the confirmation was waiting.
  perform pg_advisory_xact_lock(hashtextextended('review:'||target_child_id::text,0));
  if operation='abandoned_ocr' then
    perform pg_advisory_xact_lock(hashtextextended('ocr:'||auth.uid()::text,0));
  end if;
  perform 1 from public.children where id=target_child_id for update;
  if operation<>'abandoned_ocr' then
    perform 1 from public.wrong_questions where child_id=target_child_id and id=any(ids) order by id for update nowait;
    if bound and exists(select 1 from unnest(ids) as selected(id) where not exists(
      select 1 from public.wrong_questions q where q.id=selected.id and q.child_id=target_child_id and not q.deleting)) then
      raise exception '清理范围已变化，请重新预览后确认' using errcode='PT409'; end if;
  end if;
  perform 1 from public.question_ocr_drafts d where d.child_id=target_child_id
    and (operation='abandoned_ocr' and d.owner_id=auth.uid() and d.question_id is null and d.created_at<now()-interval '1 day'
      or d.question_id=any(ids)) order by d.id for update nowait;
  if operation='questions' then
    perform 1 from public.task_instances t where exists(select 1 from public.task_review_items i
      where i.task_instance_id=t.id and i.wrong_question_id=any(ids)) order by t.id for update nowait;
    perform 1 from public.worksheet_jobs w where w.child_id=target_child_id and w.question_ids && ids
      and w.status<>'deleted' order by w.id for update nowait;
  end if;
  perform 1 from public.child_export_jobs where child_id=target_child_id and state='ready' order by id for update nowait;
  -- Policy changes and model callbacks lock settings before request rows.
  perform 1 from public.family_ai_settings where family_id=family for update nowait;
  perform 1 from public.ai_analysis_requests where child_id=target_child_id and (state<>'discarded' or result is not null) order by id for update nowait;

  preview:=public.preview_question_cleanup(target_child_id,operation,ids);
  if bound and preview->>'preview_digest'<>expected_digest then
    raise exception '清理范围已变化，请重新预览后确认' using errcode='PT409'; end if;
  perform public.request_question_cleanup_before_binding(target_child_id,operation,ids,request_id,confirmation);
  select * into strict job from public.cleanup_jobs where id=request_id;
  select coalesce(jsonb_agg(f order by f->>'bucket',f->>'path'),'[]') into actual_files from jsonb_array_elements(job.manifest) f;
  if actual_files is distinct from (select coalesce(jsonb_agg(f order by f->>'bucket',f->>'path'),'[]') from jsonb_array_elements(preview->'manifest') f)
    or job.draft_ids is distinct from array(select value::uuid from jsonb_array_elements_text(preview->'draft_ids') order by 1)
    or not(job.question_ids @> ids and ids @> job.question_ids)
    or cardinality(job.worksheet_ids)<>(preview->>'worksheets')::integer
    or exists(select 1 from unnest(job.worksheet_ids) w where not exists(
      select 1 from jsonb_array_elements(preview->'manifest') f join public.worksheet_jobs s on s.pdf_path=f->>'path'
        where s.id=w and f->>'bucket'='worksheets'))
    then raise exception '清理范围已变化，请重新预览后确认' using errcode='PT409'; end if;
  update public.cleanup_jobs set confirmed_preview_digest=expected_digest where id=request_id;
  return request_id;
exception when lock_not_available then
  raise exception '清理范围已变化，请重新预览后确认' using errcode='PT409';
end $$;
revoke all on function public.run_confirmed_question_cleanup(uuid,text,uuid[],uuid,text,text,boolean) from public,anon,authenticated,service_role;

-- Older phones have no snapshot to replay. Retain their existing protocol
-- and freeze the resulting scope within the call. New phones require a digest.
create function public.request_question_cleanup(target_child_id uuid, operation text, ids uuid[], request_id uuid, confirmation text)
returns uuid language sql security definer set search_path='' as $$
  select public.run_confirmed_question_cleanup(target_child_id,operation,ids,request_id,confirmation,null,false);
$$;
create function public.request_question_cleanup_confirmed(target_child_id uuid, operation text, ids uuid[], request_id uuid,
  confirmation text, expected_preview_digest text) returns uuid language sql security definer set search_path='' as $$
  select public.run_confirmed_question_cleanup(target_child_id,operation,ids,request_id,confirmation,expected_preview_digest,true);
$$;
revoke all on function public.request_question_cleanup(uuid,text,uuid[],uuid,text),
  public.request_question_cleanup_confirmed(uuid,text,uuid[],uuid,text,text) from public,anon,service_role;
grant execute on function public.request_question_cleanup(uuid,text,uuid[],uuid,text),
  public.request_question_cleanup_confirmed(uuid,text,uuid[],uuid,text,text) to authenticated;
