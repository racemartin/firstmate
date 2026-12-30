#!/usr/bin/env bash
# Telegram adapter for the generic process-to-event runner (bin/fm-procevent.sh).
#
# Usage:
#   fm-procevent-telegram.sh arm
#   fm-procevent-telegram.sh poll <source-id>
#   fm-procevent-telegram.sh terminal <result-file>
#   fm-procevent-telegram.sh source-id
#   fm-procevent-telegram.sh retire
#
# This is the incoming half of the direct self-hosted Telegram channel
# described in bin/fm-telegram-lib.sh - NOT Relay/X mode. `poll` wraps
# Telegram's own native long-poll (`GET getUpdates?timeout=<N>&offset=<N>`),
# which blocks server-side for up to <N> seconds, so it fits this runner's
# contract exactly: it blocks in the child process, never in firstmate's
# foreground turn.
#
# arm        Register this bot's getUpdates poll as a procevent source. Needs
#            TELEGRAM_BOT_TOKEN and a non-empty TELEGRAM_ALLOWED_USERS (see
#            bin/fm-telegram-lib.sh); refuses to arm with an empty allowlist
#            rather than silently accepting messages from anyone.
# poll       The registered argv: one getUpdates long-poll. Prints nothing and
#            exits nonzero ("no-result" to the generic runner - no wake) on a
#            timeout, a transport failure, or a batch with no update from an
#            allowed sender. Prints one block per newly captured ALLOWED
#            update and exits 0 otherwise. Blocks are separated by a line
#            containing only `---` and look like:
#              update_id: 100
#              from_id: 555123456
#              from_username: rafael
#              chat_id: 555123456
#              type: text
#              text:
#              <message text, to end of block>
#            A photo or document block replaces the last two lines with
#            `type: photo` / `type: document`, `file_id: <id>`, an optional
#            `filename:` (document only), and `caption:` (the message's own
#            caption field, may be empty). An update that is none of
#            text/photo/document (sticker, voice, video, location, etc.) is
#            out of scope: its offset still advances but it is never captured
#            and never produces a block.
# terminal   Always exits 1: a Telegram long-poll source never ends on its
#            own, so the generic runner never auto-retires it. Telegram
#            retries forever through the runner's own reconcile cycle instead.
# source-id  Print the canonical source id (see bin/fm-telegram-lib.sh
#            fmt_source_id) for the currently configured bot token.
# retire     Drop the registration and this adapter's own durable offset and
#            error-dedup state for the configured bot token.
#
# OFFSET AND LOSS, stated plainly. Telegram's offset is this adapter's only
# durability mechanism: it is written to state/<source-id>.telegram-offset
# immediately after a successful getUpdates call, before the filtered allowed
# updates are printed to stdout. A crash between that write and the generic
# runner reading this process's stdout loses the batch - Telegram will never
# resend an update once an offset past it has been acknowledged. Never
# describe this adapter as at-least-once, no-loss, or lossless; it proves only
# that the OFFSET advance and the captured print happen in that fixed order.
# The very first poll after `arm` is a special case: it discovers whatever
# backlog Telegram already has queued (for example, the message the captain
# sent while reading the chat id off a manual getUpdates call) and
# acknowledges it without reporting it as a new wake, so turning the channel
# on never surfaces old queued messages as if they just arrived.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
# shellcheck source=bin/fm-telegram-lib.sh
. "$SCRIPT_DIR/fm-telegram-lib.sh"

