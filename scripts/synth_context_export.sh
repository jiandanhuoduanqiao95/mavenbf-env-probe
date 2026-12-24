#!/usr/bin/env bash
# Synthesized tier context export (Plan Jia, RQ3). Runs on a GitHub Actions runner with one image:
# starts the image, cd's to the passed source tree, applies the forward (break) patch, runs the
# image's run_passed.sh and copies out what the model must see. It is the context-export.yml export
# with the failed tree replaced by the synthesized one: the break patch is applied in the job, the
# build is run_passed.sh and the complete failing log leaves as failed.log.
#
#   bash scripts/synth_context_export.sh <synth_id> <owner/repo> <image_tag> <break-patch>
#
# Artifact layout matches context-export.yml (out/context-<synth_id>/..., export.log) plus
# failed.log and facts.txt at the artifact root. Nothing is trimmed: failed.log is the whole log.
set -u
SYNTH_ID="$1"; SLUG="$2"; TAG="$3"; BREAK="$4"
SCRIPTS="$(cd "$(dirname "$0")" && pwd)"
WORK="work-$SYNTH_ID"
rm -rf "$WORK"; mkdir -p "$WORK" "out/context-$SYNTH_ID"
rm -f failed.log facts.txt export.log

img=""
docker pull bugswarm/cached-images:$TAG >/dev/null 2>&1 && img=bugswarm/cached-images:$TAG
[ -n "$img" ] || { docker pull bugswarm/images:$TAG >/dev/null 2>&1 && img=bugswarm/images:$TAG; }
if [ -z "$img" ]; then
  printf 'task_id=%s\ntag=%s\nstatus=PULL_FAILED\n' "$SYNTH_ID" "$TAG" > facts.txt
  echo "PULL_FAILED tag=$TAG"; exit 1
fi
docker rm -f xport >/dev/null 2>&1 || true
docker run -d --privileged --name xport "$img" sleep 3600 >/dev/null
finish() { docker rm -f xport >/dev/null 2>&1 || true; }

TREE=$(docker exec xport /bin/bash -lc 'ls -d /home/*/build/passed/*/* 2>/dev/null | head -1')
if [ -z "$TREE" ]; then
  printf 'task_id=%s\ntag=%s\nimage=%s\nstatus=TREE_NOT_FOUND\n' "$SYNTH_ID" "$TAG" "$img" > facts.txt
  echo "TREE_NOT_FOUND tag=$TAG"; finish; exit 1
fi

# the break patch is the forward patch from SYNTH-TASKS; git apply first, GNU patch as fallback
docker cp "$BREAK" xport:/tmp/break.patch >/dev/null
docker exec xport /bin/bash -lc "cd '$TREE' && git -c safe.directory=* apply --recount -p1 /tmp/break.patch" > "$WORK/break-apply.log" 2>&1
break_exit=$?; break_mode=strict
if [ "$break_exit" -ne 0 ]; then
  docker exec xport /bin/bash -lc "cd '$TREE' && patch -p1 --fuzz=3 --batch --forward < /tmp/break.patch" >> "$WORK/break-apply.log" 2>&1
  break_exit=$?; break_mode=fuzz
fi
if [ "$break_exit" -ne 0 ]; then
  printf 'task_id=%s\ntag=%s\nimage=%s\ntree=%s\nbreak_apply_mode=%s\nbreak_apply_exit=%s\nstatus=BREAK_APPLY_FAILED\n' \
    "$SYNTH_ID" "$TAG" "$img" "$TREE" "$break_mode" "$break_exit" > facts.txt
  echo "BREAK_APPLY_FAILED exit=$break_exit"; finish; exit 1
fi

# the failing build: the image's own passed CI script on the synthesized (broken) tree
t0=$(date +%s); docker exec xport /bin/bash -lc 'bash /usr/local/bin/run_passed.sh' > failed.log 2>&1
broken_exit=$?; broken_seconds=$(( $(date +%s) - t0 ))

# facts for the task table: versions from mvn -v, the passed CI script, and the tree's HEAD
docker exec xport /bin/bash -lc '(mvn -v 2>&1 | head -6); (java -version 2>&1 | head -3)' > "$WORK/versions.txt" 2>&1
docker exec xport /bin/bash -lc 'cat /usr/local/bin/run_passed.sh' > "$WORK/run_passed.sh" 2>&1
head_sha=$(docker exec xport /bin/bash -lc "cd '$TREE' && git -c safe.directory=* rev-parse HEAD 2>/dev/null | head -1")
{
  echo "task_id=$SYNTH_ID"
  echo "tag=$TAG"
  echo "repo=$SLUG"
  echo "image=$img"
  echo "tree=$TREE"
  echo "break_apply_mode=$break_mode"
  echo "break_apply_exit=$break_exit"
  echo "broken_exit=$broken_exit"
  echo "broken_seconds=$broken_seconds"
  echo "head=$head_sha"
  echo "== versions"
  cat "$WORK/versions.txt"
  echo "== run_passed.sh"
  cat "$WORK/run_passed.sh"
} > facts.txt

# the files named in the errors: same rules as context_builder.trim_log (the manifest of the real
# context export is built by that function); here the log was produced inside this job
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

# same copy-out step as context-export.yml, on the passed tree
WANTED=$(cat "$WORK/wanted.txt")
docker exec -e WANTED="$WANTED" -e TREE="$TREE" xport /bin/bash -lc '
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
    git -c "safe.directory=*" log -1 --format="HEAD=%H %ci %s" 2>&1 | head -2
    echo "DIRTY_ENTRIES=$(git -c "safe.directory=*" status --porcelain 2>/dev/null | wc -l)"
  else
    echo "NO_GIT_OR_NO_DOT_GIT"
  fi
' > export.log 2>&1
cat export.log
docker cp xport:/tmp/files.tar "out/context-$SYNTH_ID/files.tar" 2>/dev/null
if [ -f "out/context-$SYNTH_ID/files.tar" ]; then
  ( cd "out/context-$SYNTH_ID" && tar -xf files.tar && rm -f files.tar )
fi
docker cp xport:/tmp/tree.txt "out/context-$SYNTH_ID/tree.txt" 2>/dev/null || true
echo "COPIED_FILES=$(find "out/context-$SYNTH_ID" -type f -not -name tree.txt | wc -l) COPIED_BYTES=$(du -sk "out/context-$SYNTH_ID" | cut -f1)KB" | tee -a export.log
finish
cat facts.txt | head -10
