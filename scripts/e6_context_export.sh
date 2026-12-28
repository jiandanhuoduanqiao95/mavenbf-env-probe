#!/usr/bin/env bash
# E6 renamed-context export (Plan Jia, contamination probe E6). Runs on a GitHub Actions runner
# with one image: starts the image, cd's to the failing source tree, applies the renaming patch,
# runs the image's run_failed.sh, checks that the build still fails with the expected goal /
# file / error text, and copies out the same context layout as context-export.yml from the
# RENAMED tree. Nothing here calls a model.
#
#   bash scripts/e6_context_export.sh <task_id> <owner/repo> <image_tag> <rename-patch> \
#        <expect-goal-regex> <expect-file> <expect-error>
#
# Artifact layout matches synth_context_export.sh: out/context-<task_id>/..., export.log,
# failed.log and facts.txt at the artifact root. Nothing is trimmed: failed.log is the whole log.
set -u
TASK_ID="$1"; SLUG="$2"; TAG="$3"; RENAME="$4"
EXPECT_GOAL="$5"; EXPECT_FILE="$6"; EXPECT_ERROR="$7"
SCRIPTS="$(cd "$(dirname "$0")" && pwd)"
WORK="work-$TASK_ID"
rm -rf "$WORK"; mkdir -p "$WORK" "out/context-$TASK_ID"
rm -f failed.log facts.txt export.log

img=""
docker pull bugswarm/cached-images:$TAG >/dev/null 2>&1 && img=bugswarm/cached-images:$TAG
[ -n "$img" ] || { docker pull bugswarm/images:$TAG >/dev/null 2>&1 && img=bugswarm/images:$TAG; }
if [ -z "$img" ]; then
  printf 'task_id=%s\ntag=%s\nstatus=PULL_FAILED\n' "$TASK_ID" "$TAG" > facts.txt
  echo "PULL_FAILED tag=$TAG"; exit 1
fi
docker rm -f e6x >/dev/null 2>&1 || true
docker run -d --privileged --name e6x "$img" sleep 3600 >/dev/null
finish() { docker rm -f e6x >/dev/null 2>&1 || true; }

TREE=$(docker exec e6x /bin/bash -lc 'ls -d /home/*/build/failed/*/* 2>/dev/null | head -1')
if [ -z "$TREE" ]; then
  TREE=$(docker exec e6x /bin/bash -lc 'ls -d /home/*/build/*/* 2>/dev/null | head -1')
fi
if [ -z "$TREE" ]; then
  printf 'task_id=%s\ntag=%s\nimage=%s\nstatus=TREE_NOT_FOUND\n' "$TASK_ID" "$TAG" "$img" > facts.txt
  echo "TREE_NOT_FOUND tag=$TAG"; finish; exit 1
fi

# apply the renaming patch: git apply --check --recount first, GNU patch fuzz fallback
docker cp "$RENAME" e6x:/tmp/rename.patch >/dev/null
printf '%s\n' "$TREE" > "$WORK/tree.txt"
docker exec e6x /bin/bash -lc "cd '$TREE' && git -c safe.directory=* apply --recount -p1 /tmp/rename.patch" > "$WORK/rename-apply.log" 2>&1
rename_exit=$?; rename_mode=strict
if [ "$rename_exit" -ne 0 ]; then
  docker exec e6x /bin/bash -lc "cd '$TREE' && patch -p1 --fuzz=3 --batch --forward < /tmp/rename.patch" >> "$WORK/rename-apply.log" 2>&1
  rename_exit=$?; rename_mode=fuzz
fi
if [ "$rename_exit" -ne 0 ]; then
  {
    echo "task_id=$TASK_ID"
    echo "tag=$TAG"
    echo "repo=$SLUG"
    echo "image=$img"
    echo "tree=$TREE"
    echo "rename_apply_mode=$rename_mode"
    echo "rename_apply_exit=$rename_exit"
    echo "status=RENAME_APPLY_FAILED"
    echo "== rename-apply.log"
    cat "$WORK/rename-apply.log"
  } > facts.txt
  echo "RENAME_APPLY_FAILED mode=$rename_mode exit=$rename_exit"
  finish; exit 1
