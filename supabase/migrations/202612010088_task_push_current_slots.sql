-- Check the current merged slot before applying the claim quota and before retrying.
-- Previously-issued leases and the task-push-v1 payload keep their existing format.
create or replace function public.claim_task_push_jobs(max_jobs integer) returns jsonb
language plpgsql security definer set search_path='' as $$
declare job record; claims jsonb:='[]'; token uuid;
begin
  if max_jobs is null or max_jobs not between 1 and 20 then raise exception 'INVALID_TASK_PUSH_CLAIM'; end if;
  update public.task_push_jobs set state='cancelled',result_code='expired',finished_at=now(),lease_until=null
    where state in ('queued','running') and (expires_at<=now() or attempts>=5 and (state='queued' or lease_until<=now()));
  for job in select j.id,d.registration_hash from public.task_push_jobs j join public.task_push_devices d on d.device_id=j.device_id
    where (j.state='queued' and j.next_attempt_at<=now() or j.state='running' and j.lease_until<=now())
      and j.expires_at>now() and j.attempts<5 and d.state='enabled' and d.expires_at>now()
      and d.intent_version=j.device_version and d.child_id=j.child_id and d.owner_id=j.owner_id
      and public.task_push_is_allowed(j.child_id,j.owner_id,now())
      and exists(select 1 from public.task_reminder_candidates(j.child_id,now(),true) r
        where r.reminder_key=j.reminder_key and r.remind_at=j.scheduled_at)
    order by j.scheduled_at,j.id limit max_jobs for update of j skip locked
  loop
    token:=gen_random_uuid();
    update public.task_push_jobs set state='running',attempts=attempts+1,device_token_hash=job.registration_hash,
      lease_token=token,lease_until=least(clock_timestamp()+interval '2 minutes',expires_at) where id=job.id;
    claims:=claims||jsonb_build_array(jsonb_build_object('job_id',job.id,'lease_token',token));
  end loop;
  return claims;
end $$;

create or replace function public.finish_task_push_job(target_job_id uuid,token uuid,outcome text) returns jsonb
language plpgsql security definer set search_path='' as $$
declare job public.task_push_jobs; device public.task_push_devices; instant timestamptz;
begin
  if outcome is null or outcome not in ('accepted','retry','rejected','invalid_token') then raise exception 'INVALID_TASK_PUSH_OUTCOME'; end if;
  select * into job from public.task_push_jobs where id=target_job_id;
  if not found then return jsonb_build_object('status','stale'); end if;
  begin perform public.lock_task_push_scope(job.child_id,job.owner_id);
  exception when insufficient_privilege then return jsonb_build_object('status','stale'); end;
  select * into device from public.task_push_devices where device_id=job.device_id for update;
  select * into job from public.task_push_jobs where id=target_job_id for update;
  instant:=clock_timestamp();
  if not found or job.lease_token is distinct from token then return jsonb_build_object('status','stale'); end if;
  if job.state='sent' then return jsonb_build_object('status','sent'); end if;
  if job.state<>'running' or job.lease_until<=instant then return jsonb_build_object('status','stale'); end if;
  if device.state is distinct from 'enabled' or device.intent_version is distinct from job.device_version
    or device.child_id is distinct from job.child_id or device.owner_id is distinct from job.owner_id or device.expires_at<=instant then
    update public.task_push_jobs set state='cancelled',result_code='superseded',finished_at=instant,lease_until=null where id=job.id;
    return jsonb_build_object('status','cancelled');
  end if;
  -- A transport failure can arrive after the family cancelled or moved the
  -- reminder. A different task at the same instant still needs the merged job.
  if outcome='retry' and not exists(select 1 from public.task_reminder_candidates(job.child_id,instant,true) r
    where r.reminder_key=job.reminder_key and r.remind_at=job.scheduled_at) then
    update public.task_push_jobs set state='cancelled',result_code='superseded',finished_at=instant,lease_until=null where id=job.id;
    return jsonb_build_object('status','cancelled');
  end if;
  if device.registration_hash is distinct from job.device_token_hash then
    update public.task_push_jobs set state='queued',next_attempt_at=instant,lease_token=null,lease_until=null,attempts=greatest(0,attempts-1) where id=job.id;
    return jsonb_build_object('status','deferred');
  end if;
  if outcome='accepted' then
    update public.task_push_jobs set state='sent',result_code=outcome,finished_at=instant,lease_until=null where id=job.id;
  elsif outcome='retry' and job.attempts<5 then
    update public.task_push_jobs set state='queued',result_code=outcome,next_attempt_at=instant+make_interval(secs=>30*power(2,job.attempts-1)::integer),
      lease_token=null,lease_until=null where id=job.id;
  else
    update public.task_push_jobs set state='cancelled',result_code=outcome,finished_at=instant,lease_until=null where id=job.id;
    if outcome='invalid_token' then
      update public.task_push_devices set state='disabled',registration_token=null,registration_hash=null,expires_at=null,updated_at=instant
        where device_id=job.device_id and intent_version=job.device_version and registration_hash=job.device_token_hash;
    end if;
  end if;
  return jsonb_build_object('status',case when outcome='accepted' then 'sent' when outcome='retry' and job.attempts<5 then 'queued' else 'cancelled' end);
end $$;
