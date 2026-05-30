#!/usr/bin/env bash

set -Eeuo pipefail
IFS=$'\n\t'

PROGRAM_NAME="unifi-cam-volume-alert"
CONFIG_FILE="${CONFIG_FILE:-/etc/default/unifi-cam-volume-alert}"
MODE="monitor"
STOP_REQUESTED=0
LAST_SAMPLE_ALERT_SENT=0

usage() {
  cat <<USAGE
Usage: $PROGRAM_NAME [--config PATH] [--check-config] [--once]

Monitors an RTSP camera stream and sends a Pushover notification when the
measured mean audio volume is at or above VOLUME_THRESHOLD.

Options:
  --config PATH    Load configuration from PATH instead of $CONFIG_FILE
  --check-config  Validate configuration and dependencies, then exit
  --once          Take one sample, send an alert if needed, then exit
  --help          Show this help
USAGE
}

parse_args() {
  while (($#)); do
    case "$1" in
      --config)
        [[ $# -ge 2 ]] || {
          printf 'Missing value for --config\n' >&2
          exit 64
        }
        CONFIG_FILE="$2"
        shift 2
        ;;
      --check-config)
        MODE="check"
        shift
        ;;
      --once)
        MODE="once"
        shift
        ;;
      --help|-h)
        usage
        exit 0
        ;;
      *)
        printf 'Unknown argument: %s\n\n' "$1" >&2
        usage >&2
        exit 64
        ;;
    esac
  done
}

load_config() {
  if [[ -r "$CONFIG_FILE" ]]; then
    # shellcheck source=/dev/null
    . "$CONFIG_FILE"
  elif [[ "${CONFIG_FILE_REQUIRED:-false}" == "true" ]]; then
    printf 'Configuration file is not readable: %s\n' "$CONFIG_FILE" >&2
    exit 78
  fi
}

set_defaults() {
  : "${SAMPLE_WINDOW:=10}"
  : "${SAMPLE_INTERVAL:=0}"
  : "${SILENCE_VOLUME_DBFS:=-120}"
  : "${VOLUME_THRESHOLD:=-22}"
  : "${ALERT_SNOOZE_SECONDS:=120}"
  : "${ERROR_BACKOFF_SECONDS:=15}"
  : "${CAMERA_NAME:=My camera}"
  : "${LOG_FILE=/var/log/unifi-cam-volume-alert.log}"
  : "${FFMPEG_BIN:=ffmpeg}"
  : "${CURL_BIN:=curl}"
  : "${AWK_BIN:=awk}"
  : "${RTSP_TRANSPORT:=tcp}"
  : "${FFMPEG_READ_TIMEOUT_SECONDS:=20}"
  : "${PUSHOVER_ENABLED:=true}"
  : "${PUSHOVER_API_URL:=https://api.pushover.net/1/messages.json}"
  : "${PUSHOVER_TIMEOUT_SECONDS:=10}"
  : "${PUSHOVER_RETRY_ATTEMPTS:=3}"
  : "${PUSHOVER_RETRY_DELAY_SECONDS:=5}"
  : "${PUSHOVER_PRIORITY:=0}"
  : "${PUSHOVER_DEVICE:=}"
  : "${PUSHOVER_SOUND:=}"
  : "${PUSHOVER_URL:=}"
  : "${PUSHOVER_URL_TITLE:=}"
  : "${PUSHOVER_TTL_SECONDS:=}"
  : "${PUSHOVER_EMERGENCY_RETRY_SECONDS:=}"
  : "${PUSHOVER_EMERGENCY_EXPIRE_SECONDS:=}"
  if [[ -z "${ALERT_BODY_TEMPLATE+x}" ]]; then
    ALERT_BODY_TEMPLATE='Sound detected on {camera}: mean volume {volume} dBFS (threshold {threshold} dBFS)'
  fi
  if [[ -z "${ALERT_TITLE_TEMPLATE+x}" ]]; then
    ALERT_TITLE_TEMPLATE='Sound alert: {camera}'
  fi
}

