-- Bind today's counts and task link to the same family clock as generation.
create or replace function public.review_overview(target_child_id uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
declare result jsonb; zone text; local_now timestamp; valid_until timestamp;
begin
  result := public.review_overview_before_snooze(target_child_id);
  -- Generation holds the family lock until the end of this transaction.
  select f.timezone into strict zone from public.children c
    join public.families f on f.id=c.family_id where c.id=target_child_id;
  local_now := now() at time zone zone;
  valid_until := case when local_now::time < time '00:05'
    then local_now::date + time '00:05' else (local_now::date+1)::timestamp end;
  if result->>'task_id' is not null then
    result := result || jsonb_build_object('reminder', public.review_reminder_state((result->>'task_id')::uuid));
  end if;
  return result || jsonb_build_object('family_day',local_now::date,'timezone',zone,
    'server_at',now(),'valid_until',valid_until at time zone zone);
end $$;
