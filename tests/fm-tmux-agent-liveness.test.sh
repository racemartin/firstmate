#!/usr/bin/env bash
# tests/fm-tmux-agent-liveness.test.sh - portable regression for the tmux
# agent-liveness classifier (bin/backends/tmux.sh).
#
# It runs REAL processes in a REAL tmux server on a private socket (`-L`), and
# needs no harness and no credentials, so it runs everywhere CI runs tmux. The
# live per-harness counterpart is tests/fm-harness-liveness-drift-live-e2e.test.sh.
#
# The defect it exists for: a harness that rewrites its own process title made
# `#{pane_current_command}` report a version string, the classifier could not
# attribute the pane, and supervision lost the agent. The version-string case
# below carries the proof that the verdict never depends on a single name
# surface: it drives the two sources apart on purpose and asserts that
# divergence, so it cannot go quietly vacuous. tmux and `ps -o comm=` read
# different name surfaces, and which one a given construction blinds differs
# between macOS and Linux, so every case asserts only the platform-independent
# property that the verdict itself is correct.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

fail() { printf 'not ok - %s\n' "$1" >&2; cleanup_all; exit 1; }
pass() { printf 'ok - %s\n' "$1"; }

command -v tmux >/dev/null 2>&1 || { echo "skip: tmux not found"; exit 0; }
SLEEP_BIN=$(command -v sleep) || { echo "skip: sleep not found"; exit 0; }

REAL_TMUX=$(command -v tmux)
SOCKET="fm-liveness-$$"
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-liveness.XXXXXX")
SESSION=liveness

cleanup_all() {
  "$REAL_TMUX" -L "$SOCKET" kill-server >/dev/null 2>&1 || true
  [ -n "${LAB:-}" ] && rm -rf "$LAB"
}
trap cleanup_all EXIT

# A `tmux` shim on PATH so bin/backends/tmux.sh's bare `tmux` calls reach the
# private socket and never touch the host's real sessions.
mkdir -p "$LAB/shim" "$LAB/bin" "$LAB/bin/claude" "$LAB/bin/decoy" "$LAB/wt"
cat > "$LAB/shim/tmux" <<SH
#!/usr/bin/env bash
exec "$REAL_TMUX" -L "$SOCKET" "\$@"
SH
chmod +x "$LAB/shim/tmux"
PATH="$LAB/shim:$PATH"
export PATH

# Stand-in "harness" binaries. These are SYMLINKS to a real long-running system
# binary, never copies: a copied platform binary fails code-signing validation
# and is killed on macOS arm64. The symlink name is what the kernel records as
# the executable identity, which is exactly the signal under test.
ln -s "$SLEEP_BIN" "$LAB/bin/claude-link"
ln -s "$SLEEP_BIN" "$LAB/bin/notaharness"
# `pi` is respawned thousands of times by the launcher's retry loop below
# (real hosted-CI evidence: 2026-12-25 run 159885070536 logged "Security
# violation: Requested utility `pi` does not match executable name:
# /usr/lib/cargo/bin/coreutils/sleep" on every single attempt). Ubuntu's
# `ubuntu-latest` runner image now ships uutils (Rust) coreutils as a
# multicall binary carrying Ubuntu's own `require-utility-to-be-invoked-at-
# matching-path` AppArmor-motivated patch, which refuses to run under an
# argv[0] it does not recognize as its own real name - exactly what every
# SYMLINK in this file does on purpose. A thin shell-script stand-in sidesteps
# that dispatcher entirely: the kernel still records the SCRIPT's own
# basename as the pane's foreground comm (ordinary shebang behavior, no
# multicall involved), while the real sleep underneath is invoked by its own
# true name as a plain child, so it never trips the identity check. The
# trailing `:` keeps dash/bash from tail-call-optimizing the sole sleep
# invocation into an `exec` that would overwrite this comm with "sleep".
cat > "$LAB/bin/pi" <<SH
#!/bin/sh
"$SLEEP_BIN" "\$@"
:
SH
chmod +x "$LAB/bin/pi"
# muse's installed binary is muse-bin-<version>: the launcher execs it, so the
# version is the LIVE process name and it changes on every auto-update. Unlike
# Claude Code's version-named binary there is no `muse` path component to fall
# back on (~/.local/bin/muse-bin-<version>), so the executable name is the ONLY
# signal, and `muse` alone is a common English fragment that must not widen into
# a substring match. The last two names are the decoys that would be misread.
ln -s "$SLEEP_BIN" "$LAB/bin/muse-bin-0.1.0-R708.1"
ln -s "$SLEEP_BIN" "$LAB/bin/musescore"
ln -s "$SLEEP_BIN" "$LAB/bin/amuse"
ln -s "$SLEEP_BIN" "$LAB/bin/muse-binary"
ln -s "$SLEEP_BIN" "$LAB/bin/muse-bind"

