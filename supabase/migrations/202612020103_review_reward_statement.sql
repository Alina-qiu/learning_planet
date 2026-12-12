-- A coin approval points to a pending award. A completion points directly to
-- its task. Both links must stay within the child on the ledger entry.
create function public.review_reward_task(target_child_id uuid, entry_type text, entry_source_id uuid)
returns uuid language sql stable set search_path='' as $$
  select t.id from public.task_instances t
  where t.child_id=target_child_id and t.source_type='automatic_wrong_review' and t.status='completed'
    and t.id=case entry_type when 'task_completion' then entry_source_id when 'coin_approval' then (
      select a.source_id from public.pending_coin_awards a where a.id=entry_source_id
        and a.child_id=target_child_id and a.source_type='task_completion' and a.status='approved'
    ) end;
$$;
revoke all on function public.review_reward_task(uuid,text,uuid) from public,anon,authenticated,service_role;

-- Include a review link only on the bounded page of qualifying entries.
create or replace function public.economy_page_rows(target_child_id uuid,target_family_id uuid,section text,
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
      select coalesce(jsonb_agg((to_jsonb(q)-'idempotency_key') ||
        case when q.source_type in ('redemption_freeze','redemption_refund','redemption_spend')
          then jsonb_build_object('reward_title',rd.reward_title)
        when q.source_type in ('task_completion','coin_approval') then jsonb_strip_nulls(jsonb_build_object(
          'review_task_id',public.review_reward_task(q.child_id,q.source_type,q.source_id)))
        else '{}'::jsonb end
        order by q.created_at desc,q.id desc),'[]') into raw
      from (
        select * from public.ledger_entries t where t.child_id=target_child_id
          and (after_id is null or (t.created_at,t.id)<(after_created_at,after_id))
          order by t.created_at desc,t.id desc limit page_size+1) q
      left join public.redemptions rd on rd.id=q.source_id and rd.child_id=q.child_id
        and q.source_type in ('redemption_freeze','redemption_refund','redemption_spend');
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

create function public.review_reward_statement(target_child_id uuid,target_ledger_id uuid)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare
  family uuid;
  zone text;
  entry public.ledger_entries;
  task public.task_instances;
  totals jsonb;
  items jsonb;
begin
  if not coalesce(public.child_is_visible(target_child_id),false) then
    raise exception 'Child access required' using errcode='42501';
  end if;
  select c.family_id,f.timezone into family,zone from public.children c
    join public.families f on f.id=c.family_id where c.id=target_child_id;
  perform public.require_parent_authorization(family);
  select * into entry from public.ledger_entries where id=target_ledger_id and child_id=target_child_id;
  select * into task from public.task_instances
    where id=public.review_reward_task(target_child_id,entry.source_type,entry.source_id);
  if not found then raise exception 'Review reward unavailable' using errcode='42501'; end if;

  -- These are the original, unique completion and approval keys. The task's
  -- earnings do not change when excess coins are approved on a later date.
  select jsonb_build_object('earned_coins',task.coin_reward,'earned_xp',task.xp_reward,
    'credited_coins',coalesce(coin.amount,0)+coalesce(approval.amount,0),
    'credited_xp',coalesce(xp.amount,0),
    'pending_coins',case when excess.status='pending' then excess.amount else 0 end,
    'rejected_coins',case when excess.status='rejected' then excess.amount else 0 end)
  into totals from (values ('task-completion:'||task.id::text)) original(key)
  left join public.ledger_entries coin on coin.idempotency_key=original.key||':coin'
    and coin.source_type='task_completion' and coin.source_id=task.id and coin.child_id=target_child_id and coin.asset_type='coin'
  left join public.ledger_entries xp on xp.idempotency_key=original.key||':xp'
    and xp.source_type='task_completion' and xp.source_id=task.id and xp.child_id=target_child_id and xp.asset_type='xp'
  left join public.pending_coin_awards excess on excess.source_key=coin.idempotency_key
    and excess.source_type='task_completion' and excess.source_id=task.id and excess.child_id=target_child_id
  left join public.ledger_entries approval on approval.idempotency_key='coin-approval:'||excess.id::text
    and approval.source_type='coin_approval' and approval.source_id=excess.id
    and approval.child_id=target_child_id and approval.asset_type='coin' and excess.status='approved';

  select coalesce(jsonb_agg(jsonb_build_object(
    'sequence',i.sequence,'prompt',i.prompt,'result',i.result,
    'review_step_snapshot',i.review_step_snapshot,'reward_status',i.reward_status,
    'reward_coins',case when task.review_reward_policy=2 then i.reward_coins end,
    'reward_xp',case when task.review_reward_policy=2 then i.reward_xp end)
    order by i.sequence),'[]'::jsonb)
  into items from public.task_review_items i where i.task_instance_id=task.id;
  return jsonb_build_object('owner_id',auth.uid(),'family_id',family,'child_id',target_child_id,'family_timezone',zone,
    'entry',jsonb_build_object('id',entry.id,'source_type',entry.source_type,'source_id',entry.source_id,
      'asset_type',entry.asset_type,'amount',entry.amount),
    'task',jsonb_build_object('id',task.id,'title',task.title,'due_date',task.due_date,'review_reward_policy',task.review_reward_policy),
    'totals',totals,'items',items);
end $$;
revoke all on function public.review_reward_statement(uuid,uuid) from public,anon,service_role;
grant execute on function public.review_reward_statement(uuid,uuid) to authenticated;
