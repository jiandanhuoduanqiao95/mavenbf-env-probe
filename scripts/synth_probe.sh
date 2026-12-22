#!/usr/bin/env bash
# Synthesized tier, feasibility probe (Plan Jia, RQ3, step 1). Runs on a GitHub Actions runner with
# one image: can the breakage operators turn the build-passing source tree into a failing one, and
# does the inverse patch restore it? Nothing is written that survives the job.
#
#   bash scripts/synth_probe.sh <task_id> <owner/repo> <image_tag>
#
# Per operator one candidate (the smallest site). Each candidate: forward patch -> run_passed.sh must
# fail -> inverse patch -> run_passed.sh must pass again and the tree must be clean. The baseline is
# run first: a passed tree that does not pass makes the whole job inconclusive.
set -u
TASK_ID="$1"; SLUG="$2"; TAG="$3"
SCRIPTS="$(cd "$(dirname "$0")" && pwd)"
OUT="synth-$TASK_ID"
rm -rf "$OUT"; mkdir -p "$OUT/before"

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
python3 "$SCRIPTS/select_candidates.py" "$OUT/before" "$OUT/cands.json" > "$OUT/select.log" 2>&1 || echo "SELECT_FAILED" > "$OUT/status.txt"
cat "$OUT/select.log" | cut -c1-600

# a scratch repository turns before/after into one -p1 patch
rm -rf "$OUT/scratch"; cp -a "$OUT/before" "$OUT/scratch"
git -C "$OUT/scratch" init -q; git -C "$OUT/scratch" add -A
git -C "$OUT/scratch" -c user.name=synth -c user.email=synth@localhost commit -qm before

: > "$OUT/results.jsonl"
n=$(python3 -c "import json;print(len(json.load(open('$OUT/cands.json'))))" 2>/dev/null || echo 0)
for i in $(seq 0 $((n - 1))); do
  op=$(python3 -c "import json;print(json.load(open('$OUT/cands.json'))[$i]['op'])")
  f=$(python3 -c "import json;print(json.load(open('$OUT/cands.json'))[$i]['edits'][0]['path'])")
  python3 "$SCRIPTS/select_candidates.py" "$OUT/before" "$OUT/cands.json" --apply "$i" "$OUT/scratch" || { echo "{\"i\":$i,\"op\":\"$op\",\"status\":\"EDIT_FAILED\"}" >> "$OUT/results.jsonl"; continue; }
  git -C "$OUT/scratch" add -A; git -C "$OUT/scratch" diff --cached --binary > "$OUT/fwd.patch"
  git -C "$OUT/scratch" checkout -q -- . 2>/dev/null; git -C "$OUT/scratch" reset -q --hard >/dev/null 2>&1
  [ -s "$OUT/fwd.patch" ] || { echo "{\"i\":$i,\"op\":\"$op\",\"file\":\"$f\",\"status\":\"EMPTY_PATCH\"}" >> "$OUT/results.jsonl"; continue; }
  docker cp "$OUT/fwd.patch" synth:/tmp/fwd.patch
  fwd=$(docker exec synth /bin/bash -lc "cd '$TREE' && git apply /tmp/fwd.patch >/dev/null 2>&1; echo \$?")
  t0=$(date +%s); bexit=$(run_passed "$OUT/broken-$i.log"); bsecs=$(( $(date +%s) - t0 ))
  inv=$(docker exec synth /bin/bash -lc "cd '$TREE' && git apply -R /tmp/fwd.patch >/dev/null 2>&1; echo \$?")
  dirty=$(docker exec synth /bin/bash -lc "cd '$TREE' && git status --porcelain --untracked-files=no 2>/dev/null | wc -l")   # build output is untracked: only tracked changes count
  t0=$(date +%s); fexit=$(run_passed "$OUT/fixed-$i.log"); fsecs=$(( $(date +%s) - t0 ))
  berr=$(grep -a -m1 -E '^\[ERROR\]' "$OUT/broken-$i.log" | cut -c1-200 | tr -d '"\\')
  ferr=$(grep -a -m1 -E '^\[ERROR\]' "$OUT/fixed-$i.log" | cut -c1-200 | tr -d '"\\')
  echo "{\"i\":$i,\"op\":\"$op\",\"file\":\"$f\",\"patch_bytes\":$(wc -c < "$OUT/fwd.patch"),\"apply_exit\":$fwd,\"broken_exit\":$bexit,\"broken_seconds\":$bsecs,\"inverse_apply_exit\":$inv,\"dirty_after_inverse\":$dirty,\"fixed_exit\":$fexit,\"fixed_seconds\":$fsecs,\"broken_error\":\"$berr\",\"fixed_error\":\"$ferr\"}" >> "$OUT/results.jsonl"
  tail -1 "$OUT/results.jsonl" | cut -c1-300
done
echo "OK candidates=$n" > "$OUT/status.txt"
rm -f "$OUT/files.tar"; rm -rf "$OUT/scratch" "$OUT/before"
finish
cat "$OUT/status.txt"
