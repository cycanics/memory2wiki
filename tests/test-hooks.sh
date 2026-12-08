#!/usr/bin/env bash
# Runs the hook script against local bare repositories. Needs git; the checks that use a local HTTP server
# (public, private and silent remotes) also need python3 and are skipped without it.
set -u
here=$(cd "$(dirname "$0")/.." && pwd)
hook="$here/plugins/memory2wiki/hooks/memory2wiki.sh"
work=$(mktemp -d); srv_pid=; trap '[ -z "$srv_pid" ] || kill "$srv_pid" 2>/dev/null; rm -rf "$work"' EXIT
export GIT_CONFIG_GLOBAL="$work/gitconfig" CLAUDE_CONFIG_DIR="$work/claude"
git config --global user.name tester; git config --global user.email tester@example.invalid
git config --global init.defaultBranch main
failed=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; failed=1; fi; }
run_hook() { # <project dir> <transcript path> <start|stop>
  printf '{"session_id":"s","transcript_path":"%s","cwd":"%s"}' "$2" "$1" | CLAUDE_PROJECT_DIR="$1" "$hook" "$3"
}
in_wiki() { git -C "$1" show "main:$2" >/dev/null 2>&1; } # <bare wiki> <path>

# server: a code repository and its wiki; the wiki holds a home page and one memory in memory/
git init -q --bare "$work/srv/proj.git"; git init -q --bare "$work/srv/proj.wiki.git"
git clone -q "$work/srv/proj.wiki.git" "$work/seed" 2>/dev/null; mkdir "$work/seed/memory"
echo home > "$work/seed/Home.md"
printf -- '- [Canary](reference_canary.md) — canary\n' > "$work/seed/memory/MEMORY.md"; echo canary > "$work/seed/memory/reference_canary.md"
git -C "$work/seed" add -A; git -C "$work/seed" commit -qm seed; git -C "$work/seed" push -q origin HEAD:main

git init -q "$work/proj"; git -C "$work/proj" remote add origin "$work/srv/proj.git"
cdir="$work/claude/projects/proj"; t="$cdir/session.jsonl"; mem="$cdir/memory"; mkdir -p "$cdir"; echo '{}' > "$t"

out=$(run_hook "$work/proj" "$t" start)
check "start checks out the wiki's memory/ as the memory folder" '[ -f "$mem/reference_canary.md" ] && [ -f "$mem/MEMORY.md" ]'
check "start checks out nothing outside memory/" '[ ! -e "$cdir/Home.md" ]'
check "start prints the memory index" 'printf "%s" "$out" | grep -q "Canary"'

echo new > "$mem/project_new.md"; printf -- '- [New](project_new.md) — new\n' >> "$mem/MEMORY.md"
run_hook "$work/proj" "$t" stop
check "stop pushes new memory into memory/ of the wiki" 'in_wiki "$work/srv/proj.wiki.git" memory/project_new.md'
check "stop pushes nothing else from the Claude project folder" '[ "$(git -C "$work/srv/proj.wiki.git" ls-tree -r --name-only main | grep -vc "^memory/")" = 1 ]'
before=$(git -C "$work/srv/proj.wiki.git" rev-parse main); echo '{"more":1}' >> "$t"; run_hook "$work/proj" "$t" stop
check "stop without memory changes pushes nothing" '[ "$before" = "$(git -C "$work/srv/proj.wiki.git" rev-parse main)" ]'

# a second machine pushed in the meantime
git clone -q "$work/srv/proj.wiki.git" "$work/other"; echo other > "$work/other/memory/feedback_other.md"
git -C "$work/other" add -A; git -C "$work/other" commit -qm other; git -C "$work/other" push -q
run_hook "$work/proj" "$t" start >/dev/null
check "start pulls memory pushed from elsewhere" '[ -f "$mem/feedback_other.md" ]'

# memory folder that already holds files and is not managed
c2="$work/claude/projects/local"; mkdir -p "$c2/memory"; echo mine > "$c2/memory/MEMORY.md"
out=$(run_hook "$work/proj" "$c2/session.jsonl" start)
check "start leaves an existing unmanaged memory folder untouched" '[ "$(cat "$c2/memory/MEMORY.md")" = mine ] && [ ! -d "$c2/.git" ] && [ -z "$out" ]'

