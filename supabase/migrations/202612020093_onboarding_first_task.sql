-- The first-task milestone requires a generated instance, including one from a
-- previous family day if the child returns to finish the guide later.
alter table public.task_templates add column onboarding_starter boolean not null default false;
create unique index one_onboarding_starter_per_child on public.task_templates(child_id) where onboarding_starter;

create function public.onboarding_first_template(target_child_id uuid, family_day date)
returns uuid language sql stable set search_path='' as $$
  select coalesce(
    (select id from public.task_templates where child_id=target_child_id and onboarding_starter),
    (select i.template_id
     from public.task_instances i join public.task_templates t
       on t.id=i.template_id and t.child_id=i.child_id
     where i.child_id=target_child_id and i.source_type in ('parent_template','long_plan')
       and i.due_date<=family_day
       and (i.started_at is not null or i.status in ('scheduled','ready','in_progress','paused','completed')
            or (i.due_date<family_day and i.status='expired'))
     order by i.due_date,i.created_at,i.id limit 1)
  )
$$;
revoke all on function public.onboarding_first_template(uuid,date) from public,anon,authenticated,service_role;

create or replace function public.create_starter_task(target_child_id uuid,config jsonb) returns uuid
language plpgsql security definer set search_path='' as $$
declare family uuid; existing uuid; today date; completed timestamptz;
begin
  select family_id into family from public.children where id=target_child_id;
  perform public.require_parent_authorization(family);
  perform 1 from public.families where id=family for key share;
  select onboarding_completed_at into completed from public.children where id=target_child_id for key share;
  if not found then raise exception 'Child access required' using errcode='42501'; end if;
  perform pg_advisory_xact_lock(hashtextextended('starter-task:'||target_child_id::text,0));
  today:=public.family_today(target_child_id);
  existing:=public.onboarding_first_template(target_child_id,today);
  if existing is null then
    if completed is not null then
      -- An old client may retry a first-task request after completing the old guide.
      select id into existing from public.task_templates where child_id=target_child_id order by created_at,id limit 1;
      if found then return existing; end if;
    end if;
    if (config->>'starts_on')::date is distinct from today then raise exception '首个任务请从家庭今天开始'; end if;
    existing:=public.save_task_schedule(target_child_id,config);
    if not exists(select 1 from public.task_instances where template_id=existing and child_id=target_child_id and due_date=today)
      then raise exception '首个任务需要包含今天，请检查重复日期'; end if;
  end if;
  -- Preserve the accepted template for a retry even if the parent later
  -- excuses the day or the family changes time zones across the date line.
  update public.task_templates set onboarding_starter=true where id=existing and not onboarding_starter;
  return existing;
end $$;

create or replace function public.onboarding_overview(target_child_id uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
declare child public.children; appearance jsonb; assets jsonb; today date;
begin
  if not public.child_is_visible(target_child_id) then raise exception 'Child access required' using errcode='42501'; end if;
  select * into child from public.children where id=target_child_id;
  if not found then raise exception 'Child access required' using errcode='42501'; end if;
  today:=public.family_today(target_child_id);
  appearance:=public.growth_overview(target_child_id);
  select coalesce(jsonb_agg(value),'[]') into assets from jsonb_array_elements(appearance->'assets') where value->>'kind'='pet' and (value->>'unlocked')::boolean;
  return jsonb_build_object('child',to_jsonb(child),'today',today,'appearance',appearance->'appearance','pets',assets,
    'daily_limit',coalesce((select daily_soft_limit from public.wallet_settings where child_id=target_child_id),150),
    'has_task',child.onboarding_completed_at is not null or public.onboarding_first_template(target_child_id,today) is not null,
    'has_template',exists(select 1 from public.task_templates where child_id=target_child_id),
    'active_rewards',(select count(*) from public.rewards where family_id=child.family_id and active),
    'starter_rewards',coalesce((select jsonb_agg(starter_key) from public.rewards where family_id=child.family_id and starter_key is not null),'[]'));
end $$;

create or replace function public.finish_onboarding(target_child_id uuid) returns void
language plpgsql security definer set search_path='' as $$
declare child public.children;
begin
  if not public.child_is_visible(target_child_id) then raise exception 'Child access required' using errcode='42501'; end if;
  select * into child from public.children where id=target_child_id for update;
  if not found then raise exception 'Child access required' using errcode='42501'; end if;
  if child.onboarding_completed_at is not null then return; end if;
  if child.guide_step<>3 or child.starter_rules_at is null or public.onboarding_first_template(target_child_id,public.family_today(target_child_id)::date) is null
    then raise exception '请先完成家长规则、三步引导并生成首个任务'; end if;
  update public.children set onboarding_completed_at=now() where id=target_child_id;
end $$;
