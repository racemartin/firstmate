#!/usr/bin/env bash
# Send one text message, photo, or document to the captain's Telegram chat
# through the direct self-hosted Telegram channel (see bin/fm-telegram-lib.sh
# for what this is and is not - it is NOT Relay/X mode).
#
# Usage:
#   fm-telegram-send.sh [--chat-id <id>] --text <text>
#   fm-telegram-send.sh [--chat-id <id>] --text-file <path>
#   fm-telegram-send.sh [--chat-id <id>] -                      (text on stdin)
#   fm-telegram-send.sh [--chat-id <id>] --photo <path> [--caption <text>]
#   fm-telegram-send.sh [--chat-id <id>] --document <path> [--caption <text>]
#
# --chat-id defaults to TELEGRAM_HOME_CHANNEL (home .env or environment; env
# wins). Exactly one of --text/--text-file/-/--photo/--document is required.
#
# Text is sent via sendMessage with parse_mode=Markdown. If Telegram rejects
# it specifically for unparseable Markdown entities (ordinary prose routinely
# contains an unpaired "_" or "*"), it is retried once as plain text rather
# than failing a message that was never meant to use Markdown formatting. A
# photo is sent via sendPhoto (image file, Telegram re-encodes/compresses it);
# a document is sent via sendDocument (any file, delivered byte-for-byte, no
# compression).
# --caption applies to --photo/--document only and is capped at Telegram's own
# 1024-character caption limit (text message length is left to the Bot API's
# own 4096-character limit and reported back verbatim on a 400).
#
# Every call is bounded to FMT_SEND_TIMEOUT_SECS (default 20, clamped to
# 15-30) and uses curl's default verified TLS - never pass -k/--insecure here.
#
# On success prints the Bot API's message_id and exits 0. On a non-200 (401
# bad token, 400 chat not found or bad request, etc.) prints the exact HTTP
# status and the Bot API's own error description to stderr and exits 1. A
# transport failure (no network, DNS, TLS) prints a clear diagnostic and exits
# 2 rather than silently doing nothing.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
# shellcheck source=bin/fm-telegram-lib.sh
. "$SCRIPT_DIR/fm-telegram-lib.sh"

die() { printf 'fm-telegram-send: %s\n' "$1" >&2; exit 2; }
usage() { sed -n '2,24p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 2; }

CHAT_ID=
TEXT=
TEXT_FILE=
STDIN_TEXT=0
PHOTO=
DOCUMENT=
CAPTION=

while [ $# -gt 0 ]; do
  case "$1" in
    --chat-id) CHAT_ID=${2-}; shift 2 ;;
    --text) TEXT=${2-}; shift 2 ;;
    --text-file) TEXT_FILE=${2-}; shift 2 ;;
    --photo) PHOTO=${2-}; shift 2 ;;
    --document) DOCUMENT=${2-}; shift 2 ;;
    --caption) CAPTION=${2-}; shift 2 ;;
    -) STDIN_TEXT=1; shift ;;
    -h|--help) usage ;;
    *) die "unknown argument: $1" ;;
  esac
done

MODE_COUNT=0
[ -n "$TEXT" ] && MODE_COUNT=$((MODE_COUNT + 1))
[ -n "$TEXT_FILE" ] && MODE_COUNT=$((MODE_COUNT + 1))
[ "$STDIN_TEXT" -eq 1 ] && MODE_COUNT=$((MODE_COUNT + 1))
[ -n "$PHOTO" ] && MODE_COUNT=$((MODE_COUNT + 1))
[ -n "$DOCUMENT" ] && MODE_COUNT=$((MODE_COUNT + 1))
[ "$MODE_COUNT" -eq 1 ] || die "exactly one of --text/--text-file/-/--photo/--document is required"

