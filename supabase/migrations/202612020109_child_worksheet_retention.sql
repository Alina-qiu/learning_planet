-- Retention keeps an empty row so the original request ID cannot create a new file.
alter table public.worksheet_jobs drop constraint worksheet_child_config;
alter table public.worksheet_jobs add constraint worksheet_child_config check (
  not child_copy or case when status='deleted' then
    config='{}'::jsonb and cardinality(question_ids)=0 and sha256 is null and byte_size is null and pages is null
  else
    config @> '{"child_copy":true,"include_questions":true,"include_answers":false,"include_explanations":false,"pinyin_mode":"word_to_pinyin"}'::jsonb
  end
);

create or replace function public.request_child_worksheet(target_child_id uuid, question_ids uuid[], request_id uuid)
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
    if not existing.child_copy or existing.owner_id<>auth.uid() or existing.child_id<>target_child_id then
      raise exception '组卷标识已用于其他内容';
    end if;
    if existing.status in ('deleting','deleted') or existing.expires_at<=now() then
      raise exception '这份练习卷已过期或已移除' using errcode='PT410';
    end if;
    if existing.question_ids<>question_ids then raise exception '组卷标识已用于其他内容'; end if;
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
  if written<>cardinality(question_ids) then raise exception '题目不属于当前孩子或已经移除' using errcode='PT410'; end if;
  insert into public.audit_logs(family_id,actor_user_id,action,target_type,target_id,details)
    values(family,auth.uid(),'worksheet.child_request','worksheet',request_id::text,jsonb_build_object('count',written));
  return request_id;
end $$;