timestamp() {
  date '+%Y-%m-%d %H:%M:%S%z'
}

log() {
  local level="$1"
  shift

  local line
  line="[$(timestamp)] [$level] $*"
  printf '%s\n' "$line" >&2

  if [[ -n "${LOG_FILE:-}" ]]; then
    if ! printf '%s\n' "$line" >> "$LOG_FILE"; then
      printf '[%s] [ERROR] Failed to write log file: %s\n' "$(timestamp)" "$LOG_FILE" >&2
    fi
  fi
}

die() {
  log ERROR "$*"
  exit 78
}

setup_logging() {
  [[ -n "${LOG_FILE:-}" ]] || return 0

  local log_dir
  log_dir="$(dirname "$LOG_FILE")"
  [[ -d "$log_dir" ]] || mkdir -p "$log_dir" || die "Unable to create log directory: $log_dir"
  touch "$LOG_FILE" || die "Unable to create log file: $LOG_FILE"
  [[ -w "$LOG_FILE" ]] || die "Log file is not writable: $LOG_FILE"
}

is_number() {
  [[ "$1" =~ ^-?[0-9]+([.][0-9]+)?$ ]]
}

is_non_negative_number() {
  is_number "$1" && "$AWK_BIN" -v value="$1" 'BEGIN { exit !(value >= 0) }'
}

is_positive_number() {
  is_number "$1" && "$AWK_BIN" -v value="$1" 'BEGIN { exit !(value > 0) }'
}

is_non_negative_integer() {
  [[ "$1" =~ ^[0-9]+$ ]]
}

is_positive_integer() {
  [[ "$1" =~ ^[1-9][0-9]*$ ]]
}

is_integer() {
  [[ "$1" =~ ^-?[0-9]+$ ]]
}

is_boolean() {
  case "$1" in
    true|TRUE|True|1|yes|YES|Yes|on|ON|On|false|FALSE|False|0|no|NO|No|off|OFF|Off)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

bool_true() {
  case "$1" in
    true|TRUE|True|1|yes|YES|Yes|on|ON|On)
      return 0
      ;;
    false|FALSE|False|0|no|NO|No|off|OFF|Off)
      return 1
      ;;
    *)
      return 2
      ;;
  esac
}

require_config_value() {
  local name="$1"
  local value="${!name-}"
  [[ -n "$value" ]] || die "Missing required configuration value: $name"
}

resolve_command() {
  local configured="$1"
  local resolved

  resolved="$(command -v "$configured" 2>/dev/null)" || die "Required command not found: $configured"
  printf '%s\n' "$resolved"
}

