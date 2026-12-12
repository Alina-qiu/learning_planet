-- An expired invitation needs explicit renewal, including on repeated invite requests.
create or replace function public.resolve_family_invitation(target_family_id uuid,request_id uuid,
  command jsonb,operation text default 'submit') returns jsonb
language plpgsql security definer set search_path=public as $$
declare receipt public.family_invitation_receipts; invitation public.family_invitations;
  fingerprint text; kind text; normalized_email text; target uuid; expected bigint; result jsonb; status text;
begin
  -- Match account deletion's lock order. Acceptance/cancellation serialize on family.
  perform 1 from auth.users where id=auth.uid() for share;
  if not public.account_is_active(auth.uid()) then
    raise exception '账号不可用' using errcode='42501'; end if;
  if request_id is null or operation is null or operation not in ('submit','inspect','cancel')
    or jsonb_typeof(command) is distinct from 'object' or octet_length(command::text)>2048
    or command->>'kind' is null or command->>'kind' not in ('invite','renew','revoke') then
    raise exception '邀请请求格式不正确' using errcode='22023'; end if;
  kind:=command->>'kind';
  fingerprint:=encode(sha256(convert_to(command::text,'UTF8')),'hex');
  perform pg_advisory_xact_lock(hashtextextended('invitation:'||auth.uid()::text||':'||request_id::text,0));
  perform 1 from public.families where id=target_family_id for update;
  perform public.require_parent_authorization(target_family_id);
  if not public.is_family_admin(target_family_id) then
    raise exception '仅管理员可管理邀请' using errcode='42501'; end if;
  select * into receipt from public.family_invitation_receipts r
    where r.owner_id=auth.uid() and r.request_id=resolve_family_invitation.request_id;
  if found then
    if receipt.family_id<>target_family_id or receipt.payload_hash<>fingerprint then
      raise exception '请求已绑定其他内容' using errcode='22023'; end if;
    return receipt.result;
  end if;
  result:=jsonb_build_object('request_id',request_id,'family_id',target_family_id,'kind',kind);
  if operation='inspect' then return result||jsonb_build_object('status','unknown'); end if;
  status:='abandoned';
  if operation='submit' then
    -- A rejected form must still be inspectable/cancellable with its original
    -- payload; cancellation records a barrier, never executes that payload.
    if kind='invite' then
      normalized_email:=lower(btrim(command->>'email'));
      if jsonb_typeof(command->'email') is distinct from 'string' or length(normalized_email)>254
        or normalized_email !~ '^[^@[:space:]]+@[^@[:space:]]+[.][^@[:space:]]+$'
        or command-ARRAY['kind','email'] <> '{}'::jsonb then
        raise exception '请输入有效邮箱' using errcode='22023'; end if;
    else
      target:=(command->>'invitation_id')::uuid; expected:=(command->>'version')::bigint;
      if target is null or expected is null or expected<1
        or command-ARRAY['kind','invitation_id','version'] <> '{}'::jsonb then
        raise exception '邀请版本不正确' using errcode='22023'; end if;
    end if;
    if kind='invite' then
      if exists(select 1 from public.family_members m join auth.users u on u.id=m.user_id
        where m.family_id=target_family_id and lower(btrim(u.email))=normalized_email) then
        status:='already_member';
      else
        -- Repeated invitations do not silently extend the original deadline.
        select * into invitation from public.family_invitations i
          where i.family_id=target_family_id and i.email=normalized_email
            and i.accepted_at is null and i.cancelled_at is null for update;
        if not found then
          insert into public.family_invitations(family_id,email,invited_by)
            values(target_family_id,normalized_email,auth.uid()) returning * into invitation;
        end if;
        if invitation.expires_at<=clock_timestamp() then
          -- A new invite cannot revive an expired one. Only a separate,
          -- version-checked renew command may extend its deadline.
          status:='conflict';
          result:=result||jsonb_build_object('reason','expired_invitation');
        else
          status:='applied';
        end if;
      end if;
    else
      select * into invitation from public.family_invitations i
        where i.family_id=target_family_id and i.id=target for update;
      if not found or invitation.version<>expected or invitation.accepted_at is not null
        or invitation.cancelled_at is not null then
        status:='conflict';
      elsif kind='renew' then
        -- Only expired invitations can be renewed. CAS fences stale screens.
        if invitation.expires_at>clock_timestamp() then status:='conflict';
        else
          update public.family_invitations set expires_at=clock_timestamp()+interval '7 days',
            created_at=clock_timestamp(),invited_by=auth.uid(),version=version+1
            where id=target returning * into invitation;
          status:='applied';
        end if;
      else
        update public.family_invitations set cancelled_at=clock_timestamp(),version=version+1
          where id=target returning * into invitation;
        status:='applied';
      end if;
    end if;
  end if;
  result:=result||jsonb_build_object('status',status);
  insert into public.family_invitation_receipts values(auth.uid(),request_id,target_family_id,fingerprint,result,now());
  if status='applied' then
    insert into public.audit_logs(family_id,actor_user_id,action,target_type,target_id,details)
      values(target_family_id,auth.uid(),'family.invitation.'||kind,'invitation',invitation.id::text,
        jsonb_build_object('request_id',request_id,'version',invitation.version));
  end if;
  return result;
end $$;
revoke all on function public.resolve_family_invitation(uuid,uuid,jsonb,text) from public,anon,service_role;
grant execute on function public.resolve_family_invitation(uuid,uuid,jsonb,text) to authenticated;

-- Keep the existing API compatible while sharing the new locking and policy.
create or replace function public.invite_family_parent(target_family_id uuid,parent_email text) returns uuid
language plpgsql security definer set search_path=public as $$
declare result jsonb; invitation_id uuid;
begin
  result:=public.resolve_family_invitation(target_family_id,gen_random_uuid(),
    jsonb_build_object('kind','invite','email',parent_email),'submit');
  if result->>'reason'='expired_invitation' then
    raise exception '邀请已过期，请在邀请列表中选择续期' using errcode='22023';
  end if;
  select id into invitation_id from public.family_invitations
    where family_id=target_family_id and email=lower(btrim(parent_email))
      and accepted_at is null and cancelled_at is null;
  return invitation_id;
end $$;