fi

# the failing build after renaming: the image's own run_failed.sh
t0=$(date +%s); docker exec e6x /bin/bash -lc 'bash /usr/local/bin/run_failed.sh' > failed.log 2>&1
failed_exit=$?; failed_seconds=$(( $(date +%s) - t0 ))

# check that the failure is the same kind: goal, file in an error line, error phrase
check_goal=skip; [ -n "$EXPECT_GOAL" ] && { grep -Eq -- "$EXPECT_GOAL" failed.log && check_goal=ok || check_goal=miss; }
check_file=skip; [ -n "$EXPECT_FILE" ] && { grep -Fq -- "$EXPECT_FILE" failed.log && check_file=ok || check_file=miss; }
check_error=skip; [ -n "$EXPECT_ERROR" ] && { grep -Fq -- "$EXPECT_ERROR" failed.log && check_error=ok || check_error=miss; }
status=OK
if [ "$failed_exit" -eq 0 ]; then status=BUILD_PASSED_UNEXPECTED; fi
if [ "$status" = "OK" ] && { [ "$check_goal" = "miss" ] || [ "$check_file" = "miss" ] || [ "$check_error" = "miss" ]; }; then
  status=EXPECTATION_MISMATCH
fi
error_line=$(grep -m1 -E '^\[ERROR\]' failed.log | head -c 1200)

docker exec e6x /bin/bash -lc 'cat /usr/local/bin/run_failed.sh' > "$WORK/run_failed.sh" 2>&1
docker exec e6x /bin/bash -lc "cd '$TREE' && git -c safe.directory=* log -1 --format='%H %cI %s' 2>/dev/null | head -2" > "$WORK/head.txt" 2>&1
{
  echo "task_id=$TASK_ID"
  echo "tag=$TAG"
  echo "repo=$SLUG"
  echo "image=$img"
  echo "tree=$TREE"
  echo "rename_apply_mode=$rename_mode"
  echo "rename_apply_exit=$rename_exit"
  echo "failed_exit=$failed_exit"
  echo "failed_seconds=$failed_seconds"
  echo "expect_goal=$EXPECT_GOAL"
  echo "expect_file=$EXPECT_FILE"
  echo "expect_error=$EXPECT_ERROR"
  echo "check_goal=$check_goal"
  echo "check_file=$check_file"
  echo "check_error=$check_error"
  echo "status=$status"
  echo "error_line=$error_line"
  echo "head=$(head -1 "$WORK/head.txt")"
  echo "== run_failed.sh"
  cat "$WORK/run_failed.sh"
} > facts.txt

# the files named in the errors: same rules as context_builder.trim_log
python3 - "$SLUG" failed.log > "$WORK/wanted.txt" <<'PY'
import re, sys
ANSI = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
ERROR_LINE = re.compile(r"^\[(?:ERROR|FATAL)\]\s?(.*)$")
ABS_PATH = re.compile(r"(?<![\w.])(/[\w.\-+@]+(?:/[\w.\-+@]+)+\.[A-Za-z]{1,5})")
TREE = re.compile(r"^.*?/build/(?:failed|passed)/[^/]+/[^/]+/(.+)$|^.*?/build/[^/]+/[^/]+/(.+)$")

def to_rel(abs_path, repo):
    marker = "/" + repo.lower() + "/"
    i = abs_path.lower().find(marker)
    if i >= 0:
        return abs_path[i + len(marker):]
    m = TREE.match(abs_path)
    return (m.group(1) or m.group(2)) if m else None

def blocks(lines):
    out, cur = [], None
    for line in lines:
        if ERROR_LINE.match(line):
            if cur:
                out.append(cur)
            cur = [line]
        elif cur is not None:
            if line.startswith("["):
                out.append(cur)
                cur = None
            else:
                cur.append(line)
    if cur:
        out.append(cur)
    return out

