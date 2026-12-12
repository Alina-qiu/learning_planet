-- An unstarted review compares the same labeled prompt that is frozen in
-- review and worksheet items, including in snapshots created before this migration.
create function public.question_snapshot_prompt(ai_generated boolean, prompt text) returns text
language sql immutable strict set search_path='' as $$
  select case when ai_generated then '【AI生成·家长已审核】'||prompt else prompt end;
$$;
revoke all on function public.question_snapshot_prompt(boolean,text) from public,anon,authenticated,service_role;

create or replace function public.label_ai_question_snapshot() returns trigger
language plpgsql security definer set search_path='' as $$
declare source_id uuid; generated boolean;
begin
  if tg_table_name='task_review_items' then
    source_id:=new.wrong_question_id;
  else
    source_id:=new.question_id;
  end if;
  select w.ai_generated into generated from public.wrong_questions w where w.id=source_id;
  new.prompt:=public.question_snapshot_prompt(coalesce(generated,false),new.prompt);
  return new;
end $$;

create or replace function public.generate_daily_wrong_review_task_before_timezone(
  target_child_id uuid, target_date date default null, max_questions integer default 10
) returns uuid language plpgsql security definer set search_path='' as $$
declare
  t public.task_instances;
  zone text;
  family_now timestamp;
  today date;
  queue_limit smallint := greatest(1,least(coalesce(max_questions,10),10));
  selected_questions uuid[];
  previously_locked uuid[];
  items_changed boolean;
  coins integer;
  xp integer;