# project whose wiki exists and is empty
git init -q --bare "$work/srv/fresh.git"; git init -q --bare "$work/srv/fresh.wiki.git"
git init -q "$work/fresh"; git -C "$work/fresh" remote add origin "$work/srv/fresh.git"
c4="$work/claude/projects/fresh"; mkdir -p "$c4"
run_hook "$work/fresh" "$c4/session.jsonl" start >/dev/null 2>&1
check "start pushes a first page to an empty wiki" 'git -C "$work/srv/fresh.wiki.git" show main:Home.md 2>/dev/null | grep -q "memory/MEMORY.md"'
check "the first page is not left in the Claude project folder" '[ ! -e "$c4/Home.md" ]'
mkdir -p "$c4/memory"; echo m > "$c4/memory/MEMORY.md"; run_hook "$work/fresh" "$c4/session.jsonl" stop
check "stop pushes memory after the first page" 'in_wiki "$work/srv/fresh.wiki.git" memory/MEMORY.md && in_wiki "$work/srv/fresh.wiki.git" Home.md'

# project whose wiki does not exist
git init -q "$work/nowiki"; git -C "$work/nowiki" remote add origin "$work/srv/absent.git"
c3="$work/claude/projects/nowiki"; mkdir -p "$c3"
run_hook "$work/nowiki" "$c3/session.jsonl" start; rc=$?
check "start with no wiki exits 0 and sets nothing up" '[ $rc -eq 0 ] && [ ! -d "$c3/.git" ]'

# project without an origin remote
git init -q "$work/noorigin"; run_hook "$work/noorigin" "$work/claude/projects/noorigin/session.jsonl" start; rc=$?
check "start without an origin remote exits 0" '[ $rc -eq 0 ]'

# ================================================================================================================
# Release checks. Each block names the audit finding (A2.x) or the release decision (D1-D8) it covers.
skip() { echo "skip $1 ($2)"; }
wiki_file() { git -C "$1" show "main:$2" 2>/dev/null; }                   # <bare wiki> <path>
ahead() { git --git-dir="$1/.git" rev-list --count origin/main..HEAD 2>/dev/null; }      # <claude project dir>
in_progress() { [ -d "$1/.git/rebase-merge" ] || [ -d "$1/.git/rebase-apply" ] || [ -f "$1/.git/MERGE_HEAD" ]; }
no_markers() { ! grep -rqE '^(<<<<<<<|>>>>>>>)( |$)' "$1"; }
lines() { printf '%s\n' "$1" | grep -c .; }
new_wiki() { # <bare path> [MEMORY.md content]: a wiki with Home.md, memory/MEMORY.md and memory/reference_canary.md
  local s; s=$(mktemp -d "$work/seed.XXXXXX"); git init -q --bare "$1"; git clone -q "$1" "$s/w" 2>/dev/null
  mkdir "$s/w/memory"; echo home > "$s/w/Home.md"; echo canary > "$s/w/memory/reference_canary.md"
  printf '%s\n' "${2:-- [Canary](reference_canary.md) — canary}" > "$s/w/memory/MEMORY.md"
  git -C "$s/w" add -A; git -C "$s/w" commit -qm seed; git -C "$s/w" push -q origin HEAD:main; rm -rf "$s"
}
new_project() { git init -q "$work/$1"; git -C "$work/$1" remote add origin "$2"; mkdir -p "$work/claude/projects/$1"; }
hook_in() { # <project name> <start|stop> [VAR=value...]: run the hook for $work/<name>
  local n=$1 m=$2; shift 2
  printf '{"session_id":"s","transcript_path":"%s","cwd":"%s"}' "$work/claude/projects/$n/s.jsonl" "$work/$n" \
    | env CLAUDE_PROJECT_DIR="$work/$n" "$@" "$hook" "$m"
}
wg_of() { local d=$1; shift; git --git-dir="$d/.git" --work-tree="$d" -C "$d" "$@"; }
mkdir -p "$work/bin"
printf '#!/bin/sh\n{ echo "$1"; cat; } >> "%s/cred.log"\n' "$work" > "$work/bin/cred-log"; chmod +x "$work/bin/cred-log"
git config --global credential.helper "$work/bin/cred-log"; git config --global credential.useHttpPath true

# --- local HTTP servers: a public repository (dumb HTTP), one that answers 401, one that never answers, a closed port
PUB= AUTH= HANG= CLOSED=
if command -v python3 >/dev/null 2>&1; then
  cat > "$work/srv.py" <<'PY'
import functools, http.server, socket, sys, threading
class Quiet:
    def log_message(self, *a): pass
class Public(Quiet, http.server.SimpleHTTPRequestHandler): pass
class Auth(Quiet, http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(401); self.send_header("WWW-Authenticate", 'Basic realm="x"')
        self.send_header("Content-Length", "0"); self.end_headers()
    do_POST = do_GET
def serve(h):
    s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), h)
    threading.Thread(target=s.serve_forever, daemon=True).start(); return s.server_address[1]
