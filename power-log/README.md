# Power event log

Grid, servo and generator on/off events (pzem-eth) and inverter input/output events
(pzem-inside) are detected **on the ESPs themselves** and written to a Supabase Postgres database. Home Assistant reads the history from there, so no event is lost
while HA is off, restarting, or unreachable.

```
PZEM x3 ─► pzem-eth (Ethernet) ──┐ state change ─► RAM queue ──HTTPS──► Supabase  power_ingest()
PZEM x3 ─► pzem-inside (Wi-Fi) ──┘                (retries until 2xx)          │
                │                                                              │
                └── native API ─► Home Assistant ◄──── SQL integration ────────┘
```

| Piece | File |
|---|---|
| Database schema, ingest function, summaries, `ha_reader` role | [supabase/schema.sql](supabase/schema.sql) |
| Migration: pzem-inside sources + cross-checked `mains` timeline (applied 2026-12-18) | [supabase/002_mains.sql](supabase/002_mains.sql) |
| Migration: Telegram alerts via pg_net, token placeholder (applied 2026-12-18) | [supabase/003_telegram.sql](supabase/003_telegram.sql) |
| Telegram bot avatar | [bot-avatar/](bot-avatar/) |
| ESP event queue and sender | [esphome/power_events.h](esphome/power_events.h) |
| ESP configs (binary sensors, `http_request`, sender interval) | [../pzem-eth.yaml](../pzem-eth.yaml), [../pzem-inside.yaml](../pzem-inside.yaml) |

## Why this exists

Before this, Home Assistant was the only thing watching the meters. Power-cut tracking (the
`mains_on` / `generator_on` input_booleans, History Stats helpers and Telegram alerts) only worked
while HA was running and connected. On 2026-12-17 that broke:

- A grid cut started at 20:17. HA's recorder has a hole from about 20:47 to 21:58, and HA
  restarted at 21:58 with the `mains_on` / `generator_on` latches reset, so that cut's count and
  duration came out wrong.
- Meanwhile the ESP stayed powered throughout (its uptime kept climbing through every outage), so
  the data existed. Nothing was listening.

The goal was simple: **never miss a power event, even if HA is off**. That drove each design choice:

