-- Actionable requests are filtered before pagination, with the same cutoff as family_overview.
create index redemptions_parent_queue_idx on public.redemptions(child_id,status,created_at desc,id desc)
  where status in ('requested','approved');

create function public.parent_redemption_page(target_child_id uuid,target_family_id uuid,
  target_status public.redemption_status,after_created_at timestamptz default null,after_id uuid default null,
  page_size integer default 50) returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare zone text; sample timestamptz:=statement_timestamp(); items jsonb; more boolean; last_row jsonb;
begin
  perform public.require_parent_authorization(target_family_id);
  select f.timezone into zone from public.children c join public.families f on f.id=c.family_id
    where c.id=target_child_id and c.family_id=target_family_id;
  if not found or not coalesce(public.child_is_visible(target_child_id),false) then
    raise exception 'Child access required' using errcode='42501';
  end if;
  if target_status is null or target_status not in ('requested','approved') or page_size is null
    or page_size not between 1 and 100 or (after_created_at is null)<>(after_id is null)
    or after_created_at is not null and not isfinite(after_created_at) then
    raise exception 'Invalid redemption queue' using errcode='22023';
  end if;

  with matches as (
    select r.* from public.redemptions r where r.child_id=target_child_id and r.status in ('requested','approved')
      and r.status=target_status and r.expires_at>sample
      and (after_id is null or (r.created_at,r.id)<(after_created_at,after_id))
    order by r.created_at desc,r.id desc limit page_size+1
  ), numbered as (
    select to_jsonb(m) as item,row_number() over (order by m.created_at desc,m.id desc) as n from matches m
  )
  select coalesce(jsonb_agg(item order by n) filter(where n<=page_size),'[]'::jsonb),count(*)>page_size
    into items,more from numbered;
  last_row:=items->-1;
  return jsonb_build_object('owner_id',auth.uid(),'child_id',target_child_id,'family_id',target_family_id,
    'section',target_status,'include_inactive',true,'family_today',(sample at time zone zone)::date,
    'family_timezone',zone,'fetched_at',sample,'items',items,'next_cursor',case when more then
      jsonb_build_object('created_at',last_row->>'created_at','id',last_row->>'id') end);
end $$;
revoke all on function public.parent_redemption_page(uuid,uuid,public.redemption_status,timestamptz,uuid,integer)
  from public,anon,service_role;
grant execute on function public.parent_redemption_page(uuid,uuid,public.redemption_status,timestamptz,uuid,integer)
  to authenticated;