pub = serve(functools.partial(Public, directory=sys.argv[1])); auth = serve(Auth)
hang = socket.socket(); hang.bind(("127.0.0.1", 0)); hang.listen(64)     # connects, never answers
c = socket.socket(); c.bind(("127.0.0.1", 0)); closed = c.getsockname()[1]; c.close()
print(pub, auth, hang.getsockname()[1], closed, flush=True)
threading.Event().wait()
PY
  mkdir -p "$work/www/o"; python3 -I "$work/srv.py" "$work/www" > "$work/ports" 2>/dev/null & srv_pid=$!
  for _ in $(seq 50); do [ -s "$work/ports" ] && break; sleep 0.1; done
  read -r PUB AUTH HANG CLOSED < "$work/ports"
fi

# --- D1 / audit 1: public repositories --------------------------------------------------------------------------
if [ -n "$PUB" ]; then
  git init -q --bare "$work/www/o/pub.git"; git clone -q "$work/www/o/pub.git" "$work/pubsrc" 2>/dev/null
  echo code > "$work/pubsrc/README"; git -C "$work/pubsrc" add -A; git -C "$work/pubsrc" commit -qm code
  git -C "$work/pubsrc" push -q origin HEAD:main; git -C "$work/www/o/pub.git" update-server-info
  new_wiki "$work/srv/pub.wiki.git"
  git config --global url."$work/srv/pub.wiki.git".insteadOf "http://127.0.0.1:$PUB/o/pub.wiki.git"
  new_project pubp "http://127.0.0.1:$PUB/o/pub.git"; cpub="$work/claude/projects/pubp"
  out=$(hook_in pubp start)
  check "D1 public repository: start does nothing" '[ ! -e "$cpub/.git" ] && [ -z "$(ls -A "$cpub")" ]'
  check "D1 public repository: start says why in one line, with the opt-in" '[ "$(lines "$out")" = 1 ] && printf "%s" "$out" | grep -q "can be read without logging in" && printf "%s" "$out" | grep -q "git config memory2wiki.allowPublic true"'
  git config --global memory2wiki.allowPublic true; out=$(hook_in pubp start)
  check "D1 public repository: an opt-in in the global git config does not count" '[ ! -e "$cpub/.git" ]'
  git config --global --unset memory2wiki.allowPublic
  git -C "$work/pubp" config memory2wiki.allowPublic true; hook_in pubp start >/dev/null
  echo opted > "$cpub/memory/project_opted.md"; hook_in pubp stop
  check "D1 public repository: git config memory2wiki.allowPublic true in the checkout syncs it" 'in_wiki "$work/srv/pub.wiki.git" memory/project_opted.md'
  git -C "$work/pubp" config --unset memory2wiki.allowPublic
  before=$(git -C "$work/srv/pub.wiki.git" rev-parse main)
  out=$(hook_in pubp start); echo later > "$cpub/memory/project_later.md"; hook_in pubp stop
  check "D1 public repository: opt-in removed, start says why and stop pushes nothing" 'printf "%s" "$out" | grep -q "can be read without logging in" && [ "$before" = "$(git -C "$work/srv/pub.wiki.git" rev-parse main)" ]'

  # private: the probe gets 401. Its wiki is cloned through an insteadOf rule, which the anonymous probe must not
  # use; a second rule would send the probe to the public server if it did.
  new_wiki "$work/srv/priv.wiki.git"
  git config --global url."$work/srv/priv.wiki.git".insteadOf "http://127.0.0.1:$AUTH/o/priv.wiki.git"
  git config --global url."http://127.0.0.1:$PUB/o/pub.git".insteadOf "http://127.0.0.1:$AUTH/o/priv.git"
  new_project priv "http://127.0.0.1:$AUTH/o/priv.git"; rm -f "$work/cred.log"
  out=$(hook_in priv start)
  check "D1 private repository (the probe gets 401): start clones the wiki and prints the index" '[ -f "$work/claude/projects/priv/memory/reference_canary.md" ] && printf "%s" "$out" | grep -q Canary'
  check "D1 the probe is anonymous: no credential helper, no insteadOf rewrite" '! grep -q "o/priv.git" "$work/cred.log" 2>/dev/null'

  new_project offl "http://127.0.0.1:$CLOSED/o/offl.git"; out=$(hook_in offl start)
  check "D1 undecided (connection refused): start does nothing and says why in one line" '[ ! -e "$work/claude/projects/offl/.git" ] && [ "$(lines "$out")" = 1 ] && printf "%s" "$out" | grep -q "could not check whether"'
  new_project hung "http://127.0.0.1:$HANG/o/hung.git"
  t0=$SECONDS; out=$(hook_in hung start MEMORY2WIKI_TIMEOUT=2); dt=$((SECONDS - t0))
  check "D1+D2 undecided (the server never answers): start gives up at the time limit and does nothing" '[ $dt -le 7 ] && [ ! -e "$work/claude/projects/hung/.git" ] && printf "%s" "$out" | grep -q "could not check whether"'
