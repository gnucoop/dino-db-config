-- A metric created by a user, from the metric editor or by an import, is added to that user's
-- groups on the server.
--
-- The metric editor used to do it in the browser, updating every group of the user; since only
-- Dino admins may change user_group (guard_user_tables), that update was refused for everybody
-- else, and the refused change stopped the sync of user_group on that device. Imports did not
-- do it at all. The server now does it for every metric row inserted through a user's session,
-- admin or not, and the app no longer pushes the groups of non-admins.
--
-- Same rule as the app: nothing is added when one of the user's groups already has 'all' for
-- that metric; otherwise the id is appended to every live group of the user that lacks it.
-- Dino admins belong to a group with 'all', so their metrics are not added anywhere. Writes
-- made with the admin secret or without a Hasura session (operators, functions) are left alone.
--
-- Rule 7 of the guard (1795083000000_user_group_member_additions) stays: clients released before
-- this change still push the groups of non-admins, and it keeps those pushes from being refused.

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
  -- 2b. grant_new_metric_to_creator adding a metric just created to its creator's groups. The
  -- flag is transaction-local and raised only around that update: clients cannot set it.
  IF TG_TABLE_NAME = 'user_group' AND TG_OP = 'UPDATE'
     AND current_setting('dino.metric_grant', true) = 'on' THEN
    RETURN NEW;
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

  -- 7. TEMPORARY, until no client older than the server-side grant is left. A non-admin
  -- updating a group: the stored row, plus the ids the pushed row adds to the permission
  -- columns when the caller is a live member of the group. Anything else in the push is
  -- dropped rather than refused, so that no push of a non-admin can stop the sync.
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

-- Granting happens in two steps, so that a push of many new metrics (an import sends up to
-- thousands of rows in one mutation, hence one transaction) updates user_group once rather
-- than once per row: every update of user_group refreshes the permission views, and thousands
-- of refreshes in a row would hold the commit for minutes.
--
-- 1. note_new_metric, a plain AFTER INSERT row trigger, only notes the id of each new metric in
--    a transaction-local setting (dino.new_<column>). It does not touch user_group.
CREATE OR REPLACE FUNCTION public.note_new_metric()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
  _setting text := 'dino.new_' || TG_ARGV[0];
  _session jsonb := nullif(current_setting('hasura.user', true), '')::jsonb;
BEGIN
  IF NEW.is_deleted OR NEW._deleted
     OR _session IS NULL OR _session ->> 'x-hasura-role' = 'admin' THEN
    RETURN NULL;
  END IF;
  PERFORM set_config(
    _setting,
    concat_ws(',', nullif(current_setting(_setting, true), ''), NEW.id::text),
    true);
  RETURN NULL;
END;
$$;

-- 2. grant_new_metric_to_creator, deferred to the commit, adds every id noted for its column
--    to the creator's groups in one update, and clears the list: the calls for the other rows
--    of the same transaction find it empty and do nothing.
CREATE OR REPLACE FUNCTION public.grant_new_metric_to_creator()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
  _column text := TG_ARGV[0];
  _setting text := 'dino.new_' || TG_ARGV[0];
  _ids jsonb;
  _uid uuid;
  _group_ids jsonb;
  _has_all boolean;
BEGIN
  SELECT jsonb_agg(DISTINCT x) INTO _ids
  FROM unnest(string_to_array(nullif(current_setting(_setting, true), ''), ',')) AS x;
  IF _ids IS NULL THEN
    RETURN NULL;
  END IF;
  PERFORM set_config(_setting, '', true);

  _uid := nullif(nullif(current_setting('hasura.user', true), '')::jsonb ->> 'x-hasura-user-id', '')::uuid;
  IF _uid IS NULL THEN
    RETURN NULL;
  END IF;

  SELECT ud.user_group_ids INTO _group_ids
  FROM public.user_data ud
  WHERE ud.user_auth_ref_id = _uid AND NOT ud.is_deleted AND NOT ud._deleted
  LIMIT 1;
  IF _group_ids IS NULL OR jsonb_typeof(_group_ids) <> 'array' THEN
    RETURN NULL;
  END IF;

  EXECUTE format(
    'SELECT EXISTS (SELECT 1 FROM public.user_group ug
       WHERE ug.id::text IN (SELECT jsonb_array_elements_text($1))
         AND NOT ug.is_deleted AND NOT ug._deleted
         AND ug.%I ? ''all'')',
    _column)
    INTO _has_all USING _group_ids;
  IF _has_all THEN
    RETURN NULL;
  END IF;

  PERFORM set_config('dino.metric_grant', 'on', true);
  EXECUTE format(
    'UPDATE public.user_group ug
       SET %1$I = coalesce(ug.%1$I, ''[]''::jsonb) || (
         SELECT jsonb_agg(x) FROM jsonb_array_elements_text($2) AS x
         WHERE NOT coalesce(ug.%1$I, ''[]''::jsonb) ? x)
     WHERE ug.id::text IN (SELECT jsonb_array_elements_text($1))
       AND NOT ug.is_deleted AND NOT ug._deleted
       AND NOT coalesce(ug.%1$I, ''[]''::jsonb) @> $2',
    _column)
    USING _group_ids, _ids;
  PERFORM set_config('dino.metric_grant', 'off', true);

  RETURN NULL;