validate_config() {
  require_config_value RTSP_URL

  is_positive_number "$SAMPLE_WINDOW" || die "SAMPLE_WINDOW must be greater than 0"
  is_non_negative_number "$SAMPLE_INTERVAL" || die "SAMPLE_INTERVAL must be 0 or greater"
  is_number "$SILENCE_VOLUME_DBFS" || die "SILENCE_VOLUME_DBFS must be a number"
  "$AWK_BIN" -v value="$SILENCE_VOLUME_DBFS" 'BEGIN { exit !(value <= 0) }' || die "SILENCE_VOLUME_DBFS must be 0 or a negative dBFS value"
  is_number "$VOLUME_THRESHOLD" || die "VOLUME_THRESHOLD must be a number"
  "$AWK_BIN" -v value="$VOLUME_THRESHOLD" 'BEGIN { exit !(value <= 0) }' || die "VOLUME_THRESHOLD must be 0 or a negative dBFS value"
  is_non_negative_number "$ALERT_SNOOZE_SECONDS" || die "ALERT_SNOOZE_SECONDS must be 0 or greater"
  is_non_negative_number "$ERROR_BACKOFF_SECONDS" || die "ERROR_BACKOFF_SECONDS must be 0 or greater"
  is_positive_integer "$FFMPEG_READ_TIMEOUT_SECONDS" || die "FFMPEG_READ_TIMEOUT_SECONDS must be a positive integer"
  is_positive_number "$PUSHOVER_TIMEOUT_SECONDS" || die "PUSHOVER_TIMEOUT_SECONDS must be greater than 0"
  is_positive_integer "$PUSHOVER_RETRY_ATTEMPTS" || die "PUSHOVER_RETRY_ATTEMPTS must be a positive integer"
  is_non_negative_number "$PUSHOVER_RETRY_DELAY_SECONDS" || die "PUSHOVER_RETRY_DELAY_SECONDS must be 0 or greater"
  if ((PUSHOVER_RETRY_ATTEMPTS > 1)); then
    "$AWK_BIN" -v value="$PUSHOVER_RETRY_DELAY_SECONDS" 'BEGIN { exit !(value >= 5) }' || die "PUSHOVER_RETRY_DELAY_SECONDS must be at least 5 when retries are enabled"
  fi
  is_boolean "$PUSHOVER_ENABLED" || die "PUSHOVER_ENABLED must be true or false"
  is_integer "$PUSHOVER_PRIORITY" || die "PUSHOVER_PRIORITY must be an integer from -2 through 2"
  case "$PUSHOVER_PRIORITY" in
    -2|-1|0|1|2) ;;
    *) die "PUSHOVER_PRIORITY must be one of -2, -1, 0, 1, or 2" ;;
  esac
  if [[ -n "$PUSHOVER_TTL_SECONDS" ]]; then
    is_positive_integer "$PUSHOVER_TTL_SECONDS" || die "PUSHOVER_TTL_SECONDS must be a positive integer when set"
  fi
  if [[ "$PUSHOVER_PRIORITY" == "2" ]]; then
    is_positive_integer "$PUSHOVER_EMERGENCY_RETRY_SECONDS" || die "PUSHOVER_EMERGENCY_RETRY_SECONDS must be set to at least 30 when PUSHOVER_PRIORITY=2"
    ((PUSHOVER_EMERGENCY_RETRY_SECONDS >= 30)) || die "PUSHOVER_EMERGENCY_RETRY_SECONDS must be at least 30"
    is_positive_integer "$PUSHOVER_EMERGENCY_EXPIRE_SECONDS" || die "PUSHOVER_EMERGENCY_EXPIRE_SECONDS must be set when PUSHOVER_PRIORITY=2"
    ((PUSHOVER_EMERGENCY_EXPIRE_SECONDS <= 10800)) || die "PUSHOVER_EMERGENCY_EXPIRE_SECONDS must be at most 10800"
  fi

  if bool_true "$PUSHOVER_ENABLED"; then
    require_config_value PUSHOVER_APP_TOKEN
    require_config_value PUSHOVER_USER_KEY
  fi
}

resolve_dependencies() {
  AWK_BIN="$(resolve_command "$AWK_BIN")"
  FFMPEG_BIN="$(resolve_command "$FFMPEG_BIN")"

  if bool_true "$PUSHOVER_ENABLED"; then
    CURL_BIN="$(resolve_command "$CURL_BIN")"
  fi
}