# tmux's own new-window exits 0 even when its pane's command fails to exec
# (verified empirically: a missing target still reports success and simply
# never creates the window), so an unusable symlink here would otherwise
# surface 60s later as a baffling "window never appeared" rather than here,
# at the moment the broken link was actually made.
[ -x "$LAB/bin/claude-link" ] \
  || fail "SLEEP_BIN ('$SLEEP_BIN') did not resolve to an executable file; every harness-binary symlink in this test depends on it"

# A launcher whose own process identity is a bare shell, running the harness as
# a child in the same foreground process group - the shape the real Pi Launcher
# path takes, and the one where trusting a single name source can produce a
# false `dead`.
#
# Respawns its child in a loop rather than a single `& wait`. Real hosted-CI
# history for the "launcher running a harness child must classify alive,
# never dead" case below showed a single-shot child getting reaped under
# host memory pressure on every one of several CI attempts, not just
# occasionally: `wait` returns the instant that child is
# gone and a one-shot launcher then has nothing left to do but exit right
# behind it, collapsing the whole pane to genuinely dead before the next
# check ever samples it - no amount of outer kill/recreate retrying helps
# when the same race reproduces on every retry. A real launcher does not exit
# when its child dies unexpectedly; it notices and relaunches. Modeling that
# here means a single reaped child is a non-event: the loop relaunches within
# the same foreground process group before the next sample, and the launcher
# shell itself - never asked to exit - keeps the pane alive regardless.
#
# `set +m` is explicit, not decorative: POSIX only guarantees job control
# (and the pgid-per-background-job split it implies) is OFF for a
# non-interactive shell by convention, not by a portable, binding guarantee
# this script can lean on across every /bin/sh this suite will ever run
# under. The classifier's own foreground-group read
# (fm_backend_tmux_foreground_comms) deliberately keys on
# pgid == tty-foreground-pgid so a background process can never fake an
# agent (see the dedicated background-process case below, which forces the
# opposite with `set -m`) - which means the ONE thing this launcher must
# never let drift is its child landing in a different process group than
# the launcher's own. Forcing monitor mode off here removes that as a
# variable instead of trusting whatever a given host's shell defaults to.
#
# The retry's own fork/exec is throttled with a short sleep rather than
# spinning bare: if the child's fork or exec is ever the thing failing (not
# the child dying after a successful start), an un-throttled respawn loop
# retries as fast as the CPU allows - hundreds of thousands of attempts per
# second - which is itself a sustained source of the same fork/exec
# pressure it is reacting to, and can keep a transient shortage from ever
# clearing for the rest of the test's deadline. The sleep is far below the
# 0.1s sampling interval, so it costs nothing on the ordinary path where
# the child simply keeps running.
cat > "$LAB/bin/agent-launcher" <<SH
#!/bin/sh
set +m
while :; do
  "$LAB/bin/pi" 900 &
  wait
  sleep 0.02
done
SH
chmod +x "$LAB/bin/agent-launcher"

# shellcheck source=/dev/null
. "$ROOT/bin/fm-backend.sh"
fm_backend_source tmux || fail "fm_backend_source tmux failed"

"$REAL_TMUX" -L "$SOCKET" new-session -d -s "$SESSION" -n idle -c "$LAB/wt" \
  || fail "could not start the private tmux server"

