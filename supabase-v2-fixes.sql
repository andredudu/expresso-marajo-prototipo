-- ============================================================
-- Expresso Manu — Pacote de Correções v2 (Audit Top 5)
-- Idempotente e seguro para rodar no SQL Editor com dados existentes.
-- ============================================================

-- 1. Validador de CPF brasileiro (11 dígitos + dígitos verificadores)
create or replace function public.is_valid_cpf(p_digits text)
returns boolean
language plpgsql
immutable
as $$
declare
  v_sum integer := 0;
  v_rem integer;
  v_i integer;
begin
  if p_digits is null or p_digits !~ '^[0-9]{11}$' then
    return false;
  end if;

  if p_digits ~ '^([0-9])\1{10}$' then
    return false;
  end if;

  for v_i in 1..9 loop
    v_sum := v_sum + substr(p_digits, v_i, 1)::integer * (11 - v_i);
  end loop;
  v_rem := (v_sum * 10) % 11;
  if v_rem = 10 then v_rem := 0; end if;
  if v_rem <> substr(p_digits, 10, 1)::integer then
    return false;
  end if;

  v_sum := 0;
  for v_i in 1..10 loop
    v_sum := v_sum + substr(p_digits, v_i, 1)::integer * (12 - v_i);
  end loop;
  v_rem := (v_sum * 10) % 11;
  if v_rem = 10 then v_rem := 0; end if;
  if v_rem <> substr(p_digits, 11, 1)::integer then
    return false;
  end if;

  return true;
end;
$$;

-- 2. create_public_booking v2:
--    - Bloqueia horários de hoje que já partiram em America/Belem
--    - Exige documento válido (mínimo 6 dígitos; valida CPF de 11 dígitos) para não-operadores
--    - Gratuidade pública entra como 'pendente' (expires_at = null) para conferência do operador
--    - Corrige contagem de lugares com reservas de múltiplos assentos
create or replace function public.create_public_booking(
  p_trip_id text,
  p_trip_date date,
  p_name text,
  p_doc text,
  p_phone text,
  p_companions jsonb,
  p_ticket_type text,
  p_qty integer,
  p_requested_seats text[]
)
returns public.bookings
language plpgsql
security definer
set search_path = public
as $$
declare
  v_trip public.trips;
  v_cfg public.op_config;
  v_is_op boolean := public.is_operator();
  v_today date := (now() at time zone 'America/Belem')::date;
  v_dep timestamptz;
  v_name text := trim(coalesce(p_name, ''));
  v_doc text := trim(coalesce(p_doc, ''));
  v_phone text := trim(coalesce(p_phone, ''));
  v_doc_digits text := regexp_replace(coalesce(p_doc, ''), '[^0-9]', '', 'g');
  v_phone_digits text := regexp_replace(coalesce(p_phone, ''), '[^0-9]', '', 'g');
  v_companions jsonb := coalesce(p_companions, '[]'::jsonb);
  v_paid integer;
  v_free integer;
  v_occupied text[];
  v_pending_count integer;
  v_dup_free boolean;
  v_seats text[] := '{}';
  v_seat text;
  v_scanned integer := 0;
  v_i integer;
  v_code text;
  v_total numeric(10,2);
  v_status text;
  v_expires timestamptz;
  v_row public.bookings;
