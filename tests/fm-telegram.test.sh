#!/usr/bin/env bash
# Behavior tests for the direct self-hosted Telegram channel: the outgoing
# sender (fm-telegram-send.sh), the inbound file downloader
# (fm-telegram-fetch.sh), the config/identity library (fm-telegram-lib.sh),
# and the incoming procevent adapter (fm-procevent-telegram.sh).
#
# This is NOT Relay/X mode. The network is stubbed with a fakebin `curl` so
# these stay hermetic: no ports, no real Telegram account, deterministic in
# CI. jq stays the real tool. A real end-to-end run against the live Bot API
# is done out of band (see the PR evidence); this suite pins the client logic,
# the sender-allowlist boundary, the first-run backlog-discard behavior, the
# offset-advance/no-replay contract, and the never-terminal adapter verdict.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP_ROOT=$(fm_test_tmproot fm-telegram-tests)
export FM_PROCEVENT_CLAIM_ROOT="$TMP_ROOT/claims"

BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
JQ_DIR=$(command -v jq 2>/dev/null) && JQ_DIR=$(dirname "$JQ_DIR") || JQ_DIR=
[ -n "$JQ_DIR" ] && BASE_PATH="$JQ_DIR:$BASE_PATH"

# A fakebin `curl` that mimics the Telegram Bot API. Behavior is driven by env
# vars (FAKE_TG_CODE, FAKE_TG_BODY) and every call is appended to
# FAKE_TG_LOG when set, so a test can assert exactly what was sent without the
# real network. Recognizes -G/--data-urlencode (the adapter's getUpdates GET)
# and -F/--form-string (the sender's multipart POSTs), and intentionally has
# no case for
# -k/--insecure: real curl would reject an unknown flag, and this stub simply
# ignores one, so a test that asserts tls_flags is empty is checking the
# caller never passed it, not that this stub would have refused it.
make_fake_curl() {
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/curl" <<'SH'
#!/usr/bin/env bash
ofile="" url="" method=GET tls_flags=""
declare -a q=() f=()
while [ $# -gt 0 ]; do
  case "$1" in
    -o) ofile=$2; shift 2 ;;
    -m|-w) shift 2 ;;
    -sS|-s|-G) shift ;;
    -k|--insecure) tls_flags="$tls_flags $1"; shift ;;
    --data-urlencode) q+=("$2"); shift 2 ;;
    -F|--form-string) f+=("$2"); method=POST; shift 2 ;;
    http://*|https://*) url=$1; shift ;;
    *) shift ;;
  esac
done
if [ -n "${FAKE_TG_LOG:-}" ]; then
  {
    printf 'url=%s\n' "$url"
    printf 'method=%s\n' "$method"
    printf 'tls_flags=%s\n' "$tls_flags"
    for item in ${q[@]+"${q[@]}"}; do printf 'q:%s\n' "$item"; done
    for item in ${f[@]+"${f[@]}"}; do printf 'f:%s\n' "$item"; done
    printf '==\n'
  } >> "$FAKE_TG_LOG"
fi
if [ -n "${FAKE_TG_NO_RESPONSE:-}" ]; then
  exit 28
fi
if [ -n "${FAKE_TG_FORCE_PARSE_ERROR:-}" ]; then
  has_parse_mode=0
  for item in ${f[@]+"${f[@]}"}; do
    case "$item" in parse_mode=*) has_parse_mode=1 ;; esac
  done
  if [ "$has_parse_mode" -eq 1 ]; then
    printf '%s' '{"ok":false,"description":"Bad Request: can'"'"'t parse entities: Can'"'"'t find end of the entity"}' > "$ofile"
    printf '400'
    exit 0
  fi
fi
case "$url" in
  */file/bot*)
    printf '%s' "${FAKE_TG_FILE_BYTES:-raw-file-bytes}" > "$ofile"
    printf '%s' "${FAKE_TG_FILE_CODE:-200}"
    exit 0
    ;;
esac
default_body='{"ok":true,"result":[]}'
printf '%s' "${FAKE_TG_BODY:-$default_body}" > "$ofile"
printf '%s' "${FAKE_TG_CODE:-200}"
SH
  chmod +x "$fakebin/curl"
  printf '%s\n' "$fakebin"
}

