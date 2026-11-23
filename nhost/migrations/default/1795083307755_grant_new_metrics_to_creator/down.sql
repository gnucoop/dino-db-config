DROP TRIGGER IF EXISTS grant_new_project ON public.project;
DROP TRIGGER IF EXISTS grant_new_organization ON public.organization;
DROP TRIGGER IF EXISTS grant_new_location ON public.location;
DROP TRIGGER IF EXISTS grant_new_case ON public."case";
DROP TRIGGER IF EXISTS grant_new_area ON public.area;
DROP TRIGGER IF EXISTS note_new_project ON public.project;
DROP TRIGGER IF EXISTS note_new_organization ON public.organization;
DROP TRIGGER IF EXISTS note_new_location ON public.location;
DROP TRIGGER IF EXISTS note_new_case ON public."case";
DROP TRIGGER IF EXISTS note_new_area ON public.area;
DROP FUNCTION IF EXISTS public.grant_new_metric_to_creator();
DROP FUNCTION IF EXISTS public.note_new_metric();

-- guard_user_tables as 1795083000000_user_group_member_additions left it: without rule 2b,
-- with rule 7.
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