else
  skip "D1 public, private and undecided repositories" "no python3 for the local HTTP server"
fi

# the probe URL for each kind of origin, and the probe's environment (a git stub records the ls-remote call)
mkdir -p "$work/stub"; realgit=$(command -v git)
cat > "$work/stub/git" <<STUB
#!/usr/bin/env bash
for a in "\$@"; do if [ "\$a" = ls-remote ]; then
  echo "\$* | prompt=\${GIT_TERMINAL_PROMPT-unset} askpass=[\${GIT_ASKPASS-unset}] global=\${GIT_CONFIG_GLOBAL-unset} nosystem=\${GIT_CONFIG_NOSYSTEM-unset}" >> "$work/probe.log"
  echo "fatal: could not read Username for 'https://x': terminal prompts disabled" >&2; exit 128
fi; done
exec "$realgit" "\$@"
STUB
printf '#!/bin/sh\necho "$*" >> "%s/ssh.log"; exit 255\n' "$work" > "$work/bin/fake-ssh"; chmod +x "$work/stub/git" "$work/bin/fake-ssh"
git config --global url."$work/srv/none.wiki.git".insteadOf "https://me:s3cret@forge.example/o/r.wiki.git"
i=0; outs=
for u in 'git@forge.example:o/r.git' 'ssh://git@forge.example:2222/o/r.git' 'https://me:s3cret@forge.example/o/r.git'; do
  i=$((i + 1)); new_project "url$i" "$u"
  outs="$outs$(hook_in "url$i" start PATH="$work/stub:$PATH" GIT_SSH_COMMAND="$work/bin/fake-ssh" MEMORY2WIKI_TIMEOUT=3)"
done
check "D1 the probe asks https://<host>/<path> for scp-style, ssh:// and https:// origins" '[ "$(grep -c "ls-remote https://forge.example/o/r.git HEAD" "$work/probe.log")" = 3 ]'
check "D2 the probe runs with prompts off, no askpass, no user or system git config" '[ "$(grep -c "prompt=0 askpass=\[\] global=/dev/null nosystem=1" "$work/probe.log")" = 3 ]'
check "D2 ssh runs in batch mode with a connect timeout" 'grep -q "BatchMode=yes" "$work/ssh.log" && grep -q "ConnectTimeout=3" "$work/ssh.log"'
check "credentials in an origin URL are neither probed nor printed" '! grep -q s3cret "$work/probe.log" && ! printf "%s" "$outs" | grep -q s3cret'

# --- D2 / A2.4: a wiki that asks for credentials never prompts ---------------------------------------------------
if [ -n "$AUTH" ]; then
  new_project cred "http://127.0.0.1:$AUTH/o/cred.git"
  printf '#!/bin/sh\necho called >> "%s/askpass.log"; echo x\n' "$work" > "$work/bin/askpass-log"; chmod +x "$work/bin/askpass-log"
  out=$(hook_in cred start GIT_ASKPASS="$work/bin/askpass-log" SSH_ASKPASS="$work/bin/askpass-log")
  check "A2.4 a wiki that asks for credentials: no askpass program is run" '[ ! -e "$work/askpass.log" ]'
  check "A2.4 a wiki that asks for credentials: start says it could not clone, and sets nothing up" '[ ! -e "$work/claude/projects/cred/.git" ] && printf "%s" "$out" | grep -q "could not clone the wiki"'
  if script -V 2>&1 | grep -q util-linux && command -v timeout >/dev/null; then
    tty_run() { timeout 30 script -qec "$1" /dev/null < /dev/null 2>&1; }
    ctl=$(tty_run "env -u GIT_TERMINAL_PROMPT git clone -q http://127.0.0.1:$AUTH/o/cred.wiki.git $work/ctl")
    printf 'unset GIT_TERMINAL_PROMPT GIT_ASKPASS SSH_ASKPASS\nprintf %s %s | CLAUDE_PROJECT_DIR=%s %s start\n' \
      "'{\"transcript_path\":\"%s\"}'" "'$work/claude/projects/cred/s.jsonl'" "'$work/cred'" "'$hook'" > "$work/cred-tty.sh"
    t0=$SECONDS; out=$(tty_run "bash $work/cred-tty.sh"); dt=$((SECONDS - t0))
    check "A2.4 on a terminal: plain git asks for a user name (control), the hook does not" 'printf "%s" "$ctl" | grep -qi "username for" && ! printf "%s" "$out" | grep -qi "username for" && [ $dt -le 10 ]'
  else
    skip "A2.4 prompt on a terminal" "needs util-linux script and timeout"
  fi
fi