new_home() {  # <dir> <token> <allowed> <channel>
  mkdir -p "$1/state"
  cat > "$1/.env" <<EOF
TELEGRAM_BOT_TOKEN=$2
TELEGRAM_ALLOWED_USERS=$3
TELEGRAM_HOME_CHANNEL=$4
EOF
}

send() { FM_HOME="$1" PATH="$FAKEBIN:$BASE_PATH" "$ROOT/bin/fm-telegram-send.sh" "${@:2}"; }
fetch() { FM_HOME="$1" PATH="$FAKEBIN:$BASE_PATH" "$ROOT/bin/fm-telegram-fetch.sh" "${@:2}"; }
adapter() { FM_HOME="$1" PATH="$FAKEBIN:$BASE_PATH" "$ROOT/bin/fm-procevent-telegram.sh" "${@:2}"; }

CURL_HOME="$TMP_ROOT/curl-fixture"
FAKEBIN=$(make_fake_curl "$CURL_HOME")

# =============================================================================
# fm-telegram-send.sh
# =============================================================================

SEND_HOME="$TMP_ROOT/send-home"; new_home "$SEND_HOME" "" "111" "111"
out=$(send "$SEND_HOME" --text hi 2>&1); code=$?
expect_code 2 "$code" "no token is a hard refusal"
assert_contains "$out" TELEGRAM_BOT_TOKEN "the refusal names the missing key"
pass "send refuses with no bot token configured"

new_home "$SEND_HOME" "tok1" "111" ""
out=$(send "$SEND_HOME" --text hi 2>&1); code=$?
expect_code 2 "$code" "no chat id anywhere is a hard refusal"
assert_contains "$out" "chat id" "the refusal names the missing destination"
pass "send refuses with no chat id and no home channel"

out=$(send "$SEND_HOME" --text hi --photo /nonexistent 2>&1); code=$?
expect_code 2 "$code" "two send modes at once is a refusal"
pass "send refuses conflicting --text/--photo"

out=$(send "$SEND_HOME" 2>&1); code=$?
expect_code 2 "$code" "zero send modes is a refusal"
pass "send refuses with no text/photo/document at all"

new_home "$SEND_HOME" "tok1" "111" "222"
LOG="$TMP_ROOT/send-text.log"; rm -f "$LOG"
out=$(FAKE_TG_LOG="$LOG" FAKE_TG_BODY='{"ok":true,"result":{"message_id":77}}' \
  send "$SEND_HOME" --text 'hello captain'); code=$?
expect_code 0 "$code" "a 200 sendMessage succeeds"
assert_contains "$out" 77 "the printed id is the Bot API's own message_id"
assert_grep "url=https://api.telegram.org/bottok1/sendMessage" "$LOG" "text defaults to sendMessage"
assert_grep "f:chat_id=222" "$LOG" "text defaults to TELEGRAM_HOME_CHANNEL" "$LOG"
assert_grep "f:text=hello captain" "$LOG" "the message text reaches the form body"
assert_grep "f:parse_mode=Markdown" "$LOG" "text is sent with Markdown parse mode"
assert_no_grep "tls_flags= -k" "$LOG" "no TLS verification bypass is ever sent"
assert_no_grep "insecure" "$LOG" "no --insecure is ever sent"
pass "a plain text send posts sendMessage with the home channel default and Markdown"

LOG="$TMP_ROOT/send-parse-fallback.log"; rm -f "$LOG"
out=$(FAKE_TG_LOG="$LOG" FAKE_TG_FORCE_PARSE_ERROR=1 \
  send "$SEND_HOME" --text 'captured update_id 538373611 from the captain'); code=$?
expect_code 0 "$code" "ordinary prose with an unpaired Markdown character must not fail the send"
[ "$(grep -c 'url=https://api.telegram.org/bottok1/sendMessage' "$LOG")" -eq 2 ] \
  || fail "expected exactly two sendMessage attempts (Markdown, then the plain-text retry)"
[ "$(grep -c 'f:parse_mode=Markdown' "$LOG")" -eq 1 ] \
  || fail "expected Markdown on exactly the first attempt, dropped on the retry"
pass "a Markdown entity-parse error is retried once as plain text instead of failing the message"

