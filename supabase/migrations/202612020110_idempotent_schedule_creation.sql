-- Keep only the identifying receipt. The template and plan remain the single
-- source for family content, exports, generation and rewards.
create table public.schedule_creation_receipts (
  request_id uuid primary key,
  owner_id uuid not null references auth.users(id) on delete cascade,
  family_id uuid not null,
  child_id uuid not null references public.children(id) on delete cascade,
  config_hash bytea not null,
  template_id uuid unique references public.task_templates(id) on delete set null
);
create index schedule_creation_by_owner on public.schedule_creation_receipts(owner_id);
create index schedule_creation_by_child on public.schedule_creation_receipts(child_id);
alter table public.schedule_creation_receipts enable row level security;
revoke all on public.schedule_creation_receipts from public, anon, authenticated, service_role;

create function public.create_task_schedule(target_child_id uuid, config jsonb, request_id uuid)
returns uuid language plpgsql security definer set search_path='' as $$
declare
  actor uuid := auth.uid();
  family uuid;
  fingerprint bytea;
  receipt public.schedule_creation_receipts;
  template uuid;
begin
  perform 1 from auth.users where id=actor for share;
  if not found or not public.account_is_active(actor) then
    raise exception '账号不可用' using errcode='42501';
  end if;
  if request_id is null or jsonb_typeof(config) is distinct from 'object' then
    raise exception '新建任务请求格式不正确' using errcode='22023';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('create-task-schedule:'||request_id::text,0));
  select family_id into family from public.children where id=target_child_id;
  perform 1 from public.families where id=family for key share;
  perform 1 from public.children where id=target_child_id and family_id=family for key share;
  if not found or not public.is_family_member(family) then
    raise exception '无权访问此孩子' using errcode='42501';
  end if;
  perform 1 from public.family_members where family_id=family and user_id=actor for share;
  if not found then raise exception '家庭成员资格已变化' using errcode='42501'; end if;

  -- Wait for an existing generation or leave approval before checking the
  -- wall-clock PIN deadline. The original scheduling RPC reuses this lock.
  perform pg_advisory_xact_lock(hashtextextended('schedule:'||target_child_id::text,0));
  perform public.require_parent_authorization(family);
  perform 1 from public.parent_authorizations a where a.family_id=family and a.user_id=actor
    and a.session_id=auth.jwt()->>'session_id' and a.expires_at>clock_timestamp() for share;
  if not found then raise exception '请重新验证家长 PIN' using errcode='42501'; end if;

  fingerprint := sha256(convert_to(config::text,'UTF8'));
  select * into receipt from public.schedule_creation_receipts r
    where r.request_id=create_task_schedule.request_id;
  if found then
    if receipt.owner_id<>actor or receipt.family_id<>family or receipt.child_id<>target_child_id then
      raise exception '该新建请求不属于当前账号和孩子' using errcode='42501';
    end if;
    if receipt.config_hash<>fingerprint then
      raise exception '该请求的配置已改变，请另行新建' using errcode='22023';
    end if;
    if receipt.template_id is null then
      raise exception '原任务模板已删除，请另行新建' using errcode='PT410';
    end if;
    return receipt.template_id;
  end if;

  begin
    template := public.save_task_schedule(target_child_id,config);
  exception when raise_exception or data_exception or not_null_violation or check_violation or unique_violation then
    raise exception using errcode='22023',message=sqlerrm;
  end;
  insert into public.schedule_creation_receipts(request_id,owner_id,family_id,child_id,config_hash,template_id)
    values(request_id,actor,family,target_child_id,fingerprint,template);
  return template;
end $$;
revoke all on function public.create_task_schedule(uuid,jsonb,uuid) from public, anon, service_role;
grant execute on function public.create_task_schedule(uuid,jsonb,uuid) to authenticated;
