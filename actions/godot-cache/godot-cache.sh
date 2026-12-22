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

STAMP=.godot-cache-restored
OF=.godot-cache-branch  # in a part: the branch whose import hit its cap (#56)

branch() { echo "${BRANCH:-${GITHUB_HEAD_REF:-${GITHUB_REF_NAME:-none}}}"; }
part_is_ours() { [ -f "$1/$OF" ] && [ "$(cat "$1/$OF")" = "$(branch)" ]; }

has_fs_cache() { [ -n "$(find "$1/editor" -maxdepth 1 -name 'filesystem_cache*' 2>/dev/null | head -1)" ]; }

locked() {  # locked ROOT KEY -s|-x CMD...: run CMD under the key's lock, a file beside the key folders
  local lock="$1/.$2.lock" how=$3; shift 3
  if command -v flock >/dev/null; then flock "$how" -w 300 "$lock" "$@"; return; fi
  # No flock (macOS): an exclusive mkdir lock; one left by a killed job clears after 10 minutes.
  local waited=0 rc=0
  until mkdir "$lock.d" 2>/dev/null; do
    find "$lock.d" -maxdepth 0 -mmin +10 -exec rmdir {} \; 2>/dev/null || true
    sleep 1; waited=$((waited + 1)); [ "$waited" -lt 300 ] || { echo "godot-cache: lock $lock held 300s" >&2; return 1; }
  done
  "$@" || rc=$?
  rmdir "$lock.d"; return "$rc"
}

forget_finished() {  # forget_finished PROJECT PART: make PART's index one that an import can carry on from (#56)
  # An index line older than its file makes Godot import that file again, also when the capped run had just done it.
  # With no line, Godot trusts the .md5 beside the result. So only the lines of files imported since the restore go:
  # a file that was not reached keeps its line and is imported. Never drop the whole index: Godot then takes old
  # results for good ones, whatever their import settings say now.
  python3 - "$1" "$2" "$STAMP" <<'PY'
import glob, os, re, sys
project, part, stamp = sys.argv[1:]
since = os.stat(f"{project}/.godot/{stamp}").st_mtime_ns
done = set()
for folder, folders, files in os.walk(project):
    folders[:] = [f for f in folders if f not in (".godot", ".git")]
    for name in files:
        if name.endswith(".import"):
            with open(os.path.join(folder, name), encoding="utf-8", errors="replace") as f:
                made = re.search(r'dest_files=\["res://\.godot/(imported/[^"]+-[0-9a-f]{32})', f.read())
            md5 = made and f"{project}/.godot/{made.group(1)}.md5"
            if md5 and os.path.exists(md5) and os.stat(md5).st_mtime_ns > since:
                done.add(os.path.relpath(os.path.join(folder, name[:-7]), project).replace(os.sep, "/"))
for index in glob.glob(f"{part}/editor/filesystem_cache*"):
    here, kept = "", []
    with open(index, encoding="utf-8") as f:
        for line in f:
            folder = re.match(r"::res://(.*?)::", line)
            if folder:
                here = folder.group(1).strip("/")
            elif "/".join(filter(None, (here, line.split("::", 1)[0]))) in done:
                continue
            kept.append(line)
    with open(index, "w", encoding="utf-8") as f:
        f.writelines(kept)
print(f"godot-cache: {len(done)} files were imported before the cap")
PY
}

