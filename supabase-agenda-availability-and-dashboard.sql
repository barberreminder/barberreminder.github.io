-- BarberReminder — disponibilité unifiée agenda manuel + réservations publiques
-- À exécuter UNE FOIS dans Supabase > SQL Editor.
-- Cette migration conserve la fonction get_available_slots existante comme base,
-- puis filtre ses créneaux avec les rendez-vous et les pauses du JSON historique.

do $migration$
declare
  v_current oid;
  v_base oid;
  v_identity text;
  v_arguments text;
  v_result text;
begin
  select p.oid into v_current
  from pg_proc p
  join pg_namespace n on n.oid=p.pronamespace
  where n.nspname='public'
    and p.proname='get_available_slots'
    and p.pronargs=4
    and p.proargnames[1:4]=array['p_slug','p_service_id','p_barber_id','p_date']::text[];

  select p.oid into v_base
  from pg_proc p
  join pg_namespace n on n.oid=p.pronamespace
  where n.nspname='public'
    and p.proname='get_available_slots_base'
    and p.pronargs=4;

  if v_base is null then
    if v_current is null then
      raise exception 'La fonction public.get_available_slots(p_slug, p_service_id, p_barber_id, p_date) est introuvable. Vérifiez que le SQL de réservation publique a bien été installé.';
    end if;
    v_identity := pg_get_function_identity_arguments(v_current);
    execute format('alter function public.get_available_slots(%s) rename to get_available_slots_base',v_identity);
    select p.oid into v_base
    from pg_proc p join pg_namespace n on n.oid=p.pronamespace
    where n.nspname='public' and p.proname='get_available_slots_base' and p.pronargs=4;
  end if;

  v_arguments := pg_get_function_arguments(v_base);
  v_identity := pg_get_function_identity_arguments(v_base);
  v_result := pg_get_function_result(v_base);

  if v_result <> 'jsonb' then
    raise exception 'La fonction de disponibilités renvoie %, alors que cette migration attend jsonb. Aucun remplacement n’a été appliqué.',v_result;
  end if;

  execute format($create$
    create or replace function public.get_available_slots(%s)
    returns jsonb
    language plpgsql
    security definer
    set search_path=public
    as $function$
    declare
      v_base_result jsonb;
      v_filtered jsonb;
      v_agenda jsonb;
      v_timezone text;
      v_owner uuid;
      v_duration integer;
    begin
      v_base_result := public.get_available_slots_base(p_slug,p_service_id,p_barber_id,p_date);
      if v_base_result is null then
        return jsonb_build_object('slots','[]'::jsonb);
      end if;

      select s.owner_id,coalesce(s.timezone,'Europe/Brussels')
        into v_owner,v_timezone
      from public.salons s
      where s.slug=p_slug;

      if v_owner is null then
        return jsonb_build_object('slots','[]'::jsonb);
      end if;

      select coalesce(ss.duration_minutes,30)
        into v_duration
      from public.salon_services ss
      where ss.id=p_service_id and ss.active=true;

      v_duration := greatest(5,coalesce(v_duration,30));

      select coalesce(b.data,'{}'::jsonb)
        into v_agenda
      from public.barberreminder b
      where b.user_id=v_owner;

      v_agenda := coalesce(v_agenda,'{}'::jsonb);

      select coalesce(jsonb_agg(candidate.slot order by parsed.starts_at),'[]'::jsonb)
        into v_filtered
      from jsonb_array_elements(
        case when jsonb_typeof(v_base_result->'slots')='array'
          then v_base_result->'slots' else '[]'::jsonb end
      ) as candidate(slot)
      cross join lateral (
        select coalesce(
          candidate.slot->>'starts_at',
          candidate.slot->>'start_at',
          candidate.slot->>'start_time',
          candidate.slot->>'time',
          case when jsonb_typeof(candidate.slot)='string' then trim(both '"' from candidate.slot::text) end
        ) as starts_at
      ) as parsed
      where parsed.starts_at is not null
        not exists (
          select 1
          from jsonb_array_elements(
            case when jsonb_typeof(v_agenda->'rdv')='array'
              then v_agenda->'rdv' else '[]'::jsonb end
          ) as appointment(item)
          where coalesce(appointment.item->>'date','')=p_date::text
            and coalesce(appointment.item->>'st','') not in ('annulé','absent')
            and (p_date::text||' '||coalesce(appointment.item->>'time','00:00'))::timestamp at time zone v_timezone
                < (parsed.starts_at)::timestamptz + make_interval(mins=>v_duration)
            and (parsed.starts_at)::timestamptz
                < ((p_date::text||' '||coalesce(appointment.item->>'time','00:00'))::timestamp at time zone v_timezone)
                  + make_interval(mins=>greatest(5,coalesce(nullif(appointment.item->>'d','')::integer,30)))
        )
        and not exists (
          select 1
          from jsonb_array_elements(
            case when jsonb_typeof(v_agenda->'blocks')='array'
              then v_agenda->'blocks' else '[]'::jsonb end
          ) as blocked(item)
          where coalesce(blocked.item->>'date','')=p_date::text
            and (p_date::text||' '||coalesce(blocked.item->>'time','00:00'))::timestamp at time zone v_timezone
                < (parsed.starts_at)::timestamptz + make_interval(mins=>v_duration)
            and (parsed.starts_at)::timestamptz
                < ((p_date::text||' '||coalesce(blocked.item->>'time','00:00'))::timestamp at time zone v_timezone)
                  + make_interval(mins=>greatest(5,coalesce(nullif(blocked.item->>'duration','')::integer,30)))
        );

      return jsonb_set(v_base_result,'{slots}',coalesce(v_filtered,'[]'::jsonb),true);
    end;
    $function$;
  $create$,v_arguments);
