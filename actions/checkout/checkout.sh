#!/usr/bin/env bash
# actions/checkout: one commit, checked out from git objects the Mac keeps (cdowin/trail#1531).
# The kept copy is a bare repo at $STUDIO_REPO_CACHE/kept.git (off the pool: $RUNNER_TEMP, so it starts
# empty). A job fetches the commit into it at depth 1, under a ref named for the branch or PR, so two
# jobs never write one ref. The work tree is a new repo whose objects are the kept copy's (alternates).
# gc.auto is off in the kept copy: a job never pays for a repack. runner/up prunes the repo cache.
set -euo pipefail

run() {
  local url=$1 sha=$2 name=$3 kept=$4 token=${5:-} lfs=${6:-false} auth=() ref start try
  if [ -n "$token" ]; then
    auth=(-c "http.extraheader=AUTHORIZATION: basic $(printf 'x-access-token:%s' "$token" | base64 | tr -d '\n')")
  fi
  ref="refs/kept/$(printf '%s' "$name" | tr -c 'A-Za-z0-9' '-')"
  start=$(date +%s)
  # Fetches into 1 kept copy take turns (#52): git's shallow.lock refuses a second fetch at once, and a first fetch
  # into a cold kept copy of Trail takes 47-154 s. A shallow.lock older than 10 minutes is a killed job's.
  mkdir -p "$(dirname "$kept")"
  exec 9> "$kept.fetch.lock"
  if command -v flock >/dev/null && ! flock -w 600 9; then echo "checkout: FAIL waited 600 s for $kept"; return 1; fi
  [ -d "$kept" ] || { git init -q --bare "$kept"; git -C "$kept" config gc.auto 0; }
  find "$kept/shallow.lock" -mmin +10 -exec rm -f {} \; 2>/dev/null || true
  for try in 1 2 3; do
    git -C "$kept" "${auth[@]}" fetch -q --depth=1 "$url" "+$sha:$ref" && break
    [ "$try" != 3 ] || { exec 9>&-; echo "checkout: FAIL the fetch of $sha failed 3 times"; return 1; }
    sleep $((try * 3))
  done
  exec 9>&-
  git init -q .
  echo "$kept/objects" > .git/objects/info/alternates
  cp "$kept/shallow" .git/shallow
  if [ "$lfs" = true ]; then
    git "${auth[@]}" -c "remote.origin.url=$url" checkout -q --detach "$sha"
  else
    GIT_LFS_SKIP_SMUDGE=1 git checkout -q --detach "$sha"
  fi
  echo "checkout: $(git rev-parse --short HEAD) in $(( $(date +%s) - start ))s; kept objects $(du -sh "$kept" | cut -f1)"
}

self_test() {
  local t src a b sha1 sha2 out
  t=$(mktemp -d); trap 'rm -rf "$t"' RETURN
  fail() { echo "self-test FAIL: $1"; exit 1; }
  src=$t/src; git init -q "$src"
  git -C "$src" -c user.name=t -c user.email=t@t commit -q --allow-empty -m zero
  echo one > "$src/file"; git -C "$src" add file; git -C "$src" -c user.name=t -c user.email=t@t commit -q -m one
  sha1=$(git -C "$src" rev-parse HEAD)
  git -C "$src" config uploadpack.allowAnySHA1InWant true
  a=$t/a; mkdir "$a"
  out=$(cd "$a" && run "file://$src" "$sha1" refs/heads/main "$t/cache/kept.git") || fail "first checkout"
  [ "$(cat "$a/file")" = one ] || fail "the first work tree lacks the file"
  [ "$(git -C "$a" rev-parse HEAD)" = "$sha1" ] || fail "the first work tree is not at the commit"
  [ -z "$(find "$a/.git/objects" -type f -name '*.pack')" ] || fail "the work tree holds its own pack"
  echo two > "$src/file"; git -C "$src" -c user.name=t -c user.email=t@t commit -q -am two
  sha2=$(git -C "$src" rev-parse HEAD)
  b=$t/b; mkdir "$b"
  out=$(cd "$b" && run "file://$src" "$sha2" refs/pull/7/merge "$t/cache/kept.git") || fail "second checkout"
  [ "$(cat "$b/file")" = two ] || fail "the second work tree lacks the new file"
  echo "$out" | grep -q '^checkout: ' || fail "no final line"
  [ "$(git -C "$t/cache/kept.git" for-each-ref refs/kept | wc -l)" = 2 ] || fail "one kept ref per branch or PR"
  [ -z "$(git -C "$b" status --porcelain)" ] || fail "the work tree is not clean"
  out=$(cd "$(mktemp -d -p "$t")" && run "file://$t/none" "$sha2" x "$t/cache/kept.git" 2>&1) && fail "a missing remote passed"
  echo "$out" | grep -q 'checkout: FAIL' || fail "a missing remote gave no FAIL line"
  # #52: a killed job's shallow.lock (older than 10 minutes) does not stop the next fetch.
  touch "$t/cache/kept.git/shallow.lock"; touch -d '20 minutes ago' "$t/cache/kept.git/shallow.lock" 2>/dev/null ||
    touch -t "$(date -v-20M +%Y%m%d%H%M)" "$t/cache/kept.git/shallow.lock"
  out=$(cd "$(mktemp -d -p "$t")" && run "file://$src" "$sha1" refs/heads/main "$t/cache/kept.git" 2>&1) || fail "a stale shallow.lock stopped the fetch: $out"
  # 2 jobs fetch into 1 cold kept copy at once: both check out (with flock, as in the studio image).
  if command -v flock >/dev/null; then
    (cd "$(mktemp -d -p "$t")" && run "file://$src" "$sha1" refs/heads/main "$t/cold/kept.git") > "$t/c1" 2>&1 & p1=$!
    (cd "$(mktemp -d -p "$t")" && run "file://$src" "$sha2" refs/pull/7/merge "$t/cold/kept.git") > "$t/c2" 2>&1 & p2=$!
    wait "$p1" && wait "$p2" || fail "2 fetches at once into a cold kept copy: $(cat "$t/c1" "$t/c2")"
  fi
  echo "checkout self-test ok"
}

if [ "${1:-}" = --self-test ]; then self_test; exit 0; fi
run "$GITHUB_SERVER_URL/$GITHUB_REPOSITORY" "$GITHUB_SHA" "$GITHUB_REF" \
  "${STUDIO_REPO_CACHE:-$RUNNER_TEMP}/kept.git" "${TOKEN:-}" "${LFS:-false}"
