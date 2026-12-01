-- Existing workers keep claiming v1 through the original signature. A v2 worker
-- negotiates its schema before dispatch, in the same transaction as the reservation.
create function public.claim_ai_analysis(
  caller_id uuid, caller_session text, target_child_id uuid, request_id uuid, input jsonb,
  expected_generation integer, available_providers text[], classification_prompt_version text
) returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  receipt jsonb;
begin
  if auth.role() is distinct from 'service_role' then
    raise exception 'service only' using errcode='42501';
  end if;
  if classification_prompt_version is distinct from 'question-structure-v2' or input ? 'kind' then
    raise exception 'unsupported classification contract' using errcode='22023';
  end if;
  receipt := public.claim_ai_analysis(caller_id, caller_session, target_child_id, request_id,
    input, expected_generation, available_providers);
  if receipt->>'status' = 'claimed' then
    update public.ai_analysis_requests set prompt_version = classification_prompt_version
      where id = request_id;
    receipt := receipt || jsonb_build_object('prompt_version', classification_prompt_version);
  end if;
  return receipt;
end $$;

revoke all on function public.claim_ai_analysis(uuid,text,uuid,uuid,jsonb,integer,text[],text)
  from public, anon, authenticated;
grant execute on function public.claim_ai_analysis(uuid,text,uuid,uuid,jsonb,integer,text[],text)
  to service_role;

-- null means the model could not infer a supported school subject.
-- The original receipt and input hint have independent meanings and stay intact.
create function public.valid_ai_classification_subject(suggestion jsonb)
returns boolean language sql immutable set search_path = '' as $$
  select case jsonb_typeof(suggestion)
    when 'null' then true
    when 'object' then
      suggestion ?& array['value','confidence']
      and suggestion - array['value','confidence'] = '{}'::jsonb
      and suggestion->'value' in ('"math"'::jsonb, '"chinese"'::jsonb, '"english"'::jsonb)
      and jsonb_typeof(suggestion->'confidence') = 'number'
      and suggestion->'confidence' between '0'::jsonb and '1'::jsonb
    else false
  end
$$;
revoke all on function public.valid_ai_classification_subject(jsonb) from public, anon, authenticated, service_role;

alter table public.ai_analysis_requests add constraint ai_classification_v2_subject check (
  purpose <> 'classification' or prompt_version <> 'question-structure-v2' or result is null or (
    public.valid_ai_classification_subject(result #> '{structured_output,subject}')
    and jsonb_typeof(result->'safety_flags') = 'array'
    and (result->'safety_flags' = '[]'::jsonb or result #> '{structured_output,subject}' = 'null'::jsonb)
  ) is true
);
