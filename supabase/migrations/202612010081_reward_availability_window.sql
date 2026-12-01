create or replace function public.save_reward_base(target_family_id uuid, config jsonb, target_reward_id uuid default null) returns uuid
language plpgsql security definer set search_path='' as $$
declare
  saved_id uuid;
  starts_at timestamptz;
  ends_at timestamptz;
  instant text;
  iso_timestamp constant text := '^[0-9]{4}-[0-9]{2}-[0-9]{2}[T ]([01][0-9]|2[0-3]):[0-5][0-9](:[0-5][0-9]([.][0-9]{1,6})?)?(Z|[+-](0[0-9]|1[0-5])(:?[0-5][0-9])?)$';
begin
  perform public.require_parent_authorization(target_family_id);
  if nullif(btrim(config->>'title'),'') is null or length(config->>'title')>100 or (config->>'cost')::integer not between 1 and 1000000
    or coalesce(config->>'cost','')='' or length(coalesce(config->>'rules',''))>1000 or length(coalesce(config->>'description',''))>1000
    then raise exception 'Invalid reward'; end if;
  foreach instant in array array[config->>'available_from', config->>'available_until'] loop
    if instant is not null and instant !~* iso_timestamp then
      raise exception '奖励时间需填写带时区的日期和时间' using errcode='22007';
    end if;
  end loop;
  starts_at := (config->>'available_from')::timestamptz;
  ends_at := (config->>'available_until')::timestamptz;
  if target_reward_id is null then
    insert into public.rewards(family_id,title,cost) values(target_family_id,btrim(config->>'title'),(config->>'cost')::integer) returning rewards.id into saved_id;
  else
    select rewards.id into saved_id from public.rewards where rewards.id=target_reward_id and family_id=target_family_id for update;
    if not found then raise exception 'Reward access required'; end if;
    if config ? 'expected_version' and not exists(select 1 from public.rewards where rewards.id=saved_id and version=(config->>'expected_version')::bigint) then raise exception '奖励已修改，请重新打开'; end if;
  end if;
  -- Older versions could save equal endpoints. Preserve the stored instants
  -- when taking such a reward off sale, including subsequent inactive edits.
  if starts_at>=ends_at and not (
    starts_at=ends_at and (config->>'active')::boolean is false and exists(
      select 1 from public.rewards where id=target_reward_id and family_id=target_family_id
        and available_from=starts_at and available_until=ends_at
    )
  ) then raise exception '结束时间必须晚于开放时间' using errcode='22023'; end if;
  update public.rewards set title=btrim(config->>'title'),cost=(config->>'cost')::integer,
    description=coalesce(config->>'description',''),rules=coalesce(config->>'rules',''),active=coalesce((config->>'active')::boolean,true),
    available_from=starts_at,available_until=ends_at,
    minimum_level=coalesce((config->>'minimum_level')::integer,1),request_days=coalesce((config->>'request_days')::integer,7),
    fulfillment_days=coalesce((config->>'fulfillment_days')::integer,30),version=version+1 where rewards.id=saved_id;
  insert into public.audit_logs(family_id,actor_user_id,action,target_type,target_id) values(target_family_id,auth.uid(),'reward.save','reward',saved_id::text);
  return saved_id;
end $$;
