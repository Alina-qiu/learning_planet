-- One household editing a question must not delay another child's daily review.
create or replace function public.run_review_maintenance() returns integer
language plpgsql security definer set search_path='' as $$
declare
  child uuid;
  task_count integer := 0;
  previous_claims text := current_setting('request.jwt.claims',true);
  previous_timeout text := current_setting('lock_timeout');
begin
  perform set_config('request.jwt.claims','{"role":"service_role"}',true);
  -- The regular generator locks its complete candidate set. Give a contended
  -- row a short wait, while respecting a caller's shorter timeout.
  if (select setting::integer from pg_settings where name='lock_timeout') not between 1 and 100 then
    perform set_config('lock_timeout','100ms',true);
  end if;
  for child in
    select c.id from public.children c join public.families f on f.id=c.family_id
    where (now() at time zone f.timezone)::time >= time '00:05'
    order by c.id
  loop
    begin
      if not pg_try_advisory_xact_lock(hashtextextended('review:'||child,0)) then continue; end if;
      perform 1 from public.children c join public.families f on f.id=c.family_id
        where c.id=child for key share of f,c nowait;
      if not found then continue; end if;
      if public.generate_daily_wrong_review_task(child) is not null then
        task_count := task_count+1;
      end if;
    exception when lock_not_available then
      -- Roll back this child's entire refresh, including locks and snapshot
      -- writes. The next scheduled run will consider the full queue again.
      continue;
    end;
  end loop;
  perform set_config('lock_timeout',previous_timeout,true);
  perform set_config('request.jwt.claims',coalesce(previous_claims,''),true);
  return task_count;
end $$;
