-- =====================================================================
-- MT Monitor - base de datos (Supabase)
-- Pegar entero en Supabase > SQL Editor > New query y pulsar Run.
-- Se puede ejecutar mas de una vez sin romper nada.
-- =====================================================================

create extension if not exists pgcrypto with schema extensions;

-- Esquema privado: configuracion y lista de usuarios con acceso.
-- Nadie lo puede leer desde la API, solo las funciones de abajo.
create schema if not exists private;
revoke all on schema private from public, anon, authenticated;

create table if not exists private.config (
  key   text primary key,
  value text not null
);

create table if not exists private.admins (
  email text primary key
);

-- ---------------------------------------------------------------------
-- Tablas
-- ---------------------------------------------------------------------

-- Estado actual de cada cuenta (una fila por cuenta, la actualiza el EA)
create table if not exists public.accounts (
  id            text primary key,          -- login@servidor
  login         bigint not null,
  server        text not null,
  company       text,
  currency      text,
  vps           text,
  label         text,                      -- InpNombre del EA
  alias         text,                      -- nombre que pones tu en el dashboard
  connected     boolean,
  algo          boolean,
  eas_loaded    int,
  eas_expected  int,
  balance       numeric(18,2),
  equity        numeric(18,2),
  floating      numeric(18,2),
  positions     int,
  closed_today  numeric(18,2),
  day           date,
  prev_closed   numeric(18,2),
  prev_day      date,
  ea_version    text,
  last_seen     timestamptz not null default now(),
  created_at    timestamptz not null default now()
);

-- Equity cada 5 minutos, ultimos 30 dias (para la mini curva)
create table if not exists public.equity_history (
  account_id text not null references public.accounts(id) on delete cascade,
  ts         timestamptz not null default now(),
  equity     numeric(18,2) not null,
  primary key (account_id, ts)
);

-- Bandeja de novedades (informe de las 8:00)
create table if not exists public.inbox (
  id          bigserial primary key,
  account_id  text not null references public.accounts(id) on delete cascade,
  kind        text not null default 'profit',
  day         date not null,                -- dia (de 08:00 a 08:00) al que se refiere
  amount      numeric(18,2) not null,
  currency    text,
  created_at  timestamptz not null default now(),
  read_at     timestamptz,
  unique (account_id, kind, day)
);

create index if not exists inbox_unread_idx on public.inbox (created_at desc) where read_at is null;

-- ---------------------------------------------------------------------
-- Seguridad: solo los emails de private.admins pueden leer
-- ---------------------------------------------------------------------
create or replace function public.is_admin()
returns boolean
language sql stable security definer set search_path = ''
as $$
  select exists (
    select 1 from private.admins a
    where lower(a.email) = lower(coalesce(auth.jwt() ->> 'email', ''))
  );
$$;

alter table public.accounts       enable row level security;
alter table public.equity_history enable row level security;
alter table public.inbox          enable row level security;

drop policy if exists "admin lee cuentas"   on public.accounts;
drop policy if exists "admin lee historial" on public.equity_history;
drop policy if exists "admin lee bandeja"   on public.inbox;

create policy "admin lee cuentas"   on public.accounts       for select to authenticated using (public.is_admin());
create policy "admin lee historial" on public.equity_history for select to authenticated using (public.is_admin());
create policy "admin lee bandeja"   on public.inbox          for select to authenticated using (public.is_admin());

-- Nadie escribe directamente en las tablas: solo a traves de las funciones
revoke insert, update, delete, truncate on public.accounts, public.equity_history, public.inbox from anon, authenticated;

-- ---------------------------------------------------------------------
-- Entrada de datos desde los EAs (protegida con la clave secreta)
-- ---------------------------------------------------------------------
create or replace function public.mt_report(
  p_secret        text,
  p_login         bigint,
  p_server        text,
  p_company       text,
  p_currency      text,
  p_vps           text,
  p_label         text,
  p_connected     boolean,
  p_algo          boolean,
  p_eas_loaded    int,
  p_eas_expected  int,
  p_balance       numeric,
  p_equity        numeric,
  p_floating      numeric,
  p_positions     int,
  p_closed_today  numeric,
  p_day           date,
  p_prev_closed   numeric,
  p_prev_day      date,
  p_ea_version    text
)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  v_id        text := p_login::text || '@' || p_server;
  v_hash      text;
  v_threshold numeric;
  v_hour      int;
  v_madrid    timestamp := (now() at time zone 'Europe/Madrid');
  v_last      timestamptz;