# On a loaded CI runner, a freshly-spawned pane's command can occasionally get
# reaped within milliseconds of starting (observed in CI as the "agent" window
# existing for the create-time list-windows check below, then being gone for
# the rest of the test: tmux closes a window outright once its only pane's
# process exits). Without remain-on-exit that disappearance is silent and
# indistinguishable from "never existed", so the deliberate "absent window"
# case at the end of this file would also degrade. Keeping the dead pane
# around instead turns that race into an observable #{pane_dead}, which
# new_window checks below and retries past.
#
# This must be set with -g (global), not `-t "$SESSION"`: a window option set
# on a session target only ever lands on that session's CURRENT window at the
# time of the call (here, "idle", the only window that exists yet) - verified
# empirically, every window created afterward silently falls back to the
# server default (off) and is destroyed outright on process exit rather than
# left dead, reproducing exactly the CI failure this guards against. -g is
# still scoped to this test's own private, throwaway server socket, so it
# cannot affect anything outside this test.
"$REAL_TMUX" -L "$SOCKET" set-option -g remain-on-exit on \
  || fail "could not enable remain-on-exit for diagnostics"

# Run the pane's process DIRECTLY as the window command rather than typing into
# a shell, so no case depends on interactive shell readiness.
#
# `new-window` exits 0 as soon as the request is dispatched, even when the
# pane's command fails to exec entirely (verified empirically: a target that
# does not exist still yields exit 0 and no window). The exit code alone is
# therefore not proof the window exists, so this confirms membership in
# `list-windows` itself, with a few retries to absorb a slow/loaded tmux
# server, and fails loudly with the create command's own stderr when it still
# never appears - never a silent 60s wait for a window that will never exist.
#
# A second check then confirms the spawned command is still running right
# after creation: remain-on-exit keeps a dead-on-arrival pane visible instead
# of letting tmux silently drop the window (see above), so a transient
# fork/exec hiccup under CI load is retried here, up front, rather than
# surfacing 60s later as a baffling "missing" verdict once wait_for_state's
# whole deadline is spent polling a window that is never coming back.
# Kills <name> and waits for it to actually leave `list-windows` rather than
# trusting a best-effort `kill-window` exit code: tmux allows two windows to
# share a name, and once that happens its exact-name target lookup fails
# outright ("can't find window: <name>") instead of picking either one - so a
# kill that silently loses that race leaves a stale, dead window behind, and
# the very next same-named create produces that duplicate. From then on every
# read (display-message, ps-based probes) quietly resolves the ambiguous name
# to the OLDER (stale, dead) window, not the fresh one just created, so a
# well-intentioned retry keeps re-observing the same corpse forever. Failing
# loudly here instead turns that into a clear diagnostic up front.
kill_window() {  # <name>
  local name=$1 tries=0
  "$REAL_TMUX" -L "$SOCKET" kill-window -t "$SESSION:$name" >/dev/null 2>&1 || true
  while "$REAL_TMUX" -L "$SOCKET" list-windows -t "$SESSION" -F '#{window_name}' 2>/dev/null \
      | grep -Fqx "$name"; do
    tries=$((tries + 1))
    if [ "$tries" -ge 50 ]; then
      fail "window $name still present after kill-window (a stale duplicate here would silently swallow the next retry)"
    fi
    sleep 0.1
  done
}

new_window() {  # <name> <cmd...>
  local name=$1 tries err
  shift
  for _ in 1 2 3; do
    err=$("$REAL_TMUX" -L "$SOCKET" new-window -d -t "$SESSION:" -n "$name" -c "$LAB/wt" -- "$@" 2>&1) \
      || fail "could not create window $name: $err"
    tries=0
    while [ "$tries" -lt 50 ]; do
      "$REAL_TMUX" -L "$SOCKET" list-windows -t "$SESSION" -F '#{window_name}' 2>/dev/null \
        | grep -Fqx "$name" && break
      sleep 0.1
      tries=$((tries + 1))
    done
    if [ "$tries" -ge 50 ]; then
      fail "window $name never appeared after new-window reported success (create stderr: ${err:-<none>})"
    fi
    if [ "$("$REAL_TMUX" -L "$SOCKET" display-message -p -t "$SESSION:$name" '#{pane_dead}' 2>/dev/null)" = 0 ]; then
      return 0
    fi
    kill_window "$name"
  done
  fail "window $name's spawned command exited immediately on every attempt (transient fork/exec failure under load, not a window-existence race)"
}

