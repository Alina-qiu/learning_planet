-- A local midnight or 00:05 may occur twice, or fall in a clock gap.
create or replace function public.review_overview(target_child_id uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
declare
  result jsonb; zone text; sampled_at timestamptz := now();
  local_now timestamp; cutoff timestamp; deadline timestamptz; candidate timestamptz;
  low timestamptz; middle timestamptz;
begin
  result := public.review_overview_before_snooze(target_child_id);
  select f.timezone into strict zone from public.children c
    join public.families f on f.id=c.family_id where c.id=target_child_id;
  local_now := sampled_at at time zone zone;
  cutoff := case when local_now::time < time '00:05'
    then local_now::date + time '00:05' else (local_now::date+1)::timestamp end;
  deadline := cutoff at time zone zone;
  -- PostgreSQL normally picks the later occurrence during a fold. Test the
  -- offset in effect at sampling time to find the first matching future instant.
  candidate := ((sampled_at at time zone 'UTC') + (cutoff - local_now)) at time zone 'UTC';
  if candidate > sampled_at and candidate < deadline and (candidate at time zone zone) = cutoff then
    deadline := candidate;
  elsif (deadline at time zone zone) > cutoff then
    -- The wall time is skipped. Expire at the clock change itself, even when
    -- the skipped interval starts on the previous date and straddles midnight.
    low := sampled_at;
    while deadline - low > interval '1 microsecond' loop
      middle := low + (deadline-low)/2;
      if (middle at time zone zone) >= cutoff then deadline := middle;
      else low := middle; end if;
    end loop;
  end if;
  if result->>'task_id' is not null then
    result := result || jsonb_build_object('reminder',public.review_reminder_state((result->>'task_id')::uuid));
  end if;
  return result || jsonb_build_object('family_day',local_now::date,'timezone',zone,
    'server_at',sampled_at,'valid_until',deadline);
end $$;
