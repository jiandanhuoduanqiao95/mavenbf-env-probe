#!/usr/bin/env bash
# Synthesized tier, scale-up (Plan Jia, RQ3, step 2). Runs on a GitHub Actions runner with one image:
# up to three candidates per tree (easy B5/B6, medium B1-B4, hard two sites in two files). For each
# candidate: the forward patch is saved as fwd-<i>.patch and its inverse as inv-<i>.patch; applying
# the forward patch makes run_passed.sh fail, applying the inverse makes it pass again and leaves
# the tracked tree clean. The baseline is run first: a passed tree that does not pass makes the whole
# job inconclusive.
#
#   bash scripts/synth_scale.sh <task_id> <owner/repo> <image_tag>
#
# Nothing is deleted from the output directory except the scratch copies (before/, scratch/) and the
# transfer tarball: every candidate's patches, logs and results line leave the job as one artifact.
set -u
TASK_ID="$1"; SLUG="$2"; TAG="$3"
SCRIPTS="$(cd "$(dirname "$0")" && pwd)"
OUT="synth-$TASK_ID"
rm -rf "$OUT"; mkdir -p "$OUT/before"
OUT_ABS="$(cd "$OUT" && pwd)"

img=""
docker pull bugswarm/cached-images:$TAG >/dev/null 2>&1 && img=bugswarm/cached-images:$TAG
[ -n "$img" ] || { docker pull bugswarm/images:$TAG >/dev/null 2>&1 && img=bugswarm/images:$TAG; }
[ -n "$img" ] || { echo "PULL_FAILED tag=$TAG" > "$OUT/status.txt"; cat "$OUT/status.txt"; exit 1; }
docker run -d --privileged --name synth "$img" sleep 14400 >/dev/null

run_passed() {   # exit code of the image's passed CI script; the log goes to $1
  docker exec synth /bin/bash -lc 'bash /usr/local/bin/run_passed.sh' > "$1" 2>&1; echo $?
}
finish() { docker rm -f synth >/dev/null 2>&1 || true; }

TREE=$(docker exec synth /bin/bash -lc 'ls -d /home/*/build/passed/*/* 2>/dev/null | head -1')
printf 'task_id=%s\ntag=%s\nimage=%s\ntree=%s\n' "$TASK_ID" "$TAG" "$img" "$TREE" > "$OUT/facts.txt"
t0=$(date +%s); base=$(run_passed "$OUT/baseline.log"); echo "baseline_exit=$base baseline_seconds=$(( $(date +%s) - t0 ))" >> "$OUT/facts.txt"
dirty0=$(docker exec synth /bin/bash -lc "cd '$TREE' && git status --porcelain --untracked-files=no 2>/dev/null | wc -l")
echo "tracked_dirty_at_baseline=$dirty0" >> "$OUT/facts.txt"
if [ "$base" -ne 0 ]; then
  echo "BASELINE_NOT_GREEN exit=$base" > "$OUT/status.txt"; cat "$OUT/status.txt"; finish; exit 0
fi

# every pom.xml and up to 400 Java sources leave the image; the list is written one path per line
docker exec synth /bin/bash -lc "cd '$TREE' && find . -name pom.xml > /tmp/files.lst; find . -path '*/src/main/java/*' -name '*.java' | sort | head -400 >> /tmp/files.lst; wc -l < /tmp/files.lst; tar -cf /tmp/files.tar -T /tmp/files.lst" > "$OUT/extract.log" 2>&1
docker cp synth:/tmp/files.tar "$OUT/files.tar"
tar -C "$OUT/before" -xf "$OUT/files.tar"
echo "pom_files=$(find "$OUT/before" -name pom.xml | wc -l) java_files=$(find "$OUT/before" -name '*.java' | wc -l) listed=$(head -1 "$OUT/extract.log")" >> "$OUT/facts.txt"
if ! python3 "$SCRIPTS/select_more.py" "$OUT/before" "$OUT/cands.json" > "$OUT/select.log" 2>&1; then
  echo "SELECT_FAILED" > "$OUT/status.txt"; cat "$OUT/select.log" | cut -c1-600; finish; exit 0
fi
cat "$OUT/select.log" | cut -c1-600

# a scratch repository turns before/after into one -p1 patch
rm -rf "$OUT/scratch"; cp -a "$OUT/before" "$OUT/scratch"
git -C "$OUT/scratch" init -q; git -C "$OUT/scratch" add -A
git -C "$OUT/scratch" -c user.name=synth -c user.email=synth@localhost commit -qm before