end;
$migration$;

-- Synchronise aussi le statut d'une réservation publique dans l'agenda historique
-- lorsqu'il est modifié directement dans salon_bookings.
create or replace function public.sync_public_booking_status_to_agenda()
returns trigger
language plpgsql
security definer
set search_path=public
as $$
declare
  v_owner uuid;
  v_status text;
  v_rdv jsonb;
begin
  if new.source <> 'public' or old.status is not distinct from new.status then
    return new;
  end if;

  select owner_id into v_owner
  from public.salons
  where id=new.salon_id;

  if v_owner is null then
    return new;
  end if;

  v_status := case new.status
    when 'confirmed' then 'confirmé'
    when 'cancelled' then 'annulé'
    when 'completed' then 'terminé'
    when 'no_show' then 'absent'
    else 'attente'
  end;

  update public.barberreminder b
  set data=jsonb_set(
    coalesce(b.data,'{}'::jsonb),
    '{rdv}',
    coalesce((
      select jsonb_agg(
        case when item->>'publicBookingId'=new.id::text
          then jsonb_set(item,'{st}',to_jsonb(v_status),true)
          else item
        end
      )
      from jsonb_array_elements(
        case when jsonb_typeof(b.data->'rdv')='array'
          then b.data->'rdv' else '[]'::jsonb end
      ) as rows(item)
    ),'[]'::jsonb),
    true
  ),
  updated_at=now()
  where b.user_id=v_owner;

  return new;
end;
$$;

drop trigger if exists trg_sync_public_booking_status_to_agenda on public.salon_bookings;
create trigger trg_sync_public_booking_status_to_agenda
after update of status on public.salon_bookings
for each row
when (old.status is distinct from new.status)
execute function public.sync_public_booking_status_to_agenda();


-- Synchronise dans l'autre sens : si le barber change le statut d'un rendez-vous
-- public depuis l'agenda BarberReminder, salon_bookings reçoit le même statut.
-- pg_trigger_depth évite une boucle entre les deux déclencheurs.
create or replace function public.sync_agenda_status_to_public_booking()
returns trigger
language plpgsql
security definer
set search_path=public
as $$
declare
  v_item jsonb;
  v_booking_id uuid;
  v_status text;
begin
  if pg_trigger_depth()>1 then
    return new;
  end if;

  for v_item in
    select item
    from jsonb_array_elements(
      case when jsonb_typeof(new.data->'rdv')='array'
        then new.data->'rdv' else '[]'::jsonb end
    ) as rows(item)
    where coalesce(item->>'publicBookingId','')<>''
  loop
    begin
      v_booking_id := (v_item->>'publicBookingId')::uuid;
    exception when invalid_text_representation then
      continue;
    end;

    v_status := case v_item->>'st'
      when 'confirmé' then 'confirmed'
      when 'annulé' then 'cancelled'
      when 'terminé' then 'completed'
      when 'absent' then 'no_show'
      else 'pending'
    end;

    update public.salon_bookings
    set status=v_status
    where id=v_booking_id
      and status is distinct from v_status;
  end loop;

  return new;
end;
$$;

drop trigger if exists trg_sync_agenda_status_to_public_booking on public.barberreminder;
create trigger trg_sync_agenda_status_to_public_booking
after update of data on public.barberreminder
for each row
when (new.data is distinct from old.data)
execute function public.sync_agenda_status_to_public_booking();
