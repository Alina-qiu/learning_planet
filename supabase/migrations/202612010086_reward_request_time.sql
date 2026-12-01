-- The sale, quota and freeze all use the time the reservation is accepted,
-- including requests that waited for a different device's wallet operation.
create or replace function public.request_reward(target_child_id uuid, target_reward_id uuid,
  command_id uuid, expected_version bigint) returns uuid
language plpgsql security definer set search_path='' as $$
declare
  family uuid;
  zone text;
  day date;
  accepted_at timestamptz;
  r public.rewards;
  wallet public.wallets;
  existing public.redemptions;
  capacity jsonb;
  saved uuid;
begin
  if not coalesce(public.child_is_visible(target_child_id),false) or command_id is null then
    raise exception 'Child access required' using errcode='42501';
  end if;
  -- The timezone editor takes FOR UPDATE. Keep the quota check and the
  -- redemption_day insert trigger on the same family calendar.
  select f.id,f.timezone into family,zone from public.children c join public.families f on f.id=c.family_id
    where c.id=target_child_id for key share of f;
  if not found then raise exception 'Child access required' using errcode='42501'; end if;
  perform pg_advisory_xact_lock(hashtextextended('reward-family:'||family::text,0));
  perform pg_advisory_xact_lock(hashtextextended('redeem:'||command_id::text,0));
  if not coalesce(public.child_is_visible(target_child_id),false) then
    raise exception 'Child access required' using errcode='42501';
  end if;
  select * into existing from public.redemptions where request_key=command_id;
  if found then
    if existing.child_id is distinct from target_child_id or existing.reward_id is distinct from target_reward_id then
      raise exception 'Command payload changed';
    end if;
    return existing.id;
  end if;
  perform public.expire_child_redemptions(target_child_id);
  select * into r from public.rewards where id=target_reward_id and family_id=family for update;
  if not found then raise exception '奖励不可用'; end if;
  if expected_version is distinct from r.version then raise exception '奖励价格或规则已变化，请刷新后重新确认'; end if;
  perform pg_advisory_xact_lock(hashtextextended('wallet:'||target_child_id::text,0));
  select * into strict wallet from public.wallets where child_id=target_child_id for update;
  if not coalesce(public.child_is_visible(target_child_id),false) then
    raise exception 'Child access required' using errcode='42501';
  end if;
  accepted_at := clock_timestamp();
  day := (accepted_at at time zone zone)::date;
  if not r.active or r.available_from>accepted_at or r.available_until<=accepted_at then
    raise exception '奖励不可用';
  end if;
  capacity := public.reward_capacity(r.id,target_child_id,day);
  if (capacity->>'stock_available')::bigint=0 then raise exception '奖励库存已用完，请选择其他奖励或联系家长'; end if;
  if (capacity->>'quota_remaining')::bigint=0 then raise exception '已达到本奖励的兑换次数限制，请等待下一周期或联系家长'; end if;
  if wallet.coin_balance<r.cost then raise exception '可用金币不足'; end if;
  if public.xp_level(wallet.xp)<r.minimum_level then raise exception '尚未达到解锁等级'; end if;

  insert into public.redemptions(reward_id,child_id,frozen_amount,request_key,reward_title,reward_rules,
    created_at,updated_at,expires_at,fulfillment_days,reward_limits)
  values(r.id,target_child_id,r.cost,command_id,r.title,r.rules,accepted_at,accepted_at,
    accepted_at+make_interval(days=>r.request_days),r.fulfillment_days,
    jsonb_build_object('stock_total',r.stock_total,'quota_period',r.quota_period,'quota_limit',r.quota_limit,'requested_on',day))
  returning id into saved;
  insert into public.ledger_entries(child_id,asset_type,amount,frozen_delta,source_type,source_id,idempotency_key,created_at)
    values(target_child_id,'coin',-r.cost,r.cost,'redemption_freeze',saved,'redeem:'||saved||':freeze',accepted_at);
  return saved;
end $$;

-- The original private writer used transaction start time and had no inventory
-- checks of its own. Its only caller is replaced above.
drop function public.request_reward_base(uuid,uuid,uuid,bigint);
