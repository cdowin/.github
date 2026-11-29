#!/bin/bash
# godot-cache: restore or save a Godot project's .godot in the Mac's cache volume (cdowin/.github#28).
#   MODE=restore|save PROJECT=. KEY=<name> ROOT=/cache/godot bash godot-cache.sh
#   bash godot-cache.sh --self-test
# Plain tar, no rsync: the studio image has no rsync (cdowin/.github#34).
# restore first sets each tracked file's mtime from its git blob: a file that did not change gets the same
# mtime as in the run that saved the cache, so the engine trusts its import record and does not rehash it.
# A changed file gets a new mtime, so the engine checks and re-imports it.
set -eu

blob_mtimes() {  # run in a git work tree
  git ls-files -s -z | python3 -c '
import os, sys
n = 0
for rec in sys.stdin.buffer.read().split(b"\0"):
    if not rec:
        continue
    meta, path = rec.split(b"\t", 1)
    sha = meta.split()[1].decode()
    t = 1500000000 + int(sha[:6], 16)
    try:
        os.utime(path, (t, t), follow_symlinks=False)
        n += 1
    except (FileNotFoundError, NotImplementedError):
        pass
print("godot-cache: set %d file times from their git blobs" % n)'
}

engine_of() {  # the engine version a cache belongs to: ENGINE, else project.godot's MAJOR.MINOR (cdowin/.github#38)
  if [ -n "${ENGINE:-}" ]; then echo "$ENGINE"; return; fi
  sed -n 's/^config\/features=PackedStringArray("\([0-9][0-9]*\.[0-9][0-9]*\)".*/\1/p' "$1/project.godot" 2>/dev/null | head -1
}

run() {
  local mode=$1 project=$2 key=$3 root=$4 start dir engine
  start=$(date +%s)
  # One folder per engine version: an upgrade starts a fresh cache instead of the old engine's imports.
  engine=$(engine_of "$project"); dir="$root/$key/${engine:-any}"
  case "$mode" in
    restore)
      (cd "$project" && cd "$(git rev-parse --show-toplevel)" && blob_mtimes)
      if [ ! -d "$root" ] || [ ! -w "$root" ]; then echo "godot-cache: no writable $root: nothing restored"; return 0; fi
      if [ ! -d "$dir" ]; then echo "godot-cache: no cache for $key yet: the import starts cold"; return 0; fi
      mkdir -p "$project/.godot"
      (cd "$dir" && tar cf - .) | (cd "$project/.godot" && tar xf -)
      echo "godot-cache: restored $(du -sh "$project/.godot" | cut -f1) for $key (engine ${engine:-any}) in $(( $(date +%s) - start ))s" ;;
    save)
      if [ ! -d "$root" ] || [ ! -w "$root" ]; then echo "godot-cache: no writable $root: nothing saved"; return 0; fi
      if [ ! -d "$project/.godot" ]; then echo "godot-cache: no $project/.godot: nothing saved"; return 0; fi
      mkdir -p "$(dirname "$dir")"
      local tmp="$dir.tmp.$$"
      mkdir -p "$tmp"
      (cd "$project/.godot" && tar cf - --exclude='*.log' --exclude='./proofs' .) | (cd "$tmp" && tar xf -)
      if [ -d "$dir" ]; then mv "$dir" "$dir.old.$$"; fi
      mv "$tmp" "$dir"
      rm -rf "$dir.old.$$"
      touch "$dir"  # the prune in HQ runner/up keeps what was used recently
      echo "godot-cache: saved $(du -sh "$dir" | cut -f1) for $key (engine ${engine:-any}) in $(( $(date +%s) - start ))s" ;;
    *) echo "godot-cache: MODE must be restore or save, not '$mode'"; return 1 ;;
  esac
}

self_test() {
  local t out
  t=$(mktemp -d)
  trap 'rm -rf "$t"' RETURN
  fail() { echo "godot-cache self-test FAIL: $1"; echo "$out"; exit 1; }
  mkdir -p "$t/repo/game" "$t/root" && cd "$t/repo" && git init -q && echo a > game/a.gd && echo b > game/b.gd &&
    printf 'config/features=PackedStringArray("4.7", "Forward Plus")\n' > game/project.godot &&
    git add . && git -c user.name=t -c user.email=t@t commit -qm x
  out=$(run restore game cache "$t/root") || fail "restore without a cache"
  echo "$out" | grep -q "no cache for cache yet" || fail "cold restore line"
  a1=$(python3 -c 'import os,sys; print(int(os.stat(sys.argv[1]).st_mtime))' game/a.gd)
  echo changed > game/b.gd && git add . && git -c user.name=t -c user.email=t@t commit -qm y
  touch game/a.gd
  run restore game cache "$t/root" >/dev/null
  a2=$(python3 -c 'import os,sys; print(int(os.stat(sys.argv[1]).st_mtime))' game/a.gd)
  b2=$(python3 -c 'import os,sys; print(int(os.stat(sys.argv[1]).st_mtime))' game/b.gd)
  [ "$a1" = "$a2" ] || fail "an unchanged file's mtime moved ($a1 then $a2)"
  [ "$a2" != "$b2" ] || fail "a changed file got an unchanged file's mtime"
  mkdir -p game/.godot/imported game/.godot/proofs && echo x > game/.godot/imported/a.ctex && echo log > game/.godot/check.log
  echo 0 > game/.godot/proofs/check.rc
  out=$(run save game cache "$t/root") || fail "save"
  [ -f "$t/root/cache/4.7/imported/a.ctex" ] && [ ! -f "$t/root/cache/4.7/check.log" ] && [ ! -d "$t/root/cache/4.7/proofs" ] || fail "save copies .godot without logs and proofs, under the engine version"
  rm -rf game/.godot
  out=$(run restore game cache "$t/root") || fail "warm restore"
  [ -f game/.godot/imported/a.ctex ] || fail "warm restore brings .godot back"
  out=$(ENGINE=4.8 run restore game cache "$t/root") && echo "$out" | grep -q "no cache for cache yet" || fail "another engine version starts cold"
  out=$(run save game cache "$t/missing") && echo "$out" | grep -q "nothing saved" || fail "no volume skips the save"
  echo "ok: godot-cache"
}

if [ "${1:-}" = --self-test ]; then self_test; exit $?; fi
run "${MODE:?}" "${PROJECT:-.}" "${KEY:?}" "${ROOT:-/cache/godot}"
