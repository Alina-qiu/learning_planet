-- Refresh expired reservations before starting the shared read snapshot.
-- All read-only helpers below see the same MVCC snapshot of the calling SELECT.
alter function public.reward_capacity(uuid, uuid, date) stable;

create function public.wallet_overview_rows(target_child_id uuid, read_at timestamptz) returns jsonb
language plpgsql stable set search_path='' as $$
declare w public.wallets; sums record; zone text; family uuid;
begin
  if not public.child_is_visible(target_child_id) then raise exception 'Child access required'; end if;
  select * into w from public.wallets where child_id=target_child_id;
  select coalesce(sum(amount) filter(where asset_type='coin'),0) coins,coalesce(sum(frozen_delta),0) frozen,
    coalesce(sum(amount) filter(where asset_type='xp'),0) xp into sums from public.ledger_entries where child_id=target_child_id;
  select c.family_id,f.timezone into family,zone from public.children c join public.families f on f.id=c.family_id where c.id=target_child_id;
  return to_jsonb(w)||jsonb_build_object('level',public.xp_level(w.xp),'reconciled',w.coin_balance=sums.coins and w.frozen_balance=sums.frozen and w.xp=sums.xp,
    'ledger_totals',to_jsonb(sums),'daily_soft_limit',coalesce((select daily_soft_limit from public.wallet_settings where child_id=target_child_id),150),
    'pending_coins',coalesce((select sum(amount) from public.pending_coin_awards where child_id=target_child_id and status='pending'),0),
    'month_income',coalesce((select sum(amount) from public.ledger_entries where child_id=target_child_id and asset_type='coin' and amount>0
      and source_type not in ('redemption_refund') and date_trunc('month',created_at at time zone zone)=date_trunc('month',read_at at time zone zone)),0),
    'month_spent',coalesce((select sum(-frozen_delta) from public.ledger_entries where child_id=target_child_id and source_type='redemption_spend'
      and date_trunc('month',created_at at time zone zone)=date_trunc('month',read_at at time zone zone)),0));
end $$;

create function public.economy_page_rows(target_child_id uuid,target_family_id uuid,section text,
  after_created_at timestamptz,after_id uuid,page_size integer,
  include_inactive boolean,read_at timestamptz) returns jsonb
language plpgsql stable set search_path='' as $$
declare family uuid; zone text; day date; balance public.wallets; r public.rewards;
  capacity jsonb; blocked text; items jsonb:='[]'; raw jsonb; last_row jsonb; more boolean;
