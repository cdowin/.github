#!/bin/bash
# beat: run 1 command with a heartbeat, a hard cap and 1 final status line (cdowin/signalandecho#346).
# Chris, 2026-11-29: "We should never suffer in silence." and "CI should take seconds."
#
#   BEAT_RUN='make check' [BEAT_NAME=check] [BEAT_EVERY=10] [BEAT_CAP=120] [BEAT_LOG=.godot/check.log] bash beat.sh
#   bash beat.sh --self-test
#
# The command's output streams as usual. Every BEAT_EVERY seconds 1 line says the elapsed time and the
# command's last output line, or BEAT_LOG's last line and line count when the command writes its output to
# a file (cdowin/.github#30). At BEAT_CAP seconds it stops the command and its children and exits 124.
# The last line is `beat: PASS <name> <s>s` or `beat: FAIL <name> <s>s (<why>) at: <last line>`.
# Bash 3.2 safe (macOS /bin/bash).
set -u

# A heartbeat line is plain text: no colour codes, no carriage return, at most 160 characters.
plain() { sed -e $'s/\x1b\\[[0-9;]*[A-Za-z]//g' | tr -d '\r' | cut -c1-160; }

beat_run() {
  local cmd=$1 name=$2 every=$3 cap=$4 watch=${5:-}
  local log pid start now el next last rc why
  log=$(mktemp "${TMPDIR:-/tmp}/beat.XXXXXX")
  start=$(date +%s)
  set -m  # the command gets its own process group, so the cap stops its children too
  ( set -o pipefail; bash -c "$cmd" 2>&1 | tee "$log" ) &
  pid=$!
  set +m
  next=$every why=""
  while kill -0 "$pid" 2>/dev/null; do
    sleep 1
    now=$(date +%s); el=$((now - start))
    if [ "$el" -ge "$cap" ]; then
      why="cap ${cap}s"
      kill -TERM -- "-$pid" 2>/dev/null
      for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
      kill -KILL -- "-$pid" 2>/dev/null
      break
    fi
    if [ "$el" -ge "$next" ] && kill -0 "$pid" 2>/dev/null; then
      if [ -n "$watch" ] && [ -s "$watch" ]; then
        last="$(tail -n 1 "$watch" 2>/dev/null | plain) ($(wc -l < "$watch" | tr -d ' ') lines in $watch)"
      else
        last=$(tail -n 1 "$log" 2>/dev/null | plain)
      fi
      echo "beat: ${el}s ${name} · last: ${last:-(no output yet)}"
      next=$((next + every))
    fi
  done
  wait "$pid" 2>/dev/null; rc=$?
  el=$(( $(date +%s) - start ))
  last=$(tail -n 1 "$log" 2>/dev/null | plain)
  rm -f "$log"
  if [ -n "$why" ]; then
    rc=124
  elif [ "$rc" -eq 0 ]; then
    echo "beat: PASS ${name} ${el}s"
    return 0
  else
    why="exit $rc"
  fi
  echo "beat: FAIL ${name} ${el}s (${why}) at: ${last}"
  if [ -n "${GITHUB_ACTIONS:-}" ]; then echo "::error title=${name}::${why} after ${el}s at: ${last}"; fi
  return "$rc"
}

self_test() {
  local out rc t0
  fail() { echo "beat self-test FAIL: $1"; echo "$out"; exit 1; }
  out=$(beat_run 'echo one; sleep 2.5; echo two' quick 1 30); rc=$?
  [ "$rc" = 0 ] || fail "pass case exit $rc"
  [ "$(echo "$out" | grep -c '^beat: [0-9]*s quick · last: one$')" -ge 2 ] || fail "want 2+ heartbeats naming the last line"
  echo "$out" | grep -q '^beat: PASS quick [2-5]s$' || fail "no PASS line"
  w=$(mktemp); out=$(beat_run "echo quiet; echo a > $w; printf '\\033[90mscene-12\\033[0m\\n' >> $w; sleep 2.5" logged 1 30 "$w"); rm -f "$w"
  echo "$out" | grep -q '^beat: [0-9]*s logged · last: scene-12 (2 lines in ' || fail "want the log file's last line and count"
  out=$(beat_run 'echo broke at x.gd:12; exit 3' bad 1 30); rc=$?
  [ "$rc" = 3 ] || fail "fail case exit $rc, want 3"
  echo "$out" | grep -q '^beat: FAIL bad [0-2]s (exit 3) at: broke at x.gd:12$' || fail "no FAIL line with the last output"
  t0=$(date +%s)
  out=$(beat_run 'echo started; sleep 31.7 & wait' slow 1 2); rc=$?
  [ "$rc" = 124 ] || fail "cap case exit $rc, want 124"
  [ $(( $(date +%s) - t0 )) -le 6 ] || fail "cap took over 6s"
  echo "$out" | grep -q '^beat: FAIL slow [2-5]s (cap 2s) at: started$' || fail "no cap FAIL line"
  if pgrep -f 'sleep 31.7' >/dev/null 2>&1; then fail "the capped command's child still runs"; fi
  out=$(BEAT_RUN='true' BEAT_CAP=400 bash "$0" 2>&1); rc=$?
  [ "$rc" = 2 ] && echo "$out" | grep -q "over the 360s hard cutoff" || fail "a cap over 360s should be refused (rc $rc)"
  echo "ok: beat"
}

if [ "${1:-}" = --self-test ]; then self_test; exit $?; fi
cmd=${BEAT_RUN:?set BEAT_RUN to the command to run}
name=${BEAT_NAME:-}; [ -n "$name" ] || name=${cmd%% *}
cap=${BEAT_CAP:-120}
# Chris, 2026-12-17: "no more than 6 minutes ever"; the 2-minute target is judged on a normal-speed host (cdowin/signalandecho#471).
if [ "$cap" -gt 360 ] 2>/dev/null; then
  echo "beat: FAIL $name: cap ${cap}s is over the 360s hard cutoff. Break the step up (HQ README \"CI rules\")."
  if [ -n "${GITHUB_ACTIONS:-}" ]; then echo "::error title=${name}::cap ${cap}s is over the 360s hard cutoff"; fi
  exit 2
fi
beat_run "$cmd" "$name" "${BEAT_EVERY:-10}" "$cap" "${BEAT_LOG:-}"
