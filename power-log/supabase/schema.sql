-- Power event log for pzem-eth (grid / servo / generator).
--
-- The ESP detects each state change itself, queues it in RAM, and pushes batches to
-- public.power_ingest() over Supabase's REST API. HA reads the results with the SQL
-- integration. Nothing here depends on Home Assistant being up.
--
-- Placeholders replaced when applying:
--   :INGEST_TOKEN   shared secret the ESP sends as the x-power-token header
--   :HA_PASSWORD    password for the read-only ha_reader role

create schema if not exists powerlog;   -- not exposed over the REST API

-- ---------------------------------------------------------------- tables

create table if not exists powerlog.config (
  id    int primary key default 1 check (id = 1),
  token text not null
);

create table if not exists powerlog.events (
  id          bigint generated always as identity primary key,
  device      text    not null,
  boot        bigint  not null,          -- random id the ESP picks at each boot
  seq         int     not null,          -- per-boot counter, for de-duplicating retries
  source      text    not null check (source in ('grid', 'servo', 'generator')),
  is_on       boolean not null,
  voltage     real,
  power_w     real,
  energy_wh   double precision,          -- that meter's lifetime counter at the event
  up_event    double precision not null, -- ESP uptime (s) when the change happened
  up_sent     double precision not null, -- ESP uptime (s) when the batch was sent
  ts          timestamptz not null,      -- when it happened: received_at - (up_sent - up_event)
  received_at timestamptz not null default now(),
  unique (device, boot, seq)
);
create index if not exists events_source_ts on powerlog.events (source, ts);

-- Last contact from each device (one row per device).
create table if not exists powerlog.heartbeats (
  device    text primary key,
  boot      bigint not null,
  uptime_s  double precision not null,
  queued    int not null default 0,
  last_seen timestamptz not null default now()
);

-- Every boot seen, so ESP reboots and the gaps around them are visible.
create table if not exists powerlog.boots (
  device     text   not null,
  boot       bigint not null,
  first_seen timestamptz not null default now(),
  started_at timestamptz not null,       -- first_seen - uptime at first contact
  primary key (device, boot)
);

-- ---------------------------------------------------------------- ingest (called by the ESP)

create or replace function public.power_ingest(p jsonb)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  hdr     json := nullif(current_setting('request.headers', true), '')::json;
  dev     text := p->>'device';
  boot_id bigint := (p->>'boot')::bigint;
  up_now  double precision := (p->>'up')::double precision;
  evs     jsonb := coalesce(p->'events', '[]'::jsonb);
  n       int;
begin
  if hdr is null
     or (hdr->>'x-power-token') is distinct from (select token from powerlog.config where id = 1) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if dev is null or boot_id is null or up_now is null then
    raise exception 'device, boot and up are required' using errcode = '22023';
  end if;
  if jsonb_typeof(evs) <> 'array' or jsonb_array_length(evs) > 100 then
    raise exception 'events must be an array of at most 100' using errcode = '22023';
  end if;

  insert into powerlog.boots (device, boot, started_at)
  values (dev, boot_id, now() - make_interval(secs => up_now))
  on conflict do nothing;

  insert into powerlog.heartbeats (device, boot, uptime_s, queued, last_seen)
  values (dev, boot_id, up_now, coalesce((p->>'queued')::int, 0), now())
  on conflict (device) do update
    set boot = excluded.boot, uptime_s = excluded.uptime_s,
        queued = excluded.queued, last_seen = excluded.last_seen;

  insert into powerlog.events
    (device, boot, seq, source, is_on, voltage, power_w, energy_wh, up_event, up_sent, ts)
  select dev, boot_id, (e->>'seq')::int, e->>'src', (e->>'on')::boolean,
         (e->>'v')::real, (e->>'p')::real, (e->>'e')::double precision,
         (e->>'up')::double precision, up_now,
         now() - make_interval(secs => greatest(up_now - (e->>'up')::double precision, 0))
  from jsonb_array_elements(evs) as e
  on conflict (device, boot, seq) do nothing;

  get diagnostics n = row_count;
  return n;
end
$$;

revoke all on function public.power_ingest(jsonb) from public, authenticated;
grant execute on function public.power_ingest(jsonb) to anon;

-- ---------------------------------------------------------------- read side