LOG="$TMP_ROOT/send-at-char.log"; rm -f "$LOG"
out=$(FAKE_TG_LOG="$LOG" FAKE_TG_BODY='{"ok":true,"result":{"message_id":78}}' \
  send "$SEND_HOME" --text '@captain <see this'); code=$?
expect_code 0 "$code" "text starting with @ or < must not be treated as a curl file-upload directive"
assert_grep "f:text=@captain <see this" "$LOG" "the literal @/< text reaches the form body unchanged"
pass "a message starting with @ or < sends successfully instead of a false transport failure"

LOG="$TMP_ROOT/send-chatid.log"; rm -f "$LOG"
FAKE_TG_LOG="$LOG" send "$SEND_HOME" --chat-id 999 --text hi >/dev/null
assert_grep "f:chat_id=999" "$LOG" "--chat-id overrides TELEGRAM_HOME_CHANNEL"
pass "an explicit --chat-id wins over the configured home channel"

IMG="$TMP_ROOT/fixture.png"; printf 'fake-png-bytes' > "$IMG"
LOG="$TMP_ROOT/send-photo.log"; rm -f "$LOG"
out=$(FAKE_TG_LOG="$LOG" FAKE_TG_BODY='{"ok":true,"result":{"message_id":78}}' \
  send "$SEND_HOME" --photo "$IMG" --caption "a pic"); code=$?
expect_code 0 "$code" "a 200 sendPhoto succeeds"
assert_contains "$out" 78 "sendPhoto echoes the Bot API message_id"
assert_grep "url=https://api.telegram.org/bottok1/sendPhoto" "$LOG" "--photo posts sendPhoto"
assert_grep "f:photo=@$IMG" "$LOG" "the photo field carries the local file path"
assert_grep "f:caption=a pic" "$LOG" "the caption reaches the form body"
pass "a photo send posts sendPhoto with the file and caption"

LOG="$TMP_ROOT/send-photo-at-caption.log"; rm -f "$LOG"
out=$(FAKE_TG_LOG="$LOG" FAKE_TG_BODY='{"ok":true,"result":{"message_id":78}}' \
  send "$SEND_HOME" --photo "$IMG" --caption "@mention <this"); code=$?
expect_code 0 "$code" "a caption starting with @ or < must not be treated as a curl file-upload directive"
assert_grep "f:caption=@mention <this" "$LOG" "the literal @/< caption reaches the form body unchanged"
pass "a caption starting with @ or < sends successfully instead of a false transport failure"

LOG="$TMP_ROOT/send-doc.log"; rm -f "$LOG"
out=$(FAKE_TG_LOG="$LOG" FAKE_TG_BODY='{"ok":true,"result":{"message_id":79}}' \
  send "$SEND_HOME" --document "$IMG"); code=$?
expect_code 0 "$code" "a 200 sendDocument succeeds"
assert_grep "url=https://api.telegram.org/bottok1/sendDocument" "$LOG" "--document posts sendDocument"
assert_grep "f:document=@$IMG" "$LOG" "the document field carries the local file path"
pass "a document send posts sendDocument with the file"

out=$(send "$SEND_HOME" --photo /nonexistent/file.png 2>&1); code=$?
expect_code 2 "$code" "a missing local file is a refusal, never a network call"
pass "send refuses a photo path that does not exist"

out=$(FAKE_TG_CODE=401 FAKE_TG_BODY='{"ok":false,"description":"Unauthorized"}' \
  send "$SEND_HOME" --text hi 2>&1); code=$?
expect_code 1 "$code" "a non-200 is a failure, not a silent success"
assert_contains "$out" 401 "the failure names the HTTP status"
assert_contains "$out" Unauthorized "the failure surfaces the Bot API's own description"
pass "a non-200 response is reported with status and description, never swallowed"

out=$(FAKE_TG_NO_RESPONSE=1 send "$SEND_HOME" --text hi 2>&1); code=$?
expect_code 2 "$code" "a transport failure is distinguishable from an HTTP failure"
assert_contains "$out" "transport failure" "a transport failure is named plainly"
pass "a transport-level curl failure is reported clearly instead of hanging or faking success"

# =============================================================================
# fm-telegram-fetch.sh
# =============================================================================

