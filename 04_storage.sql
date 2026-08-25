-- =========================================================================
-- Storage: candidate photographs
-- Run after 02_rls.sql (uses is_admin()).
-- =========================================================================

insert into storage.buckets (id, name, public)
values ('candidate-images', 'candidate-images', true)
on conflict (id) do nothing;

-- Public read (candidate photos are meant to be visible on the ballot and
-- in results without authentication).
create policy candidate_images_public_read on storage.objects
  for select using (bucket_id = 'candidate-images');

-- Only admins may upload/replace/remove candidate photos.
create policy candidate_images_admin_write on storage.objects
  for insert with check (bucket_id = 'candidate-images' and is_admin());

create policy candidate_images_admin_update on storage.objects
  for update using (bucket_id = 'candidate-images' and is_admin())
  with check (bucket_id = 'candidate-images' and is_admin());

create policy candidate_images_admin_delete on storage.objects
  for delete using (bucket_id = 'candidate-images' and is_admin());
