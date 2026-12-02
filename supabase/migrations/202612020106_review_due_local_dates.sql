-- A family day can have two midnights, or even two disjoint UTC ranges.
-- The loose UTC bound can use (child_id, review_due_at). The local date
-- decides eligibility for all supported named time zones, including folds.
create function public.review_due_on(due_at timestamptz, family_day date, zone text)
returns boolean language sql immutable parallel safe
return due_at < ((family_day + 2)::timestamp at time zone 'UTC')
   and (due_at at time zone zone)::date <= family_day;
revoke all on function public.review_due_on(timestamptz,date,text) from public,anon,authenticated,service_role;

-- Change eligibility only. Keep all existing authorization, snapshot, cursor,
-- ordering and idempotency logic, and preserve each function's grants.
do $migration$
declare
  target record;
  edit text[];
  definition text;
begin
  for target in select * from (values
    ('public.generate_daily_wrong_review_task_before_timezone(uuid,date,integer)', array[[
      'w.review_due_at<((target_date+1)::timestamp at time zone zone)',
      'public.review_due_on(w.review_due_at,target_date,zone)'
    ]]),
    ('public.submit_review_answer_before_offline(uuid,uuid,text,uuid)', array[[
      'current_question.review_due_at<(((now() at time zone zone)::date+1)::timestamp at time zone zone)',
      'public.review_due_on(current_question.review_due_at,(now() at time zone zone)::date,zone)'
    ]]),
    ('public.review_overview_before_snooze(uuid)', array[
      ['day_end timestamptz;', 'family_day date; zone text;'],
      ['(((now() at time zone f.timezone)::date + 1)::timestamp at time zone f.timezone)',
       '(now() at time zone f.timezone)::date, f.timezone'],
      ['into day_end', 'into family_day, zone'],
      ['w.review_due_at<day_end', 'public.review_due_on(w.review_due_at,family_day,zone)']
    ]),
    ('public.question_catalog_page(uuid,jsonb,jsonb)', array[
      ['day_end timestamptz;', 'family_day date; zone text;'],
      ['(((now() at time zone f.timezone)::date + 1)::timestamp at time zone f.timezone)',
       '(now() at time zone f.timezone)::date, f.timezone'],
      ['into family, day_end', 'into family, family_day, zone'],
      ['w.review_due_at < day_end', 'public.review_due_on(w.review_due_at,family_day,zone)']
    ]),
    ('public.learning_report_before_business_metrics(uuid,text,date)', array[[
      'q.review_due_at<(today+1)::timestamp at time zone zone',
      'public.review_due_on(q.review_due_at,today,zone)'
    ]]),
    ('public.learning_report(uuid,text,date)', array[
      ['day_end timestamptz;', 'family_day date; zone text;'],
      [$old$day_end := ((report->>'today')::date + 1)::timestamp at time zone (report->>'timezone');$old$,
       $new$family_day := (report->>'today')::date; zone := report->>'timezone';$new$],
      ['q.review_due_at < day_end', 'public.review_due_on(q.review_due_at,family_day,zone)']
    ])
  ) as modifications(signature, edits) loop
    definition := pg_get_functiondef(target.signature::regprocedure);
    foreach edit slice 1 in array target.edits loop
      if strpos(definition,edit[1]) = 0 then
        raise exception 'Expected review date check missing in %: %', target.signature, edit[1];
      end if;
      definition := replace(definition,edit[1],edit[2]);
    end loop;
    execute definition;
  end loop;
end $migration$;
