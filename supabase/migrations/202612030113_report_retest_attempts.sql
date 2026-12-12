-- PRD 11: retest accuracy counts graded, scheduled follow-up attempts.
-- The frozen step describes the actual attempt. Step 0 is a correction and
-- older rows without step evidence cannot be classified from today's question.
create view public.report_retest_attempts with (security_invoker = true) as
select t.child_id, i.answered_at, i.result, i.wrong_question_id,
       i.subject, i.knowledge_point, i.source_deleted
from public.task_review_items i
join public.task_instances t on t.id = i.task_instance_id
where t.source_type = 'automatic_wrong_review' and i.review_step_snapshot between 1 and 4
  and i.answered_at is not null and i.result is not null;
revoke all on public.report_retest_attempts from public, anon, authenticated, service_role;

-- Both existing reports use the same join and child/date filters. Replace
-- just that source, preserving their signatures, privileges, and all other
-- calculations (including the later family-local due-date rule in 106).
do $migration$
declare
  signature text;
  definition text;
  old_source constant text := 'from public.task_review_items i join public.task_instances t on t.id=i.task_instance_id';
  old_filter constant text := 'where t.child_id=target_child_id and i.answered_at>=first_instant';
begin
  foreach signature in array array[
    'public.learning_report_before_business_metrics(uuid,text,date)',
    'public.monthly_knowledge_distribution(uuid,timestamptz,timestamptz)'
  ] loop
    definition := pg_get_functiondef(signature::regprocedure);
    if array_length(string_to_array(definition,old_source),1) <> 2
      or array_length(string_to_array(definition,old_filter),1) <> 2 then
      raise exception 'Unexpected retest source in %', signature;
    end if;
    definition := replace(definition,old_source,'from public.report_retest_attempts i');
    definition := replace(definition,old_filter,'where i.child_id=target_child_id and i.answered_at>=first_instant');
    execute definition;
  end loop;
end $migration$;
