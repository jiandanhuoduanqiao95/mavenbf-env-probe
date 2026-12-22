#!/usr/bin/env bash
# E8 step 1 (Plan Jia): inside a BugSwarm image, check whether the PASSED source tree keeps its git
# history and, if both commits are reachable from it, measure the failed -> passed fix: wall time,
# commits in between, authors, change size. Read-only: no build is run and nothing is written.
#
# Usage (inside the container):
#     bash e8_git_probe.sh <owner>/<repo> <failed_sha> <passed_sha>
# The three arguments are the repo, fail_sha and fix_sha columns of 24-ds-handoff/task-set-v1.csv.
# BugSwarm adds a "BugSwarm patches" commit on top of each tree; the original commits stay reachable.
# E8_BUILD_ROOT overrides the detected build root (used by the local self-test only).
#
# Output: one JSON object per line (the last one is the pair measurement or says why there is none).
set -u
repo="${1:?owner/repo}"; fail_sha="${2:?failed sha}"; pass_sha="${3:?passed sha}"

root="${E8_BUILD_ROOT:-}"
if [ -z "$root" ]; then
  for p in /home/travis/build /home/github/build; do
    [ -d "$p" ] && root="$p" && break
  done
fi
[ -n "$root" ] || { echo '{"error":"no /home/travis/build or /home/github/build in this image"}'; exit 2; }

is_commit() { git -C "$1" cat-file -e "$2^{commit}" 2>/dev/null; }

find_tree() {
  # The image may keep the repository under its owner's name at build time (traccar/traccar was
  # tananaev/traccar): when the requested path is missing, match on the repository's own name.
  if [ -d "$2" ]; then echo "$2"; return 0; fi
  local alt
  alt=$(ls -d "$1"/*/"${2##*/}" 2>/dev/null | head -1)
  if [ -n "$alt" ]; then echo "$alt"; return 0; fi
  echo "$2"; return 1
}

for state in failed passed; do
  d=$(find_tree "$root/$state" "$root/$state/$repo")
  if [ ! -d "$d" ]; then echo "{\"tree\":\"$state\",\"exists\":false,\"path\":\"$d\"}"; continue; fi
  if ! git -C "$d" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    echo "{\"tree\":\"$state\",\"exists\":true,\"is_git\":false,\"path\":\"$d\"}"; continue
  fi
  gitdir="$(git -C "$d" rev-parse --git-dir 2>/dev/null)"
  shallow=no; [ -f "$gitdir/shallow" ] && shallow=yes
  head="$(git -C "$d" rev-parse HEAD)"
  n="$(git -C "$d" rev-list --count HEAD 2>/dev/null || echo -1)"
  dirty="$(git -C "$d" status --porcelain 2>/dev/null | wc -l)"
  hf=no; is_commit "$d" "$fail_sha" && hf=yes
  hp=no; is_commit "$d" "$pass_sha" && hp=yes
  first="$(git -C "$d" rev-list --max-parents=0 HEAD 2>/dev/null | tail -1)"
  echo "{\"tree\":\"$state\",\"exists\":true,\"is_git\":true,\"path\":\"$d\",\"head\":\"$head\",\"commits\":$n,\"shallow\":\"$shallow\",\"dirty_entries\":$dirty,\"has_failed_sha\":\"$hf\",\"has_passed_sha\":\"$hp\",\"root_commit\":\"$first\"}"
done

d=$(find_tree "$root/passed" "$root/passed/$repo")
if ! git -C "$d" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  echo '{"pair":"not_measured","reason":"passed tree is not a git work tree"}'; exit 0
fi
if ! is_commit "$d" "$fail_sha" || ! is_commit "$d" "$pass_sha"; then
  # The fix may live on another branch, so the passed tree does not descend from the failed commit.
  # The two committer dates still come from the two trees; such a pair is flagged cross_tree.
  fd=$(find_tree "$root/failed" "$root/failed/$repo")
  if is_commit "$fd" "$fail_sha" && is_commit "$d" "$pass_sha"; then
    t1="$(git -C "$fd" log -1 --format=%ci "$fail_sha")"; t2="$(git -C "$d" log -1 --format=%ci "$pass_sha")"
    s1="$(date -d "$t1" +%s 2>/dev/null || echo null)"; s2="$(date -d "$t2" +%s 2>/dev/null || echo null)"
    secs=null; [ "$s1" != null ] && [ "$s2" != null ] && secs=$(( s2 - s1 ))
    echo "{\"pair\":\"$fail_sha..$pass_sha\",\"measured\":\"cross_tree\",\"same_branch\":\"unknown\",\"failed_committed\":\"$t1\",\"passed_committed\":\"$t2\",\"seconds_between\":$secs,\"commits_between\":null,\"authors_between\":null,\"files_changed\":null,\"shortstat\":\"\"}"
    exit 0
  fi
  echo '{"pair":"not_measured","reason":"failed or passed sha is not reachable from either tree"}'; exit 0
fi
anc=no; git -C "$d" merge-base --is-ancestor "$fail_sha" "$pass_sha" 2>/dev/null && anc=yes
between="$(git -C "$d" rev-list --count "$fail_sha..$pass_sha")"
# %ci, not %cI: the images carry git 1.8.x, which predates the strict ISO placeholder (it printed the literal "%cI")
t1="$(git -C "$d" log -1 --format=%ci "$fail_sha")"
t2="$(git -C "$d" log -1 --format=%ci "$pass_sha")"
s1="$(date -d "$t1" +%s 2>/dev/null || echo null)"; s2="$(date -d "$t2" +%s 2>/dev/null || echo null)"
secs=null; [ "$s1" != null ] && [ "$s2" != null ] && secs=$(( s2 - s1 ))
authors="$(git -C "$d" log --format=%an "$fail_sha..$pass_sha" | sort -u | wc -l)"
stat="$(git -C "$d" diff --shortstat "$fail_sha" "$pass_sha" | tr -d '\n')"
files="$(git -C "$d" diff --name-only "$fail_sha" "$pass_sha" | wc -l)"
echo "{\"pair\":\"$fail_sha..$pass_sha\",\"measured\":\"same_tree\",\"failed_is_ancestor_of_passed\":\"$anc\",\"commits_between\":$between,\"failed_committed\":\"$t1\",\"passed_committed\":\"$t2\",\"seconds_between\":$secs,\"authors_between\":$authors,\"files_changed\":$files,\"shortstat\":\"$stat\"}"