# --- D3 / A2.7: the transcript path and working directory are checked; the code repository is never touched -----
git init -q --bare "$work/srv/victim.git"; git init -q "$work/victim"; git -C "$work/victim" remote add origin "$work/srv/victim.git"
mkdir "$work/victim/memory"; echo v1 > "$work/victim/memory/MEMORY.md"
git -C "$work/victim" add -A; git -C "$work/victim" commit -qm code; git -C "$work/victim" push -q -u origin HEAD 2>/dev/null
echo "changed by Claude" >> "$work/victim/memory/MEMORY.md"
vhead=$(git -C "$work/victim" rev-parse HEAD); vremote=$(git -C "$work/srv/victim.git" rev-parse HEAD)
mkdir -p "$work/victim/.claude/projects/p" "$work/elsewhere/projects/p"; ln -s "$work/victim" "$work/claude/projects/vlink"
mkdir -p "$work/nojq"; for f in /usr/bin/* /bin/*; do # a PATH without jq and python3, for the sed fallback
  n=${f##*/}; case $n in jq|python*) continue ;; esac; [ -e "$work/nojq/$n" ] || ln -s "$f" "$work/nojq/$n"; done
for p in 'C:\\Users\\me\\.claude\\projects\\C--victim\\s.jsonl' 's.jsonl' "$work/victim/.claude/projects/p/s.jsonl" \
         "$work/elsewhere/projects/p/s.jsonl" "$work/claude/projects/vlink/s.jsonl" "$work/claude/projects/../../victim/s.jsonl"; do
  for m in start stop; do for path in "$PATH" "$work/nojq"; do
    (cd "$work/victim" && printf '{"session_id":"s","transcript_path":"%s","cwd":"%s"}' "$p" "$work/victim" \
       | PATH="$path" CLAUDE_PROJECT_DIR="$work/victim" "$hook" "$m" >/dev/null 2>&1)
  done; done
done
check "D3/A2.7 Windows, relative, foreign and in-checkout transcript paths: no commit or push in the code repository" '[ "$vhead" = "$(git -C "$work/victim" rev-parse HEAD)" ] && [ "$vremote" = "$(git -C "$work/srv/victim.git" rev-parse HEAD)" ] && git -C "$work/victim" status --porcelain | grep -q "memory/MEMORY.md"'
check "D3 refused paths: no clone is set up anywhere" '[ ! -e "$work/victim/.claude/projects/p/.git" ] && [ ! -e "$work/elsewhere/projects/p/.git" ] && [ ! -e "$work/victim/.memory2wiki.lock" ]'
new_wiki "$work/srv/esc.wiki.git"; new_project esc "$work/srv/esc.git"
esc_t=$(printf '%s' "$work/claude/projects/esc/s.jsonl" | sed 's#/#\\/#g')
out=$(printf '{"session_id":"s","transcript_path":"%s"}' "$esc_t" | PATH="$work/nojq" CLAUDE_PROJECT_DIR="$work/esc" "$hook" start)
check "D3 without jq or python3, a JSON-escaped path is decoded and works" '! PATH="$work/nojq" command -v jq >/dev/null && [ -f "$work/claude/projects/esc/memory/reference_canary.md" ]'

