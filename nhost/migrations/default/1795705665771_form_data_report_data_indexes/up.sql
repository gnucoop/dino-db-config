-- Indexes on form_data and report_data, which had only their primary key: Postgres does not index
-- foreign-key columns, so every query by schema, area, case, user... scanned the whole table.
--
-- Names and definitions are the ones dino-mcp creates (0002_public_indexes.sql) and must stay so:
-- IF NOT EXISTS matches by name only, so on a DB where dino-mcp already ran these are skipped, and a
-- different name would build a second, identical index.
--
-- Not CONCURRENTLY, since Hasura runs a migration in a transaction: each CREATE holds a write lock
-- on its table while it builds. Apply it when nobody is syncing.
CREATE INDEX IF NOT EXISTS form_data_form_schema_ref_id_idx
  ON public.form_data (form_schema_ref_id) WHERE is_deleted = false;

CREATE INDEX IF NOT EXISTS form_data_updated_at_idx
  ON public.form_data (updated_at DESC, id DESC);

CREATE INDEX IF NOT EXISTS form_data_area_ref_id_idx
  ON public.form_data (area_ref_id) WHERE area_ref_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS form_data_location_ref_id_idx
  ON public.form_data (location_ref_id) WHERE location_ref_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS form_data_organization_ref_id_idx
  ON public.form_data (organization_ref_id) WHERE organization_ref_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS form_data_project_ref_id_idx
  ON public.form_data (project_ref_id) WHERE project_ref_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS form_data_case_ref_id_idx
  ON public.form_data (case_ref_id) WHERE case_ref_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS form_data_form_status_ref_id_idx
  ON public.form_data (form_status_ref_id) WHERE form_status_ref_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS form_data_user_data_ref_id_idx
  ON public.form_data (user_data_ref_id);

CREATE INDEX IF NOT EXISTS report_data_report_schema_ref_id_idx
  ON public.report_data (report_schema_ref_id) WHERE is_deleted = false;
