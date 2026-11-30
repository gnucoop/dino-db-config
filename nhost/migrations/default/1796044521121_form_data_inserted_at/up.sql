-- When the server received the row. Not the user's creation date: that is created_at, typed in the
-- form, date only. A record collected offline can reach the server days after it was filled in.
--
-- Added without a default first, then the default is set: existing rows stay NULL instead of all
-- getting the time of this migration, which would be a false value. Only the column default sets
-- it: the Hasura insert and update permissions do not list it, so a client cannot write it.
ALTER TABLE public.form_data ADD COLUMN IF NOT EXISTS inserted_at timestamptz;

ALTER TABLE public.form_data ALTER COLUMN inserted_at SET DEFAULT now();

COMMENT ON COLUMN public.form_data.inserted_at IS 'When the server received the row; NULL for rows received before the column existed.';