# --- D4 / A2.1: conflicts between machines -------------------------------------------------------------------------
new_wiki "$work/srv/conf.wiki.git"; new_project conf "$work/srv/conf.git"; hook_in conf start >/dev/null
cc="$work/claude/projects/conf"; mc="$cc/memory"; cw="$work/srv/conf.wiki.git"
git clone -q "$cw" "$work/A"
a_push() { git -C "$work/A" add -A; git -C "$work/A" commit -qm "$1"; git -C "$work/A" push -q; }
printf -- '- [Canary](reference_canary.md) — canary, seen by A\n' > "$work/A/memory/MEMORY.md"; a_push "A: index"
printf -- '- [Canary](reference_canary.md) — canary, seen by B\n- [B](project_b.md) — b\n' > "$mc/MEMORY.md"; echo b > "$mc/project_b.md"
hook_in conf stop
check "D4/A2.1 one index line changed on two machines: no rebase or merge left in progress" '! in_progress "$cc"'
check "D4/A2.1 one index line changed on two machines: no conflict markers here or in the wiki" 'no_markers "$mc" && ! git -C "$cw" grep -qE "^(<<<<<<<|>>>>>>>)" main -- memory'
check "D4/A2.1 one index line changed on two machines: both versions kept, here and in the wiki" 'grep -q "seen by A" "$mc/MEMORY.md" && grep -q "seen by B" "$mc/MEMORY.md" && wiki_file "$cw" memory/MEMORY.md | grep -q "seen by A" && wiki_file "$cw" memory/MEMORY.md | grep -q "seen by B"'
check "D4/A2.1 one index line changed on two machines: the new note is pushed, nothing left unpushed" 'in_wiki "$cw" memory/project_b.md && [ "$(ahead "$cc")" = 0 ]'
git -C "$work/A" pull -q; git -C "$work/A" rm -q memory/reference_canary.md; a_push "A: delete"
echo "canary, updated by B" > "$mc/reference_canary.md"; hook_in conf stop
check "D4 a note deleted on one machine and changed on the other is kept" 'wiki_file "$cw" memory/reference_canary.md | grep -q "updated by B" && ! in_progress "$cc" && [ "$(ahead "$cc")" = 0 ]'
git -C "$work/A" pull -q; printf 'A\0binary\n' > "$work/A/memory/blob.md"; a_push "A: blob"
printf 'B\0binary\n' > "$mc/blob.md"; hook_in conf stop
check "D4 two versions that cannot be merged line by line (binary): both are kept" '[ "$(git -C "$cw" ls-tree --name-only main memory/ | grep -c "^memory/blob")" = 2 ] && ! in_progress "$cc" && [ "$(ahead "$cc")" = 0 ]'
# the stuck state the first version left: no union merge, pull --rebase stopped on a conflict, and the next turn
# committed a new note into the stopped rebase
git -C "$work/A" pull -q; printf -- '- [Canary](reference_canary.md) — canary, A again\n' > "$work/A/memory/MEMORY.md"; a_push "A: again"
rm -f "$cc/.git/info/attributes"; printf -- '- [Canary](reference_canary.md) — canary, B again\n' > "$mc/MEMORY.md"
wg_of "$cc" add -A -- memory; wg_of "$cc" commit -qm "memory: update"; wg_of "$cc" pull -q --rebase >/dev/null 2>&1
echo meanwhile > "$mc/project_meanwhile.md"; wg_of "$cc" add -A -- memory; wg_of "$cc" commit -qm "memory: update" >/dev/null 2>&1
check "D4/A2.1 (setup) the first version's stuck rebase is reproduced" 'in_progress "$cc" && ! no_markers "$mc"'
out=$(hook_in conf start)
check "D4/A2.1 a stuck rebase is undone at start: nothing in progress, no markers" '! in_progress "$cc" && no_markers "$mc" && ! git -C "$cw" grep -qE "^(<<<<<<<|>>>>>>>)" main -- memory'
check "D4/A2.1 a stuck rebase is undone at start: the note written meanwhile is pushed, both index lines kept" 'in_wiki "$cw" memory/project_meanwhile.md && [ "$(ahead "$cc")" = 0 ] && wiki_file "$cw" memory/MEMORY.md | grep -q "A again" && wiki_file "$cw" memory/MEMORY.md | grep -q "B again"'
check "D4/A2.1 a stuck rebase is undone at start: the session is told, a copy of memory/ is kept" 'printf "%s" "$out" | grep -q "interrupted sync was undone" && ls -d "$cc"/.git/memory2wiki-backup-* >/dev/null 2>&1'

# --- D5 / A2.3, A2.2: unpushed commits are pushed on every run; one run at a time -----------------------------------
new_wiki "$work/srv/off.wiki.git"; new_project off "$work/srv/off.git"; hook_in off start >/dev/null; co="$work/claude/projects/off"
mv "$work/srv/off.wiki.git" "$work/srv/off.wiki.git.away"
echo offline > "$co/memory/project_offline.md"; hook_in off stop; rc=$?
check "D5/A2.3 offline: stop exits 0 and keeps the note committed here" '[ $rc -eq 0 ] && [ "$(ahead "$co")" = 1 ] && [ -z "$(wg_of "$co" status --porcelain -- memory)" ]'
mv "$work/srv/off.wiki.git.away" "$work/srv/off.wiki.git"; hook_in off stop
check "D5/A2.3 back online: a turn that changed nothing pushes what was left unpushed" 'in_wiki "$work/srv/off.wiki.git" memory/project_offline.md && [ "$(ahead "$co")" = 0 ]'
if [ -n "$HANG" ]; then # a wiki that stops answering: each call is cut off at the time limit
  new_wiki "$work/srv/slow.wiki.git"; new_project slow "http://127.0.0.1:$HANG/o/slow.git"
  git -C "$work/slow" config memory2wiki.allowPublic true
  git config --global url."$work/srv/slow.wiki.git".insteadOf "http://127.0.0.1:$HANG/o/slow.wiki.git"
  hook_in slow start >/dev/null; cs="$work/claude/projects/slow"
  git config --global --unset url."$work/srv/slow.wiki.git".insteadOf
  echo slow > "$cs/memory/project_slow.md"; t0=$SECONDS; hook_in slow stop MEMORY2WIKI_TIMEOUT=2; rc=$?; dt=$((SECONDS - t0))
  check "D2 a wiki that never answers: stop returns at the time limit, the note kept here" '[ $rc -eq 0 ] && [ $dt -le 7 ] && [ "$(ahead "$cs")" = 1 ]'
