-- ============================================================
-- Expresso Manu (Icoaraci <-> Marajó) — Schema Supabase + RLS
-- Cole este script no SQL Editor do seu projeto Supabase e clique em Run.
-- ============================================================

-- 1. Configurações globais da operação (linha única id = 1)
create table if not exists public.op_config (
  id integer primary key default 1 check (id = 1),
  fare numeric(10,2) not null default 45.00,
  free_quota integer not null default 6,
  pix_key text not null default 'pix@expressomanu.local',
  pix_receiver_name text not null default 'EXPRESSO MANU',
  pix_city text not null default 'BELEM',
  operator_whatsapp text not null default '',
  active_days boolean[] not null default array[true,true,true,true,true,true,true],
  updated_at timestamptz not null default now()
);

insert into public.op_config (id) values (1)
on conflict (id) do nothing;

-- 2. Horários / saídas cadastradas
create table if not exists public.trips (
  id text primary key,
  route text not null check (route in ('ida', 'volta')),
  departure_time text not null,
  active boolean not null default true,
  created_at timestamptz not null default now()
);

insert into public.trips (id, route, departure_time, active) values
  ('ida-0630', 'ida', '06:30', true),
  ('ida-1000', 'ida', '10:00', true),
  ('ida-1430', 'ida', '14:30', true),
  ('ida-1800', 'ida', '18:00', true),
  ('volta-0730', 'volta', '07:30', true),
  ('volta-1130', 'volta', '11:30', true),
  ('volta-1530', 'volta', '15:30', true),
  ('volta-1900', 'volta', '19:00', true)
on conflict (id) do nothing;

-- 3. Reservas / bilhetes
create table if not exists public.bookings (
  id uuid primary key default gen_random_uuid(),
  code text not null unique,
  trip_id text not null references public.trips(id) on delete restrict,
  route text not null check (route in ('ida', 'volta')),
  route_label text not null,
  trip_date date not null,
  departure_time text not null,
  passenger_name text not null,
  passenger_doc text not null default 'Não informado',
  passenger_phone text not null default '—',
  companions jsonb not null default '[]'::jsonb,
  ticket_type text not null check (ticket_type in ('inteira', 'gratuidade')),
  qty integer not null check (qty >= 1 and qty <= 78),
  seats text[] not null,
  total numeric(10,2) not null default 0,
  status text not null check (status in ('pendente', 'confirmado', 'embarcado', 'cancelado')),
  expires_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index if not exists idx_bookings_date_trip on public.bookings (trip_date, trip_id, status);
create index if not exists idx_bookings_code on public.bookings (code);

-- ============================================================
-- SEGURANÇA (Row Level Security — LGPD)
-- ============================================================
alter table public.op_config enable row level security;
alter table public.trips enable row level security;
alter table public.bookings enable row level security;

-- op_config: público lê; somente operador autenticado altera
drop policy if exists "public_read_config" on public.op_config;
create policy "public_read_config" on public.op_config
  for select using (true);

drop policy if exists "operator_write_config" on public.op_config;
create policy "operator_write_config" on public.op_config
  for all to authenticated using (true) with check (true);

-- trips: público lê; somente operador autenticado cria/edita/remove
drop policy if exists "public_read_trips" on public.trips;
create policy "public_read_trips" on public.trips
  for select using (true);

drop policy if exists "operator_write_trips" on public.trips;
create policy "operator_write_trips" on public.trips
  for all to authenticated using (true) with check (true);

-- bookings: NINGUÉM anônimo pode ler tabela completa (protege CPF/telefone LGPD)
-- Somente operador autenticado lê/edita todas as reservas
drop policy if exists "operator_all_bookings" on public.bookings;
create policy "operator_all_bookings" on public.bookings
  for all to authenticated using (true) with check (true);

-- ============================================================
-- FUNÇÕES SEGURAS (RPC) PARA PASSAGEIROS ANÔNIMOS
-- ============================================================

-- A) Disponibilidade por data (retorna apenas contagens e assentos ocupados, sem dados pessoais)
create or replace function public.get_trip_availability(p_date date)
returns table (
  trip_id text,
  paid_count integer,
  free_count integer,
  occupied_seats text[]
)
language sql
security definer
set search_path = public
as $$
  select
    b.trip_id,
    coalesce(sum(case when b.ticket_type = 'inteira' then b.qty else 0 end), 0)::integer as paid_count,
    coalesce(sum(case when b.ticket_type = 'gratuidade' then b.qty else 0 end), 0)::integer as free_count,
    coalesce(array_agg(s.seat) filter (where s.seat is not null), '{}'::text[]) as occupied_seats
  from public.bookings b
  left join lateral unnest(b.seats) as s(seat) on true
  where b.trip_date = p_date
    and (
      b.status in ('confirmado', 'embarcado')
      or (b.status = 'pendente' and (b.expires_at is null or b.expires_at > now()))
    )
  group by b.trip_id;
$$;

-- B) Criar reserva de forma atômica (impede dois passageiros pegarem a última vaga)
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
  v_paid integer;
  v_free integer;
  v_occupied text[];
  v_seats text[] := '{}';
  v_seat text;
  v_i integer;
  v_code text;
  v_total numeric(10,2);
  v_status text;
  v_expires timestamptz;
  v_row public.bookings;
