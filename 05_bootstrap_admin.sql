-- =========================================================================
-- Bootstrap: first administrator
--
-- Run this AFTER creating a Supabase Auth user for your first administrator
-- (Supabase Dashboard → Authentication → Users → Add user, or via the
-- Admin API). Copy that user's UUID in below.
--
-- This is the only admin_profiles row you should ever need to insert by
-- hand — every subsequent admin can be added by a SUPER_ADMIN through a
-- future "Settings" screen (or another SQL insert, in the meantime).
-- =========================================================================

insert into admin_profiles (id, full_name, role, is_active)
values (
  'PASTE-THE-AUTH-USER-UUID-HERE',
  'Chief Electoral Officer',
  'SUPER_ADMIN',
  true
)
on conflict (id) do update
  set role = excluded.role, is_active = true;
