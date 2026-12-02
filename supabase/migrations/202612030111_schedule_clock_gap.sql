-- One civil date and one idempotency key per recurring task, including clock changes.
-- PostgreSQL maps a skipped local time forward by the actual gap (which need not
-- be an hour). If the start moved, keep the configured elapsed duration; when
-- the start exists, preserve the existing PostgreSQL choice for both endpoints.
create function public.schedule_task_window(family_day date, start_clock time, due_clock time, zone text)
returns table(scheduled_at timestamptz, due_at timestamptz)
language sql stable strict set search_path='' as $$
  select s.instant,
    case when (s.instant at time zone zone) > s.wall_start
      then s.instant + (due_clock - start_clock)
      else (family_day + due_clock) at time zone zone end
  from (select family_day + start_clock as wall_start,
      (family_day + start_clock) at time zone zone as instant) s;
$$;
revoke all on function public.schedule_task_window(date,time,time,text) from public,anon,authenticated,service_role;

create or replace function public.generate_scheduled_tasks_before_timezone(target_child_id uuid, target_date date default null)
returns integer language plpgsql security definer set search_path=public as $$
declare zone text; day date; generated integer;
begin
  select f.timezone into zone from public.children c join public.families f on f.id=c.family_id
    where c.id=target_child_id;
  if zone is null or (auth.role() is distinct from 'service_role'
      and not public.child_is_visible(target_child_id)) then raise exception 'Child access required'; end if;
  perform pg_advisory_xact_lock(hashtextextended('schedule:'||target_child_id::text,0));
  day := (now() at time zone zone)::date;
  if auth.role()='service_role' and target_date is not null then day := target_date;
  elsif target_date is not null and target_date<>day then raise exception 'Only family-local today may be generated'; end if;
  with inserted as (
    insert into public.task_instances(child_id,template_id,title,description,due_date,
      scheduled_at,due_at,source_type,coin_reward,xp_reward,minimum_seconds,idempotency_key)
    select t.child_id,t.id,t.title,t.description,day,
      w.scheduled_at,w.due_at,
      case when p.id is null then 'parent_template'::public.task_source else 'long_plan'::public.task_source end,
      t.coin_reward,t.xp_reward,t.minimum_seconds,'template:'||t.id::text||':'||day::text
    from public.task_templates t left join public.long_plans p on p.template_id=t.id
    cross join lateral public.schedule_task_window(day,t.start_time,t.due_time,zone) w
    where t.child_id=target_child_id and t.active and public.template_due_on(t,day)
      and not exists(select 1 from public.plan_leaves l where l.plan_id=p.id and l.leave_date=day)
    on conflict(idempotency_key) do nothing returning id
  ) select count(*) into generated from inserted;
  return generated;
end;
$$;

