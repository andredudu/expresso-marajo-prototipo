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
  id text primary key check (id ~ '^[a-z0-9-]+$'),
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
  code text not null unique check (code ~ '^EXP-[0-9]{4}-[A-Z0-9]{4,12}$'),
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
-- SEGURANÇA (Row Level Security — LGPD + Allowlist de Operadores)
-- ============================================================
alter table public.op_config enable row level security;
alter table public.trips enable row level security;
alter table public.bookings enable row level security;

-- op_config: público lê
drop policy if exists "public_read_config" on public.op_config;
create policy "public_read_config" on public.op_config
  for select using (true);

-- trips: público lê
drop policy if exists "public_read_trips" on public.trips;
create policy "public_read_trips" on public.trips
  for select using (true);

-- Disponibilidade por data (retorna apenas contagens e assentos ocupados, sem dados pessoais)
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
  with active as (
    select b.trip_id, b.ticket_type, b.qty, b.seats
    from public.bookings b
    where b.trip_date = p_date
      and (
        b.status in ('confirmado', 'embarcado')
        or (b.status = 'pendente' and (b.expires_at is null or b.expires_at > now()))
      )
  ),
  counts as (
    select
      trip_id,
      coalesce(sum(case when ticket_type = 'inteira' then qty else 0 end), 0)::integer as paid_count,
      coalesce(sum(case when ticket_type = 'gratuidade' then qty else 0 end), 0)::integer as free_count
    from active
    group by trip_id
  ),
  seats_agg as (
    select
      a.trip_id,
      coalesce(array_agg(distinct s.seat order by s.seat), '{}'::text[]) as occupied_seats
    from active a
    cross join lateral unnest(a.seats) as s(seat)
    group by a.trip_id
  )
  select
    c.trip_id,
    c.paid_count,
    c.free_count,
    coalesce(sa.occupied_seats, '{}'::text[]) as occupied_seats
  from counts c
  left join seats_agg sa on sa.trip_id = c.trip_id;
$$;

-- ============================================================
-- PERMISSÕES DE TABELA (necessárias além das políticas RLS)
-- ============================================================
grant select on public.op_config to anon, authenticated;
grant insert, update, delete on public.op_config to authenticated;

grant select on public.trips to anon, authenticated;
grant insert, update, delete on public.trips to authenticated;

-- Reservas: somente operador da allowlist acessa a tabela diretamente.
-- Passageiros usam apenas as funções RPC abaixo (LGPD).
grant select, insert, update, delete on public.bookings to authenticated;
revoke all on public.bookings from anon;

-- ============================================================
-- Expresso Manu — Blindagem de Segurança (Migração Idempotente)
-- Cole este script no SQL Editor do Supabase e clique em Run.
-- Seguro para rodar em banco já populado (mantém reservas atuais).
-- ============================================================

-- 1. Lista fechada de operadores autorizados (allowlist)
create table if not exists public.operators (
  user_id uuid primary key references auth.users(id) on delete cascade,
  email text,
  created_at timestamptz not null default now()
);

-- Semeia automaticamente o operador já cadastrado
insert into public.operators (user_id, email)
select id, email
from auth.users
where lower(email) = 'andreeduardos709@gmail.com'
on conflict (user_id) do nothing;

alter table public.operators enable row level security;
revoke all on public.operators from anon, authenticated;
grant select on public.operators to authenticated;

drop policy if exists "operator_read_self" on public.operators;
create policy "operator_read_self" on public.operators
  for select to authenticated
  using ((select auth.uid()) = user_id);

-- Função helper segura para verificar se o usuário logado é operador
create or replace function public.is_operator()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1
    from public.operators
    where user_id = (select auth.uid())
  );
$$;

revoke all on function public.is_operator() from public;
grant execute on function public.is_operator() to authenticated;

-- 2. Restringe políticas RLS de escrita/leitura apenas para operadores da allowlist
drop policy if exists "operator_write_config" on public.op_config;
create policy "operator_write_config" on public.op_config
  for all to authenticated
  using (public.is_operator())
  with check (public.is_operator());

drop policy if exists "operator_write_trips" on public.trips;
create policy "operator_write_trips" on public.trips
  for all to authenticated
  using (public.is_operator())
  with check (public.is_operator());

drop policy if exists "operator_all_bookings" on public.bookings;
create policy "operator_all_bookings" on public.bookings
  for all to authenticated
  using (public.is_operator())
  with check (public.is_operator());

-- 3. Restrições de formato seguras (compatíveis com dados existentes)
do $$
begin
  alter table public.trips
    add constraint trips_id_format_chk check (id ~ '^[a-z0-9-]+$');
exception
  when duplicate_object then null;
end $$;

do $$
begin
  alter table public.bookings
    add constraint bookings_code_format_chk check (code ~ '^EXP-[0-9]{4}-[A-Z0-9]{4,12}$');
exception
  when duplicate_object then null;
end $$;

-- 4. Disponibilidade pública (revoga PUBLIC explicitamente)
revoke all on function public.get_trip_availability(date) from public;
grant execute on function public.get_trip_availability(date) to anon, authenticated;

