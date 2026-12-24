#!/usr/bin/env bash
# Three criteria for one candidate patch on one synthesized task, one job (Plan Jia, RQ3).
# Adapted from tier_verify.sh: the image starts on its passed tree, the forward (break) patch is
# applied first, then the candidate patch, and all three criteria run on run_passed.sh:
#   L1  the first Maven call of the CI script passes
#   L2  the whole CI script passes with tests compiled but not executed and network-bound goals dropped
#   L3  the whole CI script passes untouched (tests included)
# Two containers, because the sanitized run already compiles and installs: stage A (sanitized) is
# removed before stage B (strict) starts from the pristine image, re-applies the break and candidate
# patches and runs strictly. No merge step: run_passed.sh copies passed_settings.xml into place and
# the images' passed repository is already the one it uses (synth_scale.sh measured the baseline
# green without a merge). Nothing here calls a model.
#
#   bash scripts/synth_tier_verify.sh <image_tag> <synth_id> <label> <break-patch> <candidate-patch> <out-dir>
#
# Writes result.txt (key=value lines) and the logs into <out-dir>.
set -u
TAG="$1"; SYNTH_ID="$2"; LABEL="$3"; BREAK="$4"; PATCH="$5"; OUT="$6"
SCRIPTS="$(cd "$(dirname "$0")" && pwd)"
rm -rf "$OUT"; mkdir -p "$OUT"
last() { grep -a -oE "$1" "$2" 2>/dev/null | tail -1 | cut -d= -f2; }
first() { grep -a -oE "$1" "$2" 2>/dev/null | head -1 | cut -d= -f2; }

img=""
docker pull bugswarm/cached-images:$TAG >/dev/null 2>&1 && img=bugswarm/cached-images:$TAG
[ -n "$img" ] || { docker pull bugswarm/images:$TAG >/dev/null 2>&1 && img=bugswarm/images:$TAG; }
if [ -z "$img" ]; then
  printf 'label=%s\nsynth_id=%s\ntag=%s\nstatus=PULL_FAILED\nbreak_apply_exit_san=none\nbreak_apply_exit_strict=none\napply_exit_san=none\napply_exit_strict=none\nl1_exit=none\nl2_exit=none\nl3_exit=none\n' \
    "$LABEL" "$SYNTH_ID" "$TAG" > "$OUT/result.txt"
  cat "$OUT/result.txt"; exit 1
fi
echo "IMAGE=$img" > "$OUT/result.txt"

start_stage() {   # $1 = container name
  docker rm -f "$1" >/dev/null 2>&1 || true
  docker run -d --privileged --name "$1" "$img" sleep 7200 >/dev/null
  docker cp "$BREAK" "$1:/tmp/break.patch"
  docker cp "$PATCH" "$1:/tmp/model.patch"
  docker cp "$SCRIPTS/synth_tier_inside.sh" "$1:/tmp/tier_inside.sh"
}
inside() { docker exec "$1" /bin/bash -l /tmp/tier_inside.sh "${@:2}"; }
prep_stage() {    # $1 = container name; echoes the apply exit or "none"; log of the dry-run in $2
  local dry mode bexit bmode ap
  dry=$(inside "$1" dryrun 2>&1); printf '%s\n' "$dry" > "$2"
  bmode=$(printf '%s\n' "$dry" | grep -a -oE '^BREAK_APPLY_MODE=[a-z]+' | tail -1 | cut -d= -f2)
  bexit=$(printf '%s\n' "$dry" | grep -a -oE '^BREAK_APPLY_EXIT=-?[0-9]+' | tail -1 | cut -d= -f2)
  mode=$(printf '%s\n' "$dry" | grep -a -oE '^APPLY_MODE=[a-z]+' | tail -1 | cut -d= -f2)
  echo "break_apply_mode_$3=${bmode:-none}" >> "$OUT/result.txt"
  echo "break_apply_exit_$3=${bexit:-none}" >> "$OUT/result.txt"
  echo "apply_mode_$3=${mode:-none}" >> "$OUT/result.txt"
  if [ "${bexit:-1}" != "0" ] || [ "$(printf '%s\n' "$dry" | grep -a -oE '^DRY_EXIT=-?[0-9]+' | tail -1 | cut -d= -f2)" != "0" ]; then echo none; return; fi
  ap=$(inside "$1" apply "$mode" 2>&1); printf '%s\n' "$ap" > "$OUT/apply-$3.log"
  echo "apply_exit_$3=$(printf '%s\n' "$ap" | grep -a -oE 'APPLY_EXIT=-?[0-9]+' | tail -1 | cut -d= -f2)" >> "$OUT/result.txt"
  printf '%s\n' "$ap" | grep -a -oE 'APPLY_EXIT=-?[0-9]+' | tail -1 | cut -d= -f2
}

# ---- stage A: sanitized run -> L1, L2
start_stage tiera
apA=$(prep_stage tiera "$OUT/dry-run-san.log" san)
l1=none; l2=none
if [ "$apA" = "0" ]; then
  t0=$(date +%s); inside tiera sanitized > "$OUT/san.log" 2>&1; echo "san_seconds=$(( $(date +%s) - t0 ))" >> "$OUT/result.txt"
  l1=$(first 'SANITIZED_MVN: exit=-?[0-9]+' "$OUT/san.log"); l2=$(last 'JOB_EXIT=-?[0-9]+' "$OUT/san.log")
fi
docker rm -f tiera >/dev/null 2>&1 || true

# ---- stage B: strict run from the pristine image -> L3
l3=none
if [ "$apA" = "0" ]; then
  start_stage tierb
  apB=$(prep_stage tierb "$OUT/dry-run-strict.log" strict)
  if [ "$apB" = "0" ]; then
    t0=$(date +%s); inside tierb strict > "$OUT/strict.log" 2>&1; echo "strict_seconds=$(( $(date +%s) - t0 ))" >> "$OUT/result.txt"
    l3=$(last 'EXIT=-?[0-9]+' "$OUT/strict.log")
  fi
  docker rm -f tierb >/dev/null 2>&1 || true
fi
{
  echo "label=$LABEL"; echo "synth_id=$SYNTH_ID"; echo "tag=$TAG"
  echo "break_sha256=$(sha256sum "$BREAK" | cut -c1-16)"
  echo "patch_sha256=$(sha256sum "$PATCH" | cut -c1-16)"
  echo "l1_exit=${l1:-none}"; echo "l2_exit=${l2:-none}"; echo "l3_exit=${l3:-none}"
  echo "strict_build_result=$(grep -a -oE 'BUILD (SUCCESS|FAILURE)' "$OUT/strict.log" 2>/dev/null | tail -1)"
  echo "strict_downloading=$(grep -a -c 'Downloading:' "$OUT/strict.log" 2>/dev/null)"
  echo "san_downloading=$(grep -a -c 'Downloading:' "$OUT/san.log" 2>/dev/null)"
  echo "san_mvn_calls=$(grep -a -c 'SANITIZED_MVN: running' "$OUT/san.log" 2>/dev/null)"
  echo "san_dropped_goals=$(grep -a -c 'SANITIZED_MVN: dropped goal' "$OUT/san.log" 2>/dev/null)"
  echo "status=OK"
} >> "$OUT/result.txt"
for f in "$OUT"/*.log; do [ -f "$f" ] && [ "$(wc -c < "$f")" -gt 300000 ] && { tail -c 200000 "$f" > "$f.tail"; mv "$f.tail" "$f"; }; done
cat "$OUT/result.txt"
