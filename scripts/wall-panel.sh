#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
PANEL_DIR="${ROOT_DIR}/firmware"
IMAGE="ghcr.io/esphome/esphome:2026.9.0"
# Must match substitutions.device_name in firmware/wall-panel.yaml.
BUILD_NAME="wall-panel"
CONTAINER="wall-panel-builder-${$}"
FIRMWARE="${PANEL_DIR}/wall-panel.factory.bin"
DEFAULT_OTA_HOST="${WALL_PANEL_HOST:-wall-panel.local}"

usage() {
  cat <<'EOF'
Usage: scripts/wall-panel.sh COMMAND [TARGET]

Commands:
  check              Validate the ESPHome configuration in Docker.
  build              Validate and compile firmware, then export the factory image.
  flash [USB_PORT]   Build and flash an attached ESP32-P4 over USB.
  ota [HOST]         Build and upload over Wi-Fi (default: $WALL_PANEL_HOST
                     or wall-panel.local).

USB_PORT is optional when exactly one /dev/cu.usbmodem* device is connected.
HOST may be an IP address or hostname reachable from Docker.
EOF
}

fail() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
}

require_command() {
  command -v "$1" >/dev/null 2>&1 || fail "required command not found: $1"
}

require_secrets() {
  local secrets="${PANEL_DIR}/secrets.yaml"
  [[ -f "${secrets}" ]] && return
  cat >&2 <<EOF
Error: ${secrets} not found.

Create it from the template and fill in your values:
  cp firmware/secrets.example.yaml firmware/secrets.yaml
Generate the API encryption key with:
  openssl rand -base64 32
EOF
  exit 1
}

cleanup() {
  docker rm -f "${CONTAINER}" >/dev/null 2>&1 || true
}

create_builder() {
  docker info >/dev/null 2>&1 || fail "Docker is not running"
  docker volume create wall-panel-esphome-cache >/dev/null
  docker volume create wall-panel-esphome-build >/dev/null
  docker volume create wall-panel-idf-components >/dev/null

  docker create --name "${CONTAINER}" \
    -v wall-panel-esphome-cache:/cache \
    -v wall-panel-esphome-build:/build \
    -v wall-panel-idf-components:/components \
    -e ESPHOME_ESP_IDF_PREFIX=/cache/idf \
    -e ESPHOME_BUILD_PATH=/build \
    -e PLATFORMIO_PLATFORMS_DIR=/cache/platformio/platforms \
    -e PLATFORMIO_PACKAGES_DIR=/cache/platformio/packages \
    -e PLATFORMIO_CACHE_DIR=/cache/platformio/cache \
    --entrypoint sleep \
    "${IMAGE}" infinity >/dev/null
  docker start "${CONTAINER}" >/dev/null
  docker cp "${PANEL_DIR}/." "${CONTAINER}:/config/"
}

validate_config() {
  docker exec "${CONTAINER}" esphome config /config/wall-panel.yaml
}

build_firmware() {
  docker exec "${CONTAINER}" esphome compile --only-generate /config/wall-panel.yaml
  docker exec "${CONTAINER}" sh -c \
    "if [ -d /components/managed_components ] && [ -f /components/dependencies.lock ]; then
       rm -rf /build/${BUILD_NAME}/managed_components /build/${BUILD_NAME}/dependencies.lock
       cp -a /components/managed_components /build/${BUILD_NAME}/managed_components
       cp /components/dependencies.lock /build/${BUILD_NAME}/dependencies.lock
     fi"
  docker exec "${CONTAINER}" esphome compile /config/wall-panel.yaml
  docker exec "${CONTAINER}" sh -c \
    "rm -rf /components/managed_components /components/dependencies.lock
     cp -a /build/${BUILD_NAME}/managed_components /components/managed_components
     cp /build/${BUILD_NAME}/dependencies.lock /components/dependencies.lock"
  docker cp \
    "${CONTAINER}:/build/${BUILD_NAME}/build/firmware.factory.bin" \
    "${FIRMWARE}"
  print_hash "${FIRMWARE}"
}

print_hash() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1"
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1"
  else
    fail "neither shasum nor sha256sum is available"
  fi
}

detect_port() {
  local requested="${1:-}"
  local ports=()

  if [[ -n "${requested}" ]]; then
    [[ -e "${requested}" ]] || fail "USB port does not exist: ${requested}"
    printf '%s\n' "${requested}"
    return
  fi

  shopt -s nullglob
  ports=(/dev/cu.usbmodem*)
  shopt -u nullglob
  if (( ${#ports[@]} == 0 )); then
    fail "no /dev/cu.usbmodem* device found"
  fi
  if (( ${#ports[@]} > 1 )); then
    printf 'Multiple USB devices found:\n' >&2
    printf '  %s\n' "${ports[@]}" >&2
    fail "pass the panel USB port explicitly"
  fi
  printf '%s\n' "${ports[0]}"
}

flash_firmware() {
  local port="$1"
  local reply
  local chip_output

  require_command uvx
  if ! chip_output="$(uvx esptool --port "${port}" chip-id 2>&1)"; then
    fail "unable to communicate with the device on ${port}"
  fi
  [[ "${chip_output}" == *"ESP32-P4"* ]] || fail "device on ${port} is not an ESP32-P4"

  printf 'Firmware: %s\nUSB port: %s\nType FLASH to continue: ' "${FIRMWARE}" "${port}"
  read -r reply
  [[ "${reply}" == "FLASH" ]] || fail "flash cancelled"

  uvx esptool --port "${port}" --chip esp32p4 \
    write-flash 0x0 "${FIRMWARE}"

  for _ in {1..10}; do
    [[ -e "${port}" ]] && {
      printf 'Panel reconnected on %s.\n' "${port}"
      return
    }
    sleep 1
  done
  fail "flash succeeded, but ${port} did not reappear after reset"
}

upload_firmware() {
  local host="$1"
  local reply

  printf 'Firmware: %s\nOTA target: %s\nType OTA to continue: ' "${FIRMWARE}" "${host}"
  read -r reply
  [[ "${reply}" == "OTA" ]] || fail "OTA upload cancelled"

  docker exec "${CONTAINER}" esphome upload /config/wall-panel.yaml \
    --device "${host}" \
    --ota-platform esphome
}

main() {
  local command="${1:-}"
  local target="${2:-}"

  case "${command}" in
    check | build | flash | ota) ;;
    -h | --help | help)
      usage
      return
      ;;
    *)
      usage >&2
      exit 2
      ;;
  esac
  if [[ "${command}" != "flash" && "${command}" != "ota" && -n "${target}" ]]; then
    fail "a target is accepted only by the flash and ota commands"
  fi

  require_command docker
  require_secrets
  trap cleanup EXIT
  create_builder
  validate_config

  if [[ "${command}" == "check" ]]; then
    return
  fi

  build_firmware
  if [[ "${command}" == "flash" ]]; then
    flash_firmware "$(detect_port "${target}")"
  elif [[ "${command}" == "ota" ]]; then
    upload_firmware "${target:-${DEFAULT_OTA_HOST}}"
  fi
}

main "$@"