-- 5a. Validador de CPF brasileiro (11 dígitos + dígitos verificadores)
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

-- 5. create_public_booking v2:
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

-- 5b. Aprovação atômica pelo operador (evita venda dupla em Pix vencido e valida lotação)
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
  v_cfg public.op_config;
  v_other_free integer := 0;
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

  -- v3: reconfere a cota de gratuidade no momento da aprovação
  -- (ex.: operador reduziu a cota depois que os pedidos entraram)
  if v_row.ticket_type = 'gratuidade' then
    select * into v_cfg from public.op_config where id = 1;
    select coalesce(sum(b.qty), 0)::integer
    into v_other_free
    from public.bookings b
    where b.id <> v_row.id
      and b.trip_id = v_row.trip_id
      and b.trip_date = v_row.trip_date
      and b.ticket_type = 'gratuidade'
      and (
        b.status in ('confirmado', 'embarcado')
        or (b.status = 'pendente' and (b.expires_at is null or b.expires_at > now()))
      );

    if (coalesce(v_other_free, 0) + v_row.qty) > coalesce(v_cfg.free_quota, 0) then
      raise exception 'Cota de gratuidade já atingida para esta saída.';
    end if;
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

-- 6. Consulta pública LGPD: exige código + últimos 4 dígitos do documento e não expõe telefone/CPF completo
drop function if exists public.lookup_public_booking(text);
drop function if exists public.lookup_public_booking(text, text);

create or replace function public.lookup_public_booking(
  p_code text,
  p_doc_last4 text default ''
)
returns table (
  code text,
  trip_id text,
  route text,
  route_label text,
  trip_date date,
  departure_time text,
  passenger_name text,
  passenger_doc_masked text,
  companion_names text[],
  ticket_type text,
  qty integer,
  seats text[],
  total numeric(10,2),
  status text,
  expires_at timestamptz,
  created_at timestamptz
)
language sql
security definer
set search_path = public
as $$
  select
    b.code,
    b.trip_id,
    b.route,
    b.route_label,
    b.trip_date,
    b.departure_time,
    b.passenger_name,
    case
      when length(regexp_replace(b.passenger_doc, '[^0-9]', '', 'g')) >= 4
        then '•••.' || right(regexp_replace(b.passenger_doc, '[^0-9]', '', 'g'), 4)
      else 'Não informado'
    end as passenger_doc_masked,
    coalesce(
      (
        select array_agg(coalesce(nullif(trim(elem->>'name'), ''), 'Acompanhante'))
        from jsonb_array_elements(coalesce(b.companions, '[]'::jsonb)) as elem
      ),
      '{}'::text[]
    ) as companion_names,
    b.ticket_type,
    b.qty,
    b.seats,
    b.total,
    b.status,
    b.expires_at,
    b.created_at
  from public.bookings b
  where upper(b.code) = upper(trim(coalesce(p_code, '')))
    and (
      length(regexp_replace(b.passenger_doc, '[^0-9]', '', 'g')) < 4
      or (
        length(regexp_replace(coalesce(p_doc_last4, ''), '[^0-9]', '', 'g')) = 4
        and right(regexp_replace(b.passenger_doc, '[^0-9]', '', 'g'), 4)
            = regexp_replace(coalesce(p_doc_last4, ''), '[^0-9]', '', 'g')
      )
    )
  limit 1;
$$;

revoke all on function public.lookup_public_booking(text, text) from public;
grant execute on function public.lookup_public_booking(text, text) to anon, authenticated;

-- 7. Cancelamento público blindado: exige código + últimos 4 dígitos e retorna apenas (code, status)
drop function if exists public.cancel_public_booking(text);
drop function if exists public.cancel_public_booking(text, text);

create or replace function public.cancel_public_booking(
  p_code text,
  p_doc_last4 text default ''
)
returns table (
  code text,
  status text
)
language plpgsql
security definer
set search_path = public
as $$
declare
  v_row public.bookings;
  v_stored_digits text;
  v_input_digits text;
  v_dep timestamptz;
begin
  select * into v_row
  from public.bookings
  where upper(public.bookings.code) = upper(trim(coalesce(p_code, '')));

  if not found then
    raise exception 'Código ou documento não conferem';
  end if;

  v_stored_digits := regexp_replace(coalesce(v_row.passenger_doc, ''), '[^0-9]', '', 'g');
  v_input_digits := regexp_replace(coalesce(p_doc_last4, ''), '[^0-9]', '', 'g');

  if length(v_stored_digits) >= 4 then
    if length(v_input_digits) <> 4 or right(v_stored_digits, 4) <> v_input_digits then
      raise exception 'Código ou documento não conferem';
    end if;
  end if;

  if v_row.status in ('cancelado', 'embarcado') then
    return query select v_row.code, v_row.status;
    return;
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

  return query select v_row.code, v_row.status;
end;
$$;

revoke all on function public.cancel_public_booking(text, text) from public;
grant execute on function public.cancel_public_booking(text, text) to anon, authenticated;
