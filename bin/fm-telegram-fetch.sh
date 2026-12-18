#!/usr/bin/env bash
# Download the bytes behind a Telegram file_id (a captured photo or document's
# file_id - see bin/fm-procevent-telegram.sh's result format) to a local path,
# through the direct self-hosted Telegram channel (NOT Relay/X mode; see
# bin/fm-telegram-lib.sh).
#
# Usage: fm-telegram-fetch.sh <file-id> <dest-path>
#
# Two Bot API calls: getFile resolves <file-id> to a server-side file_path,
# then the file is downloaded from the separate file.telegram.org-style
# endpoint at that path. Both calls are bounded to FMT_FETCH_TIMEOUT_SECS
# (default 30, clamped to 15-60) and use curl's default verified TLS - never
# pass -k/--insecure here.
#
# On success writes the file to <dest-path> and prints <dest-path>; exits 0.
# A non-200 getFile response (expired/invalid file_id, bad token) prints the
# Bot API's own error description to stderr and exits 1. A transport failure,
# or a download that cannot be written, prints a clear diagnostic and exits 2.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
# shellcheck source=bin/fm-telegram-lib.sh
. "$SCRIPT_DIR/fm-telegram-lib.sh"

die() { printf 'fm-telegram-fetch: %s\n' "$1" >&2; exit 2; }
usage() { sed -n '2,16p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 2; }

FILE_ID=${1-}
DEST=${2-}
[ -n "$FILE_ID" ] && [ -n "$DEST" ] && [ "$#" -eq 2 ] || usage

fmt_load_config
[ -n "$FMT_TOKEN" ] || die "TELEGRAM_BOT_TOKEN is not set (env or $FM_HOME/.env)"

TIMEOUT=${FMT_FETCH_TIMEOUT_SECS:-30}
case "$TIMEOUT" in ''|*[!0-9]*) TIMEOUT=30 ;; esac
[ "$TIMEOUT" -ge 15 ] 2>/dev/null || TIMEOUT=15
[ "$TIMEOUT" -le 60 ] 2>/dev/null || TIMEOUT=60

META_FILE=$(mktemp "${TMPDIR:-/tmp}/fm-telegram-fetch-meta.XXXXXX") || die "cannot create a temp file"
trap 'rm -f "$META_FILE"' EXIT

CODE=$(fmt_call "$TIMEOUT" "$META_FILE" -G --data-urlencode "file_id=$FILE_ID" "$(fmt_api_url getFile)")
if [ "$CODE" != 200 ]; then
  if [ "$CODE" = 000 ] || [ -z "$CODE" ]; then
    die "transport failure: no response from the Telegram Bot API"
  fi
  DESC=$(jq -r '.description // empty' "$META_FILE" 2>/dev/null) || DESC=
  printf 'fm-telegram-fetch: Telegram API error (HTTP %s)%s\n' "$CODE" "${DESC:+: $DESC}" >&2
  exit 1
fi

FILE_PATH=$(jq -r '.result.file_path // empty' "$META_FILE" 2>/dev/null) || FILE_PATH=
[ -n "$FILE_PATH" ] || die "getFile returned no file_path"

FILE_URL="$FMT_API_BASE/file/bot$FMT_TOKEN/$FILE_PATH"
DL_CODE=$(curl -sS -m "$TIMEOUT" -o "$DEST" -w '%{http_code}' "$FILE_URL" 2>/dev/null)
if [ "$DL_CODE" != 200 ]; then
  rm -f -- "$DEST" 2>/dev/null || true
  if [ "$DL_CODE" = 000 ] || [ -z "$DL_CODE" ]; then
    die "transport failure downloading the file"
  fi
  die "download failed (HTTP $DL_CODE)"
fi

printf '%s\n' "$DEST"
