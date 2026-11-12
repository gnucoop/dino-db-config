DROP FUNCTION IF EXISTS public.create_dino_user(json, text, text, text, jsonb, text);
DROP TRIGGER IF EXISTS guard_user_data ON public.user_data;
DROP TRIGGER IF EXISTS guard_user_group ON public.user_group;
DROP TRIGGER IF EXISTS guard_user_role ON public.user_role;
DROP FUNCTION IF EXISTS public.guard_user_tables();
DROP FUNCTION IF EXISTS public.is_dino_admin(uuid);
DROP TABLE IF EXISTS public.admin_role_name;
