# shellcheck shell=bash
# Shared Telegram Bot API config, identity, and HTTP helpers for the direct
# self-hosted Telegram channel: bin/fm-telegram-send.sh (outgoing) and
# bin/fm-procevent-telegram.sh (incoming, via the generic process-event
# runner).
#
# This is NOT Relay/X mode (AGENTS.md section 14, the FMX_/x-/fm-x- hosted
# X/Discord integration): a separate, self-hosted channel that talks directly
# to api.telegram.org with the captain's own bot token, with no hosted broker,
# no pairing dashboard, and no shared activation flag. The only thing reused
# from the Relay surface is its .env key reader (see below); nothing else here
# depends on Relay, and nothing here changes Relay's files or behavior.
#
# Sourced, never executed. It defines:
#   fmt_load_config               - resolve FMT_TOKEN, FMT_ALLOWED, and
#                                    FMT_HOME_CHANNEL from TELEGRAM_BOT_TOKEN,
#                                    TELEGRAM_ALLOWED_USERS, and
#                                    TELEGRAM_HOME_CHANNEL (env wins over the
#                                    home's .env, mirroring fmx_load_config's
#                                    resolution order)
#   fmt_sender_allowed <user-id>  - true when <user-id> is listed in
#                                    TELEGRAM_ALLOWED_USERS
#   fmt_source_id                 - the canonical procevent source id for the
#                                    configured bot token: a stable hash, never
#                                    the raw token
#   fmt_api_url <method>          - build https://api.telegram.org/bot<token>/<method>
#   fmt_call <timeout> <body-file> <curl-arg>...  - bounded-timeout curl call
#                                    against the Bot API, printing the HTTP
#                                    status code on stdout exactly as
#                                    `-w '%{http_code}'` would; the caller
#                                    supplies the method URL as the last
#                                    <curl-arg>
#
# TLS is never weakened here: every call relies on curl's own default
# certificate verification (no -k/--insecure, no custom CA, no disabled
# hostname check). A bot token and message content travel over this
# connection, so skipping verification would expose both to interception.
# Callers must never add -k/--insecure to a call built on fmt_call.
#
# Callers must have FM_HOME set before calling fmt_load_config.

FMT_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# fm-x-lib.sh's fmx_env_get is this codebase's one .env-key reader, already
# reused read-only by non-Relay callers (fm-bootstrap.sh, fm-teardown.sh,
# fm-public-followup-lib.sh) for secrets that have nothing to do with Relay.
# Sourcing it here follows that same precedent instead of hand-rolling a
# second copy of the same parsing rules (last-assignment-wins, optional
# "export ", quote stripping).
# shellcheck source=bin/fm-x-lib.sh
. "$FMT_LIB_DIR/fm-x-lib.sh"

FMT_API_BASE=${FMT_API_BASE:-https://api.telegram.org}

fmt_load_config() {
  local env_file="${FMT_ENV_FILE:-$FM_HOME/.env}" raw
  if [ -n "${TELEGRAM_BOT_TOKEN+x}" ]; then
    FMT_TOKEN=${TELEGRAM_BOT_TOKEN-}
  else
    FMT_TOKEN=$(fmx_env_get TELEGRAM_BOT_TOKEN "$env_file")
  fi
  if [ -n "${TELEGRAM_ALLOWED_USERS+x}" ]; then
    raw=${TELEGRAM_ALLOWED_USERS-}
  else
    raw=$(fmx_env_get TELEGRAM_ALLOWED_USERS "$env_file")
  fi
  # Accept either comma- or whitespace-separated ids; fmt_sender_allowed just
  # walks this as a space-separated word list.
  # shellcheck disable=SC2034 # read by fmt_sender_allowed after sourcing.
  FMT_ALLOWED=$(printf '%s' "$raw" | tr ',' ' ')
  if [ -n "${TELEGRAM_HOME_CHANNEL+x}" ]; then
    # shellcheck disable=SC2034 # read by callers (fm-telegram-send.sh) after sourcing.
    FMT_HOME_CHANNEL=${TELEGRAM_HOME_CHANNEL-}
  else
    # shellcheck disable=SC2034 # read by callers (fm-telegram-send.sh) after sourcing.
    FMT_HOME_CHANNEL=$(fmx_env_get TELEGRAM_HOME_CHANNEL "$env_file")
  fi
}

# fmt_sender_allowed <user-id>: a real security boundary, not a convenience
# filter - an id absent from TELEGRAM_ALLOWED_USERS must never be treated as a
# captain message. Exact-match against the configured list only.
fmt_sender_allowed() {
  local id=${1-} entry
  [ -n "$id" ] || return 1
  for entry in $FMT_ALLOWED; do
    [ "$entry" = "$id" ] && return 0
  done
  return 1
}

# A stable identity for procevent's machine-wide one-owner-per-source rule,
# derived from the token rather than any caller-supplied string - mirroring
# how bin/fm-procevent-lavish.sh keys a source on physical identity instead of
# a display name. Never the raw token: this id ends up in file names, wake
# event lines, and the watcher's own pane output.
fmt_source_id() {
  [ -n "${FMT_TOKEN:-}" ] || return 1
  if command -v shasum >/dev/null 2>&1; then
    printf 'telegram-%s\n' "$(printf '%s' "$FMT_TOKEN" | shasum -a 256 | awk '{print substr($1,1,16)}')"
  else
    printf 'telegram-%s\n' "$(printf '%s' "$FMT_TOKEN" | sha256sum | awk '{print substr($1,1,16)}')"
  fi
}

fmt_api_url() {
  [ -n "${FMT_TOKEN:-}" ] || return 1
  printf '%s/bot%s/%s\n' "$FMT_API_BASE" "$FMT_TOKEN" "$1"
}

# fmt_call <timeout-secs> <body-file> <curl-arg>...: a bounded, verified-TLS
# call against the Bot API. Prints the HTTP status code on stdout; the body
# lands in <body-file>. The caller passes whatever curl needs for the request
# shape (-G --data-urlencode ... for a GET, -F field=value for a multipart
# POST) plus the target URL as the final argument (normally built with
# fmt_api_url). A transport failure (DNS, TLS, timeout) prints nothing and
# returns nonzero rather than a fabricated status code, so callers can tell
# "the network never answered" apart from a real HTTP error.
fmt_call() {
  local timeout=$1 body_file=$2
  shift 2
  curl -sS -m "$timeout" -o "$body_file" -w '%{http_code}' "$@"
}