create or replace function public.task_reminder_candidates(target_child_id uuid, as_of timestamptz, include_recent_snoozes boolean default false)
returns table(reminder_key text, remind_at timestamptz, titles text, remind_local text, tasks jsonb, delivery_policy jsonb)
language plpgsql security definer set search_path='' as $$
declare zone text; enabled boolean; qs time; qe time;
begin
  select f.timezone into zone from public.children c join public.families f on f.id=c.family_id
    where c.id=target_child_id and not exists(select 1 from public.child_deletion_tombstones d where d.child_id=c.id);
  if zone is null or as_of is null then return; end if;
  select s.enabled,s.quiet_start,s.quiet_end into enabled,qs,qe from public.reminder_settings s where s.child_id=target_child_id;
  if enabled=false then return; end if;
  qs:=coalesce(qs,'21:00'); qe:=coalesce(qe,'07:00');
  return query with candidates as (
    select i.id task_id,i.template_id,i.due_date,i.title,i.scheduled_at,i.due_at from public.task_instances i
      where i.child_id=target_child_id and i.status not in ('completed','skipped','expired','abandoned')
    union all
    select null::uuid,t.id,d.day::date,t.title,w.scheduled_at,w.due_at
    from public.task_templates t
    cross join generate_series((as_of at time zone zone)::date::timestamp,
      ((as_of at time zone zone)::date+7)::timestamp,interval '1 day') d(day)
    cross join lateral public.schedule_task_window(d.day::date,t.start_time,t.due_time,zone) w
    left join public.long_plans p on p.template_id=t.id
    where t.child_id=target_child_id and t.active and public.template_due_on(t,d.day::date)
      and not exists(select 1 from public.task_instances i where i.template_id=t.id and i.due_date=d.day::date)
      and not exists(select 1 from public.plan_leaves l where l.plan_id=p.id and l.leave_date=d.day::date)
  ), slots as (
    select i.task_id,i.template_id,i.due_date,i.title,v.at from candidates i
    cross join lateral(values(i.scheduled_at-interval '10 minutes'),(i.scheduled_at),(i.due_at-interval '15 minutes')) v(at)
    where v.at between as_of-interval '1 day' and as_of+interval '7 days'
      and (i.scheduled_at is null or v.at>=i.scheduled_at-interval '10 minutes')
    union all
    select i.id,i.template_id,i.due_date,i.title,r.remind_at
    from public.review_reminder_requests r join public.task_instances i on i.id=r.task_id
    where i.child_id=target_child_id and i.status not in ('completed','skipped','expired','abandoned')
      and i.due_date=(as_of at time zone zone)::date
      and r.remind_at>as_of-case when include_recent_snoozes then interval '15 minutes' else interval '0' end
  ), grouped as (
    select 'slot:'||extract(epoch from s.at)::bigint::text k,s.at,string_agg(distinct s.title,'、' order by s.title) names,
      jsonb_agg(distinct jsonb_build_object('task_id',s.task_id,'template_id',s.template_id,'due_date',s.due_date,'title',s.title)) entries
    from slots s where qs=qe or not (
      case when qs<qe then (s.at at time zone zone)::time>=qs and (s.at at time zone zone)::time<qe
      else (s.at at time zone zone)::time>=qs or (s.at at time zone zone)::time<qe end)
    group by s.at
  ) select g.k,g.at,g.names,to_char(g.at at time zone zone,'YYYY-MM-DD HH24:MI')||' '||zone,g.entries,
      jsonb_build_object('version','task-reminder-v1','timezone',zone,'quiet_start',to_char(qs,'HH24:MI:SS'),'quiet_end',to_char(qe,'HH24:MI:SS'))
    from grouped g where not exists(select 1 from public.reminder_receipts r where r.child_id=target_child_id and r.reminder_key=g.k)
    order by g.at;
end $$;

-- Preserve history if its original configuration or time zone cannot be
-- established. The instance stores two absolute instants, not the original
-- template clocks. Repair only live, untouched rows that reproduce both.
-- FOR SHARE conflicts with ordinary UPDATE (including non-key edits). Skip
-- busy sources/instances so an old snapshot cannot be repaired after a
-- concurrent edit, start or settlement has already committed.
with repairable as materialized (
  select i.id,w.due_at
  from public.task_instances i
  join public.task_templates t on t.id=i.template_id and t.child_id=i.child_id
  join public.children c on c.id=t.child_id
  join public.families f on f.id=c.family_id
  cross join lateral public.schedule_task_window(i.due_date,t.start_time,t.due_time,f.timezone) w
  where i.status in ('ready','scheduled')
  and i.idempotency_key='template:'||t.id::text||':'||i.due_date::text
  and t.updated_at<=i.created_at
  and ((i.source_type='parent_template' and not exists (
          select 1 from public.long_plans p where p.template_id=t.id))
    or (i.source_type='long_plan' and exists (
          select 1 from public.long_plans p where p.template_id=t.id and p.settled_at is null
          for share of p skip locked)))
  and (f.timezone_version=0 or exists (
    select 1 from public.audit_logs a
    where a.family_id=f.id and a.action='family.timezone_changed' and a.target_type='family'
      and a.target_id=f.id::text and a.details->>'version'=f.timezone_version::text
      and a.details->>'after'=f.timezone and a.created_at<i.created_at))
  and i.due_date>=(statement_timestamp() at time zone f.timezone)::date
  and w.due_at>statement_timestamp()
  and i.scheduled_at=w.scheduled_at
  and i.due_at=(i.due_date+t.due_time) at time zone f.timezone
  and i.due_at<>w.due_at
  and i.started_at is null and i.active_started_at is null and i.start_observed_at is null
  and i.accumulated_seconds=0 and i.completed_at is null and i.abandoned_at is null
  and not exists(select 1 from public.task_command_receipts r where r.task_id=i.id)
  and not exists(select 1 from public.ledger_entries l where l.child_id=i.child_id and l.source_id=i.id)
  for update of i skip locked
  for share of t,f skip locked
)
update public.task_instances i set due_at=r.due_at
from repairable r where i.id=r.id;
