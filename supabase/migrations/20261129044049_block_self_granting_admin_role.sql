-- Any signed-in user could insert (their own id, 'admin') into user_roles and become an admin. Only admins may grant or remove the admin role.
drop policy if exists "Users can insert own roles" on public.user_roles;
create policy "Users can insert own roles" on public.user_roles for insert to authenticated
  with check (auth.uid() = user_id and role <> 'admin'::public.app_role);

drop policy if exists "Users can delete own roles" on public.user_roles;
create policy "Users can delete own roles" on public.user_roles for delete to authenticated
  using (auth.uid() = user_id and role <> 'admin'::public.app_role);;
