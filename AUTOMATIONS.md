# Automations Documentation

This document explains each automation and how it works in your power monitoring system.

## Overview

Automations monitor PZEM sensor values and react when thresholds are crossed. They update helper states, track power cuts, and send notifications.

---

## 1. Mains On

**File:** `automations/mains_on.yaml`

**Trigger:** Grid voltage rises above 10V for 1 second  
**Action:** 
- Sets `input_boolean.mains_on` to ON
- Sends Telegram message with power cut duration and daily stats

**What it does:**
- Detects when main power is restored after a blackout
- Calculates how long the last power cut lasted using `input_datetime.last_power_cut`
- Reports daily totals (duration and count) using History Stats helpers
- Uses template to format duration nicely (e.g., "2h 15m")

**Dependencies:**
- `sensor.pzem_eth_grid_voltage` (must be updating)
- `input_boolean.mains_on` (helper)
- `input_datetime.last_power_cut` (timestamp)
- `sensor.daily_power_cuts` (History Stats)
- `sensor.daily_power_cuts_duration` (History Stats)

---

## 2. Mains Off

**File:** `automations/mains_off.yaml`

**Trigger:** Grid voltage drops below 1V for 10 seconds  
**Condition:** `input_boolean.mains_on` must be ON (already detected as online)  
**Actions:**
- Sends Telegram notification: "Power is gone"
- Records current timestamp in `input_datetime.last_power_cut`
- Resets `sensor.pzem_inside_power_cut_consumption` to 0 (utility meter calibration)
- Sets `input_boolean.mains_on` to OFF

**What it does:**
- Detects main power loss (blackout)
- Starts tracking energy consumed by inverter during the outage
- Saves timestamp so `Mains On` automation can calculate duration

**Why 10 second delay:**
- Avoids false triggers from momentary voltage dips
- Ensures sustained outage before recording

---

## 3. Generator On

**File:** `automations/generator_on.yaml`

**Trigger:** Generator voltage rises above 10V for 1 second  
**Condition:** `input_boolean.generator_on` must be OFF  
**Actions:**
- Sets `input_boolean.generator_on` to ON
- Sends Telegram: "Generator turned on"

**What it does:**
- Detects when diesel generator starts running
- Used by Inverter Battery Energy template to count generator power as "charging"

---

## 4. Generator Off

**File:** `automations/generator_off.yaml`

**Trigger:** Generator voltage drops below 1V for 10 seconds  
**Condition:** `input_boolean.generator_on` must be ON  
**Actions:**
- Sets `input_boolean.generator_on` to OFF
- Sends Telegram: "Generator turned off"

**What it does:**
- Detects when generator stops
- Tells battery template that active charging has stopped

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

### Weird timestamp calculations in Mains On
If duration shows incorrect values:
1. Verify `input_datetime.last_power_cut` was set by Mains Off automation
2. Check Home Assistant system time is correct
3. Look at template in `automations/mains_on.yaml` for calculation logic