| Decision | Why |
|---|---|
| Decide on/off **on the ESP**, not in HA automations | The ESP is on backup power and sees every change. HA may not be running. |
| Queue in RAM, delete only after a 2xx | Internet, Supabase or Wi-Fi can be down during a cut. Events wait instead of vanishing. |
| Timestamp from **uptime offsets**, not a clock | No SNTP dependency (it can't sync while offline). The database turns "how long ago" into a real time on arrival. |
| `(device, boot, seq)` unique key | Retries after a timeout don't create duplicates. |
| **Supabase** (free tier) instead of a self-hosted VM | A REST insert API, HTTPS, Postgres and pg_net with no server code to run. The 1 GB cloud VM was already busy. |
| One `power_ingest()` RPC with a shared token; tables in an unexposed schema | The ESP's key can only insert through one checked function. It can't read or change anything. |
| Derived **`mains`** timeline using pzem-inside's inverter input | pzem-eth reads 0 V both in a real cut and when its Modbus bus stalls. HA already had this cross-check (`binary_sensor.mains_power`). Repeating it in the database stops the log and alerts counting false cuts. |
| **Telegram alerts sent by Supabase** (pg_net trigger) | Alerts go out while HA is down. HA keeps only its "Power cut" message, because it adds battery % and backup time. |
| HA reads history with the **SQL integration** (read-only role) | Daily counts and durations include cuts that happened while HA was off. |
| Keep `input_boolean.mains_on` / `generator_on` as latches | `mains_power`'s fallback and the battery estimate need the last known state while pzem-eth is offline. The start-up runs of the automations use them to catch up. |

## How it works

- **Detection:** `Grid Present`, `Servo Output Present`, `Generator Running` (pzem-eth) and
  `Inverter Input Present`, `Inverter Output Present` (pzem-inside) are template binary sensors on
  the ESPs (voltage > 10 V, on after 1 s, off after 10 s). A PZEM is powered by
  the line it measures, so when the line dies its voltage reads 0 after the 5 s timeout filter.
  The ~15 s detection lag of an OFF (~1 s for an ON) is subtracted from the event's time.
- **Timestamps without a clock:** each event stores the ESP uptime when it happened, and each
  batch carries the uptime when it was sent. The database stamps
  `ts = received_at − (up_sent − up_event)`, so events delivered hours late keep their real time.
- **Delivery:** up to 50 events per request to `POST /rest/v1/rpc/power_ingest`. They leave the
  queue only after a 2xx. Failures back off 2 s → 120 s. When idle it sends a heartbeat every 60 s.
- **De-duplication:** `(device, boot, seq)` is unique. `boot` is a random id picked at each boot.
- **Security:** the ESP sends the Supabase publishable/anon key *and* an `x-power-token` shared
  secret. The ingest function checks the token. The tables live in the `powerlog` schema, which the
  REST API does not expose. HA uses the read-only `ha_reader` role.
- **Limit:** the queue is in RAM (500 events). Events still queued when the ESP itself reboots
  are lost. The ESP runs on backup power, so that needs a reboot *and* no internet at the same time.

## Mains: telling a real cut from a silent meter

pzem-eth reads 0 V both when the grid is cut and when its own Modbus bus stalls (every PZEM goes
quiet). The derived `mains` source applies the same rule as HA's `binary_sensor.mains_power`:

- grid on → mains on
- grid off, but the inverter input (pzem-inside, downstream of grid and generator) was already on
  before the grid went off and stayed on, with the generator off → false reading, mains on
- grid off otherwise → mains off (a generator run during a cut stays part of the cut)
- grid unknown → inverter input off means off; on with the generator off means on

It is computed on read, so events an ESP delivers late correct the history when they arrive.
Count **`mains`**, not `grid`, for power cuts.

## Database objects

| Object | Purpose |
|---|---|
| `powerlog.events` | Every reported state, including repeats after a reboot |
| `powerlog.transitions` | Only real changes, per source |
| `powerlog.mains_transitions` | The derived, cross-checked `mains` source |
| `powerlog.state_changes` | `transitions` + `mains_transitions` |
| `powerlog.periods(source, state, from, to)` | Off periods (`false`) or on periods (`true`) clipped to a window |
| `powerlog.daily_summary(source, state, day)` | `count`, `minutes`, `last_start`, `last_end`, `ongoing` for a local (IST) day |
| `powerlog.current_state` | Latest state per source and whether the ESP is online (seen in the last 3 min) |
| `powerlog.heartbeats`, `powerlog.boots` | Last contact, queue length, and every ESP boot |

## ESPHome secrets

```yaml
power_log_url: "https://<project-ref>.supabase.co/rest/v1/rpc/power_ingest"
power_log_apikey: "<publishable or anon key>"
power_log_token: "<the INGEST_TOKEN put into powerlog.config>"
```

`power_events.h` sits next to `pzem-eth.yaml` and `pzem-demo.yaml` (pzem-inside) in the ESPHome
config folder. pzem-inside uses a static IP, so its `wifi.manual_ip` needs `dns1` to resolve the
Supabase hostname.

## Home Assistant

Add the **SQL** integration (Settings → Devices & services → Add → SQL) once per sensor, with the
database URL (the Session pooler address, which works over IPv4):

```
postgresql://ha_reader.<project-ref>:<HA_PASSWORD>@aws-1-eu-central-1.pooler.supabase.com:5432/postgres?sslmode=require
```

Set up on 2026-12-18 (one SQL config entry each, scan interval 30 s):

| Entity | Source | State | Attributes |
|---|---|---|---|
| `sensor.power_log_grid_cuts_today` | `daily_summary('mains')` | `count` | minutes, last_start, last_end, ongoing |
| `sensor.power_log_grid_cut_minutes_today` | `daily_summary('mains')` | `minutes` (min) | count, ongoing |
| `sensor.power_log_last_grid_cut` | `daily_summary('mains')` | `last_start` (timestamp) | last_end, duration_min, ongoing |
| `sensor.power_log_generator_runs_today` | `daily_summary('generator', true)` | `count` | minutes, last_start, last_end, ongoing |
| `sensor.power_log_generator_minutes_today` | `daily_summary('generator', true)` | `minutes` (min) | count, ongoing |
| `sensor.power_log_online` | `heartbeats` for pzem-eth | 1 if seen in the last 3 min, else 0 | last_seen, queued, device_uptime_s |

The other columns of each row become attributes of the sensor.

### What HA uses now (switched 2026-12-18)

- **Telegram alerts come from Supabase** ([supabase/003_telegram.sql](supabase/003_telegram.sql),
  applied 2026-12-18). A dedicated bot posts to the "Home" group: power cut, power back (with the
  cut's length and today's totals), generator started and stopped. An alert that arrives late says
  how long ago it happened. These are sent even while HA is down.
- **Mains Off** (HA) still sends its own "Power cut" message, because it adds battery % and backup
  time. **Mains On** and **Generator On / Off** only keep the latches in step; their messages were
  removed in favour of the bot's.
- Mains On/Off trigger on `binary_sensor.mains_power`, the live cross-checked template. Generator
  On/Off trigger on the ESP's `binary_sensor.outdoor_pzem_eth_generator_running`. All of them also
  run at HA start.
- `input_boolean.mains_on` and `input_boolean.generator_on` stay as latches. They hold the last
  known state while pzem-eth is offline (used by `mains_power` and Inverter Battery Energy) and let
  the start-up runs catch a change missed while HA was down.
- The Home dashboard's power card reads `sensor.power_log_grid_cuts_today` and
  `sensor.power_log_last_grid_cut`.
- The History Stats helpers *Daily Power Cuts* and *Daily Power Cuts Duration* are disabled.
  They are kept, so they can be re-enabled.

Known limit: if pzem-inside can't reach Supabase during a cut, the database still has its last
report that the inverter input was on, so the cut looks like a meter stall. The cut alert goes
out, marked as late, once pzem-inside reports.

## Credits

Designed, built and tested in December 2026 by **Claude** (Anthropic's Claude Opus 5.5, via
[Claude Code](https://claude.com/claude-code)), working with
[@haideralipunjabi](https://github.com/haideralipunjabi). Haider made the decisions: Supabase over a
self-hosted VM, keeping the cross-check, which alerts to keep, the dedicated bot. Claude wrote the
ESPHome event queue, the database schema and migrations, the HA SQL sensors and automation changes,
the bot avatar, and these docs. It tested each piece in a throwaway Postgres and on the devices
before rollout.
