-- Restores guard_user_tables as 1794485123992_user_admin_server_side left it: non-admins may
-- not change user_group at all.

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
