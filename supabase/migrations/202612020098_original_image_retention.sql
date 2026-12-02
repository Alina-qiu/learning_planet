-- No policy row means indefinite storage for both existing and new families.
create table public.original_image_policies (
  family_id uuid primary key references public.families(id) on delete cascade,
  days integer check (days in (30, 90, 365)),
  version integer not null default 0 check (version >= 0),
  last_enqueued_at timestamptz
);
alter table public.original_image_policies enable row level security;
revoke all on public.original_image_policies from public, anon, authenticated, service_role;

create function public.get_original_image_retention(target_family_id uuid) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare policy public.original_image_policies;
begin
  perform public.require_parent_authorization(target_family_id);
  select * into policy from public.original_image_policies where family_id = target_family_id;
  return jsonb_build_object('family_id', target_family_id, 'retention_days', policy.days,
    'version', coalesce(policy.version, 0), 'can_edit', public.is_family_admin(target_family_id));
end $$;

create function public.set_original_image_retention(target_family_id uuid, retention_days integer, expected_version integer)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare policy public.original_image_policies;
begin
  perform public.require_parent_authorization(target_family_id);
  -- Serialize role removal with authorization, including concurrent edits to the first policy.
  perform 1 from public.families where id = target_family_id for key share;
  perform 1 from public.family_members where family_id = target_family_id and user_id = auth.uid()
    and role = 'admin' for share;
  if not found then raise exception '仅家庭管理员可以修改原图保留期' using errcode = '42501'; end if;
  if retention_days is not null and retention_days not in (30, 90, 365) then
    raise exception '不支持的原图保留期' using errcode = '22023';
  end if;
  insert into public.original_image_policies(family_id) values(target_family_id) on conflict do nothing;
  select * into strict policy from public.original_image_policies where family_id = target_family_id for update;
  if policy.version is distinct from expected_version then
    raise exception '原图保留设置已变化，请刷新后重新确认' using errcode = 'PT409';
  end if;
  if policy.days is distinct from retention_days then
    update public.original_image_policies set days = retention_days, version = version + 1
      where family_id = target_family_id;
    insert into public.audit_logs(family_id, actor_user_id, action, target_type, target_id, details)
      values(target_family_id, auth.uid(), 'original_retention.changed', 'family', target_family_id::text,
        jsonb_build_object('previous_days', policy.days, 'days', retention_days));
  end if;
  return public.get_original_image_retention(target_family_id);
end $$;
revoke all on function public.get_original_image_retention(uuid), public.set_original_image_retention(uuid,integer,integer)
  from public, anon, authenticated, service_role;
grant execute on function public.get_original_image_retention(uuid), public.set_original_image_retention(uuid,integer,integer)
  to authenticated;

create index original_retention_saved_drafts on public.question_ocr_drafts(child_id, created_at, id)
  where status = 'saved' and question_id is not null and not deleting and original_deleted_at is null;

-- A completed question has two independent variants. Never delete a path used as
-- a processed image, even by a different child or by imported historical data.
create view public.expired_original_image_candidates as
select p.family_id, d.child_id, d.id as draft_id, d.question_id, d.created_at, d.original_path
from public.original_image_policies p
join public.children c on c.family_id = p.family_id
join public.question_ocr_drafts d on d.child_id = c.id
join public.wrong_questions q on q.id = d.question_id and q.child_id = d.child_id
where p.days is not null and d.created_at <= statement_timestamp() - make_interval(hours => 24 * p.days)
  and d.status = 'saved' and not d.deleting and d.original_deleted_at is null and not q.deleting
  and d.original_path in (p.family_id::text || '/' || d.id::text || '/original.jpg',
                          d.child_id::text || '/' || d.id::text || '/original.jpg')
  and not exists (select 1 from public.question_ocr_drafts other where other.processed_path = d.original_path)
  and not exists (select 1 from public.cleanup_jobs j where j.child_id = d.child_id
    and j.status not in ('completed','superseded') and (d.id = any(j.draft_ids) or d.question_id = any(j.question_ids)));
revoke all on public.expired_original_image_candidates from public, anon, authenticated, service_role;

alter table public.cleanup_jobs add column original_retention_days integer
  check (original_retention_days in (30,90,365) and scope = 'originals' or original_retention_days is null);
-- Original photographs are never sent to AI. Automatic expiration must not
-- discard a family's independent text reports or in-flight model requests.
drop trigger discard_ai_on_cleanup on public.cleanup_jobs;
create trigger discard_ai_on_cleanup before insert on public.cleanup_jobs for each row
  when (new.original_retention_days is null) execute function public.discard_ai_on_cleanup();

create function public.enqueue_expired_original_images() returns integer
language plpgsql security definer set search_path = '' as $$
declare
  policy public.original_image_policies;
  child uuid;
  draft_ids uuid[];
  question_ids uuid[];
  files jsonb;
  job uuid;
  queued integer := 0;
begin
  if auth.role() is distinct from 'service_role' then
    raise exception 'Trusted maintenance required' using errcode = '42501';
  end if;
  -- Alternate among families carrying a backlog. A busy family/child or
  -- concurrent admin/dispatcher must not prevent other households making progress.
  for policy in select p.* from public.original_image_policies p
    where p.days is not null and exists (select 1 from public.expired_original_image_candidates v where v.family_id = p.family_id)
    order by p.last_enqueued_at nulls first, p.family_id for update of p skip locked
  loop
    perform 1 from public.families f where f.id = policy.family_id for key share skip locked;
    if not found then continue; end if;
    for child in select v.child_id from public.expired_original_image_candidates v
      where v.family_id = policy.family_id group by v.child_id order by min(v.created_at), v.child_id
    loop
      if not pg_try_advisory_xact_lock(hashtextextended('cleanup:' || child::text, 0)) then continue; end if;
      -- Recheck the policy and all file references after taking the same child
      -- lock used by explicit cleanup, profile deletion and export snapshots.
      select array_agg(batch.draft_id order by batch.draft_id), array_agg(batch.question_id order by batch.question_id),
        jsonb_agg(jsonb_build_object('bucket','wrong-question-images','path',batch.original_path) order by batch.original_path)
        into draft_ids, question_ids, files
      from (
        select v.* from public.expired_original_image_candidates v
          join public.question_ocr_drafts d on d.id = v.draft_id
        where v.child_id = child and v.family_id = policy.family_id
        order by v.created_at, v.draft_id limit 24 for update of d skip locked
      ) batch;
      if draft_ids is null then continue; end if;
      update public.question_ocr_drafts set deleting = true where id = any(draft_ids);
      job := gen_random_uuid();
      insert into public.cleanup_jobs(id, family_id, child_id, scope, question_ids, draft_ids, manifest, original_retention_days)
        values(job, policy.family_id, child, 'originals', question_ids, draft_ids, files, policy.days);
      insert into public.audit_logs(family_id, action, target_type, target_id, details)
        values(policy.family_id, 'original_retention.queued', 'cleanup_job', job::text,
          jsonb_build_object('days', policy.days, 'files', cardinality(draft_ids)));
      update public.original_image_policies set last_enqueued_at = clock_timestamp() where family_id = policy.family_id;
      queued := queued + 1;
      exit;
    end loop;
    exit when queued >= 5;
  end loop;
  return queued;
end $$;
revoke all on function public.enqueue_expired_original_images() from public, anon, authenticated;
grant execute on function public.enqueue_expired_original_images() to service_role;
