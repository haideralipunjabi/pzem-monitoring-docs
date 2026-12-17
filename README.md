# PZem Monitoring

This repo contains all my files and config related to my PZEM Monitoring setup of my house.   
I have 6 PZEM 004Ts installed in two places. Inside and Outside my House. 

[My Youtube Tutorial Playlist](https://www.youtube.com/watch?v=0bXpywO4lls&list=PLNg1kFSan9OZHMAYNGHuGW6umvFkR7fDC&pp=0gcJCcwEOCosWNinsAgC)

## Table of Contents
- [Inside Setup](#inside-setup)
- [Outside Setup](#outside-setup)
- [Power Event Log](#power-event-log-supabase) - **Power cuts logged even while Home Assistant is down**
- [Helpers](#home-assistant-helpers)
- [Setup Guide](#setup-guide) - **Start here if setting up a new instance**
- [Architecture](#architecture--data-flow)
- [Troubleshooting](#troubleshooting)
- [Automations Documentation](AUTOMATIONS.md) - **Detailed automation explanations**

![plan](/plan.png)
## Inside Setup
File: [pzem-inside.yaml](/pzem-inside.yaml)  
Inside I am monitoring - Input and Output from my Inverter, and a circuit that I call House A. This is all connected to a [ESP32 WROOM Dev Kit](https://robu.in/product/esp-wroom-32-esp32-wifi-bt-ble-mcu-module/?gad_source=1&gad_campaignid=17413441824&gbraid=0AAAAADvLFWf5dEDWLuZUbhDwoLvWX7Rrm).

## Outside Setup
File: [pzem-eth.yaml](/pzem-eth.yaml)  
Outside setup is more fancy. I am monitoring -  
a) Power coming from my Grid  
b) Power coming out of my Servo  
c) Power coming by my Diesel Generator.

All this is connected to a [Lily Go T-ETH Lite](https://lilygo.cc/en-us/products/t-eth-lite?srsltid=AfmBOooW4QHeZ4PUdgiRvk9NINSIf3WCHjAZ1A0Q3OyXgb2S60Ml-Ly4) because I wasn't sure how reliable my Wifi would be, and I had a switch nearby.  
I have also connected 3 [MAX7219 7-Segement Displays](https://robu.in/product/max7219-8-digit-led-tube-display-control-module/) to it, which are placed on a 3D printed board.

![outside box](/outside%20box.JPG)


### Wiring Diagram
![wiring diagram](/wiriring_diagram.png)

## Power Event Log (Supabase)
Full details, design reasoning and credits: [power-log/README.md](/power-log/README.md)
*(Built with [Claude Code](https://claude.com/claude-code) in December 2026.)*

Home Assistant used to be the only thing watching the meters, so a power cut while HA was off,
restarting or unreachable went unrecorded. Now both ESPs decide grid / generator / inverter
on-off **themselves** and push each change to a free [Supabase](https://supabase.com) Postgres
database. HA reads the history back from there.

```
pzem-eth ───┐ state change ─► RAM queue ──HTTPS──► Supabase ──► Telegram bot (pg_net)
pzem-inside ┘               (retries until saved)     │
                                                      └──► Home Assistant (SQL integration)
```

- **On the ESPs:** template binary sensors *Grid Present*, *Servo Output Present*,
  *Generator Running* (pzem-eth) and *Inverter Input Present* / *Inverter Output Present*
  (pzem-inside). Each change is queued in RAM (up to 500 events) and posted to Supabase. It stays
  queued until Supabase confirms, so nothing is lost while HA, the internet or Supabase is down.
  Event times come from the ESP's uptime, so no clock is needed and late events keep their real time.
  The queue and sender are in [power-log/esphome/power_events.h](/power-log/esphome/power_events.h).
- **In Supabase:** [schema.sql](/power-log/supabase/schema.sql),
  [002_mains.sql](/power-log/supabase/002_mains.sql) and
  [003_telegram.sql](/power-log/supabase/003_telegram.sql). They add the event tables, an ingest
  function protected by a token, a derived **`mains`** timeline that applies the same false-0 V
  cross-check as the *Mains Power* helper below, daily summaries, and a read-only role for HA.
- **Alerts:** Supabase itself sends power cut / power back / generator started / stopped to the
  Telegram group through a dedicated bot, so alerts go out even while HA is down. Late events say
  how long ago they happened.
- **In Home Assistant:** SQL sensors `sensor.power_log_grid_cuts_today`,
  `sensor.power_log_grid_cut_minutes_today`, `sensor.power_log_last_grid_cut`,
  `sensor.power_log_generator_runs_today`, `sensor.power_log_generator_minutes_today` and
  `sensor.power_log_online`. They replace the old History Stats helpers.

## Home Assistant Helpers 
### 1. Mains On - Sensor to check if you have electricity.   
Type: Input Boolean.  

### 2. Generator On - Sensor to check if generator is running.
Type: Input Boolean.  

> **Helpers 3 and 4 are retired (disabled since 2026-12-18).** They only counted cuts HA was up to
> see. Use `sensor.power_log_grid_cuts_today` and `sensor.power_log_grid_cut_minutes_today` from the
> [Power Event Log](#power-event-log-supabase) instead.

### 3. Daily Power Cuts - Number of Cuts in a Day.  
Type: History Stats.  
Entity: Mains On.   
State: Off.
Type: Count.  
Start: `{{ today_at('00:00') }}`.  
End: `{{ now() }}`

### 4. Daily Power Cuts Duration - Duration of Cuts in a Day.  
Type: History Stats.  
Entity: Mains On.   
State: Off. 
Type: Time.  
Start: `{{ today_at('00:00') }}`.  
End: `{{ now() }}`

### 5. Inverter Only - Power Consumed just by Inverter
Type: Template > Sensor.  
Unit: W.  
Device Class: Power.  
State Class: Measurement.  
Device: pzem-inside.  
Template: 
```
{{ clamp((float(states("sensor.pzem_inside_inverter_in_power")) - float(states("sensor.pzem_inside_inverter_out_power"))) | round(2), 0, 100000) }}
```

### 6. Power Cut Consumption - Power consumed during a power cut.
Type: Utility Meter.  
Unit: Wh.  
Input Sensor: Inverter Out Energy


### 7. Servo Only - Power Consumed just by Servo
Type: Template > Sensor.  
Unit: W.  
Device Class: Power.  
State Class: Measurement.  
Device: pzem-eth.  
Template: 
```
{{ clamp((float(states("sensor.pzem_eth_grid_power")) - float(states("sensor.pzem_eth_servo_power"))) | round(2), 0, 100000) }}
```

### 8. Inverter Usable Capacity - Input number that stores your estimated capacity of inverter. I have 2 x 200Ah 12V batteries, and I have set mine to 2040Wh. 


### 9. Inverter Battery Energy - Current Capacity of Inverter. Reduces when it has no input, and increases back to max when it has input. Defined in `configuration.yaml`

```
template:
  - trigger:
      - trigger: time_pattern
        minutes: "/1"
      - trigger: state
        entity_id: binary_sensor.mains_power
    sensor:
      - name: "Inverter Battery Energy"
        unit_of_measurement: "Wh"
        device_class: energy
        icon: mdi:battery-charging
        state: >
          {% set prev = this.state | float(0) %}
          {% set capacity = states('input_number.inverter_usable_capacity') | float(0) %}
          {% set charging = states('sensor.pzem_inside_inverter_only') | float(0) %}
          {% set load = states('sensor.pzem_inside_inverter_out_power') | float(0) %}
          {% set mains_on = is_state('input_boolean.mains_on', 'on') %}
          {% set generator_on = is_state('input_boolean.generator_on', 'on') %}
          {% set dt_h = 1/60 %}
          {% set charge_efficiency = 0.85 %}
          {% if (mains_on or generator_on) and charging < 50 and prev >= capacity * 0.95 %}
            {{ capacity | round(1) }}
          {% elif (mains_on or generator_on) and charging > 50 %}
            {% set added = (charging - 50) * dt_h * charge_efficiency %}
            {{ [prev + added, capacity] | min | round(1) }}
          {% elif not (mains_on or generator_on) %}
            {% set used = load * dt_h %}
            {{ [prev - used, 0] | max | round(1) }}
          {% else %}
            {{ prev }}
          {% endif %}
```

### 10. Inverter Low Battery Alarm Threshold - Input Number that stores the battery percentage threshold at which to trigger low battery alarms.
Type: Input Number.
Unit: %.
I have set mine to 10.

### 11. Inverter Low Battery Alarm - Toggle to enable/disable the low battery alarm sound notification.
Type: Input Boolean.

### 12. Last Power Cut - Timestamp of the last power cut occurrence.
Type: Input Datetime.
Set by *Mains Off*. It's a fallback now: `sensor.power_log_last_grid_cut` also has cuts HA missed.

### 13. Inverter Capacity - Percentage Value of Inverter Battery Energy
Type: Template > Sensor.  
Unit: %.  
Device Class: Battery.  
State Class: Measurement.  
Device: pzem-inside.  
Template: 
```
{{ ((float(states("sensor.inverter_battery_energy"))) * 100 / float(states("input_number.inverter_usable_capacity"))) | round(2) }}
```

### 14. Mains Power - Is there grid power, cross-checked against the inverter input.
Type: Template > Binary Sensor (in `configuration.yaml`).
Drives *Mains On* / *Mains Off*. A PZEM is powered by the line it measures, so pzem-eth reads 0 V
both in a real cut and when its Modbus bus stalls. If the grid reads 0 V but the inverter input
(pzem-inside) still has power while the generator is off, the reading is treated as false. If
pzem-eth is unavailable it falls back to the inverter input.
```yaml
template:
  - binary_sensor:
      - name: "Mains Power"
        unique_id: mains_power
        device_class: power
        state: >
          {% set grid = states('sensor.pzem_eth_grid_voltage') %}
          {% set inv = states('sensor.pzem_inside_inverter_in_voltage') %}
          {% set gen_on = is_state('input_boolean.generator_on', 'on') %}
          {% set prev = this.state == 'on' %}
          {% if grid | is_number %}
            {% set v = grid | float %}
            {% if v > 10 %}
              true
            {% elif v < 1 %}
              {{ inv | is_number and inv | float > 10 and not gen_on }}
            {% else %}
              {{ prev }}
            {% endif %}
          {% elif inv | is_number %}
            {% set v = inv | float %}
            {% if v < 1 %}
              false
            {% elif v > 10 and not is_state('input_boolean.generator_on', 'on') %}
              true
            {% else %}
              {{ prev }}
            {% endif %}
          {% else %}
            {{ prev }}
          {% endif %}
        attributes:
          source: >
            {% set grid = states('sensor.pzem_eth_grid_voltage') %}
            {% set inv = states('sensor.pzem_inside_inverter_in_voltage') %}
            {% if grid | is_number and grid | float < 1 and inv | is_number and inv | float > 10
                  and not is_state('input_boolean.generator_on', 'on') %}pzem_inside_override
            {% elif grid | is_number %}pzem_eth
            {% elif states('sensor.pzem_inside_inverter_in_voltage') | is_number %}pzem_inside_fallback
            {% else %}none{% endif %}
```

## Setup Guide

### Prerequisites
- Home Assistant instance running
- ESPHome add-on installed in Home Assistant
- Wired network connection (for ethernet setup) or WiFi access
- 6 x PZEM 004T devices
- ESP32 WROOM Dev Kit (for inside) and Lily Go T-ETH Lite (for outside)
- Modbus RS485 serial adapters

### Step 1: Configure ESPHome Devices

1. In Home Assistant, go to **Settings → Devices & Services → ESPHome**
2. Create new device "pzem-inside" and paste contents of `pzem-inside.yaml`
3. Create new device "pzem-eth" and paste contents of `pzem-eth.yaml`
4. Update the IP addresses and WiFi credentials in both files
5. Flash the configs to your respective ESP32 boards

**Notes:**
- Inside setup uses WiFi connection
- Outside setup uses Ethernet for reliability
- Both update every 1-2 seconds automatically

### Step 2: Create Home Assistant Helpers

Go to **Settings → Devices & Services → Helpers** and create these manually (can't be automated):

**Input Booleans:**
1. `input_boolean.mains_on` - Leave OFF initially
2. `input_boolean.generator_on` - Leave OFF initially
3. `input_boolean.inverter_low_battery_alarm` - Set to ON to enable alarms

**Input Numbers:**
1. `input_number.inverter_usable_capacity` - Set to your battery capacity in Wh (e.g., 2040)
2. `input_number.inverter_low_battery_alarm_threshold` - Set to 10 (percent)

**Input Datetime:**
1. `input_datetime.last_power_cut` - Leave empty initially

**History Stats:** not needed any more. Daily cut count and duration come from the power log
SQL sensors (Step 6).

**Template Sensors (add to `configuration.yaml`):**
- Inverter Only, Servo Only, Inverter Battery Energy, Inverter Capacity, Mains Power (see helpers section)

### Step 3: Create Utility Meter

Go to **Settings → Devices & Services → Helpers → Create Helper → Utility Meter**
- Name: `Power Cut Consumption`
- Source: `sensor.pzem_inside_inverter_out_energy`
- Cycle: Never
- Reset daily: No

### Step 4: Import Automations

Copy all files from `automations/` directory into your Home Assistant `automations.yaml` or use the UI to create them.

### Step 5: Add Telegram Integration (Optional)

If using Telegram notifications:
1. Get your Telegram Bot Token and Chat ID
2. Configure in Home Assistant: **Settings → Devices & Services → Create Integration → Telegram**
3. Update automation `data.message` values if needed

### Step 6: Power Event Log (Supabase)

Follow [power-log/README.md](/power-log/README.md). In short:
1. Create a free Supabase project, and keep the Data API and RLS-on-new-tables enabled.
2. In the SQL Editor run `schema.sql` (fill in `:INGEST_TOKEN` and `:HA_PASSWORD`), then
   `002_mains.sql`, then `003_telegram.sql` (fill in your bot token and chat ID).
3. Add `power_log_url`, `power_log_apikey` (publishable key) and `power_log_token` to ESPHome
   `secrets.yaml`, put `power_events.h` next to the device YAMLs, and flash both ESPs. A static-IP
   ESP needs `dns1` set so it can resolve Supabase.
4. Add the SQL sensors in HA (Settings → Devices & services → SQL). Use the **Session pooler**
   address with the `ha_reader.<project-ref>` user.

---

## Architecture & Data Flow

```
PZEM Sensors (6x)
    ↓
ESPHome Devices (2x)
    ↓
Home Assistant Sensors (raw power/voltage/frequency)
    ↓
Template Sensors (calculated: inverter_only, servo_only, capacity %)
    ↓
Automations (trigger on thresholds)
    ↓
Actions (notifications, utility meter calibration, state updates)
```

Running in parallel, and independent of Home Assistant:

```
ESPHome binary sensors (on the ESPs) → Supabase power log → Telegram alerts
                                               ↓
                              Home Assistant SQL sensors (daily cuts, generator runtime)
```

**Key Entities:**

- **Sensors from ESPHome:** `sensor.pzem_inside_inverter_in_power`, `sensor.pzem_eth_grid_voltage`, etc.
- **Template Sensors:** Calculated from raw sensors (power differences, percentages)
- **Helpers:** Store state changes and thresholds
- **Utility Meters:** Track energy consumption during power cuts
- **Automations:** React to state changes and trigger actions

---

## Troubleshooting

### "Inverter Battery Energy" sensor shows unknown
**Cause:** Template sensor can't find required sensors  
**Fix:**
1. Verify `sensor.pzem_inside_inverter_only` exists (Template > Sensor configured)
2. Verify `input_number.inverter_usable_capacity` exists and has a value
3. Restart Home Assistant or reload template entities

### Battery capacity not updating
**Cause:** Template sensor triggers only on minute changes or state updates  
**Fix:**
1. Check if `input_boolean.mains_on` or `input_boolean.generator_on` are stuck in wrong state
2. Verify `sensor.pzem_inside_inverter_out_power` is updating (should see value changes every 1-2s)
3. If nothing works, manually set `input_boolean.mains_on` to ON/OFF to trigger re-evaluation

### Automations not triggering
**Cause:** Helpers or entities don't exist yet  
**Fix:**
1. Verify all referenced entities exist: Check **Developer Tools → States**
2. Check automation conditions aren't blocking (e.g., `input_boolean.mains_on` in wrong state)
3. Check automation mode isn't set to "Single" when already running

### Duplicate low battery notifications
**Cause:** Both `inverter_low_battery.yaml` and `low_battery.yaml` automations trigger  
**Fix:**
- Only use `inverter_low_battery.yaml` (respects alarm toggle)
- Disable or delete `low_battery.yaml` automation

### Telegram notifications not sending
**Cause:** Telegram service not configured or unreachable  
**Fix:**
1. Verify Telegram integration is loaded: **Settings → Devices & Services**
2. Test with Developer Tools: **Services → telegram_bot.send_message**
3. Check Home Assistant logs for errors

### ESP32 losing connection
**Cause (WiFi):** Signal too weak or interference  
**Solution:**
- Move router closer or add WiFi repeater
- Consider switching to Ethernet (like outside setup)

**Cause (Ethernet):** Cable loose or port error  
**Solution:**
- Check cable connection at both ends
- Restart the Lily Go device
- Verify static IP in config matches your network

### Power log: events not reaching Supabase
Check each ESP's diagnostic sensors **Power Log Queue** and **Power Log Last Status**:
- Queue growing, status `-1`: no reply at all (DNS, network or TLS). With a static IP, set `dns1`.
  The log shows `couldn't get hostname` when DNS is the problem.
- Status `401` / `403`: wrong publishable key or `power_log_token`.
- Status `400`: the database rejected the batch, for example an unknown source. Run the latest migration.
- Status `200` and queue `0`: working. `sensor.power_log_online` shows whether pzem-eth reported
  in the last 3 minutes.

### pzem-eth offline after an OTA update
An OTA reboot is a soft reset, and the T-ETH Lite's Ethernet sometimes doesn't come back from it.
If it isn't back on the network a minute after flashing, cut its power for 10 seconds.

### Power consumption calculations seem wrong
**Cause:** Inverter/Servo template math includes stale sensor values  
**Fix:**
1. Verify all PZEM sensors are online and updating regularly
2. Check for "timeout" filters in ESPHome config (they reset to 0 if no update)
3. Look at individual sensor values in Developer Tools > States

---

## Notes

- **Charge efficiency (0.85):** Accounts for inverter/battery losses. Adjust if your system differs.
- **1-minute interval:** Inverter Battery Energy updates every minute or when mains state changes. Increases accuracy with longer intervals.
- **Power log vs. History Stats:** the old History Stats helpers only saw cuts while HA was running.
  The power log counts every cut, uses the same false-0 V cross-check as *Mains Power*, and fills in
  late events once the ESPs deliver them.
- **Utility Meter:** Automatically calibrates to 0 when power cuts start (inverter_power_loss automation)