wait_for_state() {  # <target> <expected> [deadline_seconds]
  # A wall-clock deadline rather than a fixed iteration count: each
  # fm_backend_agent_state call forks several tmux/ps processes, and on a
  # loaded CI runner that per-check cost itself can balloon well past the
  # 0.1s sleep between checks, so counting iterations silently shrinks the
  # real time budget exactly when the runner is slowest. 60s real time
  # tolerates that regardless of how expensive each check turns out to be.
  local target=$1 expected=$2 deadline=${3:-60} got start=$SECONDS
  while :; do
    got=$(fm_backend_agent_state tmux "$target")
    [ "$got" = "$expected" ] && return 0
    [ $((SECONDS - start)) -ge "$deadline" ] && break
    sleep 0.1
  done
  printf 'last verdict for %s was %s (expected %s); title=%s comms=[%s]\n' \
    "$target" "${got:-<none>}" "$expected" \
    "$(fm_backend_tmux_current_command "$target")" \
    "$(fm_backend_tmux_foreground_comms "$target" | tr '\n' ' ')" >&2
  # The pane's own tty carries whatever its foreground shell wrote to
  # stdout/stderr - in particular a `fork:`/`cannot fork`/`Cannot allocate
  # memory` line from a failed background spawn, which the name-source
  # diagnostics above cannot show since they only ever see the names of
  # processes that DID start. Dumped only on an already-failing wait, so
  # the ordinary passing path never pays for it.
  printf 'pane capture for %s:\n%s\n' "$target" \
    "$("$REAL_TMUX" -L "$SOCKET" capture-pane -p -t "$target" -S -20 2>&1)" >&2
  return 1
}

# Does the tmux current-command source, on its own, name a verified harness?
title_classifies_agent() {  # <target>
  local name
  name=$(fm_backend_tmux_current_command "$1" 2>/dev/null)
  [ "$(fm_backend_tmux_classify_process_name "$name")" = agent ]
}

# Does the foreground-process-group identity, including argv[0], name one?
comms_classify_agent() {  # <target>
  local name
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    [ "$(fm_backend_tmux_classify_process_name "$name")" = agent ] && return 0
  done <<EOF
$(fm_backend_tmux_foreground_comms "$1")
EOF
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    [ "$(fm_backend_tmux_classify_process_name '' "$name")" = agent ] && return 0
  done <<EOF
$(fm_backend_tmux_foreground_argv0s "$1")
EOF
  return 1
}

# The core anti-brittleness assertion: the two name sources must genuinely
# DISAGREE for this case, so a verdict of alive proves the surviving source
# carried it. Without this the divergence cases could silently go vacuous.
assert_sources_disagree() {  # <target> <label>
  local t=0 c=0
  title_classifies_agent "$1" && t=1
  comms_classify_agent "$1" && c=1
  [ $((t + c)) -eq 1 ] || fail \
    "$2: the two name sources were expected to disagree, but title=$t comms=$c (title='$(fm_backend_tmux_current_command "$1")' comms='$(fm_backend_tmux_foreground_comms "$1" | tr '\n' ' ')')"
}

# --- a harness-named foreground process -------------------------------------
# Invoking the symlink by its harness name proves the ordinary positive path
# with a real process. macOS exposes different names for the symlink through
# tmux and ps, while Linux can expose the symlink name through both, so the
# version-string case below owns the cross-platform divergence assertion.

new_window agent "$LAB/bin/claude-link" 900
wait_for_state "$SESSION:agent" alive \
  || fail "a running harness-named foreground process must classify alive"
pass "tmux liveness: a harness-named foreground process classifies alive"

# --- muse's version-suffixed binary name ------------------------------------
# A muse crewmate pane misclassified here reads as a dead endpoint, so a healthy
# worker would be torn down or relaunched. The decoys below are what keep the
# fix from being a substring match that claims unrelated programs.

