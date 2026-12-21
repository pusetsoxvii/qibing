alter table public.trips
  add column departure_time time;

drop function public.close_trip(uuid);

create function public.close_trip(p_trip_id uuid, p_departure_time time)
returns void language plpgsql security definer set search_path = public as $$
declare
  t trips%rowtype;
  s association_settings%rowtype;
  v_snapshot jsonb;
begin
  if p_departure_time is null then
    raise exception 'DEPARTURE_TIME_REQUIRED';
  end if;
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
      'id', t.id, 'trip_date', t.trip_date, 'departure_time', to_char(p_departure_time, 'HH24:MI'),
      'marshal_name', t.marshal_name,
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
                   departure_time = p_departure_time, print_snapshot = v_snapshot
   where id = p_trip_id;
  perform set_config('app.trip_transition', 'off', true);
  perform write_audit(auth.uid(), 'close', 'trips', p_trip_id::text);
end $$;

revoke execute on function public.close_trip(uuid, time) from public, anon;
grant execute on function public.close_trip(uuid, time) to authenticated;

create or replace function public.reopen_trip(p_trip_id uuid, p_reason text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'NOT_ALLOWED'; end if;
  if p_reason is null or length(trim(p_reason)) < 5 then raise exception 'REASON_REQUIRED'; end if;
  perform set_config('app.trip_transition', 'on', true);
  update trips set status = 'draft', closed_at = null, closed_by = null,
                   departure_time = null, print_snapshot = null
   where id = p_trip_id and status = 'closed';
  if not found then raise exception 'LIST_NOT_CLOSED'; end if;
  perform set_config('app.trip_transition', 'off', true);
  insert into trip_reopenings (trip_id, reopened_by, reason) values (p_trip_id, auth.uid(), trim(p_reason));
  perform write_audit(auth.uid(), 'reopen', 'trips', p_trip_id::text, null, null, trim(p_reason));
end $$;
