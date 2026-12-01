-- Family inventory and wallet writes can queue behind another purchase. Decide
-- against server time after acquiring their locks and use that time in the receipt.
create or replace function public.transition_redemption_base(
  target_redemption_id uuid, operation text, reason text default ''
) returns void language plpgsql security definer set search_path='' as $$
declare
  r public.redemptions;
  family uuid;
  next_status public.redemption_status;
  parent_decision boolean := operation in ('approve','reject','fulfill');
  authorized_until timestamptz;
  decided_at timestamptz;
begin
  select * into r from public.redemptions where id=target_redemption_id for update;
  if not found or (not coalesce(public.child_is_visible(r.child_id),false)
    and not (auth.role() is not distinct from 'service_role' and operation='expire')) then
    raise exception 'Redemption access required' using errcode='42501';
  end if;
  if operation is null or operation not in ('approve','reject','cancel','fulfill','expire') then
    raise exception 'Invalid transition';
  end if;
  select family_id into family from public.children where id=r.child_id;
  if parent_decision then
    perform public.require_parent_authorization(family);
    if nullif(btrim(reason),'') is null or length(reason)>500 then
      raise exception '请填写操作原因或履约说明';
    end if;
  end if;
  next_status := case operation when 'approve' then 'approved' when 'reject' then 'rejected'
    when 'cancel' then 'cancelled' when 'fulfill' then 'fulfilled' else 'expired' end;
  if r.status<>next_status then
    if r.status not in ('requested','approved') then raise exception '兑换已结束'; end if;
    if operation in ('approve','reject','cancel') and r.status<>'requested' then
      raise exception 'Only a request can be approved/rejected/cancelled';
    end if;
    if operation='fulfill' and r.status<>'approved' then raise exception '请先批准再确认履约'; end if;
    if operation<>'approve' then
      perform pg_advisory_xact_lock(hashtextextended('wallet:'||r.child_id::text,0));
      perform 1 from public.wallets where child_id=r.child_id for update;
      if not found then raise exception 'Wallet missing'; end if;
    end if;
  end if;
  if parent_decision then
    select a.expires_at into authorized_until from public.parent_authorizations a
      where a.family_id=family and a.user_id=auth.uid() and a.session_id=auth.jwt()->>'session_id' for share;
  end if;
  decided_at := clock_timestamp();
  if parent_decision and (authorized_until is null or authorized_until<=decided_at) then
    raise exception 'Parent authorization expired' using errcode='42501';
  end if;
  if r.status=next_status then return; end if;
  if operation='expire' and r.expires_at>decided_at then raise exception '兑换尚未过期'; end if;
  if operation<>'expire' and r.expires_at<=decided_at then raise exception '兑换已过期，请刷新'; end if;
  if operation<>'approve' then
    insert into public.ledger_entries(child_id,asset_type,amount,frozen_delta,source_type,source_id,idempotency_key,created_at)
      values(r.child_id,'coin',case when operation='fulfill' then 0 else r.frozen_amount end,-r.frozen_amount,
        case when operation='fulfill' then 'redemption_spend' else 'redemption_refund' end,r.id,'redeem:'||r.id||':settle',decided_at);
  end if;
  update public.redemptions set status=next_status,decision_reason=reason,actor_id=auth.uid(),updated_at=decided_at,
    fulfilled_at=case when operation='fulfill' then decided_at else fulfilled_at end,
    expires_at=case when operation='approve' then decided_at+make_interval(days=>r.fulfillment_days) else expires_at end
    where id=r.id;
  insert into public.audit_logs(family_id,actor_user_id,action,target_type,target_id,details,created_at)
    values(family,auth.uid(),'redemption.'||operation,'redemption',r.id::text,jsonb_build_object('reason',reason),decided_at);
end $$;

create or replace function public.expire_child_redemptions(target_child_id uuid) returns integer
language plpgsql security definer set search_path='' as $$
declare item uuid; count integer:=0; family uuid; cutoff timestamptz;
begin
  if auth.role() is distinct from 'service_role' and not public.child_is_visible(target_child_id) then
    raise exception 'Child access required' using errcode='42501';
  end if;
  select family_id into family from public.children where id=target_child_id;
  perform pg_advisory_xact_lock(hashtextextended('reward-family:'||family::text,0));
  perform 1 from public.children where id=target_child_id for key share;
  if not found then raise exception 'Child access required' using errcode='42501'; end if;
  cutoff := clock_timestamp();
  for item in select id from public.redemptions where child_id=target_child_id
    and status in ('requested','approved') and expires_at<=cutoff order by reward_id,id loop
    perform public.transition_redemption(item,'expire');
    count:=count+1;
  end loop;
  return count;
end $$;