FETCH_HOME="$TMP_ROOT/fetch-home"; new_home "$FETCH_HOME" "tok9" "111" "222"
DEST="$TMP_ROOT/downloaded.bin"; rm -f "$DEST"
out=$(FAKE_TG_BODY='{"ok":true,"result":{"file_path":"photos/file_1.jpg"}}' \
  FAKE_TG_FILE_BYTES='binary-image-bytes' \
  fetch "$FETCH_HOME" abc123 "$DEST"); code=$?
expect_code 0 "$code" "a resolvable file_id downloads successfully"
assert_contains "$out" "$DEST" "fetch prints the destination path on success"
[ "$(cat "$DEST")" = binary-image-bytes ] || fail "the downloaded bytes were not written to the destination"
pass "fetch resolves a file_id through getFile and downloads the real file bytes"

out=$(FAKE_TG_CODE=400 FAKE_TG_BODY='{"ok":false,"description":"Bad Request: file not found"}' \
  fetch "$FETCH_HOME" badid "$DEST" 2>&1); code=$?
expect_code 1 "$code" "an unresolvable file_id is a failure, not a silent no-op"
assert_contains "$out" "file not found" "the failure surfaces the Bot API's own description"
pass "a getFile error is reported with the Bot API's own description"

out=$(fetch "$FETCH_HOME" 2>&1); code=$?
expect_code 2 "$code" "missing arguments are a usage refusal"
pass "fetch refuses with no file-id/dest-path arguments"

# =============================================================================
# fm-procevent-telegram.sh
# =============================================================================

AD_HOME="$TMP_ROOT/adapter-home"; new_home "$AD_HOME" "tok2" "" "555"
out=$(adapter "$AD_HOME" arm 2>&1); code=$?
expect_code 1 "$code" "arming with an empty sender allowlist is refused"
assert_contains "$out" "TELEGRAM_ALLOWED_USERS" "the refusal names the missing allowlist"
pass "arm refuses to open the channel to every sender when none are allowed"

new_home "$AD_HOME" "" "111" "555"
out=$(adapter "$AD_HOME" arm 2>&1); code=$?
expect_code 1 "$code" "arming with no token is refused"
pass "arm refuses with no bot token configured"

new_home "$AD_HOME" "tok2" "111 222" "555"
ID=$(adapter "$AD_HOME" source-id)
ID2=$(adapter "$AD_HOME" source-id)
[ "$ID" = "$ID2" ] || fail "the same token must yield the same source id"
case "$ID" in
  telegram-*) : ;;
  *) fail "source id is not namespaced as a telegram source: $ID" ;;
esac
assert_not_contains "$ID" tok2 "the source id never embeds the raw token"
pass "the canonical source id is a stable, non-reversible function of the bot token"

out=$(adapter "$AD_HOME" terminal /dev/null)
code=$?
[ "$code" -ne 0 ] || fail "terminal must never report a Telegram long-poll source as ended"
printf 'anything at all' > "$TMP_ROOT/not-empty.result"
if adapter "$AD_HOME" terminal "$TMP_ROOT/not-empty.result"; then
  fail "terminal's never-ended verdict must not depend on result content"
fi
pass "terminal always keeps a Telegram source armed, regardless of what was captured"

poll() { adapter "$AD_HOME" poll "$1"; }  # <source-id>

SID=$(adapter "$AD_HOME" source-id)
FAKE_TG_BODY='{"ok":true,"result":[
  {"update_id":100,"message":{"message_id":1,"from":{"id":111,"username":"rafael"},"chat":{"id":111},"date":1,"text":"stale backlog"}}
]}'
out=$(FAKE_TG_BODY="$FAKE_TG_BODY" poll "$SID"); code=$?
[ "$code" -ne 0 ] || fail "the very first poll after arm must not surface pre-existing backlog as new: $out"
[ -z "$out" ] || fail "the first poll printed something when it should have discarded the backlog silently: $out"
assert_present "$AD_HOME/state/$SID.telegram-offset" "the first poll still durably advances the offset"
[ "$(cat "$AD_HOME/state/$SID.telegram-offset")" = 101 ] || fail "offset was not advanced past the discarded backlog"
pass "arming and polling once discovers and silently acknowledges pre-existing backlog"

