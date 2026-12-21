-- Store passenger payments as arbitrary-precision cents instead of imposing a
-- fixed R5,000 ceiling.
alter table public.trip_passengers
  drop constraint if exists trip_passengers_paid_cents_check;
alter table public.trip_passengers
  alter column paid_cents type numeric using paid_cents::numeric;
alter table public.trip_passengers
  add constraint trip_passengers_paid_cents_check
  check (paid_cents >= 0 and paid_cents = trunc(paid_cents));

-- Store the amount as text in snapshots so JavaScript does not round large values.
create or replace function public.close_trip(p_trip_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare
  t trips%rowtype;
  s association_settings%rowtype;
  v_snapshot jsonb;
begin
  select * into t from trips where id = p_trip_id for update;
  if not found then raise exception 'LIST_NOT_FOUND'; end if;
  if not (is_admin() or (is_active_user() and t.marshal_id = auth.uid())) then
    raise exception 'NOT_ALLOWED';
  end if;
  if t.status = 'closed' then raise exception 'LIST_CLOSED'; end if;
  select * into s from association_settings;

  select jsonb_build_object(
    'version', 1,
    'settings', jsonb_build_object(
      'association_name', s.association_name, 'short_name', s.short_name,
      'street_address', s.street_address, 'town', s.town, 'postal_code', s.postal_code,
      'cell_no', s.cell_no, 'email', s.email, 'registration_no', s.registration_no,
      'chairperson_line', s.chairperson_line, 'secretary_line', s.secretary_line,
      'logo_path', s.logo_path, 'watermark_path', s.watermark_path, 'paper_size', s.paper_size,
      'passenger_limit', s.passenger_limit, 'child_limit', s.child_limit,
      'show_list_reference', s.show_list_reference),
    'committee', coalesce((select jsonb_agg(jsonb_build_object('role_title', c.role_title, 'name', c.name)
                                            order by c.sort_order) from committee_members c), '[]'::jsonb),
    'trip', jsonb_build_object(
      'id', t.id, 'trip_date', t.trip_date, 'marshal_name', t.marshal_name,
      'owner_title', v.owner_title, 'owner_name', v.owner_name, 'registration_no', v.registration_no,
      'driver_name', d.full_name, 'route_name', r.name),
    'passengers', coalesce((select jsonb_agg(jsonb_build_object(
        'full_name', p.full_name, 'from_address', p.from_address,
        'destination_address', p.destination_address, 'next_of_kin_no', p.next_of_kin_no,
        'paid_cents', p.paid_cents::text, 'is_child', p.is_child) order by p.is_child, p.seat_order)
      from trip_passengers p where p.trip_id = t.id), '[]'::jsonb)
  ) into v_snapshot
  from vehicles v, drivers d, routes r
  where v.id = t.vehicle_id and d.id = t.driver_id and r.id = t.route_id;

  perform set_config('app.trip_transition', 'on', true);
  update trips set status = 'closed', closed_at = now(), closed_by = auth.uid(),
                   print_snapshot = v_snapshot
   where id = p_trip_id;
  perform set_config('app.trip_transition', 'off', true);
  perform write_audit(auth.uid(), 'close', 'trips', p_trip_id::text);
end $$;

-- Return aggregate payments as text too, preserving arbitrary precision.
drop function public.dashboard_summary(date, date);
create function public.dashboard_summary(p_from date, p_to date)
returns table (lists_created bigint, lists_closed bigint, drafts_open bigint,
               adult_passengers bigint, children bigint, total_paid_cents text)
language plpgsql stable security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'NOT_ALLOWED'; end if;
  return query
  select (select count(*) from trips t where t.trip_date between p_from and p_to),
         (select count(*) from trips t where t.trip_date between p_from and p_to and t.status = 'closed'),
         (select count(*) from trips t where t.status = 'draft'),
         (select count(*) from trip_passengers p join trips t on t.id = p.trip_id
           where t.trip_date between p_from and p_to and not p.is_child),
         (select count(*) from trip_passengers p join trips t on t.id = p.trip_id
           where t.trip_date between p_from and p_to and p.is_child),
         (select coalesce(sum(p.paid_cents), 0)::text from trip_passengers p join trips t on t.id = p.trip_id
           where t.trip_date between p_from and p_to);
end $$;
revoke execute on function public.dashboard_summary(date, date) from public, anon;
grant execute on function public.dashboard_summary(date, date) to authenticated;
