-- TEMPORARY: lets a user who is not a Dino admin add permissions to their own groups.
--
-- The metric editor adds a new metric to every group of its creator and pushes those groups.
-- Since 1794485123992_user_admin_server_side refuses every user_group change from non-admins,
-- that push is refused, and a refused push stops the sync of user_group on the device. This
-- rule takes the push in again until the server-side grant (grant_new_metric_to_creator,
-- with the app no longer pushing the groups of non-admins) has been tested; that migration
-- redefines guard_user_tables and so drops this rule.
--
-- The change is filtered, never refused, so that no push of a non-admin can stop the sync:
-- the stored row is kept, and the only thing taken from the pushed one is the ids it adds
-- to the permission columns, when the caller is a member of the group. Removals, 'all',
-- values that are not uuids, and changes to any other column (name, role, state) are dropped.
-- The row still gets a new updated_at (set_public_user_group_updated_at runs after this
-- trigger), so the next pull brings the server version back over the device's.
--
-- Known limit, accepted while this lasts: a member can give the group a metric or schema
-- they do not see, provided they know its uuid - an id they kept after a revocation, or the
-- parent_id of a metric they see. It cannot take anything away from anybody.

CREATE OR REPLACE FUNCTION public.guard_user_tables()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
  _session jsonb := nullif(current_setting('hasura.user', true), '')::jsonb;
  _uid uuid;
  _exists boolean;
  _old jsonb;
  _new jsonb;
  _out jsonb;
  _col text;
  _added jsonb;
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

  -- Rules 4-7 never match a DELETE, which falls through to the refusal.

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

  -- 7. TEMPORARY. A non-admin updating a group: the stored row, plus the ids the pushed row
  -- adds to the permission columns when the caller is a live member of the group. Anything
  -- else in the push is dropped rather than refused (see the header of this migration).
  IF TG_TABLE_NAME = 'user_group' AND TG_OP = 'UPDATE' AND _uid IS NOT NULL THEN
    _old := to_jsonb(OLD);
    _new := to_jsonb(NEW);
    _out := jsonb_set(_old, '{_rev}', coalesce(_new -> '_rev', 'null'::jsonb));
    IF EXISTS (
      SELECT 1 FROM public.user_data ud
      WHERE ud.user_auth_ref_id = _uid
        AND ud.user_group_ids ? OLD.id::text
        AND NOT ud.disabled AND NOT ud.is_deleted AND NOT ud._deleted
    ) THEN
      FOREACH _col IN ARRAY ARRAY[
        'area_ref_id', 'case_ref_id', 'location_ref_id', 'organization_ref_id',
        'project_ref_id', 'form_status_ref_id', 'groupFormSchemaIds', 'groupReportSchemaIds'
      ] LOOP
        -- The permission views cast every element to uuid: anything else would make their
        -- refresh, and so this update, fail.
        SELECT coalesce(jsonb_agg(DISTINCT e), '[]'::jsonb) INTO _added
        FROM jsonb_array_elements(
          CASE WHEN jsonb_typeof(_new -> _col) = 'array' THEN _new -> _col ELSE '[]'::jsonb END
        ) AS e
        WHERE jsonb_typeof(e) = 'string'
          AND (e #>> '{}') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
          AND NOT coalesce(_old -> _col, '[]'::jsonb) @> jsonb_build_array(e);
        IF _added <> '[]'::jsonb THEN
          _out := jsonb_set(
            _out,
            ARRAY[_col],
            CASE WHEN jsonb_typeof(_old -> _col) = 'array' THEN _old -> _col ELSE '[]'::jsonb END
              || _added
          );
        END IF;
      END LOOP;
    END IF;
    RETURN jsonb_populate_record(OLD, _out);
  END IF;

  -- check_violation: Hasura reports it as constraint-violation and keeps the message, which
  -- the app's sync handles. Other codes, such as insufficient_privilege, come out as an
  -- "unexpected" error that the sync retries forever.
  RAISE EXCEPTION USING
    ERRCODE = '23514',
    MESSAGE = format('only a Dino admin can change %s', TG_TABLE_NAME);
END;
$$;
