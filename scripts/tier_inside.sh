#!/usr/bin/env bash
# Runs inside a BugSwarm image (copied to /tmp by tier_verify.sh). One subcommand per step; each
# prints the markers the runner parses. Logic copied from patch-verify-batch.yml (policy v2):
#   dryrun    git apply --check --recount -p1 first, GNU patch --dry-run --fuzz=3 as the fallback
#   apply M   apply in the mode the dry-run found (strict | fuzz)
#   merge     copy the passed dependency repository into the failed one (no-op for one shared repo)
#   sanitized run the CI script with every mvn call wrapped: network-bound goals dropped, tests
#             compiled but not executed (gives L1 = first mvn call, L2 = whole script)
#   strict    run the CI script untouched (gives L3)
# Always started as a login shell so that the image's profile sets JAVA_HOME / PATH.
set +e

cd_tree() {
  cd /home/*/build/failed/*/* 2>/dev/null || cd /home/*/build/*/* 2>/dev/null
  [ $? -eq 0 ] || { echo "APPLY_CD_FAILED=1"; exit 0; }
  echo "TREE=$PWD"
}

case "$1" in
  dryrun)
    cd_tree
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
    case "$2" in
      strict) git -c "safe.directory=*" apply --recount -p1 /tmp/model.patch 2>&1; echo "APPLY_EXIT=$?";;
      fuzz)   patch -p1 --fuzz=3 --batch --forward < /tmp/model.patch 2>&1; echo "APPLY_EXIT=$?";;
      *)      echo "APPLY_MODE_IN=$2"; echo "APPLY_EXIT=99";;
    esac
    ;;
  merge)
    SRC=$(ls -d /home/*/.m2/passed 2>/dev/null | head -1)
    DST=$(ls -d /home/*/.m2/failed 2>/dev/null | head -1)
    if [ -z "$SRC" ] || [ -z "$DST" ]; then
      echo "REPO_DIRS_NOT_FOUND passed=[$SRC] failed=[$DST] (single shared repository: nothing to merge)"
      exit 0
    fi
    echo "SRC=$SRC"; echo "DST=$DST"
    du -sh "$SRC" "$DST"
    cp -an "$SRC/." "$DST/"
    echo "CP_EXIT=$?"
    ;;
  sanitized)
    mvn() {
      echo "SANITIZED_MVN: original: $*"
      local args=() a
      for a in "$@"; do
        case "$a" in
          *coveralls*|*cobertura*|deploy*|*:deploy*|site*|*:site*|*ghsite*|*site:deploy*)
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
    t0=$(date +%s); bash /usr/local/bin/run_failed.sh; e=$?; echo "JOB_EXIT=$e"; echo "AFTER_SECONDS=$(( $(date +%s) - t0 ))"
    ;;
  strict)
    t0=$(date +%s); bash /usr/local/bin/run_failed.sh; e=$?; echo "EXIT=$e"; echo "AFTER_SECONDS=$(( $(date +%s) - t0 ))"
    ;;
  *)
    echo "unknown subcommand: $1"; exit 2
    ;;
esac
