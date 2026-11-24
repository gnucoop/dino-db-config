DROP INDEX IF EXISTS public.user_data_user_auth_ref_id_live_key;

-- is_dino_admin as 1794485123992_user_admin_server_side left it: auth.users.disabled only.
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