repo, log_path = sys.argv[1], sys.argv[2]
text = open(log_path, encoding="utf-8", errors="replace").read()
lines = ANSI.sub("", text.replace("\r\n", "\n").replace("\r", "\n")).split("\n")
files = []
for block in blocks(lines):
    for match in ABS_PATH.finditer(" ".join(block)):
        rel = to_rel(match.group(1), repo)
        if rel and rel not in files:
            files.append(rel)
for rel in files:
    print(rel)
PY

# same copy-out step as context-export.yml, on the renamed failing tree
WANTED=$(cat "$WORK/wanted.txt")
docker exec -e WANTED="$WANTED" -e TREE="$TREE" e6x /bin/bash -lc '
  set +e
  cd "$TREE" 2>/dev/null
  if [ $? -ne 0 ]; then echo "TREE_NOT_FOUND"; exit 3; fi
  echo "TREE=$PWD"
  find . -type f -not -path "./.git/*" -not -path "*/target/*" | sort | head -20000 > /tmp/tree.txt
  echo "TREE_FILES=$(wc -l < /tmp/tree.txt)"
  printf "%s\n" "$WANTED" | sed "/^$/d" > /tmp/wanted.txt
  : > /tmp/found.txt; : > /tmp/missing.txt
  while IFS= read -r f; do
    if [ -f "$f" ]; then printf "%s\n" "$f" >> /tmp/found.txt; else printf "%s\n" "$f" >> /tmp/missing.txt; fi
  done < /tmp/wanted.txt
  echo "WANTED=$(wc -l < /tmp/wanted.txt) FOUND=$(wc -l < /tmp/found.txt) MISSING=$(wc -l < /tmp/missing.txt)"
  find . -name pom.xml -not -path "./.git/*" -not -path "*/target/*" 2>/dev/null | head -200 | sed "s#^\./##" >> /tmp/found.txt
  sed "s#^\./##" /tmp/found.txt | xargs -r -n 1 dirname 2>/dev/null | sort -u > /tmp/dirs.txt
  while IFS= read -r d; do
    find "$d" -maxdepth 1 -type f -size -400k \( -name "*.java" -o -name "*.xml" -o -name "*.properties" -o -name "*.kt" -o -name "*.scala" -o -name "*.groovy" -o -name "*.yaml" -o -name "*.yml" -o -name "*.txt" -o -name "*.md" -o -name "*.json" -o -name "*.gradle" \) 2>/dev/null | sed "s#^\./##" | head -60
  done < /tmp/dirs.txt >> /tmp/found.txt
  sed "s#^\./##" /tmp/found.txt | sort -u > /tmp/list.txt
  echo "LIST_FILES=$(wc -l < /tmp/list.txt)"
  tar -cf /tmp/files.tar --ignore-failed-read -T /tmp/list.txt
  echo "TAR_EXIT=$? IN_TAR=$(tar -tf /tmp/files.tar | wc -l)"
  echo "--- error files not in the image tree ---"; cat /tmp/missing.txt
  echo "--- git state of the tree ---"
  if command -v git >/dev/null 2>&1 && [ -d .git ]; then
    git -c "safe.directory=*" log -1 --format="HEAD=%H %cI %s" 2>&1 | head -2
    echo "DIRTY_ENTRIES=$(git -c "safe.directory=*" status --porcelain 2>/dev/null | wc -l)"
  else
    echo "NO_GIT_OR_NO_DOT_GIT"
  fi
' > export.log 2>&1
cat export.log
docker cp e6x:/tmp/files.tar "out/context-$TASK_ID/files.tar" 2>/dev/null
if [ -f "out/context-$TASK_ID/files.tar" ]; then
  ( cd "out/context-$TASK_ID" && tar -xf files.tar && rm -f files.tar )
fi
docker cp e6x:/tmp/tree.txt "out/context-$TASK_ID/tree.txt" 2>/dev/null || true
echo "COPIED_FILES=$(find "out/context-$TASK_ID" -type f -not -name tree.txt | wc -l) COPIED_BYTES=$(du -sk "out/context-$TASK_ID" | cut -f1)KB" | tee -a export.log
finish
cat facts.txt | head -20
