-- =========================================================================
-- Student Election Voting System — Core Schema
-- Run this first, in the Supabase SQL editor (or via `supabase db push`).
-- =========================================================================

create extension if not exists "pgcrypto"; -- for gen_random_uuid()

-- -------------------------------------------------------------------------
-- ENUM TYPES
-- -------------------------------------------------------------------------

create type election_status as enum (
  'DRAFT',
  'READY',
  'VOTING_OPEN',
  'VOTING_CLOSED',
  'RESULTS_PUBLISHED',
  'CLOSED'
);
-- CLOSED is a final archival state reached only from RESULTS_PUBLISHED.
-- Every other transition (READY<->DRAFT, VOTING_OPEN<->VOTING_CLOSED,
-- VOTING_CLOSED<->RESULTS_PUBLISHED) can be reversed by an administrator;
-- CLOSED cannot, by design (see admin_close_election in 03_functions.sql).

create type voting_type as enum (
  'SINGLE_CHOICE',
  'YES_NO'
);

create type yes_no_answer as enum ('YES', 'NO');

create type admin_role as enum ('ADMIN', 'SUPER_ADMIN');

-- -------------------------------------------------------------------------
-- ADMIN PROFILES
-- Extends Supabase auth.users with an election-system role.
-- A row must exist here for a Supabase Auth user to be treated as staff.
-- -------------------------------------------------------------------------

create table admin_profiles (
  id          uuid primary key references auth.users(id) on delete cascade,
  full_name   text not null,
  role        admin_role not null default 'ADMIN',
  is_active   boolean not null default true,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);

-- -------------------------------------------------------------------------
-- ELECTIONS
-- -------------------------------------------------------------------------

create table elections (
  id                    uuid primary key default gen_random_uuid(),
  name                  text not null,
  description           text,
  academic_year         text,
  status                election_status not null default 'DRAFT',
  starts_at             timestamptz,
  ends_at               timestamptz,
  results_published_at  timestamptz,
  created_by            uuid references admin_profiles(id),
  created_at            timestamptz not null default now(),
  updated_at            timestamptz not null default now()
);

create index idx_elections_status on elections(status);

-- -------------------------------------------------------------------------
-- STUDENTS
-- Eligibility roster. Not a Supabase Auth identity — students are verified
-- by index number (see 03_functions.sql: verify_voter).
-- -------------------------------------------------------------------------

create table students (
  id             uuid primary key default gen_random_uuid(),
  index_number   text not null,
  full_name      text not null,
  is_active      boolean not null default true,
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now(),
  constraint uq_students_index_number unique (index_number)
);

create index idx_students_active on students(is_active);
create index idx_students_name on students using gin (to_tsvector('simple', full_name));

-- -------------------------------------------------------------------------
-- POSITIONS
-- -------------------------------------------------------------------------

create table positions (
  id             uuid primary key default gen_random_uuid(),
  election_id    uuid not null references elections(id) on delete cascade,
  name           text not null,
  description    text,
  display_order  integer not null default 0,
  voting_type    voting_type not null default 'SINGLE_CHOICE',
  is_required    boolean not null default true,
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now()
);

create index idx_positions_election on positions(election_id);

-- -------------------------------------------------------------------------
-- CANDIDATES
-- -------------------------------------------------------------------------

create table candidates (
  id             uuid primary key default gen_random_uuid(),
  election_id    uuid not null references elections(id) on delete cascade,
  position_id    uuid not null references positions(id) on delete cascade,
  full_name      text not null,
  short_bio      text,
  photo_path     text,           -- path within the candidate-images storage bucket
  symbol         text,
  display_order  integer not null default 0,
  is_active      boolean not null default true,
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now()
);

create index idx_candidates_position on candidates(position_id);
create index idx_candidates_election on candidates(election_id);

-- A YES/NO position must have exactly one candidate. Enforced in application
-- logic / readiness check (section 26 of blueprint) rather than a DB
-- constraint, since the count can only be checked after all rows exist.

