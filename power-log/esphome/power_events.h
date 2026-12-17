// Power event queue for pzem-eth.
//
// State changes are queued in RAM and pushed to Supabase (public.power_ingest) in
// batches. A batch is removed from the queue only after a 2xx reply, so events
// survive Home Assistant, the network or Supabase being down. Each event carries the
// ESP uptime at which it happened; the database turns that into a timestamp, so the
// ESP needs no clock. (boot, seq) lets the database drop retried duplicates.
#pragma once

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <deque>
#include <string>

#include "esp_random.h"
#include "esp_timer.h"
#include "esphome/core/log.h"

namespace power_events {

static const char *const TAG = "power_events";

static const size_t MAX_QUEUE = 500;        // ~40 bytes each
static const size_t MAX_BATCH = 50;         // database accepts up to 100
static const double HEARTBEAT_S = 60.0;     // send even when idle, so gaps are visible
static const double BUSY_TIMEOUT_S = 30.0;  // a request that never reported back
static const double MAX_BACKOFF_S = 120.0;

struct Event {
  uint32_t seq;
  double up;  // uptime (s) when the change happened
  const char *src;
  bool on;
  float v, p, e;
};

struct State {
  std::deque<Event> queue;
  uint32_t seq = 0;
  uint32_t boot = 0;
  size_t in_flight = 0;  // events in the batch being sent
  bool busy = false;
  double busy_since = 0;
  double last_ok = -1e9;
  double next_try = 0;
  double backoff = 2.0;
  int last_status = 0;
  uint32_t dropped = 0;
};

inline State &st() {
  static State s;
  return s;
}

inline double uptime() { return esp_timer_get_time() / 1e6; }

inline uint32_t boot_id() {
  auto &s = st();
  while (s.boot == 0) s.boot = esp_random() & 0x7fffffff;  // fits a signed 32-bit int
  return s.boot;
}

// lag: seconds between the real change and its detection (filters), subtracted from the time.
inline void push(const char *src, bool on, float lag, float v, float p, float e) {
  auto &s = st();
  if (s.queue.size() >= MAX_QUEUE) {
    s.queue.pop_front();
    s.dropped++;
    if (s.in_flight > 0) s.in_flight--;
  }
  double up = uptime() - lag;
  if (up < 0) up = 0;
  s.queue.push_back({++s.seq, up, src, on, v, p, e});
  ESP_LOGI(TAG, "Queued #%u %s %s (queue %u)", (unsigned) s.seq, src, on ? "ON" : "OFF",
           (unsigned) s.queue.size());
  s.next_try = 0;  // send promptly
}

// Called from an interval. True when a request should be started now.
inline bool should_send() {
  auto &s = st();
  double now = uptime();
  if (s.busy) {
    if (now - s.busy_since < BUSY_TIMEOUT_S) return false;
    ESP_LOGW(TAG, "Request never finished; retrying");
    s.busy = false;
    s.in_flight = 0;
  }
  if (now < s.next_try) return false;
  if (s.queue.empty() && now - s.last_ok < HEARTBEAT_S) return false;
  s.busy = true;
  s.busy_since = now;
  return true;
}

inline void append_num(std::string &out, const char *key, float x, const char *fmt) {
  char buf[32];
  out += ",\"";
  out += key;
  out += "\":";
  if (std::isnan(x)) {
    out += "null";
  } else {
    snprintf(buf, sizeof(buf), fmt, x);
    out += buf;
  }
}

// Request body for POST /rest/v1/rpc/power_ingest.
inline std::string body(const char *device) {
  auto &s = st();
  s.in_flight = std::min(s.queue.size(), MAX_BATCH);
  std::string out;
  out.reserve(160 + s.in_flight * 110);
  char buf[96];
  snprintf(buf, sizeof(buf), "{\"p\":{\"device\":\"%s\",\"boot\":%u,\"up\":%.3f,\"queued\":%u,\"events\":[",
           device, (unsigned) boot_id(), uptime(), (unsigned) s.queue.size());
  out += buf;
  for (size_t i = 0; i < s.in_flight; i++) {
    const Event &ev = s.queue[i];
    if (i) out += ',';
    snprintf(buf, sizeof(buf), "{\"seq\":%u,\"src\":\"%s\",\"on\":%s,\"up\":%.3f", (unsigned) ev.seq, ev.src,
             ev.on ? "true" : "false", ev.up);
    out += buf;
    append_num(out, "v", ev.v, "%.1f");
    append_num(out, "p", ev.p, "%.1f");
    append_num(out, "e", ev.e, "%.0f");
    out += '}';
  }
  out += "]}}";
  return out;
}

// status: HTTP status, or -1 when the request failed before getting one.
inline void done(int status) {
  auto &s = st();
  s.busy = false;
  s.last_status = status;
  if (status >= 200 && status < 300) {
    size_t n = std::min(s.in_flight, s.queue.size());
    s.queue.erase(s.queue.begin(), s.queue.begin() + n);
    if (n) ESP_LOGI(TAG, "Delivered %u event(s), %u left", (unsigned) n, (unsigned) s.queue.size());
    s.last_ok = uptime();
    s.backoff = 2.0;
    s.next_try = s.queue.empty() ? 0 : uptime() + 1.0;
  } else {
    ESP_LOGW(TAG, "Send failed (status %d), %u queued, retry in %.0fs", status, (unsigned) s.queue.size(),
             s.backoff);
    s.next_try = uptime() + s.backoff;
    s.backoff = std::min(s.backoff * 2, MAX_BACKOFF_S);
  }
  s.in_flight = 0;
}

}  // namespace power_events
