-- Runs after the baseline, in the setup Job.

-- treetracker-api keeps its tables in the schema treetracker.
-- public stays on the search path for uuid_generate_v4 and PostGIS.
CREATE SCHEMA IF NOT EXISTS treetracker;
ALTER DATABASE treetracker SET search_path TO treetracker, public;

-- Test login of the admin panel. treetracker-admin-api checks HMAC-SHA512(password, salt).
CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA public;
BEGIN;
DELETE FROM public.admin_user_role WHERE admin_user_id IN (SELECT id FROM public.admin_user WHERE user_name = :'admin_user');
DELETE FROM public.admin_user WHERE user_name = :'admin_user';
DELETE FROM public.admin_role WHERE role_name = 'Local Super';
WITH s AS (
  SELECT encode(public.gen_random_bytes(16), 'hex') AS salt
), r AS (
  INSERT INTO public.admin_role (role_name, description, policy, active, created_at)
  VALUES ('Local Super', 'local e2e super admin',
    '{"policies":[{"name":"super_permission"},{"name":"list_tree"},{"name":"approve_tree"},{"name":"list_user"},{"name":"manager_user"}]}'::json,
    true, now()) RETURNING id
), u AS (
  INSERT INTO public.admin_user (user_name, password_hash, salt, email, active, enabled, created_at)
  SELECT :'admin_user', encode(public.hmac(:'admin_password'::text, s.salt, 'sha512'), 'hex'), s.salt,
         :'admin_user' || '@greenstand.org', true, true, now()
  FROM s RETURNING id
)
INSERT INTO public.admin_user_role (role_id, admin_user_id, active) SELECT r.id, u.id, true FROM r, u;
COMMIT;
