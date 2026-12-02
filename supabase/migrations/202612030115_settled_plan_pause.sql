-- Stopping an already-running timer is still possible after the plan's final
-- settlement. The existing pause path uses the recorded action time, checks
-- lease/version/order, and writes no rewards or plan progress.
do $migration$
declare
  definition text := pg_get_functiondef('public.apply_task_command_before_review(jsonb)'::regprocedure);
  old_guard constant text := 'elsif kind<>''abandon'' and exists(select 1 from public.long_plans p';
  new_guard constant text := 'elsif kind<>''abandon'' and not (kind=''pause'' and t.status=''in_progress'') and exists(select 1 from public.long_plans p';
begin
  if array_length(string_to_array(definition,old_guard),1) <> 2 then
    raise exception 'Expected a single settled-plan guard for ordinary task commands';
  end if;
  execute replace(definition,old_guard,new_guard);
end $migration$;
