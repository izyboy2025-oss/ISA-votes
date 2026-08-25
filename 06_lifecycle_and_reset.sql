-- =========================================================================
-- Lifecycle reversals + testing reset tools
-- Run after 03_functions.sql (fresh installs) — or, on a deployment that
-- already ran the original 01/02/03 scripts, run this file plus the enum
-- change below as a migration.
--
-- If you already deployed the original schema, run this first:
--   ALTER TYPE election_status ADD VALUE 'CLOSED' AFTER 'RESULTS_PUBLISHED';
-- (Postgres requires ADD VALUE to run in its own transaction/statement,
-- separately from anything that uses the new value — run it alone, then
-- run the rest of this file.)
-- =========================================================================

-- -------------------------------------------------------------------------
-- admin_revert_to_draft(election_id)
-- READY -> DRAFT. Lets an admin reopen configuration if they marked an
-- election ready too early.
-- -------------------------------------------------------------------------

create or replace function admin_revert_to_draft(p_election_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_election elections;
begin
  if not is_admin() then
    return jsonb_build_object('ok', false, 'error', 'NOT_AUTHORIZED');
  end if;

  select * into v_election from elections where id = p_election_id for update;
  if v_election.id is null or v_election.status <> 'READY' then
    return jsonb_build_object('ok', false, 'error', 'INVALID_TRANSITION', 'current_status', v_election.status);
  end if;

  update elections set status = 'DRAFT' where id = p_election_id;
  perform log_admin_action('ADMIN_REVERTED_TO_DRAFT', 'election', p_election_id, '{}'::jsonb);

  return jsonb_build_object('ok', true);
end;
$$;

revoke all on function admin_revert_to_draft(uuid) from public;
grant execute on function admin_revert_to_draft(uuid) to authenticated;

-- -------------------------------------------------------------------------
-- admin_reopen_election(election_id)
-- VOTING_CLOSED -> VOTING_OPEN. Covers "we closed voting too early and
-- turnout is still low" — students who haven't voted can resume; students
-- who already voted are still blocked by voter_participation as normal.
-- -------------------------------------------------------------------------

create or replace function admin_reopen_election(p_election_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_election elections;
begin
  if not is_admin() then
    return jsonb_build_object('ok', false, 'error', 'NOT_AUTHORIZED');
  end if;

  select * into v_election from elections where id = p_election_id for update;
  if v_election.id is null or v_election.status <> 'VOTING_CLOSED' then
    return jsonb_build_object('ok', false, 'error', 'INVALID_TRANSITION', 'current_status', v_election.status);
  end if;

  update elections set status = 'VOTING_OPEN', ends_at = null where id = p_election_id;
  perform log_admin_action('ADMIN_REOPENED_VOTING', 'election', p_election_id, '{}'::jsonb);

  return jsonb_build_object('ok', true);
end;
$$;

revoke all on function admin_reopen_election(uuid) from public;
grant execute on function admin_reopen_election(uuid) to authenticated;

-- -------------------------------------------------------------------------
-- admin_unpublish_results(election_id)
-- RESULTS_PUBLISHED -> VOTING_CLOSED. Pulls results back out of public
-- view (e.g. a mistake was spotted) without touching any ballot data.
-- -------------------------------------------------------------------------

create or replace function admin_unpublish_results(p_election_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_election elections;
begin
  if not is_admin() then
    return jsonb_build_object('ok', false, 'error', 'NOT_AUTHORIZED');
  end if;

  select * into v_election from elections where id = p_election_id for update;
  if v_election.id is null or v_election.status <> 'RESULTS_PUBLISHED' then
    return jsonb_build_object('ok', false, 'error', 'INVALID_TRANSITION', 'current_status', v_election.status);
  end if;

  update elections set status = 'VOTING_CLOSED', results_published_at = null where id = p_election_id;
  perform log_admin_action('ADMIN_UNPUBLISHED_RESULTS', 'election', p_election_id, '{}'::jsonb);

  return jsonb_build_object('ok', true);
end;
$$;

revoke all on function admin_unpublish_results(uuid) from public;
grant execute on function admin_unpublish_results(uuid) to authenticated;

-- -------------------------------------------------------------------------
-- admin_close_election(election_id)
-- RESULTS_PUBLISHED -> CLOSED. One-way archival: once closed, nothing
-- about the election can change again (no reopening, no unpublishing).
-- Published results remain visible to students via get_public_results()/
-- current_public_election(), which both treat CLOSED as a valid public
-- state — closing only locks the election down, it doesn't hide it.
-- -------------------------------------------------------------------------

create or replace function admin_close_election(p_election_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_election elections;
begin
  if not is_admin() then
    return jsonb_build_object('ok', false, 'error', 'NOT_AUTHORIZED');
  end if;

  select * into v_election from elections where id = p_election_id for update;
  if v_election.id is null or v_election.status <> 'RESULTS_PUBLISHED' then
    return jsonb_build_object('ok', false, 'error', 'INVALID_TRANSITION', 'current_status', v_election.status);
  end if;

  update elections set status = 'CLOSED' where id = p_election_id;
  perform log_admin_action('ADMIN_CLOSED_ELECTION', 'election', p_election_id, '{}'::jsonb);

  return jsonb_build_object('ok', true);
end;
$$;

revoke all on function admin_close_election(uuid) from public;
grant execute on function admin_close_election(uuid) to authenticated;

-- -------------------------------------------------------------------------
-- admin_reset_votes(election_id)
-- TESTING / REHEARSAL TOOL. Wipes all ballots, ballot answers,
-- participation records, and voting sessions for one election so you can
-- run through the flow again from a clean slate. Does NOT touch the
-- election's status, positions, candidates, or the student roster — set
-- the election back to VOTING_OPEN (or DRAFT) yourself afterwards using
-- the lifecycle functions above.
--
-- This is intentionally destructive and irreversible. Consider disabling
-- (revoke execute) before going into a real production election.
-- -------------------------------------------------------------------------

create or replace function admin_reset_votes(p_election_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_ballots_deleted integer;
  v_participation_deleted integer;
  v_sessions_deleted integer;
begin
  if not is_admin() then
    return jsonb_build_object('ok', false, 'error', 'NOT_AUTHORIZED');
  end if;

  delete from ballots where election_id = p_election_id;
  get diagnostics v_ballots_deleted = row_count;

  delete from voter_participation where election_id = p_election_id;
  get diagnostics v_participation_deleted = row_count;

  delete from voting_sessions where election_id = p_election_id;
  get diagnostics v_sessions_deleted = row_count;

  perform log_admin_action('ADMIN_RESET_VOTES', 'election', p_election_id, jsonb_build_object(
    'ballots_deleted', v_ballots_deleted,
    'participation_deleted', v_participation_deleted,
    'sessions_deleted', v_sessions_deleted
  ));

  return jsonb_build_object(
    'ok', true,
    'ballots_deleted', v_ballots_deleted,
    'participation_deleted', v_participation_deleted,
    'sessions_deleted', v_sessions_deleted
  );
end;
$$;

revoke all on function admin_reset_votes(uuid) from public;
grant execute on function admin_reset_votes(uuid) to authenticated;

-- -------------------------------------------------------------------------
-- Plain SQL equivalent, if you'd rather run it by hand in the SQL editor
-- instead of via the admin dashboard. Uncomment and set the election id.
-- -------------------------------------------------------------------------

-- delete from ballots where election_id = 'YOUR-ELECTION-UUID';
-- delete from voter_participation where election_id = 'YOUR-ELECTION-UUID';
-- delete from voting_sessions where election_id = 'YOUR-ELECTION-UUID';
-- update elections set status = 'VOTING_OPEN', ends_at = null, results_published_at = null
--   where id = 'YOUR-ELECTION-UUID';

-- To wipe EVERY election's votes at once during testing (leaves elections/
-- positions/candidates/students intact):
-- truncate ballot_answers, ballots, voter_participation, voting_sessions;
