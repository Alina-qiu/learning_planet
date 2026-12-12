-- Count current mastery independently from activities in the selected month.
create or replace function public.learning_report(target_child_id uuid, report_period text default 'week', anchor_date date default null)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  report jsonb;
  current_counts jsonb;
  point_counts jsonb;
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
    select
      case when report_period='month' then q.subject::text end as subject,
      case when report_period='month' then coalesce(btrim(q.knowledge_point),'') end as knowledge_point,
      case
      when q.mastery_status <> 'mastered' and q.review_due_at < day_end
        and exists (select 1 from public.wrong_question_answers a where a.question_id=q.id) then 'review_due'
      when q.mastery_status='review_due' then case when q.review_attempts>0 then 'practicing' else 'unmastered' end
      else q.mastery_status::text
    end as state
    from public.wrong_questions q
    where q.child_id=target_child_id and not q.archived and not q.deleting
      and q.review_kind='question' and not q.ai_generated
  ), groups as (
    select subject, knowledge_point, count(*) as total,
      count(*) filter (where state='unmastered') as unmastered,
      count(*) filter (where state='practicing') as practicing,
      count(*) filter (where state='review_due') as review_due,
      count(*) filter (where state='mastered') as mastered
    from current_questions
    group by subject, knowledge_point
  )
  select jsonb_build_object(
      'total',coalesce(sum(g.total),0), 'unmastered',coalesce(sum(g.unmastered),0),
      'practicing',coalesce(sum(g.practicing),0), 'review_due',coalesce(sum(g.review_due),0),
      'mastered',coalesce(sum(g.mastered),0)),
    coalesce(jsonb_agg(to_jsonb(g) order by g.subject,g.knowledge_point)
      filter (where report_period='month'),'[]'::jsonb)
  into current_counts, point_counts from groups g;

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

  if report_period='month' then
    report := report || jsonb_build_object('knowledge_mastery', jsonb_build_object(
      'version','knowledge-mastery-v1', 'as_of_date',report->'today', 'points',point_counts));
  end if;
  return report || jsonb_build_object('mastery', jsonb_build_object(
    'version','mastery-v1', 'as_of_date',report->'today', 'current',current_counts,
    'period',jsonb_build_object('mastered_questions',period_mastered)));
end $$;