begin
  if auth.role() is distinct from 'service_role' and not public.child_is_visible(target_child_id) then
    raise exception 'Child access required' using errcode='42501';
  end if;
  select f.timezone into zone from public.children c join public.families f on f.id=c.family_id
    where c.id=target_child_id;
  if zone is null then raise exception 'Child not found'; end if;
  family_now := now() at time zone zone;
  today := family_now::date;
  if auth.role() is distinct from 'service_role' and target_date is not null and target_date<>today then
    raise exception 'Only family today can be generated';
  end if;
  target_date := coalesce(target_date,today);
  perform pg_advisory_xact_lock(hashtextextended('review:'||target_child_id,0));
  select * into t from public.task_instances where child_id=target_child_id
    and due_date=target_date and source_type='automatic_wrong_review' for update;
  if found then
    if t.due_date<>today or t.started_at is not null or not t.review_auto_complete
      or t.review_reward_policy<>2 or (t.status not in ('ready','scheduled') and not t.review_waiting_for_due) then
      return case when not t.review_waiting_for_due then t.id end;
    end if;
    queue_limit := t.review_queue_limit;
  elsif target_date=today and family_now::time<time '00:05' then
    return null;
  end if;

  -- At READ COMMITTED a row can lose its top-ten rank while FOR SHARE waits
  -- for an edit. Re-read the ranking after locking so the next eligible row
  -- can take its place. The confirmed row set stays locked through start.
  loop
    select coalesce(array_agg(c.id order by c.due_day,c.wrong_count desc,c.last_answer_confidence asc nulls last,c.id),'{}'::uuid[])
      into selected_questions from (
        select w.id,(w.review_due_at at time zone zone)::date as due_day,w.wrong_count,w.last_answer_confidence
        from public.wrong_questions w join public.wrong_question_answers a on a.question_id=w.id
        where w.child_id=target_child_id and not w.archived and not w.deleting and w.mastery_status<>'mastered'
          and w.review_due_at<((target_date+1)::timestamp at time zone zone)
        order by due_day,w.wrong_count desc,w.last_answer_confidence asc nulls last,w.id
        limit queue_limit for share of w,a
      ) c;
    exit when cardinality(selected_questions)=0 or previously_locked=selected_questions;
    previously_locked := selected_questions;
  end loop;
  if cardinality(selected_questions)=0 then
    if t.id is not null and not t.review_waiting_for_due then
      delete from public.task_review_answer_keys where task_id=t.id;
      delete from public.task_review_items where task_instance_id=t.id;
      -- The terminal-status trigger cancels the previous reminder atomically.
      update public.task_instances set review_waiting_for_due=true,status='skipped',
        expected_minutes=1,coin_reward=0,xp_reward=0 where id=t.id;
    end if;
    return null;
  end if;

  if t.id is null then
    insert into public.task_instances(child_id,title,due_date,source_type,coin_reward,xp_reward,
      idempotency_key,review_reward_policy,review_auto_complete,review_queue_limit)
      values(target_child_id,'今日错题与拼音复习',target_date,'automatic_wrong_review',0,0,
        'auto-review:'||target_child_id||':'||target_date,2,true,queue_limit) returning * into t;
  end if;

  -- Compare private keys as well as the ordered public snapshot. A prompt or
  -- key edit needs a new sync version even if the cap, reward and IDs match.
  select exists(
    select 1 from unnest(selected_questions) with ordinality p(id,seq)
    join public.wrong_questions w on w.id=p.id
    join public.wrong_question_answers a on a.question_id=p.id
    left join public.task_review_items i on i.task_instance_id=t.id and i.wrong_question_id=p.id
    left join public.task_review_answer_keys k on k.task_id=t.id and k.question_id=p.id
    where row(p.seq,w.content_version,public.question_snapshot_prompt(w.ai_generated,w.final_text),w.subject,w.knowledge_point,w.review_kind,
        w.pronunciation_context,w.last_answer_confidence,w.review_step,w.review_due_at,a.accepted_answers,a.explanation)
      is distinct from row(i.sequence,i.question_version,i.prompt,i.subject,i.knowledge_point,i.review_kind,
        i.pronunciation_context,i.previous_answer_confidence,i.review_step_snapshot,i.review_due_snapshot,k.accepted_answers,k.explanation)
  ) or exists(select 1 from public.task_review_items i where i.task_instance_id=t.id
      and not(i.wrong_question_id=any(selected_questions))) into items_changed;

  if items_changed then
    delete from public.task_review_answer_keys where task_id=t.id;
    delete from public.task_review_items where task_instance_id=t.id;
    insert into public.task_review_items(task_instance_id,wrong_question_id,sequence,prompt,subject,
      knowledge_point,review_kind,pronunciation_context,question_version,previous_answer_confidence)
      select t.id,w.id,p.seq::smallint,w.final_text,w.subject,w.knowledge_point,w.review_kind,
        w.pronunciation_context,w.content_version,w.last_answer_confidence
      from unnest(selected_questions) with ordinality p(id,seq) join public.wrong_questions w on w.id=p.id;
    insert into public.task_review_answer_keys(task_id,question_id,accepted_answers,explanation)
      select t.id,a.question_id,a.accepted_answers,a.explanation from public.wrong_question_answers a
      where a.question_id=any(selected_questions);
  end if;
  select coalesce(sum(case i.reward_stage when 0 then 15 when 3 then 25 when 4 then 40 else 0 end),0),
      coalesce(sum(case i.reward_stage when 0 then 15 when 3 then 20 when 4 then 30 else 0 end),0)
    into coins,xp from public.task_review_items i where i.task_instance_id=t.id and not exists(
      select 1 from public.review_milestone_awards r where r.question_id=i.wrong_question_id
        and r.question_version=i.question_version and r.stage=i.reward_stage);
  if items_changed or t.review_waiting_for_due or
    row(t.coin_reward,t.xp_reward,t.expected_minutes) is distinct from row(coins,xp,cardinality(selected_questions)*2) then
    update public.task_instances set sync_version=sync_version+1,coin_reward=coins,xp_reward=xp,
      expected_minutes=cardinality(selected_questions)*2,review_waiting_for_due=false,
      status=case when t.review_waiting_for_due then 'ready'::public.task_status else t.status end where id=t.id;
  end if;
  return t.id;
end $$;
