-- =========================================================================
-- RPC / Database Functions
-- Run after 01_schema.sql and 02_rls.sql.
--
-- Voter-facing functions are SECURITY DEFINER: they run with the
-- privileges of the function owner (not the calling anon/authenticated
-- role), so they can read/write `students`, `voting_sessions`,
-- `voter_participation`, `ballots`, and `ballot_answers` even though RLS
-- blocks those tables for normal client roles. This is what lets the
-- database — not the browser — decide the truth described in section 50
-- of the blueprint.
--
-- Grant EXECUTE to anon/authenticated explicitly per function below;
-- nothing is granted by default.
-- =========================================================================

-- -------------------------------------------------------------------------
-- Helper: audit logging
-- -------------------------------------------------------------------------

create or replace function log_admin_action(
  p_action text,
  p_entity_type text,
  p_entity_id uuid,
  p_metadata jsonb default '{}'::jsonb
)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  insert into audit_logs (admin_id, action, entity_type, entity_id, metadata)
  values (auth.uid(), p_action, p_entity_type, p_entity_id, p_metadata);
end;
$$;

-- -------------------------------------------------------------------------
-- Helper: pick "the" election the public portal currently cares about.
-- Prefers an open election; otherwise the most recently concluded one,
-- so the portal can still show a "results released" screen afterwards.
-- -------------------------------------------------------------------------

create or replace function current_public_election()
returns elections
language sql
stable
security definer
set search_path = public
as $$
  select *
  from elections
  where status in ('VOTING_OPEN','VOTING_CLOSED','RESULTS_PUBLISHED','CLOSED')
  order by
    (status = 'VOTING_OPEN') desc,
    coalesce(results_published_at, ends_at, starts_at, created_at) desc
  limit 1;
$$;

-- -------------------------------------------------------------------------
-- get_election_state()
-- Public. Tells the portal what screen to show before/without a student
-- being verified: nothing running, voting open, closed-awaiting-results,
-- or published.
-- -------------------------------------------------------------------------

create or replace function get_election_state()
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_election elections;
begin
  v_election := current_public_election();

  if v_election.id is null then
    return jsonb_build_object('state', 'NO_ELECTION');
  end if;

  return jsonb_build_object(
    'state', v_election.status::text,
    'election_id', v_election.id,
    'name', v_election.name,
    'starts_at', v_election.starts_at,
    'ends_at', v_election.ends_at,
    'results_published_at', v_election.results_published_at
  );
end;
$$;

revoke all on function get_election_state() from public;
grant execute on function get_election_state() to anon, authenticated;

-- -------------------------------------------------------------------------
-- verify_voter(p_index_number)
-- Public. Checks eligibility rules from section 6, and on success issues a
-- short-lived voting session token (section 7). Never returns the full
-- student record or student list — only what the portal needs.
-- -------------------------------------------------------------------------