die() { printf 'error: %s\n' "$1" >&2; exit 1; }
usage() { sed -n '2,49p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 2; }

cmd_source_id() {
  fmt_load_config
  [ -n "$FMT_TOKEN" ] || die "TELEGRAM_BOT_TOKEN is not set (env or $FM_HOME/.env)"
  fmt_source_id
}

cmd_arm() {
  [ "$#" -eq 0 ] || usage
  command -v curl >/dev/null 2>&1 || die "curl is not installed"
  command -v jq >/dev/null 2>&1 || die "jq is not installed"
  fmt_load_config
  [ -n "$FMT_TOKEN" ] || die "TELEGRAM_BOT_TOKEN is not set (env or $FM_HOME/.env)"
  [ -n "${FMT_ALLOWED// /}" ] || die "TELEGRAM_ALLOWED_USERS is empty - refusing to arm with no sender allowlist"
  local id; id=$(fmt_source_id) || die "cannot derive a source id"
  "$SCRIPT_DIR/fm-procevent.sh" register telegram "$id" -- \
    "$SCRIPT_DIR/fm-procevent-telegram.sh" poll "$id" || exit 1
  printf 'armed: %s\n' "$id"
}

cmd_retire() {
  [ "$#" -eq 0 ] || usage
  fmt_load_config
  [ -n "$FMT_TOKEN" ] || die "TELEGRAM_BOT_TOKEN is not set (env or $FM_HOME/.env)"
  local id; id=$(fmt_source_id) || die "cannot derive a source id"
  "$SCRIPT_DIR/fm-procevent.sh" retire "$id"
  rm -f -- "$STATE/$id.telegram-offset" "$STATE/$id.telegram-poll.error" 2>/dev/null || true
}

# Never terminal: Telegram's long-poll has no notion of "this source is done".
cmd_terminal() {
  return 1
}

cmd_poll() {
  local id=${1-}
  [ -n "$id" ] || usage
  case "$id" in */*|*$'\n'*) die "invalid source id: $id" ;; esac
  fmt_load_config
  [ -n "$FMT_TOKEN" ] || exit 1

  local offset_file="$STATE/$id.telegram-offset" error_file="$STATE/$id.telegram-poll.error"
  local first_run=1 offset=0
  if [ -f "$offset_file" ]; then
    first_run=0
    offset=$(cat "$offset_file" 2>/dev/null)
    case "$offset" in ''|*[!0-9]*) offset=0 ;; esac
  fi

  local poll_timeout=${FMT_POLL_TIMEOUT_SECS:-25}
  case "$poll_timeout" in ''|*[!0-9]*) poll_timeout=25 ;; esac
  [ "$poll_timeout" -ge 5 ] 2>/dev/null || poll_timeout=5
  [ "$poll_timeout" -le 50 ] 2>/dev/null || poll_timeout=50
  local curl_timeout=$((poll_timeout + 10))

  local body_file
  body_file=$(mktemp "${TMPDIR:-/tmp}/fm-telegram-poll.XXXXXX") || exit 1
  trap 'rm -f "$body_file"' EXIT

  local curl_args=(-G --data-urlencode "timeout=$poll_timeout" --data-urlencode 'allowed_updates=["message"]')
  [ "$first_run" -eq 0 ] && curl_args+=(--data-urlencode "offset=$offset")

  local code
  code=$(fmt_call "$curl_timeout" "$body_file" "${curl_args[@]}" "$(fmt_api_url getUpdates)") || exit 1

  if [ "$code" != 200 ]; then
    local desc msg
    desc=$(jq -r '.description // empty' "$body_file" 2>/dev/null) || desc=
    msg="telegram getUpdates error (HTTP $code)${desc:+: $desc}"
    if [ "$(cat "$error_file" 2>/dev/null)" != "$msg" ]; then
      printf '%s\n' "$msg" > "$error_file" 2>/dev/null || true
      printf '%s\n' "$msg"
      exit 0
    fi
    exit 1
  fi
  rm -f -- "$error_file" 2>/dev/null || true

  local n
  n=$(jq '.result | length' "$body_file" 2>/dev/null) || n=0
  case "$n" in ''|*[!0-9]*) n=0 ;; esac
  [ "$n" -gt 0 ] || exit 1

  local max_id
  max_id=$(jq '[.result[].update_id] | max' "$body_file" 2>/dev/null) || exit 1
  case "$max_id" in ''|*[!0-9]*) exit 1 ;; esac
  local tmp_offset="$offset_file.tmp.$$"
  printf '%s\n' "$((max_id + 1))" > "$tmp_offset" && mv -f -- "$tmp_offset" "$offset_file" || exit 1

  # Backlog from before this source was ever armed: acknowledged above, never
  # reported (see the header's OFFSET AND LOSS note).
  [ "$first_run" -eq 0 ] || exit 1

  # fmt_sender_allowed is the one real security boundary for this channel: it
  # alone decides which update_ids survive. jq below only formats the
  # update_ids this loop already approved; it never makes the allow/deny call
  # itself.
  local pairs uid fid allowed_ids=()
  pairs=$(jq -r '.result[] | select(.message != null) | "\(.update_id)\t\(.message.from.id)"' "$body_file" 2>/dev/null) || pairs=
  if [ -n "$pairs" ]; then
    while IFS=$'\t' read -r uid fid; do
      [ -n "$uid" ] || continue
      fmt_sender_allowed "$fid" && allowed_ids+=("$uid")
    done <<< "$pairs"
  fi
  [ "${#allowed_ids[@]}" -gt 0 ] || exit 1

  local allowed_ids_str
  allowed_ids_str=$(printf '%s ' "${allowed_ids[@]}")

  local out
  out=$(jq -r --arg allowed_ids "$allowed_ids_str" '
    ($allowed_ids | split(" ") | map(select(length > 0))) as $uids
    | [
        .result[]
        | select(.message != null)
        | . as $u
        | select($uids | index($u.update_id | tostring))
        | $u.message as $m
        | ($m.from.id | tostring) as $from
        | (
            if (($m.photo // []) | length) > 0 then
              "update_id: \($u.update_id)\nfrom_id: \($from)\nfrom_username: \($m.from.username // "")\nchat_id: \($m.chat.id)\ntype: photo\nfile_id: \(($m.photo | last).file_id)\ncaption: \($m.caption // "")"
            elif ($m.document != null) then
              "update_id: \($u.update_id)\nfrom_id: \($from)\nfrom_username: \($m.from.username // "")\nchat_id: \($m.chat.id)\ntype: document\nfile_id: \($m.document.file_id)\nfilename: \($m.document.file_name // "")\ncaption: \($m.caption // "")"
            elif ($m.text != null) then
              "update_id: \($u.update_id)\nfrom_id: \($from)\nfrom_username: \($m.from.username // "")\nchat_id: \($m.chat.id)\ntype: text\ntext:\n\($m.text)"
            else
              empty
            end
          )
      ]
    | if length == 0 then empty else join("\n---\n") end
  ' "$body_file" 2>/dev/null) || out=
  [ -n "$out" ] || exit 1
  printf '%s\n' "$out"
  exit 0
}

case "${1-}" in
  arm)       shift; cmd_arm "$@" ;;
  poll)      shift; cmd_poll "$@" ;;
  terminal)  shift; cmd_terminal "$@" ;;
  source-id) shift; cmd_source_id "$@" ;;
  retire)    shift; cmd_retire "$@" ;;
  ''|-h|--help|help) usage ;;
  *) die "unknown command: $1" ;;
esac