begin
  select c.family_id,f.timezone into family,zone from public.children c join public.families f on f.id=c.family_id where c.id=target_child_id;
  if family is distinct from target_family_id or not coalesce(public.child_is_visible(target_child_id),false) then
    raise exception 'Child access required' using errcode='42501'; end if;
  if section is null or section not in ('rewards','redemptions','pending','ledger') or
    page_size is null or page_size not between 1 and 100 or include_inactive is null or
    (after_created_at is null)<>(after_id is null) or after_created_at is not null and not isfinite(after_created_at) then
    raise exception 'Invalid economy page' using errcode='22023'; end if;
  day:=(read_at at time zone zone)::date;
  if section='rewards' then
    select * into balance from public.wallets where child_id=target_child_id;
    select coalesce(jsonb_agg(to_jsonb(q) order by q.created_at desc,q.id desc),'[]') into raw from (
      select * from public.rewards t where t.family_id=family and (include_inactive or t.active)
        and (after_id is null or (t.created_at,t.id)<(after_created_at,after_id))
        order by t.created_at desc,t.id desc limit page_size+1) q;
    more:=jsonb_array_length(raw)>page_size;
    for r in select * from jsonb_populate_recordset(null::public.rewards,raw) order by created_at desc,id desc limit page_size loop
      capacity:=public.reward_capacity(r.id,target_child_id,day);
      blocked:=case when not r.active then '已下架' when r.available_from>read_at then '尚未开放' when r.available_until<=read_at then '已结束'
        when (capacity->>'stock_available')::bigint=0 then '库存已用完' when (capacity->>'quota_remaining')::bigint=0 then '已达兑换次数限制'
        when public.xp_level(balance.xp)<r.minimum_level then '尚未达到解锁等级' when balance.coin_balance<r.cost then '可用金币不足' else null end;
      items:=items||jsonb_build_array(to_jsonb(r)||capacity||jsonb_build_object('can_request',blocked is null,'blocked_reason',blocked,'family_timezone',zone));
    end loop;
  else
    if section='redemptions' then
      select coalesce(jsonb_agg(to_jsonb(q) order by q.created_at desc,q.id desc),'[]') into raw from (
        select * from public.redemptions t where t.child_id=target_child_id
          and (after_id is null or (t.created_at,t.id)<(after_created_at,after_id))
          order by t.created_at desc,t.id desc limit page_size+1) q;
    elsif section='pending' then
      select coalesce(jsonb_agg(to_jsonb(q) order by q.created_at desc,q.id desc),'[]') into raw from (
        select * from public.pending_coin_awards t where t.child_id=target_child_id and t.status='pending'
          and (after_id is null or (t.created_at,t.id)<(after_created_at,after_id))
          order by t.created_at desc,t.id desc limit page_size+1) q;
    else
      select coalesce(jsonb_agg(to_jsonb(q)-'idempotency_key' order by q.created_at desc,q.id desc),'[]') into raw from (
        select * from public.ledger_entries t where t.child_id=target_child_id
          and (after_id is null or (t.created_at,t.id)<(after_created_at,after_id))
          order by t.created_at desc,t.id desc limit page_size+1) q;
    end if;
    more:=jsonb_array_length(raw)>page_size;
    select coalesce(jsonb_agg(value order by ordinal),'[]') into items
      from jsonb_array_elements(raw) with ordinality e(value,ordinal) where ordinal<=page_size;
  end if;
  last_row:=items->(jsonb_array_length(items)-1);
  return jsonb_build_object('owner_id',auth.uid(),'child_id',target_child_id,'family_id',family,
    'section',section,'include_inactive',include_inactive,'family_today',day,'family_timezone',zone,'fetched_at',read_at,'items',items,
    'next_cursor',case when more then jsonb_build_object('created_at',last_row->>'created_at','id',last_row->>'id') else null end);
end $$;

revoke all on function public.wallet_overview_rows(uuid,timestamptz),
  public.economy_page_rows(uuid,uuid,text,timestamptz,uuid,integer,boolean,timestamptz)
  from public, anon, authenticated, service_role;

create or replace function public.wallet_overview(target_child_id uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
begin
  if not coalesce(public.child_is_visible(target_child_id), false) then raise exception 'Child access required'; end if;
  perform public.expire_child_redemptions(target_child_id);
  perform pg_advisory_xact_lock(hashtextextended('wallet:'||target_child_id::text,0));
  return public.wallet_overview_rows(target_child_id,clock_timestamp());
end $$;

create or replace function public.economy_page(target_child_id uuid,target_family_id uuid,section text,
  after_created_at timestamptz default null,after_id uuid default null,page_size integer default 50,
  include_inactive boolean default false) returns jsonb
language plpgsql security definer set search_path='' as $$
begin
  if section='rewards' then
    perform public.expire_child_redemptions(target_child_id);
  end if;
  return public.economy_page_rows(target_child_id,target_family_id,section,
    after_created_at,after_id,page_size,include_inactive,clock_timestamp());
end $$;

create function public.economy_snapshot(target_child_id uuid, target_family_id uuid, include_inactive boolean default false)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  result jsonb;
begin
  if not coalesce(public.child_is_visible(target_child_id),false) or not exists(
    select from public.children where id=target_child_id and family_id=target_family_id
  ) then raise exception 'Child access required' using errcode='42501'; end if;
  perform public.expire_child_redemptions(target_child_id);
  -- Capture one wall-clock instant for this entire read, after any expiry lock wait.
  with sample as materialized (select clock_timestamp() as read_at)
  select jsonb_build_object(
    'overview', public.wallet_overview_rows(target_child_id,sample.read_at),
    'pages', (select jsonb_object_agg(section, public.economy_page_rows(
      target_child_id, target_family_id, section, null, null, 50, include_inactive,sample.read_at))
      from unnest(array['rewards','redemptions','pending','ledger']) as sections(section))
  ) into result from sample;
  return result;
end $$;
revoke all on function public.economy_snapshot(uuid,uuid,boolean) from public,anon,service_role;
grant execute on function public.economy_snapshot(uuid,uuid,boolean) to authenticated;