fi
new_wiki "$work/srv/par.wiki.git"; new_project par "$work/srv/par.git"; hook_in par start >/dev/null; cp="$work/claude/projects/par"
rcs=0; for round in 1 2 3; do # eight sessions of one project end a turn at once, each with a note of its own
  pids=; for i in 1 2 3 4 5 6 7 8; do
    ( echo "$round $i" > "$cp/memory/project_r${round}_$i.md"; hook_in par stop ) 2>>"$work/par.err" & pids="$pids $!"
  done
  for p in $pids; do wait "$p" || rcs=1; done
done
all_pushed() { local r i; for r in 1 2 3; do for i in 1 2 3 4 5 6 7 8; do
  in_wiki "$work/srv/par.wiki.git" "memory/project_r${r}_$i.md" || return 1; done; done; }
check "D5/A2.2 eight Stops at once, three times: all exit 0 with no git lock errors" '[ $rcs = 0 ] && [ ! -s "$work/par.err" ]'
check "D5/A2.2 eight Stops at once, three times: every note pushed, nothing unpushed, no lock left" 'all_pushed && [ "$(ahead "$cp")" = 0 ] && [ ! -e "$cp/.memory2wiki.lock" ] && [ ! -e "$cp/.git/index.lock" ]'
echo stale > "$cp/memory/project_stale.md"; mkdir "$cp/.memory2wiki.lock"; (exit 0) & dead=$!; wait $dead
echo $dead > "$cp/.memory2wiki.lock/pid"; hook_in par stop
check "D5 a lock left by a run that died is taken over" 'in_wiki "$work/srv/par.wiki.git" memory/project_stale.md && [ ! -e "$cp/.memory2wiki.lock" ]'
sleep 30 & holder=$!; mkdir "$cp/.memory2wiki.lock"; echo $holder > "$cp/.memory2wiki.lock/pid"
echo held > "$cp/memory/project_held.md"; t0=$SECONDS; hook_in par stop MEMORY2WIKI_TIMEOUT=1; dt=$((SECONDS - t0))
check "D5 a lock held by a live run: stop waits its time limit, then leaves without touching anything" '[ $dt -le 4 ] && ! in_wiki "$work/srv/par.wiki.git" memory/project_held.md && [ "$(cat "$cp/.memory2wiki.lock/pid")" = "$holder" ]'
kill $holder; wait $holder 2>/dev/null; hook_in par stop
check "D5 once that run is gone, the next run pushes the note" 'in_wiki "$work/srv/par.wiki.git" memory/project_held.md'

# --- A2.6: what start prints ------------------------------------------------------------------------------------
new_wiki "$work/srv/big.wiki.git" "$(for i in $(seq 250); do echo "- line $i"; done)"; new_project big "$work/srv/big.git"
out=$(hook_in big start)
check "A2.6 start prints at most 200 lines of the index, and says so" '[ "$(printf "%s\n" "$out" | grep -c "^- line")" = 200 ] && printf "%s" "$out" | grep -q "first 200 of 250 lines"'
out=$(hook_in big start)
check "A2.6 start does not print the index again when it did not change" '[ -z "$out" ]'

# --- one memory folder per repository: worktree and subfolder sessions use the main checkout's folder ----------------
slug() { (cd "$1" && pwd -P) | sed 's/[^A-Za-z0-9]/-/g'; }
new_wiki "$work/srv/wtm.wiki.git"; git init -q --bare "$work/srv/wtm.git"; new_project wtm "$work/srv/wtm.git"
mkdir "$work/wtm/sub"; echo x > "$work/wtm/sub/f"; git -C "$work/wtm" add -A; git -C "$work/wtm" commit -qm code
git -C "$work/wtm" worktree add -q "$work/wtm-feature" 2>/dev/null
cmain="$work/claude/projects/$(slug "$work/wtm")"; cwt="$work/claude/projects/$(slug "$work/wtm-feature")"; mkdir -p "$cwt"
session() { # <checkout dir> <transcript folder> <start|stop>
  printf '{"session_id":"s","transcript_path":"%s/s.jsonl","cwd":"%s"}' "$2" "$1" | CLAUDE_PROJECT_DIR="$1" "$hook" "$3"
}
session "$work/wtm-feature" "$cwt" start >/dev/null
check "worktree session: the wiki goes into the main checkout's memory folder, not the worktree's" '[ -f "$cmain/memory/reference_canary.md" ] && [ ! -e "$cwt/.git" ] && [ ! -e "$cwt/memory" ]'
echo wt > "$cmain/memory/project_from_worktree.md"; session "$work/wtm-feature" "$cwt" stop
check "worktree session: its Stop pushes the memory it wrote" 'in_wiki "$work/srv/wtm.wiki.git" memory/project_from_worktree.md'
csub="$work/claude/projects/$(slug "$work/wtm/sub")"; mkdir -p "$csub"
echo sub > "$cmain/memory/project_from_sub.md"; session "$work/wtm/sub" "$csub" stop
check "subfolder session: same memory folder, its Stop pushes" 'in_wiki "$work/srv/wtm.wiki.git" memory/project_from_sub.md && [ ! -e "$csub/.git" ]'

