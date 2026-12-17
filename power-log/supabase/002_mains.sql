-- 002: pzem-inside sources + a cross-checked "mains" timeline.
--
-- pzem-eth can't tell a real grid cut from its own Modbus bus going silent: both read 0 V.
-- pzem-inside measures the inverter input, which is downstream of grid and generator. The
-- same rule as HA's binary_sensor.mains_power is applied here:
--   grid on                                            -> mains on
--   grid off, but inverter input on and generator off  -> grid reading is false, mains on
--     (only if the inverter input was already on before the grid went off, as in a meter
--      stall; after a generator stops its input takes a few seconds to drop)
--   grid off otherwise                                 -> mains off
--   grid unknown: inverter input off -> off; on with generator off -> on; else unknown
-- Late events (e.g. queued on an ESP during an outage) correct the timeline when they
-- arrive, because it is computed on read. Safe to run more than once.

alter table powerlog.events drop constraint if exists events_source_check;
alter table powerlog.events add constraint events_source_check
  check (source in ('grid', 'servo', 'generator', 'inverter_in', 'inverter_out'));

create or replace view powerlog.mains_transitions as
with s as (
  select ts, boot, seq,
         case when source = 'grid'        then is_on end as g,
         case when source = 'inverter_in' then is_on end as i,
         case when source = 'generator'   then is_on end as gen,
         case when source = 'grid'        then ts end as g_ts,
         case when source = 'inverter_in' then ts end as i_ts
  from powerlog.transitions
  where source in ('grid', 'inverter_in', 'generator')
), grp as (
  -- carry each source's last known state forward (count-of-non-nulls groups)
  select ts, boot, seq, g, i, gen, g_ts, i_ts,
         count(g)   over w as gg,
         count(i)   over w as ig,
         count(gen) over w as gng
  from s
  window w as (order by ts, boot, seq)
), filled as (
  select ts, boot, seq,
         first_value(g)   over (partition by gg  order by ts, boot, seq) as g,
         first_value(i)   over (partition by ig  order by ts, boot, seq) as i,
         first_value(gen) over (partition by gng order by ts, boot, seq) as gen,
         first_value(g_ts) over (partition by gg order by ts, boot, seq) as g_ts,
         first_value(i_ts) over (partition by ig order by ts, boot, seq) as i_ts
  from grp
), m as (
  select ts, boot, seq,
         case
           when g then true
           when g is not null then coalesce(i, false) and not coalesce(gen, false) and i_ts <= g_ts
           when i is null then null                      -- nothing known
           when not i then false
           when not coalesce(gen, false) then true
           else null                                     -- grid unknown, generator on: can't tell
         end as is_on
  from filled
), changes as (
  select ts, is_on, lag(is_on) over (order by ts, boot, seq) as prev_on
  from m
  where is_on is not null
)
select 'mains'::text as source, ts, is_on
from changes
where prev_on is distinct from is_on;

-- Every source's changes, including the derived 'mains'.
create or replace view powerlog.state_changes as
select source, ts, is_on from powerlog.transitions
union all
select source, ts, is_on from powerlog.mains_transitions;

-- periods() now reads state_changes, so daily_summary('mains') works.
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
    from powerlog.state_changes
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

-- Latest state per source, 'mains' included, and whether the reporting device is online.
create or replace view powerlog.current_state as
with latest as (
  select distinct on (source) source, is_on, ts
  from powerlog.state_changes
  order by source, ts desc
), dev as (
  select source, device from (
    select distinct on (source) source, device from powerlog.events order by source, ts desc
  ) d
)
select l.source, l.is_on, l.ts as since, h.last_seen,
       coalesce(now() - h.last_seen < interval '3 minutes', false) as device_online
from latest l
left join dev d on d.source = l.source
left join powerlog.heartbeats h on h.device = d.device;

grant select on powerlog.mains_transitions, powerlog.state_changes, powerlog.current_state to ha_reader;
grant execute on all functions in schema powerlog to ha_reader;