-- Only real changes (a repeated state, e.g. the first reading after a reboot, is dropped).
create or replace view powerlog.transitions as
select source, ts, is_on, voltage, power_w, energy_wh, device, boot, seq
from (
  select e.*, lag(is_on) over (partition by source order by ts, boot, seq) as prev_on
  from powerlog.events e
) x
where prev_on is distinct from is_on;

-- Periods where a source was in p_state (false = off, e.g. power cuts; true = on, e.g.
-- generator runs) that overlap [p_from, p_to). Durations are clipped to the window.
create or replace function powerlog.periods(
  p_source text,
  p_state  boolean     default false,
  p_from   timestamptz default now() - interval '7 days',
  p_to     timestamptz default now()
)
returns table (started_at timestamptz, ended_at timestamptz, duration_s double precision, ongoing boolean)
language sql stable
as $$
  with t as (
    select ts, is_on, lead(ts) over (order by ts) as next_ts
    from powerlog.transitions
    where source = p_source
  )
  select ts, next_ts,
         extract(epoch from least(coalesce(next_ts, now()), p_to) - greatest(ts, p_from)),
         next_ts is null
  from t
  where is_on = p_state
    and ts < p_to
    and coalesce(next_ts, now()) > p_from
  order by ts
$$;

-- One row per source per local day, like the old History Stats helpers.
--   grid cuts:       daily_summary('grid')
--   generator runs:  daily_summary('generator', true)
create or replace function powerlog.daily_summary(
  p_source text,
  p_state  boolean default false,
  p_day    date    default (now() at time zone 'Asia/Kolkata')::date
)
returns table (
  count      int,              -- periods that started on p_day
  minutes    double precision, -- time in p_state during p_day
  last_start timestamptz,      -- most recent period, any day
  last_end   timestamptz,
  ongoing    boolean
)
language sql stable
as $$
  with w as (
    select (p_day::timestamp at time zone 'Asia/Kolkata') as f,
           ((p_day + 1)::timestamp at time zone 'Asia/Kolkata') as t
  ), o as (
    select o.*, w.f from w, powerlog.periods(p_source, p_state, w.f, w.t) o
  ), last_p as (
    select started_at, ended_at, ongoing
    from powerlog.periods(p_source, p_state, '-infinity', 'infinity')
    order by started_at desc
    limit 1
  )
  select (select count(*) from o where o.started_at >= o.f)::int,
         coalesce((select sum(duration_s) from o), 0) / 60.0,
         (select started_at from last_p),
         (select ended_at from last_p),
         coalesce((select ongoing from last_p), false)
$$;

-- Latest known state of each source, plus how fresh the device's data is.
create or replace view powerlog.current_state as
select distinct on (e.source)
       e.source, e.is_on, e.ts as since, h.last_seen,
       now() - h.last_seen < interval '3 minutes' as device_online
from powerlog.events e
left join powerlog.heartbeats h using (device)
order by e.source, e.ts desc, e.boot, e.seq desc;

-- ---------------------------------------------------------------- read-only role for Home Assistant

do $$
begin
  if not exists (select 1 from pg_roles where rolname = 'ha_reader') then
    create role ha_reader login password ':HA_PASSWORD';
  end if;
end
$$;
grant usage on schema powerlog to ha_reader;
grant select on all tables in schema powerlog to ha_reader;
revoke select on powerlog.config from ha_reader;
grant execute on all functions in schema powerlog to ha_reader;
alter default privileges in schema powerlog grant select on tables to ha_reader;

-- RLS on every table (Supabase may also turn it on automatically). Writes only happen through
-- power_ingest(), which runs as the table owner and so is not limited by these policies.
-- ha_reader may read everything except config, which has no policy and no grant.
alter table powerlog.config     enable row level security;
alter table powerlog.events     enable row level security;
alter table powerlog.heartbeats enable row level security;
alter table powerlog.boots      enable row level security;

drop policy if exists ha_read on powerlog.events;
drop policy if exists ha_read on powerlog.heartbeats;
drop policy if exists ha_read on powerlog.boots;
create policy ha_read on powerlog.events     for select to ha_reader using (true);
create policy ha_read on powerlog.heartbeats for select to ha_reader using (true);
create policy ha_read on powerlog.boots      for select to ha_reader using (true);

-- ---------------------------------------------------------------- secret

insert into powerlog.config (id, token) values (1, ':INGEST_TOKEN')
on conflict (id) do update set token = excluded.token;