new_window muse "$LAB/bin/muse-bin-0.1.0-R708.1" 900
wait_for_state "$SESSION:muse" alive \
  || fail "muse's version-suffixed binary name must classify alive"
pass "tmux liveness: muse's version-suffixed muse-bin-<version> classifies alive"

for decoy in musescore amuse muse-binary muse-bind; do
  new_window "decoy-$decoy" "$LAB/bin/$decoy" 900
  wait_for_state "$SESSION:decoy-$decoy" ambiguous \
    || fail "'$decoy' merely contains 'muse' and must not classify as a live agent pane"
done
pass "tmux liveness: unrelated muse-containing command names stay ambiguous"

# --- hermes: the kernel comm carries identity, tmux's own field does not ----
# Hermes Agent runs as `<venv>/bin/python <install>/hermes ...` and renames its
# own kernel process name to the literal value `hermes` (verified live via
# /proc/<pid>/comm on Hermes Agent 0.20.0), a process self-rename via prctl
# PR_SET_NAME - the same mechanism Python's `setproctitle` package uses on
# Linux - rather than an argv[0] or exe-path change. tmux's OWN
# #{pane_current_command} does NOT track that rename: it reported the generic
# `python` on the same live pane, which is exactly the trap Cursor's bare
# `node` falls into and MUST classify neither agent nor a live shell on its
# own. This reproduces that exact divergence with a real process rather than
# asserting it from a symlink, because the defect is specifically a POST-EXEC
# self-rename, which a symlinked name can never model.
if command -v python3 >/dev/null 2>&1; then
  cat > "$LAB/hermes_rename.py" <<'PY'
import ctypes
import time

PR_SET_NAME = 15
libc = ctypes.CDLL(None, use_errno=True)
libc.prctl(PR_SET_NAME, b"hermes", 0, 0, 0)
time.sleep(900)
PY
  new_window hermes python3 "$LAB/hermes_rename.py"
  wait_for_state "$SESSION:hermes" alive \
    || fail "a process whose kernel comm is renamed to 'hermes' must classify alive"
  assert_sources_disagree "$SESSION:hermes" "hermes comm self-rename under a generic python argv0"
  pass "tmux liveness: hermes's renamed kernel comm classifies alive even though tmux's own field reports the generic python interpreter name"
else
  echo "skip: no python3, so the hermes comm-self-rename divergence case cannot run"
fi

# --- a version name blinds one source ---------------------------------------
# Giving a genuine harness-named executable the version-string argv[0] that
# Claude Code 2.1.220 reports drives the two sources apart on both supported
# platforms and proves the surviving source carries the verdict. This needs a
# real executable file rather than a symlink, because macOS takes the title
# from the resolved target's name, so it is skipped where no C compiler exists.

CC_BIN=$(command -v cc 2>/dev/null || command -v gcc 2>/dev/null || true)
if [ -n "$CC_BIN" ] &&
  printf '%s\n' '#include <unistd.h>' 'int main(void){for(;;)sleep(60);return 0;}' > "$LAB/spin.c" &&
  "$CC_BIN" -o "$LAB/bin/claude/2.1.220" "$LAB/spin.c" 2>/dev/null &&
  "$CC_BIN" -o "$LAB/bin/decoy/2.1.220" "$LAB/spin.c" 2>/dev/null; then
  new_window titled "$LAB/bin/claude/2.1.220"
  wait_for_state "$SESSION:titled" alive \
    || fail "a version-named executable under a harness install path must classify alive"
  assert_sources_disagree "$SESSION:titled" "version-string process name"
  pass "tmux liveness: a version-named executable under a harness install path classifies alive"

  new_window path-decoy "$LAB/bin/decoy/2.1.220"
  wait_for_state "$SESSION:path-decoy" ambiguous \
    || fail "a version-named executable without a whole harness path component must stay ambiguous"
  pass "tmux liveness: a version-named executable under a decoy path stays ambiguous"
else
  echo "skip: no C compiler, so the version-string process-name case cannot build its executable"
fi

# --- neither source names a harness: no invented agent ----------------------

