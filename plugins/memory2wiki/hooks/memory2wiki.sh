#!/usr/bin/env bash
# memory2wiki: keep Claude Code's memory folder for a project as the folder memory/ of the project's wiki repository.
# usage: memory2wiki.sh start|stop   (Claude Code hook JSON on stdin)
#
# The wiki is cloned into Claude Code's folder for the project (the parent of memory/), with only memory/ checked
# out and everything else in that folder ignored. Every git command on that clone names its .git explicitly, so it
# never acts on another repository. Written for bash 3.2 and later.
set -u

mode=${1:-}
case $mode in start|stop) ;; *) exit 0 ;; esac
T=${MEMORY2WIKI_TIMEOUT:-15}                         # seconds allowed for each network call (the first clone: 4x)
case $T in ''|*[!0-9]*|0) T=15 ;; esac

# --- never prompt, never hang, never pick up another repository from the environment --------------------------
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_COMMON_DIR \
      GIT_NAMESPACE GIT_PREFIX
export GIT_TERMINAL_PROMPT=0 GIT_ASKPASS= SSH_ASKPASS= GCM_INTERACTIVE=never GIT_EDITOR=true GIT_MERGE_AUTOEDIT=no \
       GIT_HTTP_LOW_SPEED_LIMIT=1000 GIT_HTTP_LOW_SPEED_TIME=10
net_ready=
net() { # before the first network call: ssh in batch mode (no password or passphrase prompt), with time limits
  [ -z "$net_ready" ] || return 0; net_ready=1
  [ -z "${GIT_SSH:-}" ] || return 0
  local c=${GIT_SSH_COMMAND:-$(git config --get core.sshCommand 2>/dev/null)}
  export GIT_SSH_COMMAND="${c:-ssh} -o BatchMode=yes -o ConnectTimeout=$T -o ServerAliveInterval=5 -o ServerAliveCountMax=2"
}

limit() { # <seconds> <command...>: run it with a time limit (exit 124 when the time is up)
  local s=$1; shift
  if command -v timeout >/dev/null 2>&1; then timeout -k 3 "$s" "$@"; return; fi
  "$@" & local p=$!
  ( sleep "$s"; kill -TERM "$p"; sleep 3; kill -KILL "$p" ) >/dev/null 2>&1 & local k=$!
  wait "$p"; local rc=$?
  kill "$k" 2>/dev/null; wait "$k" 2>/dev/null
  [ $rc -eq 143 ] && rc=124
  return $rc
}

input=$(cat)
json_field() { # <key>: a top-level string field of the hook input, with JSON escapes decoded
  if command -v jq >/dev/null 2>&1; then
    printf '%s' "$input" | jq -r --arg k "$1" '.[$k] | strings' 2>/dev/null
  elif command -v python3 >/dev/null 2>&1; then
    printf '%s' "$input" | python3 -I -c 'import json, sys
v = json.load(sys.stdin).get(sys.argv[1])
if isinstance(v, str): sys.stdout.write(v)' "$1" 2>/dev/null
  else # last resort: only "\/" is decoded; any other escape leaves a backslash, and such a path is refused below
    local re='"'"$1"'"[[:space:]]*:[[:space:]]*"(([^"\\]|\\.)*)"'
    printf '%s' "$input" | sed -n -E "s/.*$re.*/\\1/p" | head -n 1 | sed 's#\\/#/#g'
  fi
}
abs_path() { # <path>: an absolute POSIX path with no backslash or line break (a Windows path is refused)
  case $1 in /*) ;; *) return 1 ;; esac
  case $1 in *\\*|*$'\n'*|*$'\r'*) return 1 ;; esac
}

# --- the memory folder: must be <claude config dir>/projects/<name>/memory, from an absolute transcript path ----
transcript=$(json_field transcript_path)
abs_path "$transcript" || exit 0
case $transcript in *.jsonl) ;; *) exit 0 ;; esac
tdir=${transcript%/*}; name=${tdir##*/}; up=${tdir%/*}
case $name in ''|.|..) exit 0 ;; esac
[ -n "$up" ] || exit 0
pdir=$(cd "$up" 2>/dev/null && pwd -P) || exit 0
[ "${pdir##*/}" = projects ] || exit 0
cfg=; [ -z "${CLAUDE_CONFIG_DIR:-}" ] || cfg=$(cd "$CLAUDE_CONFIG_DIR" 2>/dev/null && pwd -P)
cdir=${pdir%/*}
[ "${cdir##*/}" = .claude ] || { [ -n "$cfg" ] && [ "$cdir" = "$cfg" ]; } || exit 0
proj="$pdir/$name"; mem="$proj/memory"
[ ! -L "$proj" ] && [ ! -L "$mem" ] && [ ! -L "$proj/.git" ] || exit 0