: > "$OUT/results.jsonl"
n=$(python3 -c "import json;print(len(json.load(open('$OUT/cands.json'))))" 2>/dev/null || echo 0)
for i in $(seq 0 $((n - 1))); do
  band=$(python3 -c "import json;print(json.load(open('$OUT/cands.json'))[$i]['band'])")
  ops=$(python3 -c "import json;print(json.dumps(json.load(open('$OUT/cands.json'))[$i]['ops']))")
  files=$(python3 -c "import json;print(json.dumps(json.load(open('$OUT/cands.json'))[$i]['files']))")
  if ! python3 "$SCRIPTS/select_more.py" "$OUT/before" "$OUT/cands.json" --apply "$i" "$OUT/scratch"; then
    echo "{\"i\":$i,\"band\":\"$band\",\"ops\":$ops,\"files\":$files,\"status\":\"EDIT_FAILED\"}" >> "$OUT/results.jsonl"
    continue
  fi
  git -C "$OUT/scratch" add -A; git -C "$OUT/scratch" diff --cached --binary > "$OUT/fwd-$i.patch"
  if [ ! -s "$OUT/fwd-$i.patch" ]; then
    echo "{\"i\":$i,\"band\":\"$band\",\"ops\":$ops,\"files\":$files,\"status\":\"EMPTY_PATCH\"}" >> "$OUT/results.jsonl"
    git -C "$OUT/scratch" checkout -q -- . 2>/dev/null; git -C "$OUT/scratch" reset -q --hard >/dev/null 2>&1
    continue
  fi
  # the inverse: apply the staged forward patch backwards to the worktree (git apply -R), then diff
  # index(after) against worktree(before); the standard a/ b/ headers are kept
  git -C "$OUT/scratch" apply -R "$OUT_ABS/fwd-$i.patch"
  git -C "$OUT/scratch" diff --binary > "$OUT/inv-$i.patch"
  git -C "$OUT/scratch" checkout -q -- . 2>/dev/null; git -C "$OUT/scratch" reset -q --hard >/dev/null 2>&1
  docker cp "$OUT/fwd-$i.patch" synth:/tmp/fwd.patch
  docker cp "$OUT/inv-$i.patch" synth:/tmp/inv.patch
  fwd=$(docker exec synth /bin/bash -lc "cd '$TREE' && git apply /tmp/fwd.patch >/dev/null 2>&1; echo \$?")
  t0=$(date +%s); bexit=$(run_passed "$OUT/broken-$i.log"); bsecs=$(( $(date +%s) - t0 ))
  inv=$(docker exec synth /bin/bash -lc "cd '$TREE' && git apply /tmp/inv.patch >/dev/null 2>&1; echo \$?")
  dirty=$(docker exec synth /bin/bash -lc "cd '$TREE' && git status --porcelain --untracked-files=no 2>/dev/null | wc -l")   # build output is untracked: only tracked changes count
  t0=$(date +%s); fexit=$(run_passed "$OUT/fixed-$i.log"); fsecs=$(( $(date +%s) - t0 ))
  berr=$(grep -a -m1 -E '^\[ERROR\]' "$OUT/broken-$i.log" | cut -c1-200 | tr -d '"\\' | tr '\t\r' '  ')
  ferr=$(grep -a -m1 -E '^\[ERROR\]' "$OUT/fixed-$i.log" | cut -c1-200 | tr -d '"\\' | tr '\t\r' '  ')
  echo "{\"i\":$i,\"band\":\"$band\",\"ops\":$ops,\"files\":$files,\"patch_file\":\"fwd-$i.patch\",\"patch_bytes\":$(wc -c < "$OUT/fwd-$i.patch"),\"apply_exit\":$fwd,\"broken_exit\":$bexit,\"broken_seconds\":$bsecs,\"inverse_apply_exit\":$inv,\"dirty_after_inverse\":$dirty,\"fixed_exit\":$fexit,\"fixed_seconds\":$fsecs,\"broken_error\":\"$berr\",\"fixed_error\":\"$ferr\"}" >> "$OUT/results.jsonl"
  tail -1 "$OUT/results.jsonl" | cut -c1-300
done
echo "OK candidates=$n" > "$OUT/status.txt"
rm -f "$OUT/files.tar"                                   # transfer tarball, before/ and scratch/ are scratch copies
rm -rf "$OUT/scratch" "$OUT/before"
finish
cat "$OUT/status.txt"
