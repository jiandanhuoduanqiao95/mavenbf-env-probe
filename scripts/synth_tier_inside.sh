#!/usr/bin/env bash
# Runs inside a BugSwarm image (copied to /tmp by synth_tier_verify.sh). One subcommand per step;
# each prints the markers the runner parses. Adapted from tier_inside.sh for the synthesized tier:
# the tree is the passed source tree and the CI script is run_passed.sh. The forward (break) patch
# is applied first, then the candidate patch:
#   dryrun    apply break, then git apply --check --recount -p1 for the candidate, GNU patch fallback
#   apply M   apply the candidate in the mode the dry-run found (strict | fuzz); the break is already
#             in the tree from dryrun, tracked by /tmp/break.done
#   sanitized run run_passed.sh with every mvn call wrapped: network-bound goals dropped, tests
#             compiled but not executed (gives L1 = first mvn call, L2 = whole script)
#   strict    run run_passed.sh untouched (gives L3)
# Always started as a login shell so that the image's profile sets JAVA_HOME / PATH.
set +e

cd_tree() {
  cd /home/*/build/passed/*/* 2>/dev/null
  [ $? -eq 0 ] || { echo "APPLY_CD_FAILED=1"; exit 0; }
  echo "TREE=$PWD"
}

# The forward (break) patch is the reference from SYNTH-TASKS; git apply first, GNU patch fallback.
apply_break() {
  if [ -f /tmp/break.done ]; then
    echo "BREAK_APPLY_MODE=$(cat /tmp/break.done)"
    echo "BREAK_APPLY_EXIT=0"
    return 0
  fi
  if command -v git >/dev/null 2>&1; then
    git -c "safe.directory=*" apply --recount -p1 /tmp/break.patch 2>&1
    if [ $? -eq 0 ]; then
      echo strict > /tmp/break.done
      echo "BREAK_APPLY_MODE=strict"; echo "BREAK_APPLY_EXIT=0"; return 0
    fi
  fi
  patch -p1 --fuzz=3 --batch --forward < /tmp/break.patch 2>&1
  if [ $? -eq 0 ]; then
    echo fuzz > /tmp/break.done
    echo "BREAK_APPLY_MODE=fuzz"; echo "BREAK_APPLY_EXIT=0"; return 0
  fi
  echo "BREAK_APPLY_MODE=none"; echo "BREAK_APPLY_EXIT=1"; return 1
}

case "$1" in
  dryrun)
    cd_tree
    apply_break || { echo "APPLY_MODE=none"; echo "DRY_EXIT=1"; exit 0; }
    if command -v git >/dev/null 2>&1; then echo "GIT_PRESENT=yes"; else echo "GIT_PRESENT=no"; fi
    mode=none
    if command -v git >/dev/null 2>&1; then
      echo "--- git apply --check (strict, policy v2) ---"
      git -c "safe.directory=*" apply --check --recount -p1 /tmp/model.patch 2>&1 && mode=strict
    fi
    if [ "$mode" = none ] && command -v patch >/dev/null 2>&1; then
      echo "--- patch --dry-run --fuzz=3 (fallback, policy v2) ---"
      patch -p1 --dry-run --fuzz=3 --batch --forward < /tmp/model.patch 2>&1 && mode=fuzz
    fi
    echo "APPLY_MODE=$mode"
    echo "DRY_EXIT=$([ "$mode" != none ] && echo 0 || echo 1)"
    ;;
  apply)
    cd_tree
    apply_break || { echo "APPLY_EXIT=99"; exit 0; }
    case "$2" in
      strict) git -c "safe.directory=*" apply --recount -p1 /tmp/model.patch 2>&1; echo "APPLY_EXIT=$?";;
      fuzz)   patch -p1 --fuzz=3 --batch --forward < /tmp/model.patch 2>&1; echo "APPLY_EXIT=$?";;
      *)      echo "APPLY_MODE_IN=$2"; echo "APPLY_EXIT=99";;
    esac
    ;;
  sanitized)
    mvn() {
      echo "SANITIZED_MVN: original: $*"
      local args=() a
      for a in "$@"; do
        case "$a" in
          *coveralls*|*cobertura*|*deploy*|*:deploy*|site*|*:site*|*ghsite*|*site:deploy*)
            echo "SANITIZED_MVN: dropped goal: $a"; continue;;
        esac
        args+=("$a")
      done
      case " $* " in *" -DskipTests"*|*" -Dmaven.test.skip"*) ;; *) args+=("-DskipTests=true");; esac
      echo "SANITIZED_MVN: running: mvn ${args[*]}"
      local t0=$(date +%s)
      command mvn "${args[@]}"; local e=$?
      echo "SANITIZED_MVN: exit=$e seconds=$(( $(date +%s) - t0 )) for: ${args[*]}"
      return $e
    }
    export -f mvn
    t0=$(date +%s); bash /usr/local/bin/run_passed.sh; e=$?; echo "JOB_EXIT=$e"; echo "AFTER_SECONDS=$(( $(date +%s) - t0 ))"
    ;;
  strict)
    t0=$(date +%s); bash /usr/local/bin/run_passed.sh; e=$?; echo "EXIT=$e"; echo "AFTER_SECONDS=$(( $(date +%s) - t0 ))"
    ;;
  *)
    echo "unknown subcommand: $1"; exit 2
    ;;
esac
