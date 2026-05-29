# PZem Monitoring

This repo contains all my files and config related to my PZEM Monitoring setup of my house.   
I have 6 PZEM 004Ts installed in two places. Inside and Outside my House. 

[My Youtube Tutorial Playlist](https://www.youtube.com/watch?v=0bXpywO4lls&list=PLNg1kFSan9OZHMAYNGHuGW6umvFkR7fDC&pp=0gcJCcwEOCosWNinsAgC)

## Table of Contents
- [Inside Setup](#inside-setup)
- [Outside Setup](#outside-setup)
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

## Home Assistant Helpers 
### 1. Mains On - Sensor to check if you have electricity.   
Type: Input Boolean.  

### 2. Generator On - Sensor to check if generator is running.
Type: Input Boolean.  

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

**History Stats:**
1. `sensor.daily_power_cuts` - Entity: `input_boolean.mains_on`, State filter: Off, Type: Count
2. `sensor.daily_power_cuts_duration` - Entity: `input_boolean.mains_on`, State filter: Off, Type: Time

**Template Sensors (add to `configuration.yaml`):**
- Inverter Only, Servo Only, Inverter Battery Energy, Inverter Capacity (see helpers section)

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
- **History Stats:** Only count state changes (0→1, 1→0). If state doesn't change, it won't be counted.
- **Utility Meter:** Automatically calibrates to 0 when power cuts start (inverter_power_loss automation)