FAKE_TG_BODY='{"ok":true,"result":[
  {"update_id":101,"message":{"message_id":2,"from":{"id":999,"username":"intruder"},"chat":{"id":999},"date":1,"text":"not allowed"}},
  {"update_id":102,"message":{"message_id":3,"from":{"id":111,"username":"rafael"},"chat":{"id":111},"date":1,"text":"hello firstmate"}}
]}'
out=$(FAKE_TG_BODY="$FAKE_TG_BODY" poll "$SID"); code=$?
expect_code 0 "$code" "a batch containing an allowed sender is captured"
assert_not_contains "$out" intruder "a disallowed sender's update never reaches the captured result"
assert_not_contains "$out" "not allowed" "a disallowed sender's text never reaches the captured result"
assert_contains "$out" "update_id: 102" "the allowed update is captured"
assert_contains "$out" "from_id: 111" "the captured block names the sender id"
assert_contains "$out" "type: text" "a plain message is typed text"
assert_contains "$out" $'text:\nhello firstmate' "the captured block carries the message text"
[ "$(cat "$AD_HOME/state/$SID.telegram-offset")" = 103 ] || fail "offset was not advanced past both updates, including the filtered one"
pass "a mixed batch filters out the disallowed sender and captures only the allowed one"

FAKE_TG_BODY='{"ok":true,"result":[
  {"update_id":103,"message":{"message_id":4,"from":{"id":999,"username":"intruder"},"chat":{"id":999},"date":1,"text":"still not allowed"}}
]}'
out=$(FAKE_TG_BODY="$FAKE_TG_BODY" poll "$SID"); code=$?
[ "$code" -ne 0 ] || fail "a batch with no allowed sender must not be captured: $out"
[ -z "$out" ] || fail "an all-filtered batch printed something: $out"
[ "$(cat "$AD_HOME/state/$SID.telegram-offset")" = 104 ] || fail "offset must still advance past a fully-filtered batch"
pass "a batch with no allowed sender advances the offset but produces no capture"

FAKE_TG_BODY='{"ok":true,"result":[
  {"update_id":104,"message":{"message_id":5,"from":{"id":111,"username":"rafael"},"chat":{"id":111},"date":1,
    "caption":"look at this",
    "photo":[{"file_id":"thumb-small","file_size":100},{"file_id":"full-size","file_size":50000}]}}
]}'
out=$(FAKE_TG_BODY="$FAKE_TG_BODY" poll "$SID"); code=$?
expect_code 0 "$code" "a photo update from an allowed sender is captured"
assert_contains "$out" "type: photo" "a photo message is typed photo"
assert_contains "$out" "file_id: full-size" "the largest photo size's file_id is selected, not the thumbnail"
assert_not_contains "$out" "thumb-small" "the thumbnail file_id is never selected"
assert_contains "$out" "caption: look at this" "the photo's caption is carried through"
pass "a photo update captures the largest size's file_id and its caption"

FAKE_TG_BODY='{"ok":true,"result":[
  {"update_id":105,"message":{"message_id":6,"from":{"id":111,"username":"rafael"},"chat":{"id":111},"date":1,
    "document":{"file_id":"doc-abc","file_name":"notes.pdf"}}}
]}'
out=$(FAKE_TG_BODY="$FAKE_TG_BODY" poll "$SID"); code=$?
expect_code 0 "$code" "a document update from an allowed sender is captured"
assert_contains "$out" "type: document" "a file-document message is typed document"
assert_contains "$out" "file_id: doc-abc" "the document's file_id is captured"
assert_contains "$out" "filename: notes.pdf" "the document's filename is captured"
pass "a document update captures its file_id and filename"

FAKE_TG_BODY='{"ok":true,"result":[
  {"update_id":106,"message":{"message_id":7,"from":{"id":111,"username":"rafael"},"chat":{"id":111},"date":1,
    "sticker":{"file_id":"sticker-abc","emoji":"up"}}}
]}'
out=$(FAKE_TG_BODY="$FAKE_TG_BODY" poll "$SID"); code=$?
[ "$code" -ne 0 ] || fail "an unsupported update type (sticker) must never produce a wake: $out"
[ -z "$out" ] || fail "an unsupported update type printed something: $out"
[ "$(cat "$AD_HOME/state/$SID.telegram-offset")" = 107 ] || fail "offset must still advance past an unsupported update"
pass "an unsupported update type from an allowed sender advances the offset but produces no spurious empty-text capture"