run() {
  local mode=$1 project=$2 key=$3 root=$4 start dir engine part from to
  start=$(date +%s)
  # One folder per engine version: an upgrade starts a fresh cache instead of the old engine's imports.
  engine=$(engine_of "$project"); dir="$root/$key/${engine:-any}"
  # One part for each key: what the last import that hit its cap had finished, for that branch only (#56).
  part="$dir.part"
  case "$mode" in
    restore)
      (cd "$project" && cd "$(git rev-parse --show-toplevel)" && blob_mtimes)
      if [ ! -d "$root" ] || [ ! -w "$root" ]; then echo "godot-cache: no writable $root: nothing restored"; return 0; fi
      mkdir -p "$project/.godot"
      # The restore time: save compares Godot's filesystem_cache against it to see whether the import finished.
      touch "$project/.godot/$STAMP"
      from=$dir; if part_is_ours "$part"; then from=$part; fi
      if [ ! -d "$from" ]; then echo "godot-cache: no cache for $key yet: the import starts cold"; return 0; fi
      # Shared lock: a save never swaps the folder out while this copy reads it.
      locked "$root" "$key" -s sh -c '{ cd "$1" 2>/dev/null || cd "$2"; } && tar cf - .' sh "$from" "$dir" | (cd "$project/.godot" && tar xf -)
      if [ "$from" = "$part" ]; then echo "godot-cache: carrying on from the import of $(branch) that hit its cap"; fi
      echo "godot-cache: restored $(du -sh "$project/.godot" | cut -f1) for $key (engine ${engine:-any}) in $(( $(date +%s) - start ))s" ;;
    save)
      if [ ! -d "$root" ] || [ ! -w "$root" ]; then echo "godot-cache: no writable $root: nothing saved"; return 0; fi
      if [ ! -d "$project/.godot" ]; then echo "godot-cache: no $project/.godot: nothing saved"; return 0; fi
      mkdir -p "$(dirname "$dir")"
      # Godot writes .godot/editor/filesystem_cache* only when an import finishes (#49). An import stopped at its
      # cap leaves the restored one, older than the restore stamp. Saving that over a finished cache makes every
      # later capped run re-import from the start, so the good cache stays and the progress goes beside it, for
      # the next run of this branch (#56). A cache that never finished (a cold start) saves its progress in
      # place: the next run carries on from it (#36).
      to=$dir
      if has_fs_cache "$dir" && [ -f "$project/.godot/$STAMP" ] &&
        [ -z "$(find "$project/.godot/editor" -maxdepth 1 -name 'filesystem_cache*' -newer "$project/.godot/$STAMP" 2>/dev/null)" ]; then
        to=$part
      fi
      # mktemp, never $$: each job container has its own PID space, so 2 jobs got the same $$ (#49).
      local tmp; tmp=$(mktemp -d "$to.tmp.XXXXXX")
      (cd "$project/.godot" && tar cf - --exclude='*.log' --exclude='./proofs' --exclude="./$STAMP" --exclude="./$OF" .) | (cd "$tmp" && tar xf -)
      if [ "$to" = "$part" ]; then forget_finished "$project" "$tmp"; branch > "$tmp/$OF"; touch "$dir"; fi
      # Two jobs of one repo (game, expedition) can save the same key at once: the swap holds the key's lock.
      locked "$root" "$key" -x sh -c 'if [ -d "$1" ]; then mv "$1" "$2.old"; fi; mv "$2" "$1"; rm -rf "$2.old"; touch "$1"' sh "$to" "$tmp"
      if [ "$to" = "$part" ]; then
        echo "godot-cache: the import did not finish: kept the finished cache for $key (engine ${engine:-any}), and saved the progress of $(branch) beside it"
        return 0
      fi
      if part_is_ours "$part"; then locked "$root" "$key" -x rm -rf "$part"; fi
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
  # #49: an import that did not finish never saves over a finished cache; a finished one saves.
  rm -rf game/.godot "$t/root/cache"
  run restore game cache "$t/root" >/dev/null
  mkdir -p game/.godot/editor game/.godot/imported && echo cold > game/.godot/imported/a.ctex
  out=$(run save game cache "$t/root") && echo "$out" | grep -q "saved" || fail "a cold import that did not finish saves its progress"
  rm -rf game/.godot
  run restore game cache "$t/root" >/dev/null; sleep 1
  echo done > game/.godot/editor/filesystem_cache10 && echo good > game/.godot/imported/a.ctex
  out=$(run save game cache "$t/root") && echo "$out" | grep -q "saved" || fail "a finished import saves"
  rm -rf game/.godot
  run restore game cache "$t/root" >/dev/null
  echo partial > game/.godot/imported/a.ctex
  out=$(BRANCH=slow run save game cache "$t/root") && echo "$out" | grep -q "did not finish" || fail "an unfinished import is told"
  [ "$(cat "$t/root/cache/4.7/imported/a.ctex")" = good ] || fail "the finished cache stays after an unfinished import"
  [ ! -e "$t/root/cache/4.7/.godot-cache-restored" ] || fail "the restore stamp is never saved"
  # #56: the branch whose import hit its cap carries on from it, no other branch does, and a finished import ends it.
  rm -rf game/.godot; out=$(BRANCH=other run restore game cache "$t/root")
  [ "$(cat game/.godot/imported/a.ctex)" = good ] || fail "another branch restores the finished cache"
  rm -rf game/.godot; out=$(BRANCH=slow run restore game cache "$t/root")
  [ "$(cat game/.godot/imported/a.ctex)" = partial ] && echo "$out" | grep -q "carrying on" || fail "the branch carries on from its own part"
  echo further > game/.godot/imported/a.ctex; BRANCH=slow run save game cache "$t/root" >/dev/null
  rm -rf game/.godot; BRANCH=slow run restore game cache "$t/root" >/dev/null
  [ "$(cat game/.godot/imported/a.ctex)" = further ] || fail "a second capped import carries on again"
  sleep 1; echo done > game/.godot/editor/filesystem_cache10; echo whole > game/.godot/imported/a.ctex
  BRANCH=slow run save game cache "$t/root" >/dev/null
  [ "$(cat "$t/root/cache/4.7/imported/a.ctex")" = whole ] && [ ! -e "$t/root/cache/4.7.part" ] &&
    [ ! -e "$t/root/cache/4.7/.godot-cache-branch" ] || fail "a finished import saves in place and removes the part"
  # #56: in a part's index, the file imported since the restore has no line and the one not reached keeps its own.
  local h1=0123456789abcdef0123456789abcdef; mkdir -p "$t/p/.godot/imported" "$t/p/art" "$t/part/editor"
  for f in done late; do printf 'dest_files=["res://.godot/imported/%s.png-%s.ctex"]\n' "$f" "$h1" > "$t/p/art/$f.png.import"; done
  echo x > "$t/p/.godot/imported/late.png-$h1.md5"; sleep 0.1; touch "$t/p/.godot/$STAMP"; sleep 0.1
  echo x > "$t/p/.godot/imported/done.png-$h1.md5"
  printf 'head\n::res://::1\nart.gd::a\n::res://art/::1\ndone.png::a\nlate.png::a\n' > "$t/part/editor/filesystem_cache10"
  out=$(forget_finished "$t/p" "$t/part") && [ "$(cut -d: -f1 "$t/part/editor/filesystem_cache10" | tr '\n' ' ')" = "head  art.gd  late.png " ] ||
    fail "a part's index forgets the finished files and no other"
  # Two jobs save the same key at once (game and expedition): both succeed, and 1 whole cache is left.
  sleep 1; touch game/.godot/editor/filesystem_cache10
  cp -R game "$t/other"
  run save game cache "$t/root" > "$t/s1" 2>&1 & p1=$!
  run save "$t/other" cache "$t/root" > "$t/s2" 2>&1 & p2=$!
  wait "$p1" && wait "$p2" || { out=$(cat "$t/s1" "$t/s2"); fail "concurrent saves"; }
  out=$(cat "$t/s1" "$t/s2"); ! grep -q "mv:" "$t/s1" "$t/s2" || fail "concurrent saves race in the swap"
  [ -f "$t/root/cache/4.7/imported/a.ctex" ] && [ -z "$(ls -d "$t/root/cache/"*.tmp.* "$t/root/cache/"*.old.* 2>/dev/null)" ] || fail "concurrent saves leave 1 whole cache"
  echo "ok: godot-cache"
}

if [ "${1:-}" = --self-test ]; then self_test; exit $?; fi
run "${MODE:?}" "${PROJECT:-.}" "${KEY:?}" "${ROOT:-/cache/godot}"