# A previous round wrapped this in `bash -c "exec -a 2.1.220 ...notaharness
# 900"`, betting that a renamed-but-unmatched identity was needed to prove the
# no-name-source-attributes case. Real hosted-runner CI logs instead showed
# that inner `exec -a` deterministically never completing: every one of three
# fresh attempts read back pane_current_command stuck at `bash` with an empty
# foreground process group (the wrapping bash exited before the replacement
# ever took hold), classifying `dead`, not the transient `missing`/`unreadable`
# hiccup the retry loop was built to absorb. Execing the symlink directly -
# the same mechanism already proven reliable for every other case in this
# file - sidesteps that indirection entirely: `notaharness` alone, with no
# install path and no argv0 trick, already names nothing on either source, so
# the one-shot-exec race and its retry loop are no longer needed either.
new_window unknown "$LAB/bin/notaharness" 900
wait_for_state "$SESSION:unknown" ambiguous \
  || fail "a foreground process no name source attributes must stay ambiguous"
pass "tmux liveness: a process neither name source attributes stays ambiguous rather than inventing an agent"

# --- a launcher whose own identity reads as a bare shell --------------------
# The single-source classifier would read this pane as an idle shell and call
# it dead - the one verdict that can start a duplicate agent on a live worktree.

# new_window's own dead-on-arrival retry only guards the instant of creation.
# The launcher's backgrounded child can still be reaped later, mid-wait, by
# host-level memory pressure on a loaded CI runner. Real hosted-CI logs show
# TWO distinct shapes of that same pressure, not one: the pane_dead=1 case
# this retry originally targeted, but also - reproduced across multiple real
# CI attempts after the respawn loop above was already in place - a pane that
# stays fully alive (remain-on-exit never fires; the leading shell keeps
# looping) while its backgrounded child is reaped so quickly and repeatedly
# that not one of wait_for_state's ~600 samples over 60s ever catches it
# running, so the verdict sits at `ambiguous` the whole time. Gating the retry
# on pane_dead=1 missed that second shape outright and failed on the very
# first sample. Both shapes are the same transient host condition, not a
# classifier defect, so the retry here is keyed on try count alone and covers
# either one the same way new_window's own creation-time retry does.
new_window launcher "$LAB/bin/agent-launcher"
launcher_tries=0
while ! wait_for_state "$SESSION:launcher" alive; do
  launcher_tries=$((launcher_tries + 1))
  [ "$launcher_tries" -lt 5 ] \
    || fail "a launcher running a harness child must classify alive, never dead"
  kill_window launcher
  new_window launcher "$LAB/bin/agent-launcher"
done
comms_classify_agent "$SESSION:launcher" \
  || fail "the launcher's harness child must be visible in the foreground process group"
pass "tmux liveness: a launcher whose own identity reads as a bare shell classifies alive from its harness child"

# --- an idle shell is still confidently dead --------------------------------

wait_for_state "$SESSION:idle" dead \
  || fail "an idle shell pane must classify dead"
pass "tmux liveness: an idle shell pane classifies dead"

# --- a harness-named BACKGROUND process must not fake an agent --------------
# Scoping to the foreground process group is what prevents this false alive; a
# descendant walk of the pane would report this pane as running an agent.
# `set -m` gives the background job its own process group, which is what an
# interactive shell does for a job an exited agent left behind.

new_window background bash -c "set -m; '$LAB/bin/claude-link' 900 & printf '%s\n' \"\$!\" > '$LAB/bg.pid'; exec /bin/sh"
bg_pid=
bg_start=$SECONDS
# A wall-clock deadline rather than a fixed iteration count, matching
# wait_for_state above: this still waits on a real pane's shell to schedule
# and run on a loaded CI runner, not just a local stat call.
while [ $((SECONDS - bg_start)) -lt 30 ]; do
  [ -s "$LAB/bg.pid" ] && bg_pid=$(cat "$LAB/bg.pid") && break
  sleep 0.1
done
[ -n "$bg_pid" ] || fail "the background harness-named process never started"
kill -0 "$bg_pid" 2>/dev/null \
  || fail "the background harness-named process is not running, so this case would prove nothing"
wait_for_state "$SESSION:background" dead \
  || fail "a pane whose only harness-named process is backgrounded must classify dead"