out=$(FAKE_TG_CODE=401 FAKE_TG_BODY='{"ok":false,"description":"Unauthorized"}' poll "$SID"); code=$?
expect_code 0 "$code" "the first occurrence of an auth error is surfaced as a wake-worthy line"
assert_contains "$out" 401 "the surfaced error names the HTTP status"
out2=$(FAKE_TG_CODE=401 FAKE_TG_BODY='{"ok":false,"description":"Unauthorized"}' poll "$SID"); code2=$?
[ "$code2" -ne 0 ] || fail "a repeated identical auth error must not wake firstmate again: $out2"
[ -z "$out2" ] || fail "a repeated identical auth error printed something: $out2"
pass "an auth/config error is surfaced once and then deduplicated until it changes"

out=$(FAKE_TG_CODE=200 FAKE_TG_BODY='{"ok":true,"result":[]}' poll "$SID"); code=$?
[ "$code" -ne 0 ] || fail "recovering to a clean 200 with no updates must still be a no-result: $out"
out=$(FAKE_TG_CODE=401 FAKE_TG_BODY='{"ok":false,"description":"Unauthorized"}' poll "$SID")
assert_contains "$out" 401 "a fresh error after a clean poll is surfaced again, not treated as the old duplicate"
pass "a successful poll clears the error dedup marker so a later error surfaces again"

# --- full integration through the generic runner ----------------------------
INT_HOME="$TMP_ROOT/integration-home"; new_home "$INT_HOME" "tok3" "111" "555"
SID3=$(adapter "$INT_HOME" source-id)
out=$(adapter "$INT_HOME" arm 2>&1)
assert_contains "$out" "armed: $SID3" "arm registers the derived source id with the generic runner"

FAKE_TG_BODY='{"ok":true,"result":[
  {"update_id":200,"message":{"message_id":1,"from":{"id":111,"username":"rafael"},"chat":{"id":111},"date":1,"text":"first ever message"}}
]}'
out=$(FAKE_TG_BODY="$FAKE_TG_BODY" FM_HOME="$INT_HOME" PATH="$FAKEBIN:$BASE_PATH" "$ROOT/bin/fm-procevent.sh" start "$SID3")
assert_contains "$out" "no-result" "the first runner-driven start discovers and discards backlog, same as a direct poll"

FAKE_TG_BODY='{"ok":true,"result":[
  {"update_id":201,"message":{"message_id":2,"from":{"id":111,"username":"rafael"},"chat":{"id":111},"date":1,"text":"a genuinely new message"}}
]}'
out=$(FAKE_TG_BODY="$FAKE_TG_BODY" FM_HOME="$INT_HOME" PATH="$FAKEBIN:$BASE_PATH" "$ROOT/bin/fm-procevent.sh" start "$SID3")
assert_contains "$out" "captured:" "a second runner-driven start captures the new message"

payload=$(awk -F '\t' '{print $5}' "$INT_HOME/state/.wake-queue" 2>/dev/null)
assert_contains "$payload" "procevent telegram $SID3 1" "the wake carries the generic procevent event shape the agent-only skill expects"
assert_not_contains "$payload" "a genuinely new message" "the message text never reaches the event line itself"
pass "arm + the generic runner's start produce exactly the documented procevent wake"

RESULT="$INT_HOME/state/procevent-inbox/$SID3.1.result"
assert_present "$RESULT" "the captured result is durably stored where the skill documents it"
assert_grep "a genuinely new message" "$RESULT" "the durable result holds the real message text for the agent to read"

FM_HOME="$INT_HOME" PATH="$FAKEBIN:$BASE_PATH" "$ROOT/bin/fm-procevent.sh" handled "$SID3" 1 >/dev/null
adapter "$INT_HOME" retire >/dev/null
out=$(FM_HOME="$INT_HOME" PATH="$FAKEBIN:$BASE_PATH" "$ROOT/bin/fm-procevent.sh" list)
assert_contains "$out" "no sources registered" "retire drops the registration"
assert_absent "$INT_HOME/state/$SID3.telegram-offset" "retire cleans up this adapter's own offset state"
pass "handled plus retire leave no registration and no adapter-private state behind"
