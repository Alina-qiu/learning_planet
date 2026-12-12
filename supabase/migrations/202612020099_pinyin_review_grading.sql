-- The answer key has already been approved by a parent. Keep the strict
-- validator for keys; a child's submitted spelling can be wrong and still
-- counts as an attempt. Compare only against the frozen answer being graded.
create function public.review_answer_matches(expected text, submitted text, kind text)
returns boolean language plpgsql immutable set search_path = '' as $$
declare
  syllables text[];
  syllable_no integer := 1;
  raw text;
  token text;
  numeral text;
  letters text;
  expected_part text;
  entered_part text;
  canonical_part text;
  joined boolean;
  inside_word boolean;
begin
  if kind <> 'pinyin' then
    return public.normalize_review_answer(expected,kind) = public.normalize_review_answer(submitted,kind);
  end if;
  syllables := string_to_array(public.normalize_pinyin(expected), ' ');
  raw := regexp_replace(normalize(submitted,NFC), '[uU]:', 'ü', 'g');
  raw := regexp_replace(raw, '[''’·-]', ' ', 'g');
  raw := regexp_replace(raw, '([0-5])', '\1 ', 'g');
  for token in select regexp_split_to_table(btrim(raw), '\s+') loop
    if token = '' then continue; end if;
    numeral := coalesce(substring(token from '[0-5]$'), '');
    letters := left(token,length(token) - length(numeral));
    if letters = '' then return false; end if;
    inside_word := false;
    while letters <> '' loop
      expected_part := syllables[syllable_no];
      if expected_part is null then return false; end if;
      entered_part := left(letters,length(expected_part) - 1);
      letters := substr(letters,length(entered_part) + 1);
      joined := inside_word or letters <> '';
      -- Require an explicit boundary for vowel-initial syllables (e.g. Xi'an).
      if inside_word and expected_part ~ '^[aoe]' then return false; end if;
      if letters = '' then entered_part := entered_part || numeral; end if;
      -- An unmarked neutral syllable requires a separator; never guess where
      -- to split an untoned word. An explicit 0 or 5 is a neutral tone.
      if joined and right(expected_part,1) = '5' and entered_part !~ '[05]$' then return false; end if;
      begin
        canonical_part := public.normalize_pinyin(entered_part);
      exception when raise_exception then
        return false;
      end;
      if canonical_part <> expected_part then return false; end if;
      syllable_no := syllable_no + 1;
      inside_word := true;
    end loop;
  end loop;
  return syllable_no = cardinality(syllables) + 1;
end $$;
revoke all on function public.review_answer_matches(text,text,text) from public,anon,authenticated,service_role;


create or replace function public.submit_review_answer_before_offline(target_task_id uuid,target_question_id uuid,answer text,command_id uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare t public.task_instances; item public.task_review_items; key public.task_review_answer_keys;
  correct boolean; zone text; days integer; current_question public.wrong_questions; current_snapshot boolean; reason text;
begin
  select * into t from public.task_instances where id=target_task_id for update;
  if not found or not public.child_is_visible(t.child_id) or t.source_type<>'automatic_wrong_review' then
    raise exception 'Review task access required' using errcode='42501'; end if;
  select * into item from public.task_review_items where task_instance_id=t.id and wrong_question_id=target_question_id for update;
  if not found or command_id is null or answer is null or answer !~ '[^[:space:]]' or length(answer)>500 then raise exception 'Invalid review answer'; end if;
  if item.result is not null then
    if item.answer_text<>answer then raise exception '此题已提交，不能修改已判定答案'; end if;
    return public.load_review_task(t.id);
  end if;
  if t.status<>'in_progress' then raise exception '请先开始或继续复习'; end if;
  select * into key from public.task_review_answer_keys where task_id=t.id and question_id=target_question_id;
  if not found then raise exception '此旧任务缺少标准答案，请联系家长更新错题'; end if;
  correct:=exists(select 1 from unnest(key.accepted_answers) a
    where public.review_answer_matches(a,answer,item.review_kind));
  select * into current_question from public.wrong_questions where id=target_question_id for update;
  select f.timezone into zone from public.children c join public.families f on f.id=c.family_id where c.id=t.child_id;
  current_snapshot:=current_question.content_version=item.question_version;
  reason:='legacy';
  if t.review_reward_policy=2 then
    current_snapshot:=coalesce(current_snapshot and current_question.review_step=item.review_step_snapshot
      and current_question.review_due_at is not distinct from item.review_due_snapshot
      and current_question.review_due_at<(((now() at time zone zone)::date+1)::timestamp at time zone zone)
      and current_question.mastery_status<>'mastered' and not current_question.archived and not current_question.deleting,false);
    reason:=case when not current_snapshot then 'stale' when not correct then 'wrong'
      when item.reward_stage is null then 'practice'
      when exists(select 1 from public.review_milestone_awards r where r.question_id=target_question_id and r.question_version=item.question_version and r.stage=item.reward_stage) then 'already_rewarded'
      else 'eligible' end;
  end if;
  update public.task_review_items set result=correct,answer_text=answer,answer_command_id=command_id,
    answered_at=now(),reward_status=reason where task_instance_id=t.id and wrong_question_id=target_question_id;
  if current_snapshot then
    days:=case when correct then (array[1,3,7,30])[least(current_question.review_step+1,4)] else 1 end;
    update public.wrong_questions set review_attempts=review_attempts+1,last_reviewed_at=now(),
      wrong_count=wrong_count+case when correct then 0 else 1 end,
      review_step=case when correct then least(review_step+1,4) else 0 end,
      mastery_status=case when correct and review_step=4 then 'mastered'::public.mastery_status else 'practicing'::public.mastery_status end,
      review_due_at=case when correct and review_step=4 then null
        else (((now() at time zone zone)::date+days)::timestamp at time zone zone) end,updated_at=now()
      where id=current_question.id;
  end if;
  return public.load_review_task(t.id);
end $$;
revoke all on function public.submit_review_answer_before_offline(uuid,uuid,text,uuid) from public,anon,authenticated,service_role;