truncate_text() {
  local value="$1"
  local max_length="${2:-240}"
  value="${value//$'\n'/ }"

  if ((${#value} > max_length)); then
    printf '%s...' "${value:0:max_length}"
  else
    printf '%s' "$value"
  fi
}

redact_secret() {
  local value="$1"

  if ((${#value} <= 6)); then
    printf '****'
  else
    printf '***%s' "${value: -6}"
  fi
}

parse_mean_volume() {
  # shellcheck disable=SC2016
  "$AWK_BIN" -v silence="$SILENCE_VOLUME_DBFS" '
    /mean_volume:/ {
      for (i = 1; i <= NF; i++) {
        if ($i == "mean_volume:") {
          value = $(i + 1)
        }
      }
    }
    END {
      if (value ~ /^-?[0-9]+(\.[0-9]+)?$/) {
        print value
      } else if (value == "-inf") {
        print silence
      } else {
        exit 1
      }
    }
  '
}

last_non_empty_line() {
  # shellcheck disable=SC2016
  "$AWK_BIN" 'NF { line = $0 } END { print line }'
}

measure_volume() {
  local output status volume timeout_us summary
  timeout_us=$((FFMPEG_READ_TIMEOUT_SECONDS * 1000000))

  local -a ffmpeg_cmd=(
    "$FFMPEG_BIN"
    -nostdin
    -hide_banner
    -loglevel info
    -rtsp_transport "$RTSP_TRANSPORT"
    -rw_timeout "$timeout_us"
    -i "$RTSP_URL"
    -t "$SAMPLE_WINDOW"
    -vn
    -af volumedetect
    -f null
    -
  )

  set +e
  output="$("${ffmpeg_cmd[@]}" 2>&1)"
  status=$?
  set -e

  if ((status != 0)); then
    summary="$(printf '%s\n' "$output" | last_non_empty_line)"
    log WARN "ffmpeg sample failed with status $status: $(truncate_text "$summary")"
    return 1
  fi

  if ! volume="$(printf '%s\n' "$output" | parse_mean_volume)"; then
    summary="$(printf '%s\n' "$output" | last_non_empty_line)"
    log WARN "ffmpeg completed without a parseable mean volume: $(truncate_text "$summary")"
    return 1
  fi

  printf '%s\n' "$volume"
}

volume_exceeds_threshold() {
  "$AWK_BIN" -v volume="$1" -v threshold="$2" 'BEGIN { exit !(volume >= threshold) }'
}

render_template() {
  local template="$1"
  local volume="$2"

  template="${template//\{camera\}/$CAMERA_NAME}"
  template="${template//\{volume\}/$volume}"
  template="${template//\{threshold\}/$VOLUME_THRESHOLD}"
  printf '%s\n' "$template"
}

render_alert_body() {
  render_template "$ALERT_BODY_TEMPLATE" "$1"
}

render_alert_title() {
  render_template "$ALERT_TITLE_TEMPLATE" "$1"
}

pushover_response_success() {
  [[ "$1" =~ \"status\"[[:space:]]*:[[:space:]]*1 ]]
}

pushover_failure_retryable() {
  local curl_status="$1"
  local http_code="$2"

  if ((curl_status != 0)); then
    return 0
  fi

  [[ "$http_code" =~ ^5[0-9][0-9]$ || "$http_code" == "000" ]]
}

send_alert() {
  local volume="$1"
  local body title response status http_code response_body attempt recipient

  body="$(render_alert_body "$volume")"
  title="$(render_alert_title "$volume")"

  if ! bool_true "$PUSHOVER_ENABLED"; then
    log INFO "Alert suppressed because PUSHOVER_ENABLED=false: $body"
    return 0
  fi

  recipient="$(redact_secret "$PUSHOVER_USER_KEY")"
  attempt=1
  while ((attempt <= PUSHOVER_RETRY_ATTEMPTS)); do
    local -a curl_args=(
      "$CURL_BIN"
      --silent
      --show-error
      --connect-timeout "$PUSHOVER_TIMEOUT_SECONDS"
      --max-time "$PUSHOVER_TIMEOUT_SECONDS"
      --write-out $'\n%{http_code}'
      --request POST
      --data-urlencode "token=$PUSHOVER_APP_TOKEN"
      --data-urlencode "user=$PUSHOVER_USER_KEY"
      --data-urlencode "message=$body"
      --data-urlencode "priority=$PUSHOVER_PRIORITY"
    )

    [[ -n "$title" ]] && curl_args+=(--data-urlencode "title=$title")
    [[ -n "$PUSHOVER_DEVICE" ]] && curl_args+=(--data-urlencode "device=$PUSHOVER_DEVICE")
    [[ -n "$PUSHOVER_SOUND" ]] && curl_args+=(--data-urlencode "sound=$PUSHOVER_SOUND")
    [[ -n "$PUSHOVER_URL" ]] && curl_args+=(--data-urlencode "url=$PUSHOVER_URL")
    [[ -n "$PUSHOVER_URL_TITLE" ]] && curl_args+=(--data-urlencode "url_title=$PUSHOVER_URL_TITLE")
    [[ -n "$PUSHOVER_TTL_SECONDS" ]] && curl_args+=(--data-urlencode "ttl=$PUSHOVER_TTL_SECONDS")
    if [[ "$PUSHOVER_PRIORITY" == "2" ]]; then
      curl_args+=(--data-urlencode "retry=$PUSHOVER_EMERGENCY_RETRY_SECONDS")
      curl_args+=(--data-urlencode "expire=$PUSHOVER_EMERGENCY_EXPIRE_SECONDS")
    fi
    curl_args+=("$PUSHOVER_API_URL")

    set +e
    response="$("${curl_args[@]}" 2>&1)"
    status=$?
    set -e

    http_code="${response##*$'\n'}"
    response_body="${response%$'\n'"$http_code"}"

    if ((status == 0)) && [[ "$http_code" == "200" ]] && pushover_response_success "$response_body"; then
      log INFO "Pushover alert sent to $recipient"
      return 0
    fi

    log WARN "Pushover alert failed for $recipient (attempt $attempt/$PUSHOVER_RETRY_ATTEMPTS, curl status $status, HTTP $http_code): $(truncate_text "$response_body")"

    if ! pushover_failure_retryable "$status" "$http_code"; then
      return 1
    fi

    if ((attempt < PUSHOVER_RETRY_ATTEMPTS)); then
      sleep_interruptible "$PUSHOVER_RETRY_DELAY_SECONDS"
    fi
    attempt=$((attempt + 1))
  done

  return 1
}

sleep_interruptible() {
  local seconds="$1"
  "$AWK_BIN" -v value="$seconds" 'BEGIN { exit !(value > 0) }' || return 0
  sleep "$seconds" || true
}

handle_signal() {
  STOP_REQUESTED=1
  log INFO "Shutdown requested"
}

run_sample() {
  local volume="$1"

  LAST_SAMPLE_ALERT_SENT=0
  log INFO "Mean volume: ${volume} dBFS"
  if volume_exceeds_threshold "$volume" "$VOLUME_THRESHOLD"; then
    log WARN "Threshold exceeded: ${volume} dBFS >= ${VOLUME_THRESHOLD} dBFS"
    if send_alert "$volume"; then
      LAST_SAMPLE_ALERT_SENT=1
      return 0
    fi
    log ERROR "Alert delivery failed"
    return 1
  fi

  return 0
}

monitor_loop() {
  local volume sample_result

  trap handle_signal INT TERM
  log INFO "Starting monitor for $CAMERA_NAME: sample=${SAMPLE_WINDOW}s threshold=${VOLUME_THRESHOLD}dBFS transport=$RTSP_TRANSPORT"

  while ((STOP_REQUESTED == 0)); do
    if volume="$(measure_volume)"; then
      if run_sample "$volume"; then
        sample_result=0
      else
        sample_result=$?
      fi

      if ((sample_result == 0 && LAST_SAMPLE_ALERT_SENT == 1)); then
        sleep_interruptible "$ALERT_SNOOZE_SECONDS"
      elif ((sample_result != 0)); then
        sleep_interruptible "$ERROR_BACKOFF_SECONDS"
      else
        sleep_interruptible "$SAMPLE_INTERVAL"
      fi
    else
      sleep_interruptible "$ERROR_BACKOFF_SECONDS"
    fi
  done

  log INFO "Monitor stopped"
}

run_once() {
  local volume sample_result

  if ! volume="$(measure_volume)"; then
    return 1
  fi

  if run_sample "$volume"; then
    return 0
  else
    sample_result=$?
    return "$sample_result"
  fi
}

main() {
  parse_args "$@"
  load_config
  set_defaults
  setup_logging
  resolve_dependencies
  validate_config

  case "$MODE" in
    check)
      log INFO "Configuration check passed"
      ;;
    once)
      run_once
      ;;
    monitor)
      monitor_loop
      ;;
    *)
      die "Unknown mode: $MODE"
      ;;
  esac
}

main "$@"
