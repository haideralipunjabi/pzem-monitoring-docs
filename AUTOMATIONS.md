# Automations Documentation

This document explains each automation and how it works in your power monitoring system.

## Overview

Automations monitor PZEM sensor values and react when thresholds are crossed. They update helper states, track power cuts, and send notifications.

---

## 1. Mains On

**File:** `automations/mains_on.yaml`

**Trigger:** `binary_sensor.mains_power` turns on (for 1 second), HA start, or automations reloaded
**Condition:** Mains Power is on and `input_boolean.mains_on` is OFF
**Action:**
- Sets `input_boolean.mains_on` to ON

**What it does:**
- Keeps the `mains_on` latch in step. Running at HA start catches a restore that happened while HA was down.
- The "power back" Telegram message (cut length, today's totals) is sent by the Supabase power
  log, not by HA, so it arrives even while HA is down. See [power-log/README.md](power-log/README.md).

**Dependencies:**
- `binary_sensor.mains_power` (template, see README helper 14)
- `input_boolean.mains_on` (helper)

---

## 2. Mains Off

**File:** `automations/mains_off.yaml`

**Trigger:** `binary_sensor.mains_power` turns off (for 10 seconds), HA start, or automations reloaded
**Conditions:**
- Mains Power is off and `input_boolean.mains_on` is ON
- Servo output voltage is also gone (not a number or below 1 V)

**Actions:**
- Records the current time in `input_datetime.last_power_cut`
- Resets `sensor.pzem_inside_power_cut_consumption` to 0 (utility meter calibration)
- Sets `input_boolean.mains_on` to OFF
- Sends a Telegram message: "Power cut. Battery 72% · about 3h of backup."

**What it does:**
- Detects main power loss using the cross-checked Mains Power sensor, so a stalled meter bus
  doesn't raise a false alarm
- Starts tracking energy consumed by the inverter during the outage
- Its message is kept alongside the Supabase bot's "Power cut" message because it adds battery %
  and backup time

**Why 10 second delay:**
- Avoids false triggers from momentary voltage dips

---

## 3. Generator On

**File:** `automations/generator_on.yaml`

**Trigger:** `binary_sensor.outdoor_pzem_eth_generator_running` turns on, HA start, or automations reloaded
**Condition:** Generator Running is on and `input_boolean.generator_on` is OFF
**Actions:**
- Sets `input_boolean.generator_on` to ON

**What it does:**
- Generator Running is decided on pzem-eth (voltage > 10 V for 1 s), which also logs it to Supabase
- Keeps the `generator_on` latch in step. It's used by Mains Power and the Inverter Battery Energy
  template, and holds the last known state while pzem-eth is offline.
- The "Generator started" Telegram message is sent by the Supabase power log

---

## 4. Generator Off

**File:** `automations/generator_off.yaml`

**Trigger:** `binary_sensor.outdoor_pzem_eth_generator_running` turns off, HA start, or automations reloaded
**Condition:** Generator Running is off and `input_boolean.generator_on` is ON
**Actions:**
- Sets `input_boolean.generator_on` to OFF

**What it does:**
- Generator Running turns off on pzem-eth after 10 s without generator voltage
- Tells the battery template that charging from the generator has stopped
- The "Generator stopped after 44m" Telegram message is sent by the Supabase power log

---

## 5. Inverter Power Loss

**File:** `automations/inverter_power_loss.yaml`

**Trigger:** Inverter input voltage drops below 1V for 1 second  
**Actions:**
- Calibrates utility meter `sensor.pzem_inside_power_cut_consumption` to 0

**What it does:**
- Detects when inverter loses AC power input (mains + generator both down)
- Resets energy counter to track consumption during power cut from this point forward
- Different from Mains Off: specifically monitors inverter health

---

## 6. Inverter Power Restored

**File:** `automations/inverter_power_restored.yaml`

**Trigger:** Inverter input voltage rises above 10V for 1 second  
**Actions:**
- Sends Telegram message showing energy consumed during outage
- Message includes `sensor.pzem_inside_power_cut_consumption` value

**What it does:**
- Detects when AC power returns to inverter
- Reports how much energy the inverter provided during the outage
- Helpful for tracking battery usage

**Example message:**
```
✅ Inverter power restored.
Inverter delivered 450 Wh this round.
```


## 7. Inverter Low Battery Alarm

**File:** `automations/inverter_low_battery.yaml`

**Trigger:** `sensor.pzem_inside_inverter_capacity` drops below `input_number.inverter_low_battery_alarm_threshold`  
**Condition:** `input_boolean.inverter_low_battery_alarm` must be ON  
**Actions:**
- Plays alarm sound on bedroom speaker (configurable)
- Sends Telegram: "Inverter Low Battery Alarm Triggered"

**What it does:**
- Provides audio + visual warning when battery hits critical level
- Can be toggled ON/OFF with `input_boolean.inverter_low_battery_alarm`
- More reliable than #7 because it checks the alarm toggle

---

### Automations not triggering at all
Check:
1. ESPHome devices are online and reporting data
2. All referenced sensors exist in Home Assistant
3. Conditions are met (e.g., boolean values in correct state)
4. Automation is not in "Single" mode while already running

### Telegram notifications not sending
1. Verify Telegram integration is installed and configured
2. Check bot token and chat ID are correct
3. Test service call from Developer Tools

### Power back / generator messages missing
These come from Supabase, not HA. Check the ESPs' **Power Log Last Status** sensors (200 = OK),
then the troubleshooting section in [README.md](README.md#power-log-events-not-reaching-supabase).
