-- A snooze may wait behind completion or another device's edit. Schedule it
-- from the instant the task lock is acquired and the family policy is read.
create function public.review_reminder_state_at(target_task_id uuid, read_at timestamptz)
returns jsonb language plpgsql stable set search_path='' as $$
declare
  current_state record;
  allowed boolean;
  upcoming timestamptz;
begin
  select t.child_id, t.status, t.due_date, f.timezone, coalesce(s.enabled,true) as enabled,
         coalesce(r.revision,0) as revision, r.remind_at
    into current_state
    from public.task_instances t
    join public.children c on c.id=t.child_id
    join public.families f on f.id=c.family_id
    left join public.reminder_settings s on s.child_id=c.id
    left join public.review_reminder_requests r on r.task_id=t.id
    where t.id=target_task_id and t.source_type='automatic_wrong_review';
  if not found or not coalesce(public.child_is_visible(current_state.child_id),false) then
    raise exception 'Review task access required' using errcode='42501';
  end if;
  allowed := current_state.status not in ('completed','skipped','expired','abandoned')
    and current_state.due_date=(read_at at time zone current_state.timezone)::date;
  if allowed and current_state.remind_at>read_at then upcoming := current_state.remind_at; end if;
  return jsonb_build_object('revision',current_state.revision,'enabled',current_state.enabled,'allowed',allowed,
    'remind_at',upcoming,'remind_local',to_char(upcoming at time zone current_state.timezone,'MM-DD HH24:MI')||' '||current_state.timezone);
end $$;
revoke all on function public.review_reminder_state_at(uuid,timestamptz) from public,anon,authenticated,service_role;

create or replace function public.review_reminder_state(target_task_id uuid)
returns jsonb language sql volatile security definer set search_path='' as $$
  select public.review_reminder_state_at(target_task_id,clock_timestamp());
$$;

create or replace function public.set_review_reminder(target_task_id uuid,delay_minutes integer,command_id uuid,expected_revision bigint)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  t public.task_instances;
  previous public.review_reminder_requests;
  family uuid;
  zone text;
  enabled boolean;
  quiet_start time;
  quiet_end time;
  accepted_at timestamptz;
  candidate timestamptz;
  local_time time;
begin
  if auth.uid() is null then raise exception 'Authentication required' using errcode='42501'; end if;
  if command_id is null or expected_revision is null or expected_revision not between 0 and 9007199254740990
    or delay_minutes is null or delay_minutes not in (0,15,30,60) then raise exception '无效的复习提醒请求'; end if;

  select * into t from public.task_instances where id=target_task_id for update;
  if not found or not coalesce(public.child_is_visible(t.child_id),false) or t.source_type<>'automatic_wrong_review' then
    raise exception 'Review task access required' using errcode='42501';
  end if;
  select * into previous from public.review_reminder_requests where task_id=t.id;
  select f.id,f.timezone,coalesce(s.enabled,true),coalesce(s.quiet_start,time '21:00'),
         coalesce(s.quiet_end,time '07:00'),clock_timestamp()
    into family,zone,enabled,quiet_start,quiet_end,accepted_at
    from public.children c join public.families f on f.id=c.family_id
    left join public.reminder_settings s on s.child_id=c.id where c.id=t.child_id;

  if previous.command_id=command_id then
    if previous.delay_minutes<>delay_minutes or previous.revision<>expected_revision+1 then
      raise exception '请求标识已用于其他操作'; end if;
    return public.review_reminder_state_at(t.id,accepted_at);
  end if;
  if coalesce(previous.revision,0)<>expected_revision then
    raise exception '提醒已在其他设备更新，请刷新后再选择' using errcode='40001'; end if;

  if delay_minutes>0 then
    if t.status in ('completed','skipped','expired','abandoned') or t.due_date<>(accepted_at at time zone zone)::date then
      raise exception '这次复习已结束，请刷新查看今日任务'; end if;
    if not enabled then raise exception '家长已关闭任务提醒'; end if;
    candidate := date_trunc('minute',accepted_at)+make_interval(mins=>delay_minutes+1);
    if (candidate at time zone zone)::date<>t.due_date then raise exception '提醒时间已跨到次日，请选择更早的时间'; end if;
    local_time := (candidate at time zone zone)::time;
    if quiet_start<>quiet_end and (case when quiet_start<quiet_end then local_time>=quiet_start and local_time<quiet_end
        else local_time>=quiet_start or local_time<quiet_end end) then
      raise exception '该时点处于安静时段，请选择其他时间'; end if;
  end if;

  insert into public.review_reminder_requests(task_id,revision,command_id,delay_minutes,remind_at,requested_at)
    values(t.id,expected_revision+1,command_id,delay_minutes,candidate,accepted_at)
    on conflict(task_id) do update set revision=excluded.revision,command_id=excluded.command_id,
      delay_minutes=excluded.delay_minutes,remind_at=excluded.remind_at,requested_at=excluded.requested_at;
  insert into public.audit_logs(family_id,actor_user_id,action,target_type,target_id,details,created_at)
    values(family,auth.uid(),'review_reminder_changed','task',t.id::text,
      jsonb_build_object('revision',expected_revision+1,'remind_at',candidate),accepted_at);
  return public.review_reminder_state_at(t.id,accepted_at);
end $$;
