-- Existing files and active leases retain their renderer. A new claim uses this default.
alter table public.worksheet_jobs alter column renderer_version set default 'a4-v4';
