-- The stored learning state changes on answers. The catalog's due state also
-- changes when a family day starts, even if nobody opens the app that day.
create or replace function public.question_catalog_page(target_child_id uuid, filters jsonb, cursor jsonb default null)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  family uuid;
  day_end timestamptz;
  rows jsonb;
  last_row jsonb;
  after_id uuid;
  after_archived boolean;
  after_due timestamptz;
  keyword text;
begin
  if not coalesce(public.child_is_visible(target_child_id), false) then
    raise exception 'Child access required' using errcode='42501';
  end if;
  select f.id, (((now() at time zone f.timezone)::date + 1)::timestamp at time zone f.timezone)
    into family, day_end from public.children c join public.families f on f.id=c.family_id
    where c.id=target_child_id;
  if jsonb_typeof(filters) is distinct from 'object' or filters-array['kind','subject','mastery','archive','keyword']<>'{}'::jsonb
    or filters->>'kind' is null or filters->>'kind' not in ('question','pinyin')
    or filters->>'subject' is null or filters->>'subject' not in ('all','math','chinese','english')
    or filters->>'mastery' is null or filters->>'mastery' not in ('all','unmastered','practicing','review_due','mastered')
    or filters->>'archive' is null or filters->>'archive' not in ('all','active','archived')
    or jsonb_typeof(filters->'keyword') is distinct from 'string' or char_length(filters->>'keyword')>100 then
    raise exception 'Invalid question filters' using errcode='22023';
  end if;
  keyword := lower(btrim(filters->>'keyword'));
  if cursor is not null then
    if jsonb_typeof(cursor) is distinct from 'object' or cursor-array['id','archived','due_at']<>'{}'::jsonb
      or jsonb_typeof(cursor->'id') is distinct from 'string' or jsonb_typeof(cursor->'archived') is distinct from 'boolean'
      or not cursor ? 'due_at' or jsonb_typeof(cursor->'due_at') not in ('null','string') then
      raise exception 'Invalid cursor' using errcode='22023';
    end if;
    after_id := (cursor->>'id')::uuid;
    after_archived := (cursor->>'archived')::boolean;
    after_due := (cursor->>'due_at')::timestamptz;
    if after_id is null or after_due is not null and not isfinite(after_due) then
      raise exception 'Invalid cursor' using errcode='22023';
    end if;
  end if;

  with page as (
    select w as question, s.mastery
    from public.wrong_questions w
    cross join lateral (
      select case
        when not w.archived and w.mastery_status <> 'mastered' and w.review_due_at < day_end
          and exists (select from public.wrong_question_answers a where a.question_id=w.id)
          then 'review_due'
        when w.mastery_status='review_due' then case when w.review_attempts>0 then 'practicing' else 'unmastered' end
        else w.mastery_status::text
      end as mastery
    ) s
    where w.child_id=target_child_id and not w.deleting and w.review_kind=filters->>'kind'
      and (filters->>'subject'='all' or w.subject=filters->>'subject')
      and (filters->>'mastery'='all' or s.mastery=filters->>'mastery')
      and (filters->>'archive'='all' or w.archived=(filters->>'archive'='archived'))
      and (keyword='' or position(keyword in lower(concat_ws(' ',w.final_text,w.knowledge_point,w.pronunciation_context,w.error_reason,
        (select string_agg(case tag when 'reading' then '审题' when 'concept' then '概念' when 'calculation' then '计算' when 'handwriting' then '书写' when 'memory' then '记忆' when 'other' then '其他' end,' ') from unnest(w.error_reason_tags) tag))))>0)
      and (after_id is null or w.archived>after_archived or w.archived=after_archived and (
        after_due is null and w.review_due_at is null and w.id>after_id
        or after_due is not null and (w.review_due_at is null or w.review_due_at>after_due or w.review_due_at=after_due and w.id>after_id)))
    order by w.archived, w.review_due_at nulls last, w.id limit 51
  )
  select coalesce(jsonb_agg(to_jsonb(question) || jsonb_build_object('mastery_status',mastery)
    order by (question).archived, (question).review_due_at nulls last, (question).id), '[]'::jsonb)
    into rows from page;
  last_row := rows->49;
  return jsonb_build_object('owner_id',auth.uid(),'child_id',target_child_id,'family_id',family,'filters',filters,'server_time',clock_timestamp(),
    'items',(select coalesce(jsonb_agg(value order by ordinal),'[]') from jsonb_array_elements(rows) with ordinality e(value,ordinal) where ordinal<=50),
    'next_cursor',case when jsonb_array_length(rows)>50 then jsonb_build_object('id',last_row->>'id','archived',last_row->'archived','due_at',last_row->'review_due_at') else null end);
end $$;
