-- BarberReminder — synchronisation automatique des réservations publiques vers les fiches clients et l'agenda
-- À exécuter dans Supabase > SQL Editor. Remplace la version précédente du trigger.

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
  v_phone_key text;
  v_client_id text;
  v_rdv_id text;
  v_client jsonb;
  v_rdv jsonb;
  v_data jsonb;
  v_clients jsonb;
  v_rdv_array jsonb;
  v_existing_client jsonb;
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

  v_phone_key := regexp_replace(coalesce(new.customer_phone, ''), '[^0-9]', '', 'g');
  -- Sérialise les réservations simultanées du même client pour limiter les doublons.
  perform pg_advisory_xact_lock(hashtextextended(v_owner::text || ':' || v_phone_key, 0));

  select coalesce(data, '{}'::jsonb)
    into v_data
  from public.barberreminder
  where user_id = v_owner
  for update;

  if not found then
    v_data := '{}'::jsonb;
  end if;

  v_clients := case
    when jsonb_typeof(v_data->'clients') = 'array' then v_data->'clients'
    else '[]'::jsonb
  end;

  -- Réutilise la fiche existante si le numéro correspond (espaces, +, tirets ignorés).
  select c
    into v_existing_client
  from jsonb_array_elements(v_clients) as c
  where v_phone_key <> ''
    and regexp_replace(coalesce(c->>'t', ''), '[^0-9]', '', 'g') = v_phone_key
  limit 1;

  if v_existing_client is not null then
    v_client_id := coalesce(v_existing_client->>'id', 'pubc' || replace(new.id::text, '-', ''));
  else
    v_client_id := 'pubc' || replace(new.id::text, '-', '');
  end if;

  v_rdv_id := 'pub' || replace(new.id::text, '-', '');

  if v_existing_client is null then
    v_client := jsonb_build_object(
      'id', v_client_id,
      'n', new.customer_name,
      't', new.customer_phone,
      'notes', '',
      'preference', '',
      'vip', false
    );
  end if;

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

  if not exists (select 1 from public.barberreminder where user_id = v_owner) then
    insert into public.barberreminder(user_id, data, updated_at)
    values (
      v_owner,
      jsonb_build_object(
        'shop', jsonb_build_object('n', v_shop_name, 'h', '', 'c', ''),
        'services', v_services,
        'clients', case when v_existing_client is null then jsonb_build_array(v_client) else v_clients end,
        'rdv', jsonb_build_array(v_rdv),
        'blocks', '[]'::jsonb
      ),
      now()
    );
  else
    v_rdv_array := case
      when jsonb_typeof(v_data->'rdv') = 'array' then v_data->'rdv'
      else '[]'::jsonb
    end;

    update public.barberreminder
    set data = jsonb_set(
      jsonb_set(
        v_data,
        '{clients}',
        case
          when v_existing_client is not null then v_clients
          else v_clients || jsonb_build_array(v_client)
        end,
        true
      ),
      '{rdv}',
      v_rdv_array || jsonb_build_array(v_rdv),
      true
    ),
    updated_at = now()
    where user_id = v_owner;
  end if;

  return new;
end;
$$;

drop trigger if exists trg_sync_public_booking_to_agenda on public.salon_bookings;

create trigger trg_sync_public_booking_to_agenda
after insert on public.salon_bookings
for each row
execute function public.sync_public_booking_to_agenda();