begin
  select value into v_hash from private.config where key = 'ingest_secret_sha256';
  if v_hash is null
     or encode(extensions.digest(coalesce(p_secret, ''), 'sha256'), 'hex') <> v_hash then
    raise exception 'clave secreta incorrecta' using errcode = '28000';
  end if;

  insert into public.accounts as a (
    id, login, server, company, currency, vps, label,
    connected, algo, eas_loaded, eas_expected,
    balance, equity, floating, positions,
    closed_today, day, prev_closed, prev_day, ea_version, last_seen
  ) values (
    v_id, p_login, p_server, p_company, p_currency, nullif(p_vps, ''), nullif(p_label, ''),
    p_connected, p_algo, p_eas_loaded, p_eas_expected,
    p_balance, p_equity, p_floating, p_positions,
    p_closed_today, p_day, p_prev_closed, p_prev_day, p_ea_version, now()
  )
  on conflict (id) do update set
    company      = excluded.company,
    currency     = excluded.currency,
    vps          = excluded.vps,
    label        = excluded.label,
    connected    = excluded.connected,
    algo         = excluded.algo,
    eas_loaded   = excluded.eas_loaded,
    eas_expected = excluded.eas_expected,
    balance      = excluded.balance,
    equity       = excluded.equity,
    floating     = excluded.floating,
    positions    = excluded.positions,
    closed_today = excluded.closed_today,
    day          = excluded.day,
    prev_closed  = excluded.prev_closed,
    prev_day     = excluded.prev_day,
    ea_version   = excluded.ea_version,
    last_seen    = now();

  -- Historial de equity: un punto cada 5 minutos, se guardan 30 dias
  select max(ts) into v_last from public.equity_history where account_id = v_id;
  if v_last is null or v_last < now() - interval '5 minutes' then
    insert into public.equity_history (account_id, equity) values (v_id, p_equity);
    delete from public.equity_history where account_id = v_id and ts < now() - interval '30 days';
  end if;

  -- Informe de las 8:00: cuentas que cerraron mas del umbral en el dia anterior
  select value::numeric into v_threshold from private.config where key = 'profit_threshold';
  select value::int     into v_hour      from private.config where key = 'day_start_hour';
  v_threshold := coalesce(v_threshold, 500);
  v_hour      := coalesce(v_hour, 8);
  if extract(hour from v_madrid) >= v_hour
     and p_prev_day = (v_madrid::date - 1)
     and p_prev_closed > v_threshold then
    insert into public.inbox (account_id, kind, day, amount, currency)
    values (v_id, 'profit', p_prev_day, p_prev_closed, p_currency)
    on conflict (account_id, kind, day) do nothing;
  end if;
end;
$$;

revoke all on function public.mt_report(text, bigint, text, text, text, text, text, boolean, boolean, int, int,
  numeric, numeric, numeric, int, numeric, date, numeric, date, text) from public;
grant execute on function public.mt_report(text, bigint, text, text, text, text, text, boolean, boolean, int, int,
  numeric, numeric, numeric, int, numeric, date, numeric, date, text) to anon, authenticated;

-- ---------------------------------------------------------------------
-- Acciones del dashboard (solo usuarios con acceso)
-- ---------------------------------------------------------------------
create or replace function public.set_alias(p_id text, p_alias text)
returns void
language plpgsql security definer set search_path = ''
as $$
begin
  if not public.is_admin() then
    raise exception 'no autorizado' using errcode = '42501';
  end if;
  update public.accounts set alias = nullif(btrim(p_alias), '') where id = p_id;
end;
$$;

create or replace function public.mark_read(p_id bigint)
returns void
language plpgsql security definer set search_path = ''
as $$
begin
  if not public.is_admin() then
    raise exception 'no autorizado' using errcode = '42501';
  end if;
  update public.inbox set read_at = now() where id = p_id and read_at is null;
end;
$$;

create or replace function public.mark_all_read()
returns void
language plpgsql security definer set search_path = ''
as $$
begin
  if not public.is_admin() then
    raise exception 'no autorizado' using errcode = '42501';
  end if;
  update public.inbox set read_at = now() where read_at is null;
end;
$$;

-- Borrar una cuenta que ya no usas (y su historial y avisos)
create or replace function public.forget_account(p_id text)
returns void
language plpgsql security definer set search_path = ''
as $$
begin
  if not public.is_admin() then
    raise exception 'no autorizado' using errcode = '42501';
  end if;
  delete from public.accounts where id = p_id;
end;
$$;

revoke all on function public.set_alias(text, text)     from public, anon;
revoke all on function public.mark_read(bigint)         from public, anon;
revoke all on function public.mark_all_read()           from public, anon;
revoke all on function public.forget_account(text)      from public, anon;
grant execute on function public.set_alias(text, text)  to authenticated;
grant execute on function public.mark_read(bigint)      to authenticated;
grant execute on function public.mark_all_read()        to authenticated;
grant execute on function public.forget_account(text)   to authenticated;

-- ---------------------------------------------------------------------
-- Configuracion (rellenar en la parte privada, NO en el repo)
-- ---------------------------------------------------------------------
-- insert into private.config (key, value) values
--   ('ingest_secret_sha256', '<sha256 de la clave secreta de los EAs>'),
--   ('profit_threshold',     '500'),
--   ('day_start_hour',       '8')
-- on conflict (key) do update set value = excluded.value;
--
-- insert into private.admins (email) values ('<tu email>') on conflict do nothing;