begin
  if p_qty is null or p_qty < 1 or p_qty > 78 then
    raise exception 'Quantidade inválida';
  end if;

  if p_ticket_type not in ('inteira', 'gratuidade') then
    raise exception 'Tipo de passagem inválido';
  end if;

  if length(v_name) < 2 or length(v_name) > 120 then
    raise exception 'Nome do passageiro inválido (2 a 120 caracteres)';
  end if;

  if length(v_doc) > 24 then
    raise exception 'Documento muito longo (máximo de 24 caracteres)';
  end if;

  if length(v_phone) > 24 then
    raise exception 'Telefone muito longo (máximo de 24 caracteres)';
  end if;

  if not v_is_op then
    if length(v_doc_digits) < 6 then
      raise exception 'Informe um CPF ou RG válido (mínimo 6 números).';
    end if;
    if length(v_doc_digits) = 11 and not public.is_valid_cpf(v_doc_digits) then
      raise exception 'CPF inválido. Confira os números digitados.';
    end if;
  end if;

  if jsonb_typeof(v_companions) <> 'array' then
    raise exception 'Lista de acompanhantes inválida';
  end if;

  if jsonb_array_length(v_companions) > (p_qty - 1) then
    raise exception 'Número de acompanhantes excede a quantidade reservada';
  end if;

  if octet_length(v_companions::text) > 4000 then
    raise exception 'Dados de acompanhantes excedem o limite permitido';
  end if;

  if p_trip_date is null or p_trip_date < v_today then
    raise exception 'Não é possível reservar para uma data que já passou';
  end if;

  if p_trip_date > (v_today + 90) then
    raise exception 'Reservas abertas somente para os próximos 90 dias';
  end if;

  -- Limites anti-abuso para reservas públicas (operador autenticado no + Balcão não sofre trava)
  if not v_is_op and p_qty > 10 then
    raise exception 'Para mais de 10 lugares, fale com o operador no WhatsApp';
  end if;

  if not v_is_op and p_ticket_type = 'gratuidade' and p_qty > 2 then
    raise exception 'Limite de até 2 gratuidades por reserva online';
  end if;

  -- Lock por saída+data para evitar venda dupla simultânea
  perform pg_advisory_xact_lock(hashtext(p_trip_id || ':' || p_trip_date::text));

  select * into v_trip from public.trips where id = p_trip_id and active = true;
  if not found then
    raise exception 'Saída indisponível';
  end if;

  v_dep := ((p_trip_date::text || ' ' || v_trip.departure_time || ':00')::timestamp at time zone 'America/Belem');
  if not v_is_op and v_dep <= now() then
    raise exception 'Este horário já partiu. Escolha uma saída futura.';
  end if;

  select * into v_cfg from public.op_config where id = 1;

  if coalesce(v_cfg.active_days[extract(dow from p_trip_date)::int + 1], true) is not true then
    raise exception 'Não há operação neste dia da semana';
  end if;

  -- Expira reservas pendentes vencidas dessa saída
  update public.bookings
    set status = 'cancelado', updated_at = now()
    where trip_id = p_trip_id
      and trip_date = p_trip_date
      and status = 'pendente'
      and expires_at is not null
      and expires_at <= now();

  -- Anti-abuso de gratuidade duplicada na mesma saída pelo mesmo documento
  if not v_is_op and p_ticket_type = 'gratuidade' and length(v_doc_digits) >= 6 then
    select exists (
      select 1
      from public.bookings b
      where b.trip_id = p_trip_id
        and b.trip_date = p_trip_date
        and b.ticket_type = 'gratuidade'
        and b.status in ('pendente', 'confirmado', 'embarcado')
        and regexp_replace(b.passenger_doc, '[^0-9]', '', 'g') = v_doc_digits
    ) into v_dup_free;

    if v_dup_free then
      raise exception 'Este documento já possui gratuidade ativa nesta saída';
    end if;
  end if;

  -- Anti-DoS: limita reservas pendentes simultâneas na mesma data por documento ou telefone
  if not v_is_op and (length(v_doc_digits) >= 6 or length(v_phone_digits) >= 8) then
    select count(*)::integer into v_pending_count
    from public.bookings b
    where b.trip_date = p_trip_date
      and b.status = 'pendente'
      and (b.expires_at is null or b.expires_at > now())
      and (
        (length(v_doc_digits) >= 6 and regexp_replace(b.passenger_doc, '[^0-9]', '', 'g') = v_doc_digits)
        or (length(v_phone_digits) >= 8 and regexp_replace(b.passenger_phone, '[^0-9]', '', 'g') = v_phone_digits)
      );

    if v_pending_count >= 2 then
      raise exception 'Você já possui reservas pendentes de pagamento para esta data. Conclua ou cancele uma delas antes de criar outra.';
    end if;
  end if;

  select
    coalesce(sum(case when b.ticket_type = 'inteira' then b.qty else 0 end), 0)::integer,
    coalesce(sum(case when b.ticket_type = 'gratuidade' then b.qty else 0 end), 0)::integer
  into v_paid, v_free
  from public.bookings b
  where b.trip_id = p_trip_id
    and b.trip_date = p_trip_date
    and b.status in ('pendente', 'confirmado', 'embarcado');

  select
    coalesce(array_agg(s.seat) filter (where s.seat is not null), '{}'::text[])
  into v_occupied
  from public.bookings b
  cross join lateral unnest(b.seats) as s(seat)
  where b.trip_id = p_trip_id
    and b.trip_date = p_trip_date
    and b.status in ('pendente', 'confirmado', 'embarcado');

  if (v_paid + v_free + p_qty) > 78 then
    raise exception 'Não há vagas suficientes nesta saída';
  end if;

  if p_ticket_type = 'gratuidade' and (v_free + p_qty) > v_cfg.free_quota then
    raise exception 'Cota de gratuidade esgotada nesta saída';
  end if;

  -- Usa assentos escolhidos se válidos (01..78) e livres; completa automaticamente se necessário
  if p_requested_seats is not null then
    foreach v_seat in array p_requested_seats loop
      v_scanned := v_scanned + 1;
      exit when v_scanned > 78 or coalesce(array_length(v_seats, 1), 0) >= p_qty;
      if v_seat ~ '^(0[1-9]|[1-6][0-9]|7[0-8])$'
         and not (v_seat = any(v_occupied))
         and not (v_seat = any(v_seats)) then
        v_seats := array_append(v_seats, v_seat);
      end if;
    end loop;
  end if;

  v_i := 1;
  while (coalesce(array_length(v_seats, 1), 0) < p_qty) and v_i <= 78 loop
    v_seat := lpad(v_i::text, 2, '0');
    if not (v_seat = any(v_occupied)) and not (v_seat = any(v_seats)) then
      v_seats := array_append(v_seats, v_seat);
    end if;
    v_i := v_i + 1;
  end loop;

  v_code := 'EXP-' || replace(v_trip.departure_time, ':', '') || '-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 8));
  v_total := case when p_ticket_type = 'gratuidade' then 0 else p_qty * v_cfg.fare end;
  v_status := case when p_ticket_type = 'gratuidade' and v_is_op then 'confirmado' else 'pendente' end;
  v_expires := case when p_ticket_type = 'gratuidade' then null else now() + interval '15 minutes' end;

  insert into public.bookings (
    code, trip_id, route, route_label, trip_date, departure_time,
    passenger_name, passenger_doc, passenger_phone, companions,
    ticket_type, qty, seats, total, status, expires_at
  ) values (
    v_code,
    v_trip.id,
    v_trip.route,
    case when v_trip.route = 'ida' then 'Icoaraci → Marajó' else 'Marajó → Icoaraci' end,
    p_trip_date,
    v_trip.departure_time,
    v_name,
    coalesce(nullif(v_doc, ''), 'Não informado'),
    coalesce(nullif(v_phone, ''), '—'),
    v_companions,
    p_ticket_type,
    p_qty,
    v_seats,
    v_total,
    v_status,
    v_expires
  )
  returning * into v_row;

  return v_row;
