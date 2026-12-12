-- Preserve the review cycle when an authorized editor saves identical content.
-- The public RPCs still own version checks, OCR lifecycle, AI checks and receipts.
create or replace function public.save_review_question_before_ocr(
  target_child_id uuid, config jsonb, target_question_id uuid default null
) returns uuid language plpgsql security definer set search_path='' as $$
declare
  family uuid;
  question uuid;
  kind text := config->>'kind';
  subject_value text := config->>'subject';
  prompt text := btrim(config->>'prompt');
  knowledge text := nullif(btrim(config->>'knowledge_point'), '');
  context_value text := coalesce(config->>'context', '');
  explanation_value text := coalesce(config->>'explanation', '');
  answer text;
  answers text[] := '{}';
begin
  select family_id into family from public.children where id=target_child_id;
  perform public.require_parent_authorization(family);
  if kind is null or kind not in ('question','pinyin') or nullif(prompt,'') is null
    or length(config->>'prompt')>2000 or subject_value is null or subject_value not in ('chinese','math','english')
    or jsonb_typeof(config->'answers') is distinct from 'array'
    or jsonb_array_length(config->'answers') not between 1 and 5 then
    raise exception 'Invalid review question';
  end if;
  if kind='pinyin' and (subject_value<>'chinese' or nullif(btrim(context_value),'') is null
    or config->>'pronunciation_confirmed' is distinct from 'true') then
    raise exception '拼音需提供语境，并由家长确认标准读音';
  end if;
  for answer in select jsonb_array_elements_text(config->'answers') loop
    if nullif(btrim(answer),'') is null or length(answer)>500 then
      raise exception '答案不能为空或超过500字';
    end if;
    perform public.normalize_review_answer(answer,kind);
    answers := array_append(answers,btrim(answer));
  end loop;

  perform pg_advisory_xact_lock(hashtextextended('review:'||target_child_id,0));
  if target_question_id is null then
    insert into public.wrong_questions(child_id,subject,final_text,knowledge_point,review_kind,
      pronunciation_context,review_due_at)
      values(target_child_id,subject_value,prompt,knowledge,kind,context_value,now())
      returning id into question;
  else
    -- Older callers omit difficulty/tags to retain them. Tags are validated
    -- and stored as a set; the displayed answers preserve their order.
    if exists(
      select 1 from public.wrong_questions w
      join public.wrong_question_answers a on a.question_id=w.id
      where w.id=target_question_id and w.child_id=target_child_id and not w.deleting
        and w.subject=subject_value and w.final_text=prompt and w.review_kind=kind
        and w.knowledge_point is not distinct from knowledge and w.pronunciation_context=context_value
        and a.accepted_answers=answers and a.explanation=explanation_value
        and w.error_reason=coalesce(config->>'error_reason','')
        and (not (config ? 'difficulty') or w.difficulty=config->>'difficulty')
        and (not (config ? 'error_reason_tags') or
          (to_jsonb(w.error_reason_tags) @> (config->'error_reason_tags')
            and to_jsonb(w.error_reason_tags) <@ (config->'error_reason_tags')))
    ) then
      return target_question_id;
    end if;

    update public.wrong_questions set subject=subject_value,final_text=prompt,
      knowledge_point=knowledge,review_kind=kind,pronunciation_context=context_value,
      content_version=content_version+1,review_step=0,mastery_status='unmastered',
      review_due_at=now(),updated_at=now()
      where id=target_question_id and child_id=target_child_id returning id into question;
    if not found then raise exception 'Question access required' using errcode='42501'; end if;
  end if;
  insert into public.wrong_question_answers(question_id,accepted_answers,explanation)
    values(question,answers,explanation_value)
    on conflict(question_id) do update set accepted_answers=excluded.accepted_answers,explanation=excluded.explanation;
  insert into public.audit_logs(family_id,actor_user_id,action,target_type,target_id)
    values(family,auth.uid(),'review.question_save','wrong_question',question::text);
  return question;
end $$;
revoke all on function public.save_review_question_before_ocr(uuid,jsonb,uuid)
  from public,anon,authenticated,service_role;
