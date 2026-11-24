-- is_dino_admin also checks user_data.disabled, not only auth.users.disabled. The disable_user
-- trigger copies user_data.disabled to auth.users only on UPDATE, so a user_data row inserted
-- already disabled left its login enabled, and the check passed.
--
-- At most one live user_data row per login. Two live rows of the same login in the same group
-- make the permission views emit duplicate rows, so REFRESH ... CONCURRENTLY fails and with it
-- every write to user_data and user_group, for every user. The app also reads only one row as
-- the active user. Deleted rows are left out: accounts deleted before the delete_user trigger
-- (October 2024) kept their login, and a deleted row can sit next to the live one.
--
-- Fails if an instance already has two live rows for one login; find them with
--   SELECT user_auth_ref_id, count(*) FROM public.user_data
--   WHERE user_auth_ref_id IS NOT NULL AND NOT is_deleted GROUP BY 1 HAVING count(*) > 1;
CREATE UNIQUE INDEX IF NOT EXISTS user_data_user_auth_ref_id_live_key
  ON public.user_data (user_auth_ref_id)
  WHERE user_auth_ref_id IS NOT NULL AND NOT is_deleted;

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
      AND NOT ud.disabled AND NOT ud.is_deleted AND NOT ud._deleted
      AND NOT ug.is_deleted AND NOT ug._deleted
      AND NOT ur.is_deleted AND NOT ur._deleted
      AND NOT coalesce((SELECT u.disabled FROM auth.users u WHERE u.id = _auth_id), true)
  );
$$;