end;
$$;

revoke all on function public.create_public_booking(text, date, text, text, text, jsonb, text, integer, text[]) from public;
grant execute on function public.create_public_booking(text, date, text, text, text, jsonb, text, integer, text[]) to anon, authenticated;

-- 3. Aprovação atômica pelo operador (evita venda dupla em Pix vencido e valida lotação)
create or replace function public.approve_operator_booking(p_booking_id uuid)
returns public.bookings
language plpgsql
security definer
set search_path = public
as $$
declare
  v_row public.bookings;
  v_other_total integer := 0;
  v_other_seats text[] := '{}';
begin
  if not public.is_operator() then
    raise exception 'Sem permissão de operador';
  end if;

  select * into v_row
  from public.bookings
  where id = p_booking_id;

  if not found then
    raise exception 'Reserva não encontrada';
  end if;

  perform pg_advisory_xact_lock(hashtext(v_row.trip_id || ':' || v_row.trip_date::text));

  select * into v_row
  from public.bookings
  where id = p_booking_id;

  if v_row.status in ('cancelado', 'embarcado') then
    raise exception 'Esta reserva não pode mais ser aprovada.';
  end if;

  if v_row.status = 'confirmado' then
    return v_row;
  end if;

  select coalesce(sum(b.qty), 0)::integer
  into v_other_total
  from public.bookings b
  where b.id <> v_row.id
    and b.trip_id = v_row.trip_id
    and b.trip_date = v_row.trip_date
    and (
      b.status in ('confirmado', 'embarcado')
      or (b.status = 'pendente' and (b.expires_at is null or b.expires_at > now()))
    );

  select coalesce(array_agg(s.seat) filter (where s.seat is not null), '{}'::text[])
  into v_other_seats
  from public.bookings b
  cross join lateral unnest(b.seats) as s(seat)
  where b.id <> v_row.id
    and b.trip_id = v_row.trip_id
    and b.trip_date = v_row.trip_date
    and (
      b.status in ('confirmado', 'embarcado')
      or (b.status = 'pendente' and (b.expires_at is null or b.expires_at > now()))
    );

  if (coalesce(v_row.seats, '{}'::text[]) && coalesce(v_other_seats, '{}'::text[]))
     or (v_other_total + v_row.qty) > 78 then
    update public.bookings
      set status = 'cancelado', updated_at = now()
      where id = v_row.id;
    raise exception 'Esta reserva venceu e os assentos já foram ocupados por outro passageiro.';
  end if;

  update public.bookings
    set status = 'confirmado', expires_at = null, updated_at = now()
    where id = v_row.id
    returning * into v_row;

  return v_row;
end;
$$;

revoke all on function public.approve_operator_booking(uuid) from public;
grant execute on function public.approve_operator_booking(uuid) to authenticated;