-- -------------------------------------------------------------------------
-- VOTER PARTICIPATION
-- Tracks *whether* a student voted — deliberately separate from ballot
-- content so that participation and ballot answers are not directly joined.
-- -------------------------------------------------------------------------

create table voter_participation (
  id           uuid primary key default gen_random_uuid(),
  election_id  uuid not null references elections(id) on delete cascade,
  student_id   uuid not null references students(id) on delete cascade,
  has_voted    boolean not null default false,
  voted_at     timestamptz,
  constraint uq_participation_election_student unique (election_id, student_id)
);

create index idx_participation_election on voter_participation(election_id);
create index idx_participation_voted on voter_participation(election_id, has_voted);

-- -------------------------------------------------------------------------
-- VOTING SESSIONS
-- Short-lived, server-issued tokens that bridge "verified" to "submitted"
-- without ever exposing the student's identity to the browser as a
-- reusable credential. The token itself is the bearer secret.
-- -------------------------------------------------------------------------

create table voting_sessions (
  id            uuid primary key default gen_random_uuid(),
  token         uuid not null default gen_random_uuid(),
  election_id   uuid not null references elections(id) on delete cascade,
  student_id    uuid not null references students(id) on delete cascade,
  created_at    timestamptz not null default now(),
  expires_at    timestamptz not null default (now() + interval '15 minutes'),
  consumed_at   timestamptz,
  constraint uq_voting_sessions_token unique (token)
);

create index idx_voting_sessions_token on voting_sessions(token);
create index idx_voting_sessions_expiry on voting_sessions(expires_at);

-- -------------------------------------------------------------------------
-- BALLOTS  /  BALLOT_ANSWERS
-- Ballots intentionally omit student_id — the link between "who voted" and
-- "what they voted for" only exists transiently inside submit_ballot()'s
-- transaction, via voter_participation, never as a stored foreign key.
-- -------------------------------------------------------------------------

create table ballots (
  id            uuid primary key default gen_random_uuid(),
  election_id   uuid not null references elections(id) on delete cascade,
  submitted_at  timestamptz not null default now()
);

create index idx_ballots_election on ballots(election_id);

create table ballot_answers (
  id            uuid primary key default gen_random_uuid(),
  ballot_id     uuid not null references ballots(id) on delete cascade,
  position_id   uuid not null references positions(id) on delete cascade,
  candidate_id  uuid not null references candidates(id) on delete cascade,
  answer        yes_no_answer, -- NULL for SINGLE_CHOICE, YES/NO for YES_NO positions
  constraint uq_ballot_answers_ballot_position unique (ballot_id, position_id)
);

create index idx_ballot_answers_ballot on ballot_answers(ballot_id);
create index idx_ballot_answers_position on ballot_answers(position_id);
create index idx_ballot_answers_candidate on ballot_answers(candidate_id);

-- -------------------------------------------------------------------------
-- AUDIT LOG
-- -------------------------------------------------------------------------

create table audit_logs (
  id           uuid primary key default gen_random_uuid(),
  admin_id     uuid references admin_profiles(id),
  action       text not null,
  entity_type  text,
  entity_id    uuid,
  metadata     jsonb,
  created_at   timestamptz not null default now()
);

create index idx_audit_logs_created on audit_logs(created_at desc);
create index idx_audit_logs_entity on audit_logs(entity_type, entity_id);

-- -------------------------------------------------------------------------
-- updated_at TRIGGER
-- -------------------------------------------------------------------------

create or replace function set_updated_at()
returns trigger
language plpgsql
as $$
begin
  new.updated_at = now();
  return new;
end;
$$;

create trigger trg_admin_profiles_updated_at before update on admin_profiles
  for each row execute function set_updated_at();
create trigger trg_elections_updated_at before update on elections
  for each row execute function set_updated_at();
create trigger trg_students_updated_at before update on students
  for each row execute function set_updated_at();
create trigger trg_positions_updated_at before update on positions
  for each row execute function set_updated_at();
create trigger trg_candidates_updated_at before update on candidates
  for each row execute function set_updated_at();