# --- the code checkout: its origin names the wiki; the memory folder must lie outside it ------------------------
code=${CLAUDE_PROJECT_DIR:-}; [ -n "$code" ] || code=$(json_field cwd)
abs_path "$code" || exit 0
code_top= common=
{ read -r code_top; read -r common; } <<EOF
$(git -C "$code" rev-parse --path-format=absolute --show-toplevel --git-common-dir 2>/dev/null)
EOF
[ -n "$code_top" ] && [ -n "$common" ] || exit 0
code_top=$(cd "$code_top" 2>/dev/null && pwd -P) || exit 0
main_top=$code_top
case $common in */.git) main_top=$(cd "${common%/.git}" 2>/dev/null && pwd -P) || exit 0 ;; esac
slug_of() { # <path>: Claude Code's folder name for it; fails where Claude Code would hash it, or for non-ASCII paths
  ( LC_ALL=C
    case $1 in *[!\ -~]*) exit 1 ;; esac
    s=${1//[^A-Za-z0-9]/-}; [ ${#s} -le 200 ] || exit 1
    printf '%s\n' "$s" )
}
# Claude Code keeps one memory folder per repository: a session in a worktree or a subfolder uses the main
# checkout's folder, while its transcript goes to a folder of its own.
if [ "$(cd "$code" 2>/dev/null && pwd -P)" != "$main_top" ]; then
  [ -z "${CLAUDE_CODE_PROJECT_DIR_NAME:-}" ] && slug=$(slug_of "$main_top") || exit 0
  proj="$pdir/$slug"; mem="$proj/memory"
  [ ! -L "$proj" ] && [ ! -L "$mem" ] && [ ! -L "$proj/.git" ] || exit 0
fi
case "$proj/" in "$code_top"/*|"$main_top"/*) exit 0 ;; esac
case "$code_top/" in "$proj"/*) exit 0 ;; esac
case "$main_top/" in "$proj"/*) exit 0 ;; esac
origin=$(git -C "$code_top" config --get remote.origin.url 2>/dev/null) || exit 0
origin=${origin%/}
wiki_url="${origin%.git}.wiki.git"

G=(-C "$proj" --git-dir="$proj/.git" --work-tree="$proj" -c core.quotePath=false)
wg() { git "${G[@]}" "$@"; }
notes="$proj/.git/memory2wiki-notes"
note() { [ -d "$proj/.git" ] && printf '%s\n' "$1" >> "$notes"; }
say() { printf '%s\n' "$1"; }

parse_url() { # <url>: sets U_KIND (http|ssh|local|other), U_SCHEME, U_HOST (with port), U_NAME (no port), U_PATH
  local u=$1 r
  U_KIND=other U_SCHEME= U_HOST= U_NAME= U_PATH=
  case $u in
    http://*|https://*|ssh://*|git://*|git+ssh://*|ssh+git://*|file://*)
      U_SCHEME=${u%%://*}; r=${u#*://}
      case $U_SCHEME in file) U_KIND=local U_PATH=$r; return ;; http|https) U_KIND=http ;; *) U_KIND=ssh ;; esac
      U_HOST=${r%%/*}; U_PATH=${r#*/}; [ "$U_PATH" != "$r" ] || { U_KIND=other; return; }
      U_HOST=${U_HOST##*@} ;;
    /*|./*|../*) U_KIND=local U_PATH=$u; return ;;
    *:*)
      U_HOST=${u%%:*}; U_PATH=${u#*:}
      case $U_HOST in */*) U_KIND=local U_PATH=$u; return ;; esac
      U_KIND=ssh U_HOST=${U_HOST##*@} U_PATH=${U_PATH#/} ;;
    *) U_KIND=local U_PATH=$u; return ;;
  esac
  U_NAME=$U_HOST; local port=${U_HOST##*:}
  case $port in "$U_HOST"|''|*[!0-9]*) ;; *) U_NAME=${U_HOST%:*} ;; esac
}
repo_id() { # <url>: host/path without credentials, port or .git; for display and comparison
  parse_url "$1"
  case $U_KIND in
    local) printf '%s\n' "${U_PATH%.git}" ;;
    other) printf '%s\n' "${1%%://*}" ;;
    *) local p=${U_PATH%/}; printf '%s/%s\n' "$U_NAME" "${p%.git}" ;;
  esac
}