create or replace function verify_voter(p_index_number text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_student students;
  v_election elections;
  v_participation voter_participation;
  v_session voting_sessions;
  v_index text;
begin
  v_index := trim(p_index_number);

  if v_index is null or v_index = '' then
    return jsonb_build_object('ok', false, 'error', 'INDEX_NUMBER_REQUIRED');
  end if;

  select * into v_student from students where index_number = v_index;

  if v_student.id is null then
    return jsonb_build_object('ok', false, 'error', 'STUDENT_NOT_FOUND');
  end if;

  if not v_student.is_active then
    return jsonb_build_object('ok', false, 'error', 'STUDENT_NOT_ELIGIBLE');
  end if;

  v_election := current_public_election();

  if v_election.id is null then
    return jsonb_build_object('ok', false, 'error', 'NO_ELECTION_AVAILABLE');
  end if;

  if v_election.status = 'VOTING_CLOSED' then
    return jsonb_build_object('ok', false, 'error', 'VOTING_CLOSED', 'election_id', v_election.id);
  end if;

  if v_election.status = 'RESULTS_PUBLISHED' then
    return jsonb_build_object('ok', false, 'error', 'RESULTS_ALREADY_PUBLISHED', 'election_id', v_election.id);
  end if;

  if v_election.status <> 'VOTING_OPEN' then
    return jsonb_build_object('ok', false, 'error', 'VOTING_NOT_OPEN');
  end if;

  select * into v_participation
  from voter_participation
  where election_id = v_election.id and student_id = v_student.id;

  if v_participation.id is not null and v_participation.has_voted then
    return jsonb_build_object('ok', false, 'error', 'ALREADY_VOTED');
  end if;

  -- Invalidate any stale unconsumed sessions for this student+election
  -- before issuing a fresh one.
  delete from voting_sessions
  where election_id = v_election.id
    and student_id = v_student.id
    and consumed_at is null;

  insert into voting_sessions (election_id, student_id)
  values (v_election.id, v_student.id)
  returning * into v_session;

  return jsonb_build_object(
    'ok', true,
    'session_token', v_session.token,
    'expires_at', v_session.expires_at,
    'election_id', v_election.id,
    'election_name', v_election.name,
    'student_display_name', v_student.full_name
  );
end;
$$;

revoke all on function verify_voter(text) from public;
grant execute on function verify_voter(text) to anon, authenticated;

-- -------------------------------------------------------------------------
-- get_active_ballot(p_session_token)
-- Public (token-gated). Loads the positions + candidates for the ballot
-- tied to a valid, unconsumed, unexpired session.
-- -------------------------------------------------------------------------

create or replace function get_active_ballot(p_session_token uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_session voting_sessions;
  v_election elections;
  v_student students;
  v_positions jsonb;
begin
  select * into v_session from voting_sessions where token = p_session_token;

  if v_session.id is null then
    return jsonb_build_object('ok', false, 'error', 'SESSION_INVALID');
  end if;

  if v_session.consumed_at is not null then
    return jsonb_build_object('ok', false, 'error', 'SESSION_ALREADY_USED');
  end if;

  if v_session.expires_at < now() then
    return jsonb_build_object('ok', false, 'error', 'SESSION_EXPIRED');
  end if;

  select * into v_election from elections where id = v_session.election_id;
  select * into v_student from students where id = v_session.student_id;

  if v_election.status <> 'VOTING_OPEN' then
    return jsonb_build_object('ok', false, 'error', 'VOTING_NOT_OPEN');
  end if;

  select coalesce(jsonb_agg(
    jsonb_build_object(
      'id', p.id,
      'name', p.name,
      'description', p.description,
      'display_order', p.display_order,
      'voting_type', p.voting_type,
      'is_required', p.is_required,
      'candidates', (
        select coalesce(jsonb_agg(
          jsonb_build_object(
            'id', c.id,
            'full_name', c.full_name,
            'short_bio', c.short_bio,
            'photo_path', c.photo_path,
            'symbol', c.symbol,
            'display_order', c.display_order
          ) order by c.display_order, c.full_name
        ), '[]'::jsonb)
        from candidates c
        where c.position_id = p.id and c.is_active = true
      )
    ) order by p.display_order, p.name
  ), '[]'::jsonb)
  into v_positions
  from positions p
  where p.election_id = v_election.id;

  return jsonb_build_object(
    'ok', true,
    'election_id', v_election.id,
    'election_name', v_election.name,
    'student_display_name', v_student.full_name,
    'positions', v_positions
  );
end;
$$;

revoke all on function get_active_ballot(uuid) from public;
grant execute on function get_active_ballot(uuid) to anon, authenticated;

-- -------------------------------------------------------------------------
-- submit_ballot(p_session_token, p_answers)
-- Public (token-gated). The single most security-critical function in the
-- system. p_answers shape:
--   [ { "position_id": "...", "candidate_id": "...", "answer": "YES" }, ... ]
-- "answer" is required (YES/NO) for YES_NO positions and must be omitted
-- or null for SINGLE_CHOICE positions.
--
-- Implements the atomic transaction from section 16 and every rule in
-- section 17. On any failure, nothing is written — the function raises
-- (which rolls back the whole implicit transaction) or returns an
-- ok:false result before any write occurs.
-- -------------------------------------------------------------------------

create or replace function submit_ballot(p_session_token uuid, p_answers jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_session voting_sessions;
  v_election elections;
  v_student students;
  v_participation voter_participation;
  v_ballot ballots;
  v_position record;
  v_answer jsonb;
  v_position_id uuid;
  v_candidate_id uuid;
  v_answer_value text;
  v_candidate candidates;
  v_submitted_position_ids uuid[] := '{}';
  v_seen_position_ids uuid[] := '{}';
  v_pid uuid;
begin
  -- Lock the session row first so two concurrent requests with the same
  -- token cannot both proceed.
  select * into v_session from voting_sessions where token = p_session_token for update;

  if v_session.id is null then
    return jsonb_build_object('ok', false, 'error', 'SESSION_INVALID');
  end if;

  if v_session.consumed_at is not null then
    return jsonb_build_object('ok', false, 'error', 'SESSION_ALREADY_USED');
  end if;

  if v_session.expires_at < now() then
    return jsonb_build_object('ok', false, 'error', 'SESSION_EXPIRED');
  end if;

  select * into v_election from elections where id = v_session.election_id for update;

  if v_election.id is null or v_election.status <> 'VOTING_OPEN' then
    return jsonb_build_object('ok', false, 'error', 'VOTING_NOT_OPEN');
  end if;

  select * into v_student from students where id = v_session.student_id;

  if v_student.id is null or not v_student.is_active then
    return jsonb_build_object('ok', false, 'error', 'STUDENT_NOT_ELIGIBLE');
  end if;

  -- Lock (or create) the participation row for this student+election so a
  -- concurrent second attempt via a different session is blocked here too.
  insert into voter_participation (election_id, student_id, has_voted)
  values (v_election.id, v_student.id, false)
  on conflict (election_id, student_id) do nothing;

  select * into v_participation
  from voter_participation
  where election_id = v_election.id and student_id = v_student.id
  for update;

  if v_participation.has_voted then
    return jsonb_build_object('ok', false, 'error', 'ALREADY_VOTED');
  end if;

  if p_answers is null or jsonb_typeof(p_answers) <> 'array' then
    return jsonb_build_object('ok', false, 'error', 'BALLOT_MALFORMED');
  end if;

  -- Validate: no duplicate positions submitted, no unknown positions,
  -- and collect the set of position_ids that were submitted.
  for v_answer in select * from jsonb_array_elements(p_answers)
  loop
    v_position_id := (v_answer->>'position_id')::uuid;

    if v_position_id is null then
      return jsonb_build_object('ok', false, 'error', 'BALLOT_MALFORMED');
    end if;

    if v_position_id = any(v_seen_position_ids) then
      return jsonb_build_object('ok', false, 'error', 'DUPLICATE_POSITION_ANSWER', 'position_id', v_position_id);
    end if;
    v_seen_position_ids := v_seen_position_ids || v_position_id;
  end loop;

  -- Validate every position belonging to this election: required
  -- positions must be present; every submitted position must belong to
  -- this election.
  for v_position in
    select * from positions where election_id = v_election.id
  loop
    if v_position.is_required and not (v_position.id = any(v_seen_position_ids)) then
      return jsonb_build_object(
        'ok', false, 'error', 'REQUIRED_POSITION_MISSING',
        'position_id', v_position.id, 'position_name', v_position.name
      );
    end if;
  end loop;

  for v_pid in select unnest(v_seen_position_ids) loop
    if not exists (select 1 from positions where id = v_pid and election_id = v_election.id) then
      return jsonb_build_object('ok', false, 'error', 'UNKNOWN_POSITION', 'position_id', v_pid);
    end if;
  end loop;

  -- Per-answer validation of candidate/position/type relationships.
  for v_answer in select * from jsonb_array_elements(p_answers)
  loop
    v_position_id := (v_answer->>'position_id')::uuid;
    v_candidate_id := (v_answer->>'candidate_id')::uuid;
    v_answer_value := v_answer->>'answer';

    select * into v_position from positions where id = v_position_id;

    if v_candidate_id is null then
      return jsonb_build_object('ok', false, 'error', 'CANDIDATE_REQUIRED', 'position_id', v_position_id);
    end if;

    select * into v_candidate from candidates where id = v_candidate_id;

    if v_candidate.id is null
       or v_candidate.position_id <> v_position_id
       or v_candidate.election_id <> v_election.id
       or not v_candidate.is_active then
      return jsonb_build_object('ok', false, 'error', 'INVALID_CANDIDATE', 'position_id', v_position_id);
    end if;

    if v_position.voting_type = 'SINGLE_CHOICE' then
      if v_answer_value is not null then
        return jsonb_build_object('ok', false, 'error', 'UNEXPECTED_ANSWER_VALUE', 'position_id', v_position_id);
      end if;
    elsif v_position.voting_type = 'YES_NO' then
      if v_answer_value is null or v_answer_value not in ('YES', 'NO') then
        return jsonb_build_object('ok', false, 'error', 'YES_NO_ANSWER_REQUIRED', 'position_id', v_position_id);
      end if;
    end if;
  end loop;

  -- All validation passed. Write the ballot.
  insert into ballots (election_id) values (v_election.id) returning * into v_ballot;

  for v_answer in select * from jsonb_array_elements(p_answers)
  loop
    insert into ballot_answers (ballot_id, position_id, candidate_id, answer)
    values (
      v_ballot.id,
      (v_answer->>'position_id')::uuid,
      (v_answer->>'candidate_id')::uuid,
      nullif(v_answer->>'answer', '')::yes_no_answer
    );
  end loop;

  update voter_participation
  set has_voted = true, voted_at = now()
  where id = v_participation.id;

  update voting_sessions
  set consumed_at = now()
  where id = v_session.id;

  return jsonb_build_object('ok', true, 'ballot_id', v_ballot.id, 'submitted_at', v_ballot.submitted_at);
exception
  when others then
    -- Any unexpected error rolls back the whole transaction implicitly;
    -- nothing partial is ever left recorded.
    return jsonb_build_object('ok', false, 'error', 'SUBMISSION_FAILED', 'detail', sqlerrm);
end;
$$;

revoke all on function submit_ballot(uuid, jsonb) from public;
grant execute on function submit_ballot(uuid, jsonb) to anon, authenticated;

-- -------------------------------------------------------------------------
-- get_public_results()
-- Public. Only returns data once the election is RESULTS_PUBLISHED.
-- Applies the YES/NO winner rule from section 9.3 (strict majority; a
-- tie, including 0-0, is NOT_ELECTED).
-- -------------------------------------------------------------------------

create or replace function get_public_results()
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_election elections;
  v_results jsonb;
begin
  v_election := current_public_election();

  if v_election.id is null or v_election.status not in ('RESULTS_PUBLISHED', 'CLOSED') then
    return jsonb_build_object('ok', false, 'error', 'RESULTS_NOT_AVAILABLE');
  end if;

  select coalesce(jsonb_agg(
    jsonb_build_object(
      'position_id', p.id,
      'position_name', p.name,
      'voting_type', p.voting_type,
      'candidates', (
        select coalesce(jsonb_agg(
          jsonb_build_object(
            'candidate_id', c.id,
            'full_name', c.full_name,
            'photo_path', c.photo_path,
            'yes_votes', (
              select count(*) from ballot_answers ba
              where ba.candidate_id = c.id and ba.answer = 'YES'
            ),
            'no_votes', (
              select count(*) from ballot_answers ba
              where ba.candidate_id = c.id and ba.answer = 'NO'
            ),
            'votes', (
              select count(*) from ballot_answers ba
              where ba.candidate_id = c.id and p.voting_type = 'SINGLE_CHOICE'
            )
          ) order by c.display_order, c.full_name
        ), '[]'::jsonb)
        from candidates c where c.position_id = p.id
      ),
      'winner_candidate_id', (
        case p.voting_type
          when 'SINGLE_CHOICE' then (
            select ba.candidate_id
            from ballot_answers ba
            where ba.position_id = p.id
            group by ba.candidate_id
            order by count(*) desc
            limit 1
          )
          when 'YES_NO' then (
            select c.id from candidates c
            where c.position_id = p.id
            and (
              select count(*) from ballot_answers ba
              where ba.candidate_id = c.id and ba.answer = 'YES'
            ) > (
              select count(*) from ballot_answers ba
              where ba.candidate_id = c.id and ba.answer = 'NO'
            )
            limit 1
          )
        end
      )
    ) order by p.display_order, p.name
  ), '[]'::jsonb)
  into v_results
  from positions p
  where p.election_id = v_election.id;

  return jsonb_build_object(
    'ok', true,
    'election_id', v_election.id,
    'election_name', v_election.name,
    'results_published_at', v_election.results_published_at,
    'positions', v_results
  );
end;
$$;

revoke all on function get_public_results() from public;
grant execute on function get_public_results() to anon, authenticated;

-- -------------------------------------------------------------------------
-- Admin: election lifecycle transitions
-- Each checks is_admin() itself (defense in depth beyond the RLS grant),
-- validates the transition, and writes an audit log entry.
-- -------------------------------------------------------------------------

create or replace function admin_check_readiness(p_election_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_election elections;
  v_student_count integer;
  v_issues jsonb := '[]'::jsonb;
  v_position record;
  v_candidate_count integer;
begin
  if not is_admin() then
    return jsonb_build_object('ok', false, 'error', 'NOT_AUTHORIZED');
  end if;

  select * into v_election from elections where id = p_election_id;
  if v_election.id is null then
    return jsonb_build_object('ok', false, 'error', 'ELECTION_NOT_FOUND');
  end if;

  select count(*) into v_student_count from students where is_active = true;
  if v_student_count = 0 then
    v_issues := v_issues || jsonb_build_object('issue', 'NO_ELIGIBLE_STUDENTS');
  end if;

  if not exists (select 1 from positions where election_id = p_election_id) then
    v_issues := v_issues || jsonb_build_object('issue', 'NO_POSITIONS_CONFIGURED');
  end if;

  for v_position in select * from positions where election_id = p_election_id
  loop
    select count(*) into v_candidate_count
    from candidates where position_id = v_position.id and is_active = true;

    if v_candidate_count = 0 then
      v_issues := v_issues || jsonb_build_object(
        'issue', 'POSITION_HAS_NO_CANDIDATES', 'position_id', v_position.id, 'position_name', v_position.name
      );
    elsif v_position.voting_type = 'YES_NO' and v_candidate_count <> 1 then
      v_issues := v_issues || jsonb_build_object(
        'issue', 'YES_NO_POSITION_MUST_HAVE_ONE_CANDIDATE',
        'position_id', v_position.id, 'position_name', v_position.name
      );
    elsif v_position.voting_type = 'SINGLE_CHOICE' and v_candidate_count < 2 then
      v_issues := v_issues || jsonb_build_object(
        'issue', 'SINGLE_CHOICE_POSITION_NEEDS_AT_LEAST_TWO_CANDIDATES',
        'position_id', v_position.id, 'position_name', v_position.name
      );
    end if;
  end loop;

  return jsonb_build_object(
    'ok', true,
    'ready', (jsonb_array_length(v_issues) = 0),
    'eligible_student_count', v_student_count,
    'issues', v_issues
  );
end;
$$;

revoke all on function admin_check_readiness(uuid) from public;
grant execute on function admin_check_readiness(uuid) to authenticated;

create or replace function admin_start_election(p_election_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_election elections;
  v_readiness jsonb;
begin
  if not is_admin() then
    return jsonb_build_object('ok', false, 'error', 'NOT_AUTHORIZED');
  end if;

  select * into v_election from elections where id = p_election_id for update;
  if v_election.id is null then
    return jsonb_build_object('ok', false, 'error', 'ELECTION_NOT_FOUND');
  end if;

  if v_election.status not in ('DRAFT', 'READY') then
    return jsonb_build_object('ok', false, 'error', 'INVALID_TRANSITION', 'current_status', v_election.status);
  end if;

  v_readiness := admin_check_readiness(p_election_id);
  if not (v_readiness->>'ready')::boolean then
    return jsonb_build_object('ok', false, 'error', 'NOT_READY', 'readiness', v_readiness);
  end if;

  update elections
  set status = 'VOTING_OPEN', starts_at = coalesce(starts_at, now())
  where id = p_election_id;

  perform log_admin_action('ADMIN_STARTED_ELECTION', 'election', p_election_id, '{}'::jsonb);

  return jsonb_build_object('ok', true);
end;
$$;

revoke all on function admin_start_election(uuid) from public;
grant execute on function admin_start_election(uuid) to authenticated;

create or replace function admin_end_election(p_election_id uuid)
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
  if v_election.id is null then
    return jsonb_build_object('ok', false, 'error', 'ELECTION_NOT_FOUND');
  end if;

  if v_election.status <> 'VOTING_OPEN' then
    return jsonb_build_object('ok', false, 'error', 'INVALID_TRANSITION', 'current_status', v_election.status);
  end if;

  update elections set status = 'VOTING_CLOSED', ends_at = now() where id = p_election_id;

  perform log_admin_action('ADMIN_ENDED_ELECTION', 'election', p_election_id, '{}'::jsonb);

  return jsonb_build_object('ok', true);
end;
$$;

revoke all on function admin_end_election(uuid) from public;
grant execute on function admin_end_election(uuid) to authenticated;

create or replace function admin_publish_results(p_election_id uuid)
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
  if v_election.id is null then
    return jsonb_build_object('ok', false, 'error', 'ELECTION_NOT_FOUND');
  end if;

  if v_election.status <> 'VOTING_CLOSED' then
    return jsonb_build_object('ok', false, 'error', 'INVALID_TRANSITION', 'current_status', v_election.status);
  end if;

  update elections
  set status = 'RESULTS_PUBLISHED', results_published_at = now()
  where id = p_election_id;

  perform log_admin_action('ADMIN_PUBLISHED_RESULTS', 'election', p_election_id, '{}'::jsonb);

  return jsonb_build_object('ok', true);
end;
$$;

revoke all on function admin_publish_results(uuid) from public;
grant execute on function admin_publish_results(uuid) to authenticated;

create or replace function admin_mark_ready(p_election_id uuid)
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
  if v_election.id is null or v_election.status <> 'DRAFT' then
    return jsonb_build_object('ok', false, 'error', 'INVALID_TRANSITION');
  end if;

  update elections set status = 'READY' where id = p_election_id;
  perform log_admin_action('ADMIN_MARKED_ELECTION_READY', 'election', p_election_id, '{}'::jsonb);

  return jsonb_build_object('ok', true);
end;
$$;

revoke all on function admin_mark_ready(uuid) from public;
grant execute on function admin_mark_ready(uuid) to authenticated;

-- -------------------------------------------------------------------------
-- Admin: live / final results (available before publication, unlike
-- get_public_results()). Same shape as get_public_results() but callable
-- any time by an admin.
-- -------------------------------------------------------------------------

create or replace function admin_get_live_results(p_election_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_results jsonb;
begin
  if not is_admin() then
    return jsonb_build_object('ok', false, 'error', 'NOT_AUTHORIZED');
  end if;

  select coalesce(jsonb_agg(
    jsonb_build_object(
      'position_id', p.id,
      'position_name', p.name,
      'voting_type', p.voting_type,
      'candidates', (
        select coalesce(jsonb_agg(
          jsonb_build_object(
            'candidate_id', c.id,
            'full_name', c.full_name,
            'photo_path', c.photo_path,
            'yes_votes', (select count(*) from ballot_answers ba where ba.candidate_id = c.id and ba.answer = 'YES'),
            'no_votes', (select count(*) from ballot_answers ba where ba.candidate_id = c.id and ba.answer = 'NO'),
            'votes', (select count(*) from ballot_answers ba where ba.candidate_id = c.id and p.voting_type = 'SINGLE_CHOICE')
          ) order by c.display_order, c.full_name
        ), '[]'::jsonb)
        from candidates c where c.position_id = p.id
      )
    ) order by p.display_order, p.name
  ), '[]'::jsonb)
  into v_results
  from positions p
  where p.election_id = p_election_id;

  return jsonb_build_object('ok', true, 'positions', v_results);
end;
$$;

revoke all on function admin_get_live_results(uuid) from public;
grant execute on function admin_get_live_results(uuid) to authenticated;

-- -------------------------------------------------------------------------
-- Admin: turnout summary for the dashboard (section 20).
-- -------------------------------------------------------------------------

create or replace function admin_get_turnout(p_election_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_total integer;
  v_voted integer;
begin
  if not is_admin() then
    return jsonb_build_object('ok', false, 'error', 'NOT_AUTHORIZED');
  end if;

  select count(*) into v_total from students where is_active = true;
  select count(*) into v_voted
  from voter_participation
  where election_id = p_election_id and has_voted = true;

  return jsonb_build_object(
    'ok', true,
    'total_eligible', v_total,
    'voted', v_voted,
    'not_voted', greatest(v_total - v_voted, 0),
    'turnout_pct', case when v_total = 0 then 0 else round((v_voted::numeric / v_total) * 100, 2) end
  );
end;
$$;

revoke all on function admin_get_turnout(uuid) from public;
grant execute on function admin_get_turnout(uuid) to authenticated;

-- -------------------------------------------------------------------------
-- Admin: bulk student import (section 21). Upserts by index_number.
-- p_rows shape: [ { "index_number": "20240001", "full_name": "John Doe" }, ... ]
-- Returns counts + any row-level problems so the caller can show a preview
-- summary; validation of shape (missing fields, duplicates within the
-- batch) should already have happened client-side, but is re-checked here
-- since the browser is untrusted.
-- -------------------------------------------------------------------------

create or replace function admin_import_students(p_rows jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_row jsonb;
  v_index text;
  v_name text;
  v_inserted integer := 0;
  v_updated integer := 0;
  v_skipped jsonb := '[]'::jsonb;
  v_existing_id uuid;
begin
  if not is_admin() then
    return jsonb_build_object('ok', false, 'error', 'NOT_AUTHORIZED');
  end if;

  if p_rows is null or jsonb_typeof(p_rows) <> 'array' then
    return jsonb_build_object('ok', false, 'error', 'ROWS_MALFORMED');
  end if;

  for v_row in select * from jsonb_array_elements(p_rows)
  loop
    v_index := trim(v_row->>'index_number');
    v_name := trim(v_row->>'full_name');

    if v_index is null or v_index = '' or v_name is null or v_name = '' then
      v_skipped := v_skipped || jsonb_build_object('row', v_row, 'reason', 'MISSING_FIELD');
      continue;
    end if;

    select id into v_existing_id from students where index_number = v_index;

    if v_existing_id is null then
      insert into students (index_number, full_name) values (v_index, v_name);
      v_inserted := v_inserted + 1;
    else
      update students set full_name = v_name where id = v_existing_id;
      v_updated := v_updated + 1;
    end if;
  end loop;

  perform log_admin_action('ADMIN_IMPORTED_STUDENTS', 'students', null,
    jsonb_build_object('inserted', v_inserted, 'updated', v_updated, 'skipped', jsonb_array_length(v_skipped)));

  return jsonb_build_object(
    'ok', true, 'inserted', v_inserted, 'updated', v_updated, 'skipped', v_skipped
  );
end;
$$;

revoke all on function admin_import_students(jsonb) from public;
grant execute on function admin_import_students(jsonb) to authenticated;

-- -------------------------------------------------------------------------
-- Admin: set student eligibility (disable/enable — section 23).
-- -------------------------------------------------------------------------

create or replace function admin_set_student_active(p_student_id uuid, p_is_active boolean)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  if not is_admin() then
    return jsonb_build_object('ok', false, 'error', 'NOT_AUTHORIZED');
  end if;

  update students set is_active = p_is_active where id = p_student_id;

  perform log_admin_action(
    case when p_is_active then 'ADMIN_ENABLED_STUDENT' else 'ADMIN_DISABLED_STUDENT' end,
    'student', p_student_id, '{}'::jsonb
  );

  return jsonb_build_object('ok', true);
end;
$$;

revoke all on function admin_set_student_active(uuid, boolean) from public;
grant execute on function admin_set_student_active(uuid, boolean) to authenticated;

-- Periodic housekeeping: expired, never-consumed sessions can be purged.
-- Wire this to a scheduled job (pg_cron or an Edge Function on a timer)
-- if desired; it is safe to run any time.
create or replace function purge_expired_sessions()
returns void
language sql
security definer
set search_path = public
as $$
  delete from voting_sessions where expires_at < now() - interval '1 day' and consumed_at is null;
$$;

revoke all on function purge_expired_sessions() from public;