# --- autoMemoryDirectory moves the memory folder: then memory2wiki does nothing -------------------------------------
mkdir -p "$work/wtm/.claude"; printf '{"autoMemoryDirectory": "~/notes/wtm"}\n' > "$work/wtm/.claude/settings.local.json"
before=$(git -C "$work/srv/wtm.wiki.git" rev-parse main)
out=$(session "$work/wtm" "$cmain" start); echo amd > "$cmain/memory/project_amd.md"; session "$work/wtm" "$cmain" stop
check "autoMemoryDirectory set: start says so in one line, and nothing is synced" '[ "$(lines "$out")" = 1 ] && printf "%s" "$out" | grep -q autoMemoryDirectory && [ "$before" = "$(git -C "$work/srv/wtm.wiki.git" rev-parse main)" ]'
rm "$work/wtm/.claude/settings.local.json"

# --- the index is printed with Claude Code's own cap: 200 lines or 25 KB -----------------------------------------
new_wiki "$work/srv/wide.wiki.git" "$(for i in $(seq 150); do printf -- '- line %03d %0200d\n' "$i" 0; done)"
new_project wide "$work/srv/wide.git"; out=$(hook_in wide start)
check "start prints at most 25 KB of the index, and says so" '[ "$(printf "%s" "$out" | wc -c)" -le 26000 ] && printf "%s" "$out" | grep -q "first 25 KB"'

# --- D6-D8: plugin layout, license, README ---------------------------------------------------------------------
if command -v python3 >/dev/null 2>&1; then
  jq_() { python3 -I -c 'import json, sys; d = json.load(open(sys.argv[1])); print(eval(sys.argv[2]))' "$1" "$2" 2>/dev/null; }
  pl=$(jq_ "$here/.claude-plugin/marketplace.json" '[p["source"] for p in d["plugins"] if p["name"] == "memory2wiki"][0]')
  check "D6 the marketplace lists memory2wiki, and its plugin.json names it" '[ "$(jq_ "$here/$pl/.claude-plugin/plugin.json" "d[\"name\"]")" = memory2wiki ]'
  hj="$here/plugins/memory2wiki/hooks/hooks.json"
  check "D6 hooks.json runs the script from the plugin root at SessionStart and Stop, with time limits" '[ "$(jq_ "$hj" "d[\"hooks\"][\"SessionStart\"][0][\"hooks\"][0][\"command\"]")" = "bash \"\${CLAUDE_PLUGIN_ROOT}/hooks/memory2wiki.sh\" start" ] && [ "$(jq_ "$hj" "d[\"hooks\"][\"Stop\"][0][\"hooks\"][0][\"command\"]")" = "bash \"\${CLAUDE_PLUGIN_ROOT}/hooks/memory2wiki.sh\" stop" ] && [ "$(jq_ "$hj" "min(d[\"hooks\"][e][0][\"hooks\"][0][\"timeout\"] for e in (\"SessionStart\", \"Stop\"))")" -gt 0 ] && [ -f "$here/plugins/memory2wiki/hooks/memory2wiki.sh" ]'
else
  skip "D6 manifests" "no python3"
fi
check "D6 the repository runs no hook of its own (no .claude/ settings)" '[ ! -e "$here/.claude/settings.json" ] && [ ! -e "$here/.claude/hooks" ]'
check "D7 LICENSE is MIT, held by cycanics" '[ "$(head -n 1 "$here/LICENSE")" = "MIT License" ] && grep -q "^Copyright (c) 2026 cycanics$" "$here/LICENSE"'
check "D8 README: the public-wiki caveat comes first, with its history" 'head -n 8 "$here/README.md" | grep -q "the wiki of a public repository is public" && head -n 8 "$here/README.md" | grep -q "history"'
check "D8 README: opt-in, first page via the web interface, platforms tested" 'grep -q "git config memory2wiki.allowPublic true" "$here/README.md" && grep -qi "first page" "$here/README.md" && grep -qi "web interface" "$here/README.md" && grep -q "^## Tested" "$here/README.md"'

exit $failed