visibility() { # public|private|unknown: can the code repository be read without credentials?
  net; parse_url "$origin"
  local url
  case $U_KIND in
    local) echo private; return ;;
    http) url="$U_SCHEME://$U_HOST/$U_PATH" ;;
    ssh) url="https://$U_NAME/$U_PATH" ;;
    *) echo unknown; return ;;
  esac
  # Anonymous: no user or system config (so no credential helper, extra header or insteadOf rewrite to SSH),
  # only the user's proxy and CA settings; run outside any repository.
  local pass=() k v err rc
  while read -r k v; do [ -n "$k" ] && pass+=(-c "$k=$v"); done <<EOF
$(git config --get-regexp '^http\.(proxy|sslcainfo|sslcapath)$' 2>/dev/null)
EOF
  err=$(cd / && limit "$T" env GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_CEILING_DIRECTORIES=/ \
        git ${pass[@]+"${pass[@]}"} -c credential.helper= ls-remote "$url" HEAD 2>&1 >/dev/null); rc=$?
  if [ $rc -eq 0 ]; then echo public; return; fi
  case $err in
    *"could not read Username"*|*"could not read Password"*|*"terminal prompts disabled"*|*"Authentication failed"* \
    |*"returned error: 401"*|*"returned error: 403"*|*"returned error: 404"*|*"not found"*|*"Not Found"*|*"Access denied"*)
      echo private ;;
    *) echo unknown ;;
  esac
}

