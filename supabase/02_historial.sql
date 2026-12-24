-- MT Monitor - historial: curva de balance y ultimas 10 operaciones
create or replace function private.check_secret(p_secret text) returns void
language plpgsql security definer set search_path = '' as $$
declare v_hash text;
begin
  select value into v_hash from private.config where key = 'ingest_secret_sha256';
  if v_hash is null or encode(extensions.digest(coalesce(p_secret, ''), 'sha256'), 'hex') <> v_hash then
    raise exception 'clave secreta incorrecta' using errcode = '28000';
  end if;
end; $$;

create table if not exists public.balance_history (
  account_id text not null references public.accounts(id) on delete cascade,
  deal bigint not null, ts timestamptz not null, balance numeric(18,2) not null,
  kind text not null default 't', primary key (account_id, deal));
create index if not exists balance_history_ts_idx on public.balance_history (account_id, ts);

create table if not exists public.trades (
  account_id text not null references public.accounts(id) on delete cascade,
  deal bigint not null, closed_at timestamptz not null, symbol text, dir int,
  volume numeric(18,2), entry numeric(18,6), exit numeric(18,6), digits int,
  reason text, result numeric(18,2), primary key (account_id, deal));

alter table public.balance_history enable row level security;
alter table public.trades enable row level security;
drop policy if exists "admin lee balance" on public.balance_history;
drop policy if exists "admin lee operaciones" on public.trades;
create policy "admin lee balance" on public.balance_history for select to authenticated using (public.is_admin());
create policy "admin lee operaciones" on public.trades for select to authenticated using (public.is_admin());
revoke insert, update, delete, truncate on public.balance_history, public.trades from anon, authenticated;

create or replace function public.mt_history(p_secret text, p_login bigint, p_server text, p_points jsonb)
returns int language plpgsql security definer set search_path = '' as $$
declare v_id text := p_login::text || '@' || p_server; v_n int;
begin
  perform private.check_secret(p_secret);
  if jsonb_typeof(p_points) <> 'array' or jsonb_array_length(p_points) > 1000 then
    raise exception 'lote no valido' using errcode = '22023';
  end if;
  insert into public.accounts (id, login, server) values (v_id, p_login, p_server) on conflict (id) do nothing;
  insert into public.balance_history (account_id, deal, ts, balance, kind)
  select v_id, (e->>0)::bigint, to_timestamp((e->>1)::bigint), (e->>2)::numeric, coalesce(e->>3, 't')
  from jsonb_array_elements(p_points) e
  on conflict (account_id, deal) do update set ts = excluded.ts, balance = excluded.balance, kind = excluded.kind;
  get diagnostics v_n = row_count;
  return v_n;
end; $$;

create or replace function public.mt_trades(p_secret text, p_login bigint, p_server text, p_trades jsonb)
returns int language plpgsql security definer set search_path = '' as $$
declare v_id text := p_login::text || '@' || p_server; v_n int;
begin
  perform private.check_secret(p_secret);
  if jsonb_typeof(p_trades) <> 'array' or jsonb_array_length(p_trades) > 50 then
    raise exception 'lote no valido' using errcode = '22023';
  end if;
  insert into public.accounts (id, login, server) values (v_id, p_login, p_server) on conflict (id) do nothing;
  delete from public.trades where account_id = v_id;
  insert into public.trades (account_id, deal, closed_at, symbol, dir, volume, entry, exit, digits, reason, result)
  select v_id, (e->>0)::bigint, to_timestamp((e->>1)::bigint), e->>2, (e->>3)::int, (e->>4)::numeric,
         (e->>5)::numeric, (e->>6)::numeric, (e->>7)::int, e->>8, (e->>9)::numeric
  from jsonb_array_elements(p_trades) e
  on conflict (account_id, deal) do nothing;
  get diagnostics v_n = row_count;
  return v_n;
end; $$;

revoke all on function private.check_secret(text) from public, anon, authenticated;
revoke all on function public.mt_history(text, bigint, text, jsonb) from public;
revoke all on function public.mt_trades(text, bigint, text, jsonb) from public;
grant execute on function public.mt_history(text, bigint, text, jsonb) to anon, authenticated;
grant execute on function public.mt_trades(text, bigint, text, jsonb) to anon, authenticated;

select 'Historial listo' as resultado;
