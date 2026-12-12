-- Operator-selected provider and model stay together in the claim. Only the
-- worker knows which provider credentials are currently available.
alter table public.ai_gateway_config
  drop constraint ai_gateway_config_provider_check,
  add constraint ai_gateway_config_provider_check check (provider in ('openai', 'deepseek'));

create function public.claim_ai_analysis(caller_id uuid,caller_session text,target_child_id uuid,request_id uuid,input jsonb,expected_generation integer,available_providers text[]) returns jsonb
language plpgsql security definer set search_path='' as $$
declare previous text:=current_setting('request.jwt.claims',true); receipt jsonb; family uuid; grade integer;
  s public.family_ai_settings; c public.ai_gateway_config; u public.family_ai_usage; r public.ai_analysis_requests; period date; source public.wrong_questions;
begin
  if auth.role() is distinct from 'service_role' then raise exception 'service only' using errcode='42501'; end if;
  perform set_config('request.jwt.claims',jsonb_build_object('sub',caller_id,'role','authenticated','session_id',caller_session)::text,true);
  receipt:=public.resolve_ai_analysis(target_child_id,request_id,input,'inspect',expected_generation);
  if receipt->>'status'<>'unknown' then
    perform set_config('request.jwt.claims',coalesce(previous,''),true); return receipt; end if;
  if input->>'kind'='similar' then
    select * into source from public.wrong_questions where id=(input->>'source_question_id')::uuid and child_id=target_child_id and not deleting for share;
    if source.id is null or source.review_kind<>'question' or source.content_version<>(input->>'source_version')::integer
      or source.final_text is distinct from input->>'text' or source.subject is distinct from input->>'subject' then
      raise exception '原题已变化，请重新打开相似题'; end if;
  end if;
  if input->>'kind'='weekly_report' and (public.weekly_report_ai_context(target_child_id,(input->>'end_date')::date)->'input') is distinct from input then
    raise exception 'AI_REPORT_CHANGED'; end if;
  select ch.family_id,ch.grade into family,grade from public.children ch where ch.id=target_child_id;
  select * into s from public.family_ai_settings where family_id=family;
  select * into c from public.ai_gateway_config;
  if not s.enabled then raise exception 'AI_DISABLED'; end if;
  if not c.enabled or nullif(c.model,'') is null or (c.provider = any(available_providers)) is not true then
    raise exception 'AI_UNAVAILABLE';
  end if;
  period:=date_trunc('month',now() at time zone 'UTC')::date;
  insert into public.family_ai_usage(family_id,month) values(family,period) on conflict do nothing;
  select * into u from public.family_ai_usage where family_id=family and month=period for update;
  if u.requests>=s.monthly_limit or u.reserved_cents+c.reserve_cents>s.budget_cents then raise exception 'AI_LIMIT_REACHED'; end if;
  update public.family_ai_usage set requests=requests+1,reserved_cents=reserved_cents+c.reserve_cents where family_id=family and month=period;
  insert into public.ai_analysis_requests(id,family_id,child_id,owner_id,input_hash,policy_version,generation,state,claim_token,model,reserve_cents,expires_at,purpose,source_question_id,source_version,subject,prompt_version)
    values(request_id,family,target_child_id,caller_id,encode(sha256(convert_to(input::text,'UTF8')),'hex'),s.version,expected_generation,
      'running',gen_random_uuid(),c.model,c.reserve_cents,now()+make_interval(days=>s.retention_days),case when input->>'kind'='weekly_report' then 'weekly_report' when input->>'kind'='similar' then 'similar' else 'classification' end,
      source.id,source.content_version,input->>'subject',case when input->>'kind'='weekly_report' then 'weekly-report-v1' when input->>'kind'='similar' then 'similar-question-v1' else 'question-structure-v1' end) returning * into r;
  if input->>'kind'='weekly_report' then
    update public.ai_analysis_requests set result=jsonb_build_object('evidence',input) where id=request_id returning * into r;
  end if;
  perform set_config('request.jwt.claims',coalesce(previous,''),true);
  return public.ai_request_receipt(r)||jsonb_build_object('status','claimed','token',r.claim_token,
    'model',r.model,'provider',c.provider,'prompt_version',r.prompt_version,'grade',grade);
exception when others then perform set_config('request.jwt.claims',coalesce(previous,''),true); raise;
end $$;

revoke all on function public.claim_ai_analysis(uuid,text,uuid,uuid,jsonb,integer,text[]) from public,anon,authenticated;
grant execute on function public.claim_ai_analysis(uuid,text,uuid,uuid,jsonb,integer,text[]) to service_role;

-- A worker using the earlier signature can dispatch OpenAI only.
create or replace function public.claim_ai_analysis(caller_id uuid,caller_session text,target_child_id uuid,request_id uuid,input jsonb,expected_generation integer default 0) returns jsonb
language sql security definer set search_path='' as $$
  select public.claim_ai_analysis(caller_id,caller_session,target_child_id,request_id,input,expected_generation,array['openai']);
$$;
