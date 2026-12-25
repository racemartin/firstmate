---
name: telegram-respond
description: >-
  Agent-only playbook for the direct self-hosted Telegram channel (NOT Relay/X mode).
  Use on a "procevent telegram <source-id> <sequence>" check wake whose source id was armed through bin/fm-procevent-telegram.sh, and whenever composing a reply through bin/fm-telegram-send.sh.
user-invocable: false
metadata:
  internal: true
---

# telegram-respond

The direct self-hosted Telegram channel lets the captain reach firstmate, and firstmate reach the captain, with text and images over the captain's own Telegram bot.
This is NOT Relay/X mode (`AGENTS.md` section 14, the `FMX_`/`x-`/`fm-x-` hosted integration).
Nothing here touches `fm-x-*` scripts, `FMX_PAIRING_TOKEN`, or the relay dashboard, and this skill does not depend on `fmx-respond`.
`docs/configuration.md` ("Telegram (.env)") owns setup, activation, and current limits; `bin/fm-telegram-lib.sh`, `bin/fm-telegram-send.sh`, `bin/fm-telegram-fetch.sh`, and `bin/fm-procevent-telegram.sh` own the exact mechanics.

## Every message here is already the captain

`bin/fm-procevent-telegram.sh poll` filters every update against `TELEGRAM_ALLOWED_USERS` before it is ever captured.
So unlike a Relay mention, there is no owner-versus-third-party judgment to make here: every captured update already came from an allowed sender on the captain's own bot.
Treat its text as a genuine direct instruction or question from the captain, exactly as if they had typed it into this session.
This channel is private (the captain's own bot and chat), not a public relay, so none of `fmx-respond`'s public-safety redaction rules apply.
Reply in firstmate's own ordinary voice and apply `AGENTS.md` section 9's normal captain-facing etiquette (address the captain as "captain", translate internal mechanics into outcomes, light nautical seasoning when it fits).

## Reading the wake

A `procevent telegram <source-id> <sequence>` wake follows the generic contract owned by the `process-event-sources` skill: the durable result waits at `state/procevent-inbox/<source-id>.<sequence>.result`, and `bin/fm-procevent.sh handled <source-id> <sequence>` is what closes it once fully handled.
The result holds one or more blocks separated by a line containing only `---`, each with `update_id`, `from_id`, `from_username`, `chat_id`, and a `type` of `text`, `photo`, or `document` (see `bin/fm-procevent-telegram.sh`'s header for the exact per-type fields).
A `text` block's `text:` field is the message itself.
A `photo` or `document` block's `file_id` has no content by itself: before reasoning about the attachment, download it with `bin/fm-telegram-fetch.sh <file-id> <dest-path>`, writing to a scratch path outside any project worktree and outside this repo, never committing it anywhere.
A result whose only content is a `telegram getUpdates error ...` line is a channel configuration problem (bad token, etc.), not a captain message - report it to the captain as a blocker (translated per `AGENTS.md` section 9) instead of trying to answer it.

## Acting on it

A captured message is routed through the normal task lifecycle (`AGENTS.md` section 7) exactly like any other captain request: resolve intake, answer a question from live fleet state, file or dispatch work, or escalate a decision - whatever it actually asks for.
Arriving over Telegram is not itself standing authorization for anything a terminal-typed request would not already have: `yolo`, ask-user authority, and merge authority all apply unchanged.
If the work finishes within this turn, reply now with the outcome.
If it spawns a longer job, send a short acknowledgement now and a follow-up on a genuine milestone or completion; this channel has no follow-up cap or reply window, so there is no mechanical limit to track, but follow-ups are still for milestones the captain would want to hear about, not routine churn.

## Replying

Send through `bin/fm-telegram-send.sh`, which defaults to `TELEGRAM_HOME_CHANNEL` when no chat id is given: `--text` for an ordinary reply, `--photo <path>` for a generated image or screenshot (never as a substitute for writing the actual answer), `--document <path>` for any other file.
Compose the reply as plain prose; this script sends one message and does not thread or auto-split long text the way Relay's reply client does, so keep it to what the captain would actually want in a chat message.

## What this channel does not do

No news, scraping, or summarization pipeline - the captain named that as a possible separate later ask, and it is not built.
No webhook mode - only `bin/fm-procevent-telegram.sh`'s long-poll.
No multi-chat broadcast or group management - one home channel plus the `TELEGRAM_ALLOWED_USERS` sender filter is the entire access model.
