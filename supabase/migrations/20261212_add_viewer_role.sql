-- Read-only "viewer" role: can read every site's inventory and returns, cannot write or manage users.

alter table public.user_profiles drop constraint if exists user_profiles_role_check;
alter table public.user_profiles
  add constraint user_profiles_role_check check (role in ('admin', 'user', 'viewer'));

-- Read access only. Writes keep using can_access_inventory_site, which viewers do not pass.
create or replace function public.can_view_inventory_site(p_site_type text, p_site_name text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from public.user_profiles profile
    where profile.user_id = (select auth.uid())
      and (
        profile.role in ('admin', 'viewer')
        or (profile.site_type = p_site_type and profile.site_name = p_site_name)
      )
  );
$$;

drop policy if exists assets_select_site on public.assets;
create policy assets_select_site on public.assets
  for select to authenticated
  using (public.can_view_inventory_site(site_type, site_name));

drop policy if exists return_shipments_select_site on public.return_shipments;
create policy return_shipments_select_site on public.return_shipments
  for select to authenticated
  using (public.can_view_inventory_site(from_site_type, from_site_name));

drop policy if exists return_shipment_items_select_site on public.return_shipment_items;
create policy return_shipment_items_select_site on public.return_shipment_items
  for select to authenticated
  using (exists (
    select 1 from public.return_shipments shipment
    where shipment.id = return_shipment_items.shipment_id
      and public.can_view_inventory_site(shipment.from_site_type, shipment.from_site_name)
  ));

-- Keep a viewer's role when auth metadata changes (previously only 'admin' was preserved).
create or replace function public.handle_inventory_user_profile()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  metadata_username text;
begin
  if new.email is null then
    return new;
  end if;

  metadata_username := nullif(trim(new.raw_user_meta_data ->> 'username'), '');

  insert into public.user_profiles (
    user_id,
    email,
    username,
    username_key,
    display_name,
    role
  ) values (
    new.id,
    lower(new.email),
    metadata_username,
    case when metadata_username is null then null else lower(metadata_username) end,
    coalesce(nullif(new.raw_user_meta_data ->> 'display_name', ''), metadata_username, split_part(new.email, '@', 1), ''),
    case when exists (
      select 1 from public.app_admin_emails admin_email
      where admin_email.email = lower(new.email)
    ) then 'admin' else 'user' end
  )
  on conflict (user_id) do update
  set email = excluded.email,
      username = coalesce(excluded.username, public.user_profiles.username),
      username_key = coalesce(excluded.username_key, public.user_profiles.username_key),
      display_name = case
        when excluded.display_name = '' then public.user_profiles.display_name
        else excluded.display_name
      end,
      role = case
        when public.user_profiles.role in ('admin', 'viewer') then public.user_profiles.role
        else excluded.role
      end,
      updated_at = now();
  return new;
end;
$$;