begin
  if p_qty < 1 or p_qty > 78 then
    raise exception 'Quantidade inválida';
  end if;

  -- Lock por saída+data para evitar venda dupla simultânea
  perform pg_advisory_xact_lock(hashtext(p_trip_id || ':' || p_trip_date::text));

  select * into v_trip from public.trips where id = p_trip_id and active = true;
  if not found then
    raise exception 'Saída indisponível';
  end if;

  select * into v_cfg from public.op_config where id = 1;

  -- Expira reservas pendentes vencidas dessa saída
  update public.bookings
    set status = 'cancelado', updated_at = now()
    where trip_id = p_trip_id
      and trip_date = p_trip_date
      and status = 'pendente'
      and expires_at is not null
      and expires_at <= now();

  select
    coalesce(sum(case when ticket_type = 'inteira' then qty else 0 end), 0)::integer,
    coalesce(sum(case when ticket_type = 'gratuidade' then qty else 0 end), 0)::integer,
    coalesce(array_agg(s.seat) filter (where s.seat is not null), '{}'::text[])
  into v_paid, v_free, v_occupied
  from public.bookings b
  left join lateral unnest(b.seats) as s(seat) on true
  where b.trip_id = p_trip_id
    and b.trip_date = p_trip_date
    and b.status in ('pendente', 'confirmado', 'embarcado');

  if (v_paid + v_free + p_qty) > 78 then
    raise exception 'Não há vagas suficientes nesta saída';
  end if;

  if p_ticket_type = 'gratuidade' and (v_free + p_qty) > v_cfg.free_quota then
    raise exception 'Cota de gratuidade esgotada nesta saída';
  end if;

  -- Usa assentos escolhidos se livres; completa automaticamente se necessário
  if p_requested_seats is not null then
    foreach v_seat in array p_requested_seats loop
      if array_length(v_seats, 1) is null or array_length(v_seats, 1) < p_qty then
        if not (v_seat = any(v_occupied)) and not (v_seat = any(v_seats)) then
          v_seats := array_append(v_seats, v_seat);
        end if;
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

  v_code := 'EXP-' || replace(v_trip.departure_time, ':', '') || '-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 4));
  v_total := case when p_ticket_type = 'gratuidade' then 0 else p_qty * v_cfg.fare end;
  v_status := case when p_ticket_type = 'gratuidade' then 'confirmado' else 'pendente' end;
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
    trim(p_name),
    coalesce(nullif(trim(p_doc), ''), 'Não informado'),
    coalesce(nullif(trim(p_phone), ''), '—'),
    coalesce(p_companions, '[]'::jsonb),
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

-- C) Consulta segura pelo próprio passageiro (por código exato ou CPF)
create or replace function public.lookup_public_booking(p_query text)
returns setof public.bookings
language sql
security definer
set search_path = public
as $$
  select *
  from public.bookings
  where upper(code) = upper(trim(p_query))
     or (
       length(regexp_replace(trim(p_query), '[^0-9]', '', 'g')) >= 6
       and regexp_replace(passenger_doc, '[^0-9]', '', 'g') = regexp_replace(trim(p_query), '[^0-9]', '', 'g')
     )
  order by created_at desc
  limit 5;
$$;

-- D) Cancelamento pelo próprio passageiro (valida regra das 24h no servidor)
create or replace function public.cancel_public_booking(p_code text)
returns public.bookings
language plpgsql
security definer
set search_path = public
as $$
declare
  v_row public.bookings;
  v_dep timestamptz;
begin
  select * into v_row from public.bookings where upper(code) = upper(trim(p_code));
  if not found then
    raise exception 'Reserva não encontrada';
  end if;
  if v_row.status in ('cancelado', 'embarcado') then
    return v_row;
  end if;

  if v_row.status = 'confirmado' then
    v_dep := ((v_row.trip_date::text || ' ' || v_row.departure_time || ':00')::timestamp at time zone 'America/Belem');
    if (v_dep - now()) < interval '24 hours' then
      raise exception 'Cancelamento gratuito permitido somente até 24h antes da saída';
    end if;
  end if;

  update public.bookings
    set status = 'cancelado', updated_at = now()
    where id = v_row.id
    returning * into v_row;

  return v_row;
end;
$$;

grant execute on function public.get_trip_availability(date) to anon, authenticated;
grant execute on function public.create_public_booking(text, date, text, text, text, jsonb, text, integer, text[]) to anon, authenticated;
grant execute on function public.lookup_public_booking(text) to anon, authenticated;
grant execute on function public.cancel_public_booking(text) to anon, authenticated;

-- ============================================================
-- PERMISSÕES DE TABELA (necessárias além das políticas RLS)
-- Sem estes GRANTs o PostgREST responde 401 "permission denied".
-- ============================================================
grant select on public.op_config to anon, authenticated;
grant insert, update, delete on public.op_config to authenticated;

grant select on public.trips to anon, authenticated;
grant insert, update, delete on public.trips to authenticated;

-- Reservas: somente operador autenticado acessa a tabela diretamente.
-- Passageiros usam apenas as funções RPC acima (LGPD).
grant select, insert, update, delete on public.bookings to authenticated;
revoke all on public.bookings from anon;
