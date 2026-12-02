-- New and reclaimed jobs use section-aware rendering. Published files and
-- workers with an existing lease keep their original version and snapshot.
alter table public.worksheet_jobs alter column renderer_version set default 'a4-v5';
