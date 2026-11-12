-- Server-side checks for the user administration: only Dino admins may change users,
-- groups and roles, and users are created by an admin-only function instead of the
-- public sign-up.

-- crypt() and gen_salt() for create_dino_user. postinstall.sql creates it too; here it keeps
-- the migration self-contained.
CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- Role names that make a user a Dino admin, mirroring usersConfig.adminRoles in the app
-- configuration. Not tracked in Hasura: only database operators can change it.
-- Deployments with extra admin role names add them here.
CREATE TABLE IF NOT EXISTS public.admin_role_name (
  role_name text PRIMARY KEY
);
INSERT INTO public.admin_role_name (role_name) VALUES ('admin') ON CONFLICT DO NOTHING;

-- True when the auth user has a live user_data row in a live group whose live role is an
-- admin role. "Live" means not deleted and, for the user, not disabled.
CREATE OR REPLACE FUNCTION public.is_dino_admin(_auth_id uuid)
RETURNS boolean
LANGUAGE sql STABLE
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.user_data ud
    CROSS JOIN LATERAL jsonb_array_elements_text(
      CASE WHEN jsonb_typeof(ud.user_group_ids) = 'array'
           THEN ud.user_group_ids ELSE '[]'::jsonb END
    ) AS g(group_id)
    JOIN public.user_group ug ON ug.id::text = g.group_id
    JOIN public.user_role ur ON ur.id = ug.user_role_ref_id
    JOIN public.admin_role_name a ON a.role_name = ur."roleName"
    WHERE ud.user_auth_ref_id = _auth_id
      AND NOT ud.is_deleted AND NOT ud._deleted
      AND NOT ug.is_deleted AND NOT ug._deleted
      AND NOT ur.is_deleted AND NOT ur._deleted
      AND NOT coalesce((SELECT u.disabled FROM auth.users u WHERE u.id = _auth_id), true)
  );
$$;

-- Guard on user_role, user_group and user_data. The first matching rule allows the write;
-- anything else is refused with an error, so that the app's sync reports it instead of
-- believing it saved. Deletes are guarded too: Hasura grants no delete on these tables today
-- and the app only soft-deletes, so only operators and admins may remove rows, should a
-- delete permission ever be added.
CREATE OR REPLACE FUNCTION public.guard_user_tables()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
  _session jsonb := nullif(current_setting('hasura.user', true), '')::jsonb;
  _uid uuid;
  _exists boolean;
BEGIN
  -- 1. No Hasura session: direct SQL, migrations, postinstall, control plane.
  IF _session IS NULL THEN
    RETURN coalesce(NEW, OLD);
  END IF;
  -- 2. Hasura admin secret / console.
  IF _session ->> 'x-hasura-role' = 'admin' THEN
    RETURN coalesce(NEW, OLD);
  END IF;

  _uid := nullif(_session ->> 'x-hasura-user-id', '')::uuid;

  -- 3. Dino admin.
  IF _uid IS NOT NULL AND public.is_dino_admin(_uid) THEN
    RETURN coalesce(NEW, OLD);
  END IF;

  -- Rules 4-6 never match a DELETE, which falls through to the refusal.

  -- An upsert (INSERT ... ON CONFLICT DO UPDATE, as the sync pushes) fires BEFORE INSERT on
  -- the proposed row before the conflict is detected. When the row already exists the
  -- statement becomes an update, which fires BEFORE UPDATE with the stored row as OLD and is
  -- checked there, so the insert half is let through.
  IF TG_OP = 'INSERT' THEN
    EXECUTE format('SELECT EXISTS (SELECT 1 FROM %I.%I WHERE id = $1)', TG_TABLE_SCHEMA, TG_TABLE_NAME)
      INTO _exists USING NEW.id;
    IF _exists THEN
      RETURN NEW;
    END IF;
  END IF;

  -- 4. The sync re-pushing a row it did not change.
  IF TG_OP = 'UPDATE'
     AND (to_jsonb(NEW) - ARRAY['updated_at', '_rev'])
       = (to_jsonb(OLD) - ARRAY['updated_at', '_rev']) THEN
    RETURN NEW;
  END IF;

  IF TG_TABLE_NAME = 'user_data' AND _uid IS NOT NULL THEN
    -- 5. First external sign-in: the caller creates their own row, with no groups.
    IF TG_OP = 'INSERT'
       AND NEW.user_auth_ref_id = _uid
       AND NEW.user_group_ids = '[]'::jsonb
       AND NOT NEW.disabled
       AND NOT NEW.is_deleted
       AND NOT NEW._deleted THEN
      RETURN NEW;
    END IF;
    -- 6. The caller edits their own profile without touching groups, owner or state.
    IF TG_OP = 'UPDATE'
       AND OLD.user_auth_ref_id = _uid
       AND NEW.id = OLD.id
       AND NEW.user_auth_ref_id IS NOT DISTINCT FROM OLD.user_auth_ref_id
       AND NEW.user_group_ids = OLD.user_group_ids
       AND NEW.disabled = OLD.disabled
       AND NEW.is_deleted = OLD.is_deleted
       AND NEW._deleted = OLD._deleted THEN
      RETURN NEW;
    END IF;
  END IF;

  -- check_violation: Hasura reports it as constraint-violation and keeps the message, which
  -- the app's sync handles. Other codes, such as insufficient_privilege, come out as an
  -- "unexpected" error that the sync retries forever.
  RAISE EXCEPTION USING
    ERRCODE = '23514',
    MESSAGE = format('only a Dino admin can change %s', TG_TABLE_NAME);
