#!/bin/bash
# node-modules: node_modules from the Mac's repo cache when the lockfile and Node did not change (cdowin/.github#38).
#   LOCKFILE=package-lock.json INSTALL='npm ci --no-audit --no-fund' bash node-modules.sh   (in the package folder)
#   bash node-modules.sh --self-test
# The cache folder is $STUDIO_REPO_CACHE/node_modules-<node version>-<lockfile hash>. A hit is a real copy (cp -a):
# a hardlink written in place would change the cache under every other job. A miss runs INSTALL, then saves a
# copy atomically (a temp folder, then mv). With no STUDIO_REPO_CACHE (off the pool) it only runs INSTALL.
set -eu

run() {
  local lock=$1 install=$2 start key dir tmp
  start=$(date +%s)
  if [ -z "${STUDIO_REPO_CACHE:-}" ]; then
    echo "node-modules: no STUDIO_REPO_CACHE: installing"; bash -c "$install"; return
  fi
  [ -f "$lock" ] || { echo "node-modules: no $lock here"; return 1; }
  key="$(node -v 2>/dev/null || echo node-unknown)-$( (sha256sum "$lock" 2>/dev/null || shasum -a 256 "$lock") | cut -c1-16)"
  dir="$STUDIO_REPO_CACHE/node_modules-$key"
  if [ -d "$dir" ]; then
    rm -rf node_modules && cp -a "$dir" node_modules && touch "$dir"
    echo "node-modules: restored $key ($(du -sh node_modules | cut -f1)) in $(( $(date +%s) - start ))s"
    return
  fi
  echo "node-modules: no cache for $key: installing"
  bash -c "$install"
  mkdir -p "$STUDIO_REPO_CACHE"
  tmp="$dir.tmp.$$"
  cp -a node_modules "$tmp" && { mv "$tmp" "$dir" 2>/dev/null || rm -rf "$tmp"; }  # another job saved it first: keep that one
  echo "node-modules: installed and saved $key in $(( $(date +%s) - start ))s"
}

self_test() {
  local t out
  t=$(mktemp -d); trap 'rm -rf "$t"' RETURN
  fail() { echo "node-modules self-test FAIL: $1"; echo "$out"; exit 1; }
  mkdir -p "$t/p" "$t/cache" && cd "$t/p" && echo '{"v":1}' > package-lock.json
  inst='mkdir -p node_modules/a && echo installed >> ../installs && echo 1 > node_modules/a/x'
  out=$(STUDIO_REPO_CACHE="$t/cache" run package-lock.json "$inst") || fail "first run"
  echo "$out" | grep -q "installed and saved" || fail "a miss installs and saves"
  rm -rf node_modules
  out=$(STUDIO_REPO_CACHE="$t/cache" run package-lock.json "$inst") || fail "second run"
  echo "$out" | grep -q "restored" && [ -f node_modules/a/x ] || fail "a hit restores node_modules"
  [ "$(wc -l < ../installs | tr -d ' ')" = 1 ] || fail "a hit must not install again"
  echo 2 > node_modules/a/x
  [ "$(cat "$t"/cache/node_modules-*/a/x)" = 1 ] || fail "a write in node_modules changed the cache"
  echo '{"v":2}' > package-lock.json
  out=$(STUDIO_REPO_CACHE="$t/cache" run package-lock.json "$inst") || fail "changed lockfile"
  echo "$out" | grep -q "installed and saved" || fail "a changed lockfile installs again"
  out=$(STUDIO_REPO_CACHE= run package-lock.json "$inst") && echo "$out" | grep -q "no STUDIO_REPO_CACHE" || fail "off the pool it only installs"
  echo "ok: node-modules"
}

if [ "${1:-}" = --self-test ]; then self_test; exit $?; fi
run "${LOCKFILE:-package-lock.json}" "${INSTALL:-npm ci --no-audit --no-fund}"