fmt_load_config
[ -n "$FMT_TOKEN" ] || die "TELEGRAM_BOT_TOKEN is not set (env or $FM_HOME/.env)"
[ -n "$CHAT_ID" ] || CHAT_ID=$FMT_HOME_CHANNEL
[ -n "$CHAT_ID" ] || die "no chat id: pass --chat-id or set TELEGRAM_HOME_CHANNEL"

TIMEOUT=${FMT_SEND_TIMEOUT_SECS:-20}
case "$TIMEOUT" in ''|*[!0-9]*) TIMEOUT=20 ;; esac
[ "$TIMEOUT" -ge 15 ] 2>/dev/null || TIMEOUT=15
[ "$TIMEOUT" -le 30 ] 2>/dev/null || TIMEOUT=30

BODY_FILE=$(mktemp "${TMPDIR:-/tmp}/fm-telegram-send.XXXXXX") || die "cannot create a temp file"
trap 'rm -f "$BODY_FILE"' EXIT

report_failure() {  # <http-code>
  local code=$1 desc
  if [ "$code" = 000 ] || [ -z "$code" ]; then
    printf 'transport failure: no response from the Telegram Bot API\n' >&2
    exit 2
  fi
  desc=$(jq -r '.description // empty' "$BODY_FILE" 2>/dev/null) || desc=
  if [ -n "$desc" ]; then
    printf 'Telegram API error (HTTP %s): %s\n' "$code" "$desc" >&2
  else
    printf 'Telegram API error (HTTP %s)\n' "$code" >&2
  fi
  exit 1
}

report_success() {
  local id
  id=$(jq -r '.result.message_id // empty' "$BODY_FILE" 2>/dev/null) || id=
  printf '%s\n' "${id:-ok}"
}

if [ -n "$PHOTO" ] || [ -n "$DOCUMENT" ]; then
  FILE_ARG=$PHOTO
  FIELD=photo
  METHOD=sendPhoto
  if [ -n "$DOCUMENT" ]; then
    FILE_ARG=$DOCUMENT
    FIELD=document
    METHOD=sendDocument
  fi
  [ -f "$FILE_ARG" ] || die "file does not exist: $FILE_ARG"
  CURL_ARGS=(--form-string "chat_id=$CHAT_ID" -F "$FIELD=@$FILE_ARG")
  [ -n "$CAPTION" ] && CURL_ARGS+=(--form-string "caption=$CAPTION")
  CODE=$(fmt_call "$TIMEOUT" "$BODY_FILE" "${CURL_ARGS[@]}" "$(fmt_api_url "$METHOD")")
else
  if [ -n "$TEXT_FILE" ]; then
    [ -f "$TEXT_FILE" ] || die "file does not exist: $TEXT_FILE"
    TEXT=$(cat -- "$TEXT_FILE")
  elif [ "$STDIN_TEXT" -eq 1 ]; then
    TEXT=$(cat)
  fi
  [ -n "$TEXT" ] || die "message text is empty"
  CODE=$(fmt_call "$TIMEOUT" "$BODY_FILE" \
    --form-string "chat_id=$CHAT_ID" --form-string "text=$TEXT" -F "parse_mode=Markdown" \
    "$(fmt_api_url sendMessage)")
  # Plain prose routinely contains an unpaired Markdown special character (an
  # underscore in an identifier, a stray asterisk) that Telegram's Markdown
  # parser rejects outright rather than rendering literally. Retry once as
  # plain text rather than failing a message that was never meant to use
  # Markdown formatting in the first place.
  if [ "$CODE" = 400 ]; then
    DESC=$(jq -r '.description // empty' "$BODY_FILE" 2>/dev/null) || DESC=
    case "$DESC" in
      *"can't parse entities"*)
        CODE=$(fmt_call "$TIMEOUT" "$BODY_FILE" \
          --form-string "chat_id=$CHAT_ID" --form-string "text=$TEXT" \
          "$(fmt_api_url sendMessage)")
        ;;
    esac
  fi
fi

[ "$CODE" = 200 ] || report_failure "$CODE"
report_success
