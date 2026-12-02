-- An idle household's expired coins must be released even while another family
-- is checking out, editing inventory or deleting a child. Interactive changes
-- retain their existing locking and settlement rules.
create or replace function public.run_reward_maintenance() returns integer
language plpgsql security definer set search_path='' as $$
declare
  cutoff timestamptz := clock_timestamp();
  claims text := current_setting('request.jwt.claims',true);
  family uuid;
  child uuid;
  redemption uuid;
  family_refunds integer;
  refunds integer := 0;
begin
  perform set_config('request.jwt.claims','{"role":"service_role"}',true);
  for family in
    select c.family_id from public.redemptions r join public.children c on c.id=r.child_id
    where r.status in ('requested','approved') and r.expires_at<=cutoff
    group by c.family_id order by min(r.expires_at),c.family_id
  loop
    begin
      if not pg_try_advisory_xact_lock(hashtextextended('reward-family:'||family::text,0)) then continue; end if;
      -- The refund's audit record also takes a foreign-key lock on the family.
      perform 1 from public.families where id=family for key share nowait;
      if not found then continue; end if;
    exception when lock_not_available then continue;
    end;
    family_refunds := 0;
    for child in
      select c.id from public.children c join public.redemptions r on r.child_id=c.id
      where c.family_id=family and r.status in ('requested','approved') and r.expires_at<=cutoff
      group by c.id order by min(r.expires_at),c.id
    loop
      begin
        perform 1 from public.children where id=child for key share nowait;
        if not found then continue; end if;
        if not pg_try_advisory_xact_lock(hashtextextended('wallet:'||child::text,0)) then
          raise lock_not_available;
        end if;
        perform 1 from public.wallets where child_id=child for update nowait;
        if not found then continue; end if;
      exception when lock_not_available then continue;
      end;
      -- A busy redemption row also yields to the next eligible reservation.
      for redemption in
        select r.id from public.redemptions r where r.child_id=child
          and r.status in ('requested','approved') and r.expires_at<=cutoff
        order by r.expires_at,r.id limit least(16-family_refunds,128-refunds) for update skip locked
      loop
        perform public.transition_redemption(redemption,'expire');
        family_refunds := family_refunds+1;
        refunds := refunds+1;
      end loop;
      exit when family_refunds>=16 or refunds>=128;
    end loop;
    exit when refunds>=128;
  end loop;
  perform set_config('request.jwt.claims',coalesce(claims,''),true);
  return refunds;
end $$;
