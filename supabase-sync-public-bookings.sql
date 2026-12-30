-- BarberReminder — synchronisation des réservations publiques vers l'agenda existant
-- À exécuter une seule fois dans Supabase > SQL Editor.
-- Les réservations publiques sont ajoutées à l'agenda JSON du propriétaire.
-- Les réservations déjà présentes ne sont pas modifiées.

create or replace function public.sync_public_booking_to_agenda()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_owner uuid;
  v_timezone text;
  v_shop_name text;
  v_services jsonb;
  v_service_name text;
  v_price numeric;
  v_duration integer;
  v_client_id text;
  v_rdv_id text;
  v_client jsonb;
  v_rdv jsonb;
begin
  if new.source <> 'public' then
    return new;
  end if;

  select s.owner_id, coalesce(s.timezone, 'Europe/Brussels'), s.name
    into v_owner, v_timezone, v_shop_name
  from public.salons s
  where s.id = new.salon_id;

  if v_owner is null then
    raise exception 'Propriétaire du salon introuvable.';
  end if;

  select ss.name, ss.price, ss.duration_minutes
    into v_service_name, v_price, v_duration
  from public.salon_services ss
  where ss.salon_id = new.salon_id and ss.id = new.service_id;

  select coalesce(jsonb_agg(jsonb_build_object('n', name, 'p', price, 'd', duration_minutes)), '[]'::jsonb)
    into v_services
  from public.salon_services
  where salon_id = new.salon_id and active = true;

  v_client_id := 'pubc' || replace(new.id::text, '-', '');
  v_rdv_id := 'pub' || replace(new.id::text, '-', '');

  v_client := jsonb_build_object(
    'id', v_client_id,
    'n', new.customer_name,
    't', new.customer_phone,
    'notes', '',
    'preference', '',
    'vip', false
  );

  v_rdv := jsonb_build_object(
    'id', v_rdv_id,
    'c', v_client_id,
    'date', to_char(new.starts_at at time zone v_timezone, 'YYYY-MM-DD'),
    'time', to_char(new.starts_at at time zone v_timezone, 'HH24:MI'),
    's', coalesce(v_service_name, 'Prestation'),
    'd', coalesce(v_duration, greatest(5, ceil(extract(epoch from (new.ends_at-new.starts_at))/60)::integer)),
    'p', coalesce(v_price, 0),
    'st', case new.status
      when 'confirmed' then 'confirmé'
      when 'cancelled' then 'annulé'
      when 'completed' then 'terminé'
      when 'no_show' then 'absent'
      else 'attente'
    end,
    'paid', false,
    'paidAmount', 0,
    'publicBookingId', new.id::text
  );

  insert into public.barberreminder(user_id, data, updated_at)
  values (
    v_owner,
    jsonb_build_object(
      'shop', jsonb_build_object('n', v_shop_name, 'h', '', 'c', ''),
      'services', v_services,
      'clients', jsonb_build_array(v_client),
      'rdv', jsonb_build_array(v_rdv),
      'blocks', '[]'::jsonb
    ),
    now()
  )
  on conflict (user_id) do update
  set data = jsonb_set(
      jsonb_set(
        coalesce(public.barberreminder.data, '{}'::jsonb),
        '{clients}',
        case
          when exists (
            select 1
            from jsonb_array_elements(
              case when jsonb_typeof(public.barberreminder.data->'clients') = 'array'
                then public.barberreminder.data->'clients' else '[]'::jsonb end
            ) c
            where c->>'id' = v_client_id
          )
          then coalesce(
            case when jsonb_typeof(public.barberreminder.data->'clients') = 'array'
              then public.barberreminder.data->'clients' else '[]'::jsonb end,
            '[]'::jsonb
          )
          else coalesce(
            case when jsonb_typeof(public.barberreminder.data->'clients') = 'array'
              then public.barberreminder.data->'clients' else '[]'::jsonb end,
            '[]'::jsonb
          ) || jsonb_build_array(v_client)
        end,
        true
      ),
      '{rdv}',
      case
        when exists (
          select 1
          from jsonb_array_elements(
            case when jsonb_typeof(public.barberreminder.data->'rdv') = 'array'
              then public.barberreminder.data->'rdv' else '[]'::jsonb end
          ) r
          where r->>'id' = v_rdv_id
        )
        then coalesce(
          case when jsonb_typeof(public.barberreminder.data->'rdv') = 'array'
            then public.barberreminder.data->'rdv' else '[]'::jsonb end,
          '[]'::jsonb
        )
        else coalesce(
          case when jsonb_typeof(public.barberreminder.data->'rdv') = 'array'
            then public.barberreminder.data->'rdv' else '[]'::jsonb end,
          '[]'::jsonb
        ) || jsonb_build_array(v_rdv)
      end,
      true
    ),
    updated_at = now();

  return new;
end;
$$;

drop trigger if exists trg_sync_public_booking_to_agenda on public.salon_bookings;

create trigger trg_sync_public_booking_to_agenda
after insert on public.salon_bookings
for each row
execute function public.sync_public_booking_to_agenda();
