-- ============================================================
-- Expresso Manu — Correções finais v3
-- Idempotente e seguro para rodar no SQL Editor com dados existentes
-- (apenas substitui funções; não altera tabelas nem apaga reservas).
-- ============================================================

-- 1. Corrige a contagem de vagas em reservas com vários assentos.
--    Antes: sum(qty) era cruzado com unnest(seats), multiplicando a contagem
--    pelo número de assentos (ex.: 1 reserva de 3 lugares aparecia como 9).
--    Agora: contagens e assentos são agregados em CTEs separadas.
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

revoke all on function public.get_trip_availability(date) from public;
grant execute on function public.get_trip_availability(date) to anon, authenticated;

-- 2. Aprovação pelo operador: além de evitar venda dupla em Pix vencido,
--    reconfere a cota de gratuidade ao liberar uma gratuidade pendente.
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