kill -0 "$bg_pid" 2>/dev/null \
  || fail "the background harness-named process died during the check, so this case proves nothing"
pass "tmux liveness: a harness-named background process in an idle pane still classifies dead"

# --- an absent window never inherits tmux's active-window fallback ----------
# tmux answers a display-message for an absent target from the CLIENT's active
# window instead of failing, so both raw name reads can describe a completely
# different pane. The classifier's window-membership check is what contains
# that, and this case proves the composed verdict does not inherit it.

fm_backend_tmux_foreground_comms "$SESSION:no-such-window" >/dev/null \
  || fail "the foreground-comms read must stay best-effort for an absent window"
[ "$(fm_backend_agent_state tmux "$SESSION:no-such-window")" = missing ] \
  || fail "an absent window in a readable session must classify missing, not whatever the fallback pane runs"
pass "tmux liveness: an absent window classifies missing rather than inheriting tmux's active-window fallback"

# --- Cursor's composer: the terminal cursor is NOT a composer locator --------
# Cursor Agent CLI parks its terminal cursor below its footer with cursor_flag 0,
# so tmux's #{cursor_y} answers `unknown` for every Cursor pane state and the
# away-mode escalation guard could never prove the composer empty. The composite
# reader reclassifies a proven-Cursor pane the way every cursorless backend
# already does. These cases drive the two signals apart on purpose: the SAME
# screen must read differently depending only on whether the pane's foreground
# process is genuinely Cursor, and the cursor-anchored source must be asserted
# blind so the case cannot go quietly vacuous.

# shellcheck source=bin/fm-tmux-lib.sh
. "$ROOT/bin/fm-tmux-lib.sh"

# A thin shell-script stand-in, not a symlink: real hosted-CI evidence (the
# "a pane whose foreground process is cursor-agent must be identified as
# Cursor" case below, runs 51740003756 and 51753044804) shows this exact pane
# going dead under the same uutils-coreutils argv[0] dispatch mismatch
# documented on the `pi` stand-in above - the one every symlink in this file
# is exposed to, now reproduced on this one instead. The wrapper sidesteps it
# the same way: the kernel records the SCRIPT's own basename as the comm,
# while the real sleep underneath keeps its own true name.
cat > "$LAB/bin/cursor-agent" <<SH
#!/bin/sh
"$SLEEP_BIN" "\$@"
:
SH
chmod +x "$LAB/bin/cursor-agent"
ln -s "$SLEEP_BIN" "$LAB/bin/notcursor"

# Cursor's real screen shape: a BARE composer row carrying its U+2192 glyph, two
# footer rows below it, and the terminal cursor left on a blank row past the
# footer - exactly where cursor-agent 2026.08.11-e8db854 parks it. An IDLE
# composer draws its placeholder de-emphasised (SGR 2), which is what separates
# it from real typed text once the capture preserves styling; a plain-bright row
# is genuine input. Both forms are reproduced here rather than assumed.
cursor_screen() {  # <composer-text> <ghost 0|1>
  local text=$1 ghost=$2 open='' close=''
  if [ "$ghost" = 1 ]; then
    open=$(printf '\033[2m')
    close=$(printf '\033[0m')
  fi
  printf '\n  \xe2\x86\x92 %s%s%s\n\n  Cursor Grok 4.5 High                    Run Everything\n  %s \xc2\xb7 main\n\n' \
    "$open" "$text" "$close" "$LAB/wt"
}

open_composer_pane() {  # <window> <binary> <composer-text> <ghost 0|1>
  local window=$1 binary=$2 text=$3 ghost=$4 start=$SECONDS
  new_window "$window" bash -c "$(declare -f cursor_screen); LAB='$LAB'; cursor_screen '$text' '$ghost'; exec '$binary' 900"
  # A wall-clock deadline rather than a fixed iteration count, matching
  # wait_for_state above: each capture-pane call forks a real tmux client, and
  # that per-check cost can balloon on a loaded CI runner exactly when the
  # fixed budget is tightest. 30s real time tolerates that regardless of how
  # expensive each check turns out to be.
  while [ $((SECONDS - start)) -lt 30 ]; do
    case "$("$REAL_TMUX" -L "$SOCKET" capture-pane -p -t "$SESSION:$window" 2>/dev/null)" in
      *"$text"*) return 0 ;;
    esac
    sleep 0.1
  done
  fail "pane $window never rendered its composer"
}

