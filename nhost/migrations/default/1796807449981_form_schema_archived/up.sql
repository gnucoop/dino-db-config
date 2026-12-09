-- Whether the form is archived: kept with its data, but no longer in use. Not the same as is_deleted.
ALTER TABLE public.form_schema ADD COLUMN IF NOT EXISTS archived boolean DEFAULT false NOT NULL;
