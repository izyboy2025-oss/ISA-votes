-- =========================================================================
-- Row Level Security
-- Run after 01_schema.sql.
--
-- Design principle: the `anon`/`authenticated` (student-browser) role gets
-- almost nothing directly. Students never query `students`,
-- `voter_participation`, `voting_sessions`, `ballots`, or `ballot_answers`
-- as tables — they go through SECURITY DEFINER RPC functions
-- (03_functions.sql) that apply the real business rules. RLS here is
-- defense-in-depth, not the primary gate.
--
-- Admins are Supabase Auth users with a row in admin_profiles. They act
-- through the normal `authenticated` role but are identified via
-- is_admin()/is_super_admin() below.
-- =========================================================================

-- -------------------------------------------------------------------------
-- Helper functions (SECURITY DEFINER to safely read admin_profiles
-- without triggering recursive RLS evaluation)
-- -------------------------------------------------------------------------

create or replace function is_admin()
returns boolean
language sql
security definer
set search_path = public
stable
as $$
  select exists (
    select 1 from admin_profiles
    where id = auth.uid() and is_active = true
  );
$$;

create or replace function is_super_admin()
returns boolean
language sql
security definer
set search_path = public
stable
as $$
  select exists (
    select 1 from admin_profiles
    where id = auth.uid() and is_active = true and role = 'SUPER_ADMIN'
  );
$$;

-- -------------------------------------------------------------------------
-- Enable RLS everywhere
-- -------------------------------------------------------------------------

alter table admin_profiles      enable row level security;
alter table elections           enable row level security;
alter table students            enable row level security;
alter table positions           enable row level security;
alter table candidates          enable row level security;
alter table voter_participation enable row level security;
alter table voting_sessions     enable row level security;
alter table ballots             enable row level security;
alter table ballot_answers      enable row level security;
alter table audit_logs          enable row level security;

-- -------------------------------------------------------------------------
-- admin_profiles
-- -------------------------------------------------------------------------

create policy admin_profiles_self_select on admin_profiles
  for select using (id = auth.uid() or is_super_admin());

create policy admin_profiles_super_admin_write on admin_profiles
  for all using (is_super_admin()) with check (is_super_admin());

-- -------------------------------------------------------------------------
-- elections
-- Public metadata (name/status/dates) is not sensitive and is needed by
-- the student portal to know what's running. Only admins may write.
-- -------------------------------------------------------------------------

create policy elections_public_read on elections
  for select using (true);

create policy elections_admin_write on elections
  for insert with check (is_admin());
create policy elections_admin_update on elections
  for update using (is_admin()) with check (is_admin());
create policy elections_admin_delete on elections
  for delete using (is_super_admin());

-- -------------------------------------------------------------------------
-- students
-- No direct anon/authenticated read of the roster. All voter-facing
-- access happens through verify_voter(), which is SECURITY DEFINER.
-- -------------------------------------------------------------------------

create policy students_admin_all on students
  for all using (is_admin()) with check (is_admin());

-- -------------------------------------------------------------------------
-- positions / candidates
-- Readable publicly (ballot rendering + published results need this),
-- restricted to elections that are actually visible: VOTING_OPEN,
-- VOTING_CLOSED, or RESULTS_PUBLISHED. DRAFT/READY configuration stays
-- admin-only so unfinished ballots aren't visible before an election starts.
-- -------------------------------------------------------------------------

create policy positions_public_read on positions
  for select using (
    is_admin()
    or exists (
      select 1 from elections e
      where e.id = positions.election_id
        and e.status in ('VOTING_OPEN','VOTING_CLOSED','RESULTS_PUBLISHED')
    )
  );

create policy positions_admin_write on positions
  for insert with check (is_admin());
create policy positions_admin_update on positions
  for update using (is_admin()) with check (is_admin());
create policy positions_admin_delete on positions
  for delete using (is_admin());

create policy candidates_public_read on candidates
  for select using (
    is_admin()
    or (
      is_active
      and exists (
        select 1 from elections e
        where e.id = candidates.election_id
          and e.status in ('VOTING_OPEN','VOTING_CLOSED','RESULTS_PUBLISHED')
      )
    )
  );

create policy candidates_admin_write on candidates
  for insert with check (is_admin());
create policy candidates_admin_update on candidates
  for update using (is_admin()) with check (is_admin());
create policy candidates_admin_delete on candidates
  for delete using (is_admin());

-- -------------------------------------------------------------------------
-- voter_participation — admins only (turnout dashboards). Writes only
-- ever happen inside submit_ballot()/admin RPCs (SECURITY DEFINER), never
-- directly from a client role.
-- -------------------------------------------------------------------------

create policy participation_admin_read on voter_participation
  for select using (is_admin());

-- (No insert/update/delete policy for anon/authenticated: only
-- SECURITY DEFINER functions, which bypass RLS, may write this table.)

-- -------------------------------------------------------------------------
-- voting_sessions — never exposed to any client role directly. Only
-- SECURITY DEFINER functions touch this table.
-- -------------------------------------------------------------------------

-- No policies created => table is fully inaccessible to anon/authenticated
-- (RLS enabled with zero matching policies = deny all, admins included).

-- -------------------------------------------------------------------------
-- ballots / ballot_answers — admins only, and only once useful:
-- live tallies while VOTING_OPEN, full detail after VOTING_CLOSED.
-- Public results are served exclusively via get_public_results().
-- -------------------------------------------------------------------------

create policy ballots_admin_read on ballots
  for select using (is_admin());

create policy ballot_answers_admin_read on ballot_answers
  for select using (is_admin());

-- -------------------------------------------------------------------------
-- audit_logs — admin read; inserts happen via SECURITY DEFINER functions.
-- -------------------------------------------------------------------------

create policy audit_logs_admin_read on audit_logs
  for select using (is_admin());
