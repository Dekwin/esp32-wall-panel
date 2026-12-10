#pragma once

#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>

#include "esphome/core/component.h"

namespace esphome::event_history {

class SensorHistory : public Component {
 public:
  struct Entry {
    uint32_t timestamp{0};
    float value{NAN};
  };

  void record_number(size_t channel, uint32_t timestamp, float value) {
    if (!valid_channel_(channel) || timestamp == 0 || std::isnan(value)) return;
    this->prune(channel, timestamp);

    if (counts_[channel] > 0) {
      const size_t newest = (starts_[channel] + counts_[channel] - 1) % CAPACITY;
      if (entries_[channel][newest].timestamp == timestamp) {
        entries_[channel][newest].value = value;
        return;
      }
    }
    this->push_(channel, timestamp, value);
  }

  void observe_bool(size_t channel, uint32_t timestamp, bool value) {
    if (!valid_channel_(channel)) return;
    if (!bool_initialized_[channel]) {
      bool_initialized_[channel] = true;
      bool_states_[channel] = value;
      return;
    }
    if (bool_states_[channel] == value) return;

    bool_states_[channel] = value;
    if (timestamp == 0) return;
    this->prune(channel, timestamp);
    this->push_(channel, timestamp, value ? 1.0f : 0.0f);
  }

  void prune(size_t channel, uint32_t now) {
    if (!valid_channel_(channel) || now == 0) return;
    while (counts_[channel] > 0) {
      const auto &oldest = entries_[channel][starts_[channel]];
      if (oldest.timestamp <= now && now - oldest.timestamp <= RETENTION_SECONDS) break;
      starts_[channel] = (starts_[channel] + 1) % CAPACITY;
      counts_[channel]--;
    }
  }

  size_t size(size_t channel) const {
    return valid_channel_(channel) ? counts_[channel] : 0;
  }

  const Entry *newest(size_t channel, size_t offset) const {
    if (!valid_channel_(channel) || offset >= counts_[channel]) return nullptr;
    const size_t index = (starts_[channel] + counts_[channel] - 1 - offset) % CAPACITY;
    return &entries_[channel][index];
  }

  bool has_bool_state(size_t channel) const {
    return valid_channel_(channel) && bool_initialized_[channel];
  }

  bool bool_state(size_t channel) const {
    return valid_channel_(channel) && bool_states_[channel];
  }

 private:
  static constexpr size_t CHANNEL_COUNT = 7;
  static constexpr size_t CAPACITY = 100;
  static constexpr uint32_t RETENTION_SECONDS = 24U * 60U * 60U;
  static_assert(CHANNEL_COUNT <= UINT8_MAX, "channel metadata requires uint8_t indexes");
  static_assert(CAPACITY <= UINT8_MAX, "history capacity requires uint8_t indexes");

  bool valid_channel_(size_t channel) const { return channel < CHANNEL_COUNT; }

  void push_(size_t channel, uint32_t timestamp, float value) {
    size_t index;
    if (counts_[channel] < CAPACITY) {
      index = (starts_[channel] + counts_[channel]) % CAPACITY;
      counts_[channel]++;
    } else {
      index = starts_[channel];
      starts_[channel] = (starts_[channel] + 1) % CAPACITY;
    }
    entries_[channel][index] = {timestamp, value};
  }

  std::array<std::array<Entry, CAPACITY>, CHANNEL_COUNT> entries_{};
  std::array<uint8_t, CHANNEL_COUNT> starts_{};
  std::array<uint8_t, CHANNEL_COUNT> counts_{};
  std::array<bool, CHANNEL_COUNT> bool_initialized_{};
  std::array<bool, CHANNEL_COUNT> bool_states_{};
};

}  // namespace esphome::event_history
