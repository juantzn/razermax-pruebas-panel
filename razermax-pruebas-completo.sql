-- =====================================================================
-- Razer Max — Supabase (Postgres + Auth + Storage)
-- Pegar TODO este archivo en Supabase > SQL Editor y tocar "Run".
-- Seguridad: las credenciales NUNCA son legibles por anon ni por la app.
-- La app solo ve vistas públicas (stock y películas sin video) y recibe
-- UNA cuenta al gastar un token de anuncio válido, de un solo uso.
-- Películas SOLO por enlace externo https: nunca se guardan ni se
-- transmiten desde Supabase (para no gastar el plan gratis).
-- Portadas: bucket público con límite 512 KB (el panel las comprime).
-- =====================================================================

create extension if not exists pgcrypto with schema extensions;

-- ---------- Tablas ----------
create table if not exists public.services (
  id uuid primary key default gen_random_uuid(),
  name text not null check (char_length(trim(name)) between 1 and 60),
  category text not null default 'General',
  color text not null default '#00bfa5' check (color ~ '^#[0-9a-fA-F]{6}$'),
  cover_url text not null default '' check (cover_url = '' or cover_url like 'https://%'),
  cover_position text not null default '50% 50%' check (cover_position ~ '^[0-9]{1,3}% [0-9]{1,3}%$'),
  accent_color text not null default '#00e676' check (accent_color ~ '^#[0-9a-fA-F]{6}$'),
  icon text not null default 'key',
  active boolean not null default true,
  paused boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

-- v1.7: portadas de servicio (si ya corriste una versión anterior, esto las añade).
alter table public.services add column if not exists cover_url text not null default '';
alter table public.services add column if not exists cover_position text not null default '50% 50%';
alter table public.services add column if not exists accent_color text not null default '#00e676';

create table if not exists public.accounts (
  id uuid primary key default gen_random_uuid(),
  service_id uuid not null references public.services(id) on delete cascade,
  username text not null,
  password text not null,
  expires_on date,
  note text not null default '',
  status text not null default 'available' check (status in ('available','delivered')),
  created_at timestamptz not null default now(),
  delivered_at timestamptz
);
create unique index if not exists accounts_unique
  on public.accounts(service_id, lower(username), password);
create index if not exists accounts_stock on public.accounts(service_id, status);

create table if not exists public.claims (
  id uuid primary key default gen_random_uuid(),
  -- SET NULL: borrar un servicio/cuenta nunca se bloquea ni borra el historial.
  account_id uuid references public.accounts(id) on delete set null,
  service_id uuid references public.services(id) on delete set null,
  device_id text not null,
  created_at timestamptz not null default now()
);
create index if not exists claims_device on public.claims(device_id, service_id);
create index if not exists claims_date on public.claims(created_at);

-- Migración idempotente (proyectos ya creados con FK sin SET NULL):
-- sin esto, borrar un servicio con reclamos fallaba con
-- claims_service_id_fkey / claims_account_id_fkey.
alter table public.claims alter column account_id drop not null;
alter table public.claims alter column service_id drop not null;
alter table public.claims drop constraint if exists claims_account_id_fkey;
alter table public.claims drop constraint if exists claims_service_id_fkey;
alter table public.claims add constraint claims_account_id_fkey
  foreign key (account_id) references public.accounts(id) on delete set null;
alter table public.claims add constraint claims_service_id_fkey
  foreign key (service_id) references public.services(id) on delete set null;

create table if not exists public.movies (
  id uuid primary key default gen_random_uuid(),
  title text not null check (char_length(trim(title)) between 1 and 120),
  genre text not null default '',
  year text not null default '',
  duration text not null default '',
  description text not null default '',
  poster_url text not null default '' check (poster_url = '' or poster_url like 'https://%'),
  poster_path text not null default '',
  video_kind text not null default 'none' check (video_kind in ('none','link')),
  video_url text not null default '' check (video_url = '' or video_url like 'https://%'),
  video_path text not null default '',
  published boolean not null default false,
  publish_at timestamptz,
  views_count int not null default 0,
  trailer_url text not null default '' check (trailer_url = '' or trailer_url like 'https://%'),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.app_settings (
  id int primary key check (id = 1),
  claim_limit int not null default 1 check (claim_limit between 0 and 10),
  ads_enabled boolean not null default true,
  ad_on_claim boolean not null default true,
  ad_before_movie boolean not null default true,
  anti_block boolean not null default true,
  ad_on_open boolean not null default true,
  banner_ads boolean not null default true,
  announcement_text text not null default '',
  announcement_active boolean not null default false,
  low_stock_threshold int not null default 3 check (low_stock_threshold between 0 and 1000),
  daily_limit int not null default 0 check (daily_limit between 0 and 50),
  claim_window boolean not null default false,
  claim_start time not null default '08:00',
  claim_end time not null default '22:00',
  row_ads boolean not null default true,
  updated_at timestamptz not null default now()
);
insert into public.app_settings (id) values (1) on conflict (id) do nothing;

-- v2.0: programar películas, vistas, mensaje a todos y stock bajo.
alter table public.movies add column if not exists publish_at timestamptz;
alter table public.movies add column if not exists views_count int not null default 0;
alter table public.app_settings add column if not exists ad_on_open boolean not null default true;
alter table public.app_settings add column if not exists banner_ads boolean not null default true;
alter table public.app_settings add column if not exists announcement_text text not null default '';
alter table public.app_settings add column if not exists announcement_active boolean not null default false;
alter table public.app_settings add column if not exists low_stock_threshold int not null default 3;
alter table public.services add column if not exists paused boolean not null default false;
alter table public.movies add column if not exists trailer_url text not null default '';
alter table public.app_settings add column if not exists daily_limit int not null default 0;
alter table public.app_settings add column if not exists claim_window boolean not null default false;
alter table public.app_settings add column if not exists claim_start time not null default '08:00';
alter table public.app_settings add column if not exists claim_end time not null default '22:00';
alter table public.app_settings add column if not exists row_ads boolean not null default true;

create table if not exists public.app_admins (
  user_id uuid primary key,
  email text not null default '',
  created_at timestamptz not null default now()
);

-- ---------- ¿Es Jose (admin)? ----------
create or replace function public.is_admin()
returns boolean
language sql stable security definer set search_path = public
as $$
  select exists (select 1 from public.app_admins a where a.user_id = auth.uid());
$$;
revoke all on function public.is_admin() from public;
grant execute on function public.is_admin() to authenticated;

create table if not exists public.account_reports (
  id uuid primary key default gen_random_uuid(),
  service_id uuid references public.services(id) on delete set null,
  username text not null default '',
  reason text not null default 'No funciona',
  device_id text not null default '',
  created_at timestamptz not null default now()
);
alter table public.account_reports enable row level security;
revoke all on public.account_reports from anon, authenticated;
grant select, delete on public.account_reports to authenticated;
drop policy if exists reports_admin on public.account_reports;
create policy reports_admin on public.account_reports
  for select to authenticated using (public.is_admin());
drop policy if exists reports_admin_delete on public.account_reports;
create policy reports_admin_delete on public.account_reports
  for delete to authenticated using (public.is_admin());

create index if not exists account_reports_device_time
  on public.account_reports (device_id, created_at);

create or replace function public.report_account(
  p_service_id uuid, p_username text, p_reason text, p_device_id text)
returns jsonb
language plpgsql security definer set search_path = public
as $$
begin
  if p_device_id is null or char_length(trim(p_device_id)) < 8 then
    return jsonb_build_object('ok', false, 'code', 'bad_device',
      'error', 'Dispositivo no válido.');
  end if;
  -- Freno anti-abuso: máximo 5 reportes por hora y dispositivo.
  if (select count(*) from public.account_reports
       where device_id = left(p_device_id, 80)
         and created_at > now() - interval '1 hour') >= 5 then
    return jsonb_build_object('ok', false, 'code', 'rate_limited',
      'error', 'Ya enviaste varios reportes. Espera un rato.');
  end if;
  insert into public.account_reports (service_id, username, reason, device_id)
  values (p_service_id, left(coalesce(p_username,''), 120),
          left(coalesce(nullif(trim(p_reason),''),'No funciona'), 140),
          left(coalesce(p_device_id,''), 80));
  return jsonb_build_object('ok', true);
end;
$$;
revoke all on function public.report_account(uuid, text, text, text) from public;
grant execute on function public.report_account(uuid, text, text, text) to anon, authenticated;

create table if not exists public.ad_tokens (
  id uuid primary key default gen_random_uuid(),
  token_hash text not null unique,
  kind text not null check (kind in ('claim','movie')),
  target_id uuid not null,
  device_id text not null,
  expires_at timestamptz not null,
  used_at timestamptz,
  created_at timestamptz not null default now()
);
create index if not exists ad_tokens_device_time on public.ad_tokens(device_id, created_at);



-- ---------- RLS: todo cerrado por defecto ----------
alter table public.services     enable row level security;
alter table public.accounts     enable row level security;
alter table public.claims       enable row level security;
alter table public.movies       enable row level security;
alter table public.app_settings enable row level security;
alter table public.ad_tokens    enable row level security;
alter table public.app_admins   enable row level security;

revoke all on public.services, public.accounts, public.claims, public.movies,
  public.app_settings, public.ad_tokens, public.app_admins
  from anon, authenticated;

-- Panel (admin autenticado): servicios y películas completos.
grant select, insert, update, delete on public.services, public.movies to authenticated;
-- Cuentas: el panel ve usuario/estado, NUNCA la clave (sin permiso de columna).
grant select (id, service_id, username, expires_on, note, status, created_at, delivered_at)
  on public.accounts to authenticated;
grant delete on public.accounts to authenticated;
grant select on public.claims to authenticated;
grant select, update on public.app_settings to authenticated;
grant select on public.app_settings to anon;

drop policy if exists services_admin on public.services;
create policy services_admin on public.services
  for all to authenticated using (public.is_admin()) with check (public.is_admin());

drop policy if exists movies_admin on public.movies;
create policy movies_admin on public.movies
  for all to authenticated using (public.is_admin()) with check (public.is_admin());

drop policy if exists accounts_admin_read on public.accounts;
create policy accounts_admin_read on public.accounts
  for select to authenticated using (public.is_admin());

drop policy if exists accounts_admin_delete on public.accounts;
create policy accounts_admin_delete on public.accounts
  for delete to authenticated
  using (public.is_admin() and status = 'available');

drop policy if exists claims_admin_read on public.claims;
create policy claims_admin_read on public.claims
  for select to authenticated using (public.is_admin());

drop policy if exists settings_public_read on public.app_settings;
create policy settings_public_read on public.app_settings
  for select to anon, authenticated using (true);

drop policy if exists settings_admin_write on public.app_settings;
create policy settings_admin_write on public.app_settings
  for update to authenticated using (public.is_admin()) with check (public.is_admin());

-- ad_tokens y app_admins: sin políticas = nadie por API.
-- Solo las funciones security definer de abajo los tocan.

-- ---------- Vistas públicas para la app (sin credenciales, sin video) ----------
create or replace view public.services_public as
  select s.id, s.name, s.category, s.color, s.icon,
         count(a.id) filter (where a.status = 'available')::int as stock,
         s.cover_url, s.cover_position, s.accent_color,
         (select count(*) from public.claims c where c.service_id = s.id)::int as claims_count,
         s.paused
  from public.services s
  left join public.accounts a on a.service_id = s.id
  where s.active
  group by s.id
  order by s.created_at;

create or replace view public.movies_public as
  select id, title, genre, year, duration, description,
         poster_url, poster_path, created_at, publish_at, views_count, trailer_url
  from public.movies
  where published and (publish_at is null or publish_at <= now())
  order by created_at desc;

revoke all on public.services_public, public.movies_public from public;
grant select on public.services_public, public.movies_public to anon, authenticated;

-- ---------- Token de anuncio: iniciar ----------
create or replace function public.start_ad_token(p_kind text, p_target_id uuid, p_device_id text)
returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare
  v_raw text;
  v_limit int;
  v_recent int;
begin
  if p_kind not in ('claim','movie') then
    return jsonb_build_object('ok', false, 'code', 'bad_kind', 'error', 'Acción no válida.');
  end if;
  if p_device_id is null or char_length(trim(p_device_id)) < 8 or char_length(p_device_id) > 80 then
    return jsonb_build_object('ok', false, 'code', 'bad_device', 'error', 'Dispositivo no válido.');
  end if;

  -- Freno anti-abuso: máximo 10 inicios por minuto y dispositivo.
  select count(*) into v_recent from public.ad_tokens
   where device_id = p_device_id and created_at > now() - interval '1 minute';
  if v_recent >= 10 then
    return jsonb_build_object('ok', false, 'code', 'rate_limited', 'error', 'Espera un momento y vuelve a intentarlo.');
  end if;

  if p_kind = 'claim' then
    if exists (select 1 from public.services where id = p_target_id and active and paused) then
      return jsonb_build_object('ok', false, 'code', 'paused', 'error', 'Este servicio está pausado por ahora.');
    end if;
    declare
      v_daily int; v_window boolean; v_start time; v_end time; v_now time;
    begin
      select daily_limit, claim_window, claim_start, claim_end
        into v_daily, v_window, v_start, v_end
        from public.app_settings where id = 1;
      if v_window then
        v_now := (now() at time zone 'America/Lima')::time;
        if not (case when v_start <= v_end
                     then v_now >= v_start and v_now < v_end
                     else v_now >= v_start or v_now < v_end end) then
          return jsonb_build_object('ok', false, 'code', 'window',
            'error', 'Los reclamos abren a las ' || to_char(v_start, 'HH24:MI') || '. Vuelve a esa hora.');
        end if;
      end if;
      if v_daily > 0 and (select count(*) from public.claims
            where device_id = p_device_id
              and created_at >= date_trunc('day', now() at time zone 'America/Lima')
                                  at time zone 'America/Lima') >= v_daily then
        return jsonb_build_object('ok', false, 'code', 'daily_limit',
          'error', 'Llegaste al límite de hoy. Mañana puedes reclamar otra vez.');
      end if;
    end;
    if not exists (select 1 from public.services where id = p_target_id and active) then
      return jsonb_build_object('ok', false, 'code', 'no_service', 'error', 'Ese servicio ya no está disponible.');
    end if;
    select claim_limit into v_limit from public.app_settings where id = 1;
    if v_limit > 0 and (select count(*) from public.claims
                          where device_id = p_device_id and service_id = p_target_id) >= v_limit then
      return jsonb_build_object('ok', false, 'code', 'limit', 'error', 'Ya reclamaste en este servicio.');
    end if;
    if not exists (select 1 from public.accounts
                    where service_id = p_target_id and status = 'available') then
      return jsonb_build_object('ok', false, 'code', 'no_stock', 'error', 'No quedan cuentas de este servicio.');
    end if;
  else
    if not exists (select 1 from public.movies
                    where id = p_target_id and published and video_kind <> 'none'
                    and (publish_at is null or publish_at <= now())) then
      return jsonb_build_object('ok', false, 'code', 'no_movie', 'error', 'Esa película ya no está disponible.');
    end if;
  end if;

  -- Limpieza de tokens vencidos solo ~2% de las veces (ahorro de escritura).
  if random() < 0.02 then
    delete from public.ad_tokens where expires_at < now() - interval '1 day';
  end if;
  v_raw := encode(gen_random_bytes(32), 'hex');
  insert into public.ad_tokens (token_hash, kind, target_id, device_id, expires_at)
  values (encode(digest(v_raw, 'sha256'), 'hex'), p_kind, p_target_id, p_device_id,
          now() + interval '2 minutes');
  return jsonb_build_object('ok', true, 'token', v_raw,
                            'expires_in_seconds', 120);
end;
$$;
revoke all on function public.start_ad_token(text, uuid, text) from public;
grant execute on function public.start_ad_token(text, uuid, text) to anon, authenticated;

-- ---------- Token de anuncio: confirmar y entregar (atómico) ----------
create or replace function public.confirm_ad_token(p_token text, p_kind text, p_target_id uuid, p_device_id text)
returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare
  v_tok public.ad_tokens%rowtype;
  v_limit int;
  v_acc public.accounts%rowtype;
  v_svc public.services%rowtype;
  v_mov public.movies%rowtype;
  v_set public.app_settings%rowtype;
  v_now time;
begin
  select * into v_tok from public.ad_tokens
   where token_hash = encode(digest(coalesce(p_token,''), 'sha256'), 'hex')
   for update;
  if not found then
    return jsonb_build_object('ok', false, 'code', 'token_invalid', 'error', 'Vuelve a intentarlo.');
  end if;
  if v_tok.used_at is not null then
    return jsonb_build_object('ok', false, 'code', 'token_used', 'error', 'Vuelve a intentarlo.');
  end if;
  if v_tok.expires_at < now() then
    return jsonb_build_object('ok', false, 'code', 'token_expired', 'error', 'El anuncio tardó demasiado. Inténtalo otra vez.');
  end if;
  if v_tok.kind <> p_kind or v_tok.target_id <> p_target_id or v_tok.device_id <> p_device_id then
    return jsonb_build_object('ok', false, 'code', 'token_mismatch', 'error', 'Vuelve a intentarlo.');
  end if;

  select * into v_set from public.app_settings where id = 1;
  -- Espera mínima de 4 segundos cuando los anuncios están activos:
  -- nadie confirma un anuncio que no tuvo tiempo de verse.
  if coalesce(v_set.ads_enabled, true)
     and ((p_kind = 'claim' and coalesce(v_set.ad_on_claim, true))
       or (p_kind = 'movie' and coalesce(v_set.ad_before_movie, true)))
     and v_tok.created_at > now() - interval '4 seconds' then
    return jsonb_build_object('ok', false, 'code', 'too_fast',
      'error', 'Espera a que termine el anuncio.');
  end if;

  if p_kind = 'claim' then
    -- Bloquea reclamos simultáneos del mismo dispositivo.
    perform pg_advisory_xact_lock(hashtextextended(p_device_id, 0));
    -- Re-validación al entregar (el servicio pudo pausarse u ocultarse
    -- entre el inicio del anuncio y la confirmación).
    select * into v_svc from public.services where id = p_target_id and active;
    if not found then
      return jsonb_build_object('ok', false, 'code', 'no_service', 'error', 'Ese servicio ya no está disponible.');
    end if;
    if v_svc.paused then
      return jsonb_build_object('ok', false, 'code', 'paused', 'error', 'Este servicio está pausado por ahora.');
    end if;
    if coalesce(v_set.claim_window, false) then
      v_now := (now() at time zone 'America/Lima')::time;
      if not (case when v_set.claim_start <= v_set.claim_end
                   then v_now >= v_set.claim_start and v_now < v_set.claim_end
                   else v_now >= v_set.claim_start or v_now < v_set.claim_end end) then
        return jsonb_build_object('ok', false, 'code', 'window',
          'error', 'Los reclamos abren a las ' || to_char(v_set.claim_start, 'HH24:MI') || '. Vuelve a esa hora.');
      end if;
    end if;
    if coalesce(v_set.daily_limit, 0) > 0 and (select count(*) from public.claims
          where device_id = p_device_id
            and created_at >= date_trunc('day', now() at time zone 'America/Lima')
                                at time zone 'America/Lima') >= v_set.daily_limit then
      return jsonb_build_object('ok', false, 'code', 'daily_limit',
        'error', 'Llegaste al límite de hoy. Mañana puedes reclamar otra vez.');
    end if;
    v_limit := coalesce(v_set.claim_limit, 0);
    if v_limit > 0 and (select count(*) from public.claims
                          where device_id = p_device_id and service_id = p_target_id) >= v_limit then
      return jsonb_build_object('ok', false, 'code', 'limit', 'error', 'Ya reclamaste en este servicio.');
    end if;
    -- Entrega atómica: una cuenta al azar, bloqueada para que dos
    -- clientes a la vez nunca reciban la misma.
    update public.accounts set status = 'delivered', delivered_at = now()
     where id = (select id from public.accounts
                  where service_id = p_target_id and status = 'available'
                  order by random() limit 1
                  for update skip locked)
     returning * into v_acc;
    if not found then
      return jsonb_build_object('ok', false, 'code', 'no_stock', 'error', 'No quedan cuentas de este servicio.');
    end if;
    insert into public.claims (account_id, service_id, device_id)
    values (v_acc.id, p_target_id, p_device_id);
    update public.ad_tokens set used_at = now() where id = v_tok.id;
    return jsonb_build_object('ok', true, 'account', jsonb_build_object(
      'id', v_acc.id, 'service_id', v_acc.service_id, 'service_name', v_svc.name,
      'username', v_acc.username, 'password', v_acc.password,
      'expires_on', v_acc.expires_on, 'note', v_acc.note));
  else
    select * into v_mov from public.movies
     where id = p_target_id and published and video_kind <> 'none'
                    and (publish_at is null or publish_at <= now());
    if not found then
      return jsonb_build_object('ok', false, 'code', 'no_movie', 'error', 'Esa película ya no está disponible.');
    end if;
    update public.ad_tokens set used_at = now() where id = v_tok.id;
    update public.movies set views_count = views_count + 1 where id = v_mov.id;
    -- Solo enlace externo https: se entrega recién tras el anuncio.
    return jsonb_build_object('ok', true, 'movie', jsonb_build_object(
      'id', v_mov.id, 'title', v_mov.title, 'video_url', v_mov.video_url));
  end if;
end;
$$;
revoke all on function public.confirm_ad_token(text, text, uuid, text) from public;
grant execute on function public.confirm_ad_token(text, text, uuid, text) to anon, authenticated;


-- ---------- Panel: subir muchas cuentas de una vez ----------
create or replace function public.admin_import_accounts(p_service_id uuid, p_text text)
returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare
  v_line text; v_parts text[]; v_user text; v_pass text; v_exp text;
  v_added int := 0; v_dup int := 0; v_err int := 0; v_stock int;
begin
  if not public.is_admin() then
    return jsonb_build_object('ok', false, 'error', 'Solo el admin puede subir cuentas.');
  end if;
  if not exists (select 1 from public.services where id = p_service_id) then
    return jsonb_build_object('ok', false, 'error', 'Elige un servicio válido.');
  end if;
  if p_text is null or char_length(p_text) > 200000 then
    return jsonb_build_object('ok', false, 'error', 'Texto demasiado grande.');
  end if;
  foreach v_line in array string_to_array(replace(p_text, E'\r', ''), E'\n') loop
    v_line := trim(v_line);
    if v_line = '' then continue; end if;
    if position('|' in v_line) > 0 then v_parts := string_to_array(v_line, '|');
    elsif position(',' in v_line) > 0 then v_parts := string_to_array(v_line, ',');
    elsif position(':' in v_line) > 0 then
      v_parts := array[split_part(v_line, ':', 1),
                       substr(v_line, position(':' in v_line) + 1)];
    else v_parts := regexp_split_to_array(v_line, '\s+');
    end if;
    v_user := trim(coalesce(v_parts[1], ''));
    v_pass := trim(coalesce(v_parts[2], ''));
    v_exp  := trim(coalesce(v_parts[3], ''));
    if array_length(v_parts, 1) > 3 or v_user = '' or v_pass = ''
       or v_user ~ '\s'
       or (v_exp <> '' and v_exp !~ '^\d{4}-\d{2}-\d{2}$') then
      v_err := v_err + 1; continue;
    end if;
    begin
      insert into public.accounts (service_id, username, password, expires_on)
      values (p_service_id, v_user, v_pass, nullif(v_exp, '')::date);
      v_added := v_added + 1;
    exception when unique_violation then
      v_dup := v_dup + 1;
    when others then
      v_err := v_err + 1;
    end;
  end loop;
  select count(*) into v_stock from public.accounts
   where service_id = p_service_id and status = 'available';
  return jsonb_build_object('ok', true, 'added', v_added,
    'duplicates', v_dup, 'errors', v_err, 'stock', v_stock);
end;
$$;
revoke all on function public.admin_import_accounts(uuid, text) from public, anon;
grant execute on function public.admin_import_accounts(uuid, text) to authenticated;

-- ---------- Panel: resumen ----------
create or replace function public.admin_summary()
returns jsonb
language plpgsql stable security definer set search_path = public
as $$
begin
  if not public.is_admin() then
    return jsonb_build_object('ok', false, 'error', 'Solo el admin.');
  end if;
  return jsonb_build_object('ok', true,
    'available', (select count(*) from public.accounts where status = 'available'),
    'delivered', (select count(*) from public.accounts where status = 'delivered'),
    'claims_today', (select count(*) from public.claims
                      where created_at >= date_trunc('day', now() at time zone 'America/Lima')
                                            at time zone 'America/Lima'),
    'services', (select count(*) from public.services where active),
    'movies_published', (select count(*) from public.movies where published),
    'movies_total', (select count(*) from public.movies),
    'claims_7d', (select count(*) from public.claims
                   where created_at >= now() - interval '7 days'),
    'views_total', (select coalesce(sum(views_count), 0) from public.movies),
    'low_stock', (select count(*) from public.services_public sp
                   where sp.stock <= (select low_stock_threshold
                                        from public.app_settings where id = 1)));
end;
$$;
revoke all on function public.admin_summary() from public, anon;
grant execute on function public.admin_summary() to authenticated;

-- ---------- Storage: solo portadas públicas pequeñas ----------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values
  ('posters', 'posters', true, 524288,
   array['image/jpeg','image/png','image/webp']),
  ('service-covers', 'service-covers', true, 524288,
   array['image/jpeg','image/png','image/webp'])
on conflict (id) do update
  set public = excluded.public,
      file_size_limit = excluded.file_size_limit,
      allowed_mime_types = excluded.allowed_mime_types;

do $$
begin
  begin
    create policy posters_public_read on storage.objects
      for select to anon, authenticated using (bucket_id = 'posters');
  exception when duplicate_object then null; end;
  begin
    create policy posters_admin_write on storage.objects
      for all to authenticated
      using (bucket_id = 'posters' and public.is_admin())
      with check (bucket_id = 'posters' and public.is_admin());
  exception when duplicate_object then null; end;
  begin
    create policy service_covers_public_read on storage.objects
      for select to anon, authenticated using (bucket_id = 'service-covers');
  exception when duplicate_object then null; end;
  begin
    create policy service_covers_admin_write on storage.objects
      for all to authenticated
      using (bucket_id = 'service-covers' and public.is_admin())
      with check (bucket_id = 'service-covers' and public.is_admin());
  exception when duplicate_object then null; end;
  -- Sin bucket de videos a propósito: películas solo por enlace externo.
end $$;


-- ---------- Primer admin: Jose se activa desde el panel ----------
-- Solo funciona si app_admins está vacío (una sola vez). Antes de usarlo,
-- desactiva los registros públicos en Authentication > Sign In / Providers
-- para que nadie más pueda crear cuenta y reclamar el admin.
create or replace function public.claim_first_admin()
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare v_email text;
begin
  if auth.uid() is null then
    return jsonb_build_object('ok', false, 'error', 'Inicia sesión primero.');
  end if;
  if exists (select 1 from public.app_admins) then
    if public.is_admin() then
      return jsonb_build_object('ok', true, 'already', true);
    end if;
    return jsonb_build_object('ok', false, 'error', 'Ya hay un admin registrado.');
  end if;
  select email into v_email from auth.users where id = auth.uid();
  insert into public.app_admins (user_id, email)
  values (auth.uid(), coalesce(v_email, ''))
  on conflict (user_id) do nothing;
  return jsonb_build_object('ok', true);
end;
$$;
revoke all on function public.claim_first_admin() from public, anon;
grant execute on function public.claim_first_admin() to authenticated;

-- ---------- Versión del catálogo (ahorro de datos) ----------
-- La app pregunta solo este número (respuesta diminuta) y descarga el
-- catálogo completo únicamente si cambió. Así el tráfico gratis alcanza.
create table if not exists public.catalog_meta (
  id int primary key check (id = 1),
  version bigint not null default 1
);
insert into public.catalog_meta (id) values (1) on conflict (id) do nothing;
alter table public.catalog_meta enable row level security;
revoke all on public.catalog_meta from anon, authenticated;

create or replace function public.bump_catalog_version()
returns trigger
language plpgsql security definer set search_path = public
as $$
begin
  update public.catalog_meta set version = version + 1 where id = 1;
  return null;
end;
$$;

-- Solo cambios visibles del catálogo suben la versión: contar vistas
-- (views_count) o entregar cuentas (update en accounts) NO invalidan
-- el caché de miles de celulares.
drop trigger if exists trg_bump_services on public.services;
create trigger trg_bump_services
  after insert or delete
     or update of name, category, color, cover_url, cover_position,
                  accent_color, icon, active, paused
  on public.services
  for each statement execute function public.bump_catalog_version();
drop trigger if exists trg_bump_movies on public.movies;
create trigger trg_bump_movies
  after insert or delete
     or update of title, genre, year, duration, description, poster_url,
                  poster_path, video_kind, video_url, published,
                  publish_at, trailer_url
  on public.movies
  for each statement execute function public.bump_catalog_version();
drop trigger if exists trg_bump_accounts on public.accounts;
create trigger trg_bump_accounts
  after insert or delete on public.accounts
  for each statement execute function public.bump_catalog_version();
drop trigger if exists trg_bump_settings on public.app_settings;
create trigger trg_bump_settings
  after update on public.app_settings
  for each statement execute function public.bump_catalog_version();

create or replace function public.catalog_version()
returns bigint
language sql stable security definer set search_path = public
as $$ select version from public.catalog_meta where id = 1; $$;
revoke all on function public.catalog_version() from public;
grant execute on function public.catalog_version() to anon, authenticated;

-- updated_at automático en servicios y películas
create or replace function public.touch_updated_at()
returns trigger
language plpgsql set search_path = public
as $$ begin new.updated_at = now(); return new; end; $$;
drop trigger if exists trg_touch_services on public.services;
create trigger trg_touch_services before update on public.services
  for each row execute function public.touch_updated_at();
drop trigger if exists trg_touch_movies on public.movies;
create trigger trg_touch_movies before update on public.movies
  for each row execute function public.touch_updated_at();

-- =====================================================================
-- ÚLTIMO PASO (alternativa manual; el panel también puede activarte solo) (después de crear tu usuario en Authentication):
-- cambia el correo por el tuyo, quita los guiones del inicio y corre
-- solo esa línea. Sin esto, el panel no te deja entrar como admin.
--
-- insert into public.app_admins (user_id, email)
-- select id, email from auth.users where email = 'TU-CORREO@EJEMPLO.COM'
-- on conflict (user_id) do nothing;
-- =====================================================================

-- Después de verificar que tu correo ya está en public.app_admins,
-- ejecuta manualmente esta línea (quita los guiones del inicio):
-- revoke execute on function public.claim_first_admin() from authenticated;
-- Razer Max Pruebas: lista M3U propia de Jose (solo proyecto de pruebas).
-- El panel guarda nombre + enlace; la app lee la lista y muestra las
-- peliculas en la misma interfaz (group-title = categoria, tvg-logo = portada).
alter table public.app_settings add column if not exists m3u_name text not null default '';
alter table public.app_settings add column if not exists m3u_url text not null default '';