END;
$$;

DROP TRIGGER IF EXISTS guard_user_role ON public.user_role;
CREATE TRIGGER guard_user_role
  BEFORE INSERT OR UPDATE OR DELETE ON public.user_role
  FOR EACH ROW EXECUTE FUNCTION public.guard_user_tables();

DROP TRIGGER IF EXISTS guard_user_group ON public.user_group;
CREATE TRIGGER guard_user_group
  BEFORE INSERT OR UPDATE OR DELETE ON public.user_group
  FOR EACH ROW EXECUTE FUNCTION public.guard_user_tables();

DROP TRIGGER IF EXISTS guard_user_data ON public.user_data;
CREATE TRIGGER guard_user_data
  BEFORE INSERT OR UPDATE OR DELETE ON public.user_data
  FOR EACH ROW EXECUTE FUNCTION public.guard_user_tables();

-- Creates a Dino user in one transaction: the login (enabled, bcrypt password, as
-- postinstall.sql creates the first admin), its 'user' role and the user_data row with its
-- groups. Exposed by Hasura as the mutation create_dino_user; only Dino admins (or the
-- Hasura admin role) may call it.
CREATE OR REPLACE FUNCTION public.create_dino_user(
  hasura_session json,
  email text,
  password text,
  full_name text,
  user_group_ids jsonb DEFAULT '[]'::jsonb,
  locale text DEFAULT NULL
)
RETURNS SETOF public.user_data
LANGUAGE plpgsql VOLATILE
AS $$
DECLARE
  _caller uuid := nullif(hasura_session ->> 'x-hasura-user-id', '')::uuid;
  _email text := lower(trim(create_dino_user.email));
  _name text := trim(create_dino_user.full_name);
  _groups jsonb := coalesce(create_dino_user.user_group_ids, '[]'::jsonb);
  _locale text := lower(trim(create_dino_user.locale));
  _auth_id uuid;
  _user_data_id uuid;
BEGIN
  IF NOT (hasura_session ->> 'x-hasura-role' = 'admin'
          OR (_caller IS NOT NULL AND public.is_dino_admin(_caller))) THEN
    RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'only a Dino admin can create users';
  END IF;
  IF _email IS NULL OR _email !~ '^[^@\s]+@[^@\s]+$' THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'invalid e-mail';
  END IF;
  IF _name IS NULL OR _name = '' THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'full name required';
  END IF;
  -- Same minimum as AUTH_PASSWORD_MIN_LENGTH in the installers.
  IF length(coalesce(create_dino_user.password, '')) < 9 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'password too short';
  END IF;
  IF jsonb_typeof(_groups) <> 'array' THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'user_group_ids must be an array';
  END IF;
  IF _locale IS NULL OR _locale !~ '^[a-z]{2}$' THEN
    _locale := 'en';
  END IF;
  IF EXISTS (SELECT 1 FROM auth.users u WHERE lower(u.email) = _email) THEN
    RAISE EXCEPTION USING ERRCODE = '23505', MESSAGE = 'e-mail already in use';
  END IF;

  INSERT INTO auth.users (
    email, password_hash, default_role, locale,
    email_verified, phone_number_verified, is_anonymous, disabled,
    metadata, display_name, avatar_url
  ) VALUES (
    _email, crypt(create_dino_user.password, gen_salt('bf', 10)), 'user', _locale,
    true, false, false, false,
    '{}'::jsonb, _name, ''
  )
  RETURNING id INTO _auth_id;

  INSERT INTO auth.user_roles (user_id, role) VALUES (_auth_id, 'user');

  INSERT INTO public.user_data (full_name, email, user_auth_ref_id, user_group_ids)
  VALUES (_name, _email, _auth_id, _groups)
  RETURNING id INTO _user_data_id;

  RETURN QUERY SELECT * FROM public.user_data ud WHERE ud.id = _user_data_id;
END;
$$;