cursor_anchored_verdict() {  # <target>
  local cy pane
  cy=$(fm_tmux_composer_cursor_row "$1")
  pane=$(fm_tmux_composer_capture "$1")
  fm_composer_classify_screen "$(fm_tmux_composer_caps)" "$pane" "$cy"
}

open_composer_pane cursor-idle "$LAB/bin/cursor-agent" 'Plan, search, build anything' 1
# open_composer_pane only waits for the composer TEXT to render, which a
# `printf` writes to the pty before the pane's shell ever reaches its `exec`
# into cursor-agent. A single immediate check here races that exec on a
# loaded CI runner; retry on a wall-clock deadline like every other
# process-identity check in this file (wait_for_state, new_window, the
# launcher retry above) instead of sampling once.
cursor_idle_start=$SECONDS
while ! fm_tmux_pane_is_cursor "$SESSION:cursor-idle"; do
  [ $((SECONDS - cursor_idle_start)) -lt 30 ] \
    || fail "a pane whose foreground process is cursor-agent must be identified as Cursor"
  sleep 0.1
done
[ "$(cursor_anchored_verdict "$SESSION:cursor-idle")" = unknown ] \
  || fail "the cursor-anchored source must be blind here, or this case proves nothing about the fallback"
[ "$(fm_tmux_composer_state "$SESSION:cursor-idle")" = empty ] \
  || fail "an idle Cursor composer must read empty; without it every away-mode escalation defers forever"
pass "cursor composer: an idle Cursor pane reads empty even though the cursor row is blind"

open_composer_pane cursor-typed "$LAB/bin/cursor-agent" 'half typed captain text' 0
[ "$(cursor_anchored_verdict "$SESSION:cursor-typed")" = unknown ] \
  || fail "the cursor-anchored source must be blind here too"
[ "$(fm_tmux_composer_state "$SESSION:cursor-typed")" = pending ] \
  || fail "real unsubmitted text in a Cursor composer must read pending, never empty; otherwise an escalation would merge with the captain's own half-typed line"
pass "cursor composer: real typed text still reads pending, so the injection guard holds"

# The SAME rendered screen, with only the foreground process identity changed.
open_composer_pane notcursor-idle "$LAB/bin/notcursor" 'Plan, search, build anything' 1
if fm_tmux_pane_is_cursor "$SESSION:notcursor-idle"; then
  fail "a pane running a non-Cursor binary must not be identified as Cursor"
fi
[ "$(fm_tmux_composer_state "$SESSION:notcursor-idle")" = unknown ] \
  || fail "the reclassification must be gated on Cursor's own process identity; the strict blank-cursor-row posture stays in force for every other harness"
pass "cursor composer: an identical screen stays unknown when the pane is not Cursor"

# A Cursor agent that exited leaves its rendered composer on screen while the
# foreground process becomes a plain shell. Typing an escalation there would run
# it as a shell command, so this must never read empty.
new_window cursor-exited bash -c "$(declare -f cursor_screen); LAB='$LAB'; cursor_screen 'Plan, search, build anything' 1; exec /bin/sh"
for _ in $(seq 1 100); do
  case "$("$REAL_TMUX" -L "$SOCKET" capture-pane -p -t "$SESSION:cursor-exited" 2>/dev/null)" in
    *'Plan, search, build anything'*) break ;;
  esac
  sleep 0.1
done
if fm_tmux_pane_is_cursor "$SESSION:cursor-exited"; then
  fail "a pane whose Cursor process exited must not still identify as Cursor"
fi
[ "$(fm_tmux_composer_state "$SESSION:cursor-exited")" != empty ] \
  || fail "a dead-shell pane still showing Cursor's composer must never read empty"
pass "cursor composer: a stale Cursor screen over a dead shell never reads empty"

cleanup_all
trap - EXIT
