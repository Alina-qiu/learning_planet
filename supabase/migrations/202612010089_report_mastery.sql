-- Preserve the existing report (including its session PIN and child visibility checks).
alter function public.learning_report(uuid,text,date) rename to learning_report_before_mastery;

create function public.learning_report(target_child_id uuid, report_period text default 'week', anchor_date date default null)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  report jsonb;
  current_counts jsonb;
  period_mastered bigint;
  day_end timestamptz;
  period_start timestamptz;
  period_end timestamptz;
begin
  report := public.learning_report_before_mastery(target_child_id, report_period, anchor_date);
  day_end := ((report->>'today')::date + 1)::timestamp at time zone (report->>'timezone');
  period_start := (report->>'start_date')::date::timestamp at time zone (report->>'timezone');
  period_end := ((report->>'end_date')::date + 1)::timestamp at time zone (report->>'timezone');

  -- Apply the question catalog's effective due status at the current family day.
  with current_questions as (
    select case
      when q.mastery_status <> 'mastered' and q.review_due_at < day_end
        and exists (select 1 from public.wrong_question_answers a where a.question_id=q.id) then 'review_due'
      when q.mastery_status='review_due' then case when q.review_attempts>0 then 'practicing' else 'unmastered' end
      else q.mastery_status::text
    end as state
    from public.wrong_questions q
    where q.child_id=target_child_id and not q.archived and not q.deleting
      and q.review_kind='question' and not q.ai_generated
  )
  select jsonb_build_object('total', count(*),
    'unmastered', count(*) filter (where state='unmastered'),
    'practicing', count(*) filter (where state='practicing'),
    'review_due', count(*) filter (where state='review_due'),
    'mastered', count(*) filter (where state='mastered'))
  into current_counts from current_questions;

  -- Eligibility is recorded at grading, even before a multi-question task settles.
  -- Older snapshots without a stage, and right answers to stale snapshots, do not prove mastery.
  select count(distinct i.wrong_question_id) into period_mastered
  from public.task_instances t
  join public.task_review_items i on i.task_instance_id=t.id
  join public.wrong_questions q on q.id=i.wrong_question_id and q.child_id=t.child_id
  where t.child_id=target_child_id and t.source_type='automatic_wrong_review' and t.review_reward_policy=2
    and i.answered_at>=period_start and i.answered_at<period_end and i.result
    and i.review_kind='question' and i.review_step_snapshot=4
    and i.reward_status in ('eligible','awarded','already_rewarded')
    and not i.source_deleted and not q.deleting and not q.ai_generated;

  return report || jsonb_build_object('mastery', jsonb_build_object(
    'version','mastery-v1', 'as_of_date',report->'today', 'current',current_counts,
    'period',jsonb_build_object('mastered_questions',period_mastered)));
end $$;

revoke all on function public.learning_report_before_mastery(uuid,text,date),
  public.learning_report(uuid,text,date) from public,anon,authenticated,service_role;
grant execute on function public.learning_report(uuid,text,date) to authenticated;
