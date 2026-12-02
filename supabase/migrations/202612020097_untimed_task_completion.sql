-- An unstarted ordinary task with no minimum time can be checked off once its
-- family date arrives. Suggested start and end times still describe reminders.
create function public.can_complete_untimed_task(candidate public.task_instances, recorded_at timestamptz)
returns boolean language sql stable set search_path='' as $$
  select candidate.status in ('ready','scheduled') and candidate.minimum_seconds=0
    and candidate.source_type<>'automatic_wrong_review'
    and exists(select 1 from public.children c join public.families f on f.id=c.family_id
      where c.id=candidate.child_id and candidate.due_date<=(recorded_at at time zone f.timezone)::date)
    and not exists(select 1 from public.long_plans p
      where p.template_id=candidate.template_id and p.settled_at is not null);
$$;
revoke all on function public.can_complete_untimed_task(public.task_instances,timestamptz)
  from public,anon,authenticated,service_role;

-- Both ordinary completions and plan settlement can write the same wallet.
-- Take the plan lock before posting rewards, as settle_long_plan does. A
-- check-off waiting for settlement must see whether the plan actually closed.
create or replace function public.complete_task_before_review(target_task_id uuid,completion_key text,parent_reason text default null)
returns public.task_instances language plpgsql security definer set search_path='' as $$
declare t public.task_instances; locked_plan_id uuid;
begin
  select * into t from public.task_instances where id=target_task_id for update;
  if not found or not public.child_is_visible(t.child_id) then raise exception 'Task access required'; end if;
  select p.id into locked_plan_id from public.long_plans p where p.template_id=t.template_id for update;
  if exists(select 1 from public.plan_leaves l where l.plan_id=locked_plan_id and l.leave_date=t.due_date) then
    raise exception 'Approved leave cannot be completed';
  end if;
  t:=public.complete_task_timed(target_task_id,completion_key,parent_reason);
  if locked_plan_id is not null then perform public.award_plan_stages(locked_plan_id); end if;
  return t;
end $$;

-- Change only the unstarted transition in the two existing completion paths.
-- In particular, retain the ledger-only wallet projection installed by 013
-- and the exact lease, version, timestamp and idempotency checks from 042.
do $migration$
declare
  definition text;
  changed text;
begin
  definition:=pg_get_functiondef('public.complete_task_internal(uuid,text,text)'::regprocedure);
  changed:=replace(definition,
    $old$if parent_reason is null and task_record.status not in ('in_progress', 'paused') then$old$,
    $new$if parent_reason is null and task_record.status not in ('in_progress', 'paused')
      and not public.can_complete_untimed_task(task_record,now()) then$new$);
  if changed=definition then raise exception 'Expected ordinary completion guard is missing'; end if;
  execute changed;

  definition:=pg_get_functiondef('public.apply_task_command_before_review(jsonb)'::regprocedure);
  changed:=replace(definition,
    $old$elsif kind='resume' and t.status='paused' then$old$,
    $new$elsif kind='complete' and public.can_complete_untimed_task(t,occurred_at) then
        perform public.complete_task(t.id,'offline:'||request_command_id,null);
      elsif kind='resume' and t.status='paused' then$new$);
  if changed=definition then raise exception 'Expected ordinary offline transition is missing'; end if;
  execute changed;
end $migration$;