L="$proj/.memory2wiki.lock"; tmp=
cleanup() { [ -z "$tmp" ] || rm -rf "$tmp"; local o=; { read -r o < "$L/pid"; } 2>/dev/null; [ "$o" != $$ ] || rm -rf "$L"; }
trap cleanup EXIT; trap 'exit 129' HUP; trap 'exit 130' INT; trap 'exit 143' TERM
lock() { # one run per project at a time; a lock whose owner is gone, or that is 10 minutes old, is taken over
  local tries=0 pid
  until mkdir "$L" 2>/dev/null; do
    pid=; { read -r pid < "$L/pid"; } 2>/dev/null
    if { [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; } || [ -n "$(find "$L" -maxdepth 0 -mmin +10 2>/dev/null)" ]; then
      rm -rf "$L"; continue
    fi
    [ $tries -lt $((T * 5)) ] || return 1
    sleep 0.2; tries=$((tries + 1))
  done
  echo $$ > "$L/pid"
}

setup_clone() { # ignore everything but memory/; merge Markdown line by line, keeping the lines of both sides
  printf '/*\n!/memory/\n' > "$proj/.git/info/exclude"
  printf '*.md merge=union\n' > "$proj/.git/info/attributes"
}

recover() { # a run killed mid-rebase or mid-merge: undo it, keeping a copy of memory/ and every note in it
  local gd="$proj/.git" bk f
  [ -d "$gd/rebase-merge" ] || [ -d "$gd/rebase-apply" ] || [ -f "$gd/MERGE_HEAD" ] || return 0
  bk="$gd/memory2wiki-backup-$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$bk" && cp -Rp "$mem/." "$bk/" 2>/dev/null
  if [ -f "$gd/MERGE_HEAD" ]; then wg merge --abort; else wg rebase --abort; fi >/dev/null 2>&1 || {
    note "memory2wiki: an interrupted sync in $proj could not be undone; fix it by hand. A copy of memory/ is in $bk."
    return 1; }
  for f in "$bk"/*; do # put back what was written meanwhile, except half-merged files
    [ -f "$f" ] || continue
    grep -qE '^(<<<<<<<|>>>>>>>)( |$)' "$f" && continue
    cp -p "$f" "$mem/"
  done
  note "memory2wiki: an interrupted sync was undone; memory/ as it was then is kept in $bk."
}

keep_both() { # after a merge: resolve what is still unmerged so that every version of every note is kept
  local list p o t alt
  list=$(wg diff --name-only --diff-filter=U) && [ -n "$list" ] || return 1
  while IFS= read -r p; do
    o=$(wg rev-parse -q --verify ":2:$p"); t=$(wg rev-parse -q --verify ":3:$p")
    if [ -n "$o" ] && [ -n "$t" ]; then
      alt="${p%.md}.conflict-$(printf %.7s "$t").md"
      mkdir -p "$(dirname "$proj/$alt")" && wg show ":3:$p" > "$proj/$alt" && wg checkout -q --ours -- "$p" &&
        wg add --sparse -- "$p" "$alt" || return 1
      note "memory2wiki: two versions of $p could not be merged line by line; the wiki's version is kept as $alt."
    elif [ -n "$o" ]; then wg checkout -q --ours -- "$p" && wg add --sparse -- "$p" || return 1
    elif [ -n "$t" ]; then wg checkout -q --theirs -- "$p" && wg add --sparse -- "$p" || return 1
    else return 1
    fi
  done <<EOF
$list
EOF
  [ -z "$(wg diff --name-only --diff-filter=U)" ] && wg commit -q --no-edit >/dev/null 2>&1
}

integrate() { # <upstream>: bring the wiki's commits in. Rebase; if that stops, merge; *.md merge as a union.
  local up=$1
  wg merge-base --is-ancestor "$up" HEAD && return 0
  if wg merge-base --is-ancestor HEAD "$up"; then wg merge -q --ff-only "$up" >/dev/null 2>&1; return; fi
  wg rebase -q "$up" >/dev/null 2>&1 && return 0
  wg rebase --abort >/dev/null 2>&1
  if wg merge -q --ff --no-edit -m "memory: merge" "$up" >/dev/null 2>&1 || keep_both; then
    wg sparse-checkout reapply >/dev/null 2>&1; return 0
  fi
  wg merge --abort >/dev/null 2>&1
  note "memory2wiki: the wiki's changes could not be merged into $mem; local commits are kept, not pushed. Resolve in $proj."
  return 1
}

sync() { # <start|stop>: commit changes in memory/, bring in the wiki's changes, push whatever is not pushed yet
  local br= ab= changed= line up
  recover || return 1
  while IFS= read -r line; do # one status call: branch, commits ahead of the wiki, changes in memory/
    case $line in
      "# branch.head "*) br=${line#\# branch.head } ;;
      "# branch.ab "*) ab=${line#\# branch.ab } ;;
      "#"*|"") ;;
      *) changed=1 ;;
    esac
  done <<STATUS
$(wg status --porcelain=v2 --branch --untracked-files=all -- memory 2>/dev/null)
STATUS
  case $br in ''|"(detached)") note "memory2wiki: $proj is not on a branch; nothing is synced."; return 1 ;; esac
  # A turn with nothing new and nothing unpushed costs no network.
  if [ "$1" = stop ] && [ -z "$changed" ] && [ "${ab%% *}" = +0 ]; then return 0; fi
  if [ -n "$changed" ]; then wg add -A -- memory && wg commit -q -m "memory: update" >/dev/null 2>&1; fi
  net; limit "$T" git "${G[@]}" fetch -q origin >/dev/null 2>&1 || return 1
  up=$(wg rev-parse -q --verify "refs/remotes/origin/$br")
  if [ -n "$up" ]; then integrate "$up" || return 1; fi
  if [ -z "$up" ] || [ "$(wg rev-list --count "$up..HEAD")" != 0 ]; then
    limit "$T" git "${G[@]}" push -q origin "HEAD:refs/heads/$br" >/dev/null 2>&1 || return 1
  fi
}

clone_wiki() { # first run for this project: clone the wiki's .git into the project folder, check out memory/ only
  net; tmp=$(mktemp -d "$proj/.memory2wiki-clone.XXXXXX") || return 1
  if ! limit $((T * 4)) git clone -q --no-checkout "$wiki_url" "$tmp/wiki" >/dev/null 2>&1; then
    say "memory2wiki: could not clone the wiki $(repo_id "$wiki_url"), so memory stays on this machine. On GitHub a wiki exists only once its first page is created in the web interface; otherwise check that git can reach it with your credentials."
    return 1
  fi
  mv "$tmp/wiki/.git" "$proj/.git" && rm -rf "$tmp" && tmp= || return 1
  setup_clone
  wg sparse-checkout set --no-cone '/memory/' >/dev/null 2>&1
  if wg rev-parse -q --verify HEAD >/dev/null; then
    wg reset -q --hard
  else # an empty wiki (hosts that serve one) gets a first page, so it has a landing page and a branch
    printf 'Claude Code memory for this project: [memory index](memory/MEMORY.md)\n' > "$proj/Home.md"
    wg add -f --sparse Home.md && wg commit -q -m "Add Home" >/dev/null 2>&1 &&
      limit "$T" git "${G[@]}" push -q -u origin HEAD >/dev/null 2>&1
    wg sparse-checkout reapply >/dev/null 2>&1
  fi
}

managed() { # the clone in the project folder is a wiki clone (made by this script) of this checkout's wiki
  cur=$(wg config --get remote.origin.url 2>/dev/null) || return 1
  case ${cur%/} in *.wiki.git|*.wiki) ;; *) return 1 ;; esac
  [ "$(repo_id "$cur")" = "$(repo_id "$wiki_url")" ]
}

# ---------------------------------------------------------------------------------------------------------------
cur=; ok="$proj/.git/memory2wiki-ok"   # written at session start when syncing is allowed; Stop syncs only then
case $mode in
start)
  if [ -d "$proj/.git" ]; then
    if ! managed; then
      case ${cur%/} in *.wiki.git|*.wiki)
        rm -f "$ok"
        say "memory2wiki: the memory folder $mem syncs with the wiki $(repo_id "$cur"), not with this checkout's wiki $(repo_id "$wiki_url"); nothing is synced." ;;
      esac
      exit 0 # anything else in the project folder is not ours
    fi
  elif [ -n "$(ls -A "$mem" 2>/dev/null)" ]; then
    exit 0 # an existing memory folder this script does not manage is left as it is
  fi
  # autoMemoryDirectory moves Claude Code's memory folder out of the project folder: nothing to sync here.
  cfgdir=${cfg:-$HOME/.claude}
  if grep -qs '"autoMemoryDirectory"' "$cfgdir/settings.json" "$cfgdir/settings.local.json" \
       "$code_top/.claude/settings.json" "$code_top/.claude/settings.local.json" \
       "$main_top/.claude/settings.json" "$main_top/.claude/settings.local.json" \
       /etc/claude-code/managed-settings.json "/Library/Application Support/ClaudeCode/managed-settings.json"; then
    rm -f "$ok"
    say "memory2wiki: autoMemoryDirectory is set, so Claude Code keeps memory outside $proj; memory2wiki does nothing."
    exit 0
  fi
  if [ "$(git -C "$code_top" config --local --bool --get memory2wiki.allowPublic 2>/dev/null)" != true ]; then
    case $(visibility) in
      public)
        rm -f "$ok"
        say "memory2wiki: $(repo_id "$origin") can be read without logging in, so its wiki is public too; memory stays on this machine. To sync it anyway: git config memory2wiki.allowPublic true"
        exit 0 ;;
      unknown)
        rm -f "$ok"
        say "memory2wiki: could not check whether $(repo_id "$origin") is public (offline, timed out, or an address it does not understand); memory stays on this machine this session."
        exit 0 ;;
    esac
  fi
  mkdir -p "$proj" && lock || exit 0
  fresh=
  if [ ! -d "$proj/.git" ]; then clone_wiki || exit 0; fresh=1; fi
  setup_clone
  repo_id "$wiki_url" > "$ok"
  before=$(cksum < "$mem/MEMORY.md" 2>/dev/null)
  sync start || note "memory2wiki: could not sync with the wiki $(repo_id "$wiki_url") (offline, or no access); memory is kept here and pushed by a later run."
  if [ -f "$notes" ]; then cat "$notes"; rm -f "$notes"; fi
  # Printed text reaches the session as context. Claude Code loads the start of MEMORY.md itself (200 lines or
  # 25 KB), so the index is printed only when this run brought it in or changed it, with the same cap.
  if [ -f "$mem/MEMORY.md" ] && { [ -n "$fresh" ] || [ "$before" != "$(cksum < "$mem/MEMORY.md")" ]; }; then
    lines=$(wc -l < "$mem/MEMORY.md" | tr -d ' '); cap=
    [ "$lines" -le 200 ] || cap=", first 200 of $lines lines"
    [ "$(head -n 200 "$mem/MEMORY.md" | wc -c)" -le 25600 ] || cap=", first 25 KB"
    echo "Project memory index ($mem/MEMORY.md), updated from the wiki$cap:"
    head -n 200 "$mem/MEMORY.md" | head -c 25600
  fi
  ;;
stop)
  [ -d "$proj/.git" ] && [ -f "$ok" ] && managed || exit 0
  okid=; read -r okid < "$ok"; [ "$okid" = "$(repo_id "$wiki_url")" ] || exit 0
  lock || exit 0
  sync stop
  ;;
esac
exit 0