END;
$$;

-- The grant triggers are constraint triggers deferred to the commit. The sync's insert of a
-- metric checks its update permission against the metric's permission view (area_permissions,
-- case_permissions, ...), so the statement holds that view open; updating user_group from
-- inside it fires the refresh of the same view, which Postgres refuses while it is in use
-- ("cannot REFRESH MATERIALIZED VIEW ... because it is being used by active queries in this
-- session"), failing the insert. At the commit the statement is over and the view is free; the
-- grant is still part of the same transaction, and hasura.user is still set.
--
-- AFTER INSERT fires only for rows actually inserted: the update half of the sync's upsert does
-- not grant anything again.

DROP TRIGGER IF EXISTS note_new_area ON public.area;
CREATE TRIGGER note_new_area
  AFTER INSERT ON public.area
  FOR EACH ROW EXECUTE FUNCTION public.note_new_metric('area_ref_id');
DROP TRIGGER IF EXISTS grant_new_area ON public.area;
CREATE CONSTRAINT TRIGGER grant_new_area
  AFTER INSERT ON public.area
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW EXECUTE FUNCTION public.grant_new_metric_to_creator('area_ref_id');

DROP TRIGGER IF EXISTS note_new_case ON public."case";
CREATE TRIGGER note_new_case
  AFTER INSERT ON public."case"
  FOR EACH ROW EXECUTE FUNCTION public.note_new_metric('case_ref_id');
DROP TRIGGER IF EXISTS grant_new_case ON public."case";
CREATE CONSTRAINT TRIGGER grant_new_case
  AFTER INSERT ON public."case"
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW EXECUTE FUNCTION public.grant_new_metric_to_creator('case_ref_id');

DROP TRIGGER IF EXISTS note_new_location ON public.location;
CREATE TRIGGER note_new_location
  AFTER INSERT ON public.location
  FOR EACH ROW EXECUTE FUNCTION public.note_new_metric('location_ref_id');
DROP TRIGGER IF EXISTS grant_new_location ON public.location;
CREATE CONSTRAINT TRIGGER grant_new_location
  AFTER INSERT ON public.location
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW EXECUTE FUNCTION public.grant_new_metric_to_creator('location_ref_id');

DROP TRIGGER IF EXISTS note_new_organization ON public.organization;
CREATE TRIGGER note_new_organization
  AFTER INSERT ON public.organization
  FOR EACH ROW EXECUTE FUNCTION public.note_new_metric('organization_ref_id');
DROP TRIGGER IF EXISTS grant_new_organization ON public.organization;
CREATE CONSTRAINT TRIGGER grant_new_organization
  AFTER INSERT ON public.organization
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW EXECUTE FUNCTION public.grant_new_metric_to_creator('organization_ref_id');

DROP TRIGGER IF EXISTS note_new_project ON public.project;
CREATE TRIGGER note_new_project
  AFTER INSERT ON public.project
  FOR EACH ROW EXECUTE FUNCTION public.note_new_metric('project_ref_id');
DROP TRIGGER IF EXISTS grant_new_project ON public.project;
CREATE CONSTRAINT TRIGGER grant_new_project
  AFTER INSERT ON public.project
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW EXECUTE FUNCTION public.grant_new_metric_to_creator('project_ref_id');
