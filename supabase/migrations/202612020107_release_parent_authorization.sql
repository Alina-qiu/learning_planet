-- A worksheet handed back to a child releases only the PIN grant used for that handoff.
create function public.release_parent_authorization(
  target_family_id uuid, expected_expiration timestamptz
) returns void
language sql security definer set search_path = '' as $$
  delete from public.parent_authorizations
  where family_id = target_family_id
    and user_id = auth.uid()
    and session_id = (auth.jwt() ->> 'session_id')
    and expires_at = expected_expiration;
$$;
revoke all on function public.release_parent_authorization(uuid, timestamptz) from public, anon;
grant execute on function public.release_parent_authorization(uuid, timestamptz) to authenticated;
