# memory2wiki

**Claude Code's project memory as the project's wiki: visible, readable, separate from your branches.**

**Read this first: your memory goes where your wiki goes.** On GitHub, the wiki of a public repository is public, and so is its whole history. Everything Claude writes to memory there, with the names, hosts and paths in it, would be published, and deleting a note later does not remove it from the history. So memory2wiki checks at every session start whether the repository can be read without logging in, and does nothing for one that can, unless you opt in for that repository. On a private repository, everyone with access reads the memory of everyone who uses memory2wiki there, can change it, and what they write is loaded into your sessions.

On GitHub, wikis on private repositories need GitHub Pro, Team or Enterprise.

Claude Code keeps what it learns about a project in a `memory/` folder under `~/.claude/projects/`, on one machine. memory2wiki makes that folder the `memory/` folder of the project's wiki repository (`<origin>.wiki.git`): it pulls at session start and pushes at the end of each turn.

- **Visible.** The notes are wiki pages next to the code, not files in a dot-folder.
- **Readable.** You read them in the browser, and a note you fix there is loaded at the next session start.
- **Separate.** The wiki is its own git repository, so notes never show up in your branches, diffs or PRs.

The same memory also reaches every machine where you work on the repository.

```
/plugin marketplace add cycanics/memory2wiki
/plugin install memory2wiki@memory2wiki
```

Install it per repository: when `/plugin` asks, pick **Install for you, in this repo only (local scope)**, in each repository whose memory should go to its wiki. From a shell, in the checkout: `claude plugin install memory2wiki@memory2wiki --scope local`. The project scope enables it for everyone who opens the repository with Claude Code; the user scope enables it in every repository you open.

Hooks apply to sessions started after you install.

Requires `bash` and `git` 2.35 or later. Tested on Linux; written for macOS too, but untested there. On Windows it does nothing. `jq` or `python3` is used to read the hook input when present.

## What it does

| When | Action |
|---|---|
| Session start | Checks whether the repository is public (below). The first time, clones `<origin>.wiki.git` into Claude Code's folder for the project (`~/.claude/projects/<project>/`), with only `memory/` checked out and everything else in that folder ignored; if the wiki has no commits yet, pushes a first page `Home.md` that links to `memory/MEMORY.md`. After that, commits local changes, fetches, merges the wiki's changes and pushes anything not pushed yet. Prints `MEMORY.md` when this brought it in or changed it, capped as Claude Code loads it (200 lines or 25 KB). |
| End of each turn | If `memory/` changed, or earlier commits are not pushed yet: commits, fetches, merges, pushes. A turn with neither makes no network call. |

The wiki URL is the checkout's `origin` URL with `.wiki.git` in place of `.git`. Nothing else in Claude Code's folder for the project is tracked or pushed: transcripts stay local.

Claude Code keeps one memory folder per repository, so a session in a `git worktree` or in a subfolder of the checkout uses the main checkout's memory folder. memory2wiki syncs that folder from those sessions too. (When the main checkout's path has non-ASCII characters, or is long enough that Claude Code shortens its folder name, those sessions do nothing; sessions in the main checkout still sync.)

## Public repositories

At every session start, before anything else, memory2wiki runs an anonymous `git ls-remote` of the repository's HTTPS address. An SSH origin such as `git@github.com:o/r.git` is checked as `https://github.com/o/r.git`. The check uses no credential helper and none of your user or system git config (only your proxy and CA settings), with prompts off and a time limit.

| Answer | What memory2wiki does |
|---|---|
| Readable | Nothing. One line: `memory2wiki: github.com/o/r can be read without logging in, so its wiki is public too; memory stays on this machine. To sync it anyway: git config memory2wiki.allowPublic true` |
| Login required, or not found (401, 403, 404) | Syncs. |
| No answer: offline, timed out, or an address it does not understand | Nothing, for this session, with one line saying why. |
| The origin is a local path | Syncs. |

To sync a public repository anyway, opt in for that repository, in its checkout:

```bash
git config memory2wiki.allowPublic true
```

Only the repository's own git config counts; a `--global` setting is ignored. With the opt-in the check is skipped. Remove it with `git config --unset memory2wiki.allowPublic`.

If git can read a private repository without its credential helpers (for example through `~/.netrc`), the check sees it as public and memory stays local. Opt in if you know it is private.

## GitHub: create the first page in the web interface

GitHub creates a wiki's repository only when its first page is saved in the web interface. Until then the clone fails, each session start says so in one line, and memory stays on the machine. Enable the wiki in the repository settings, create any first page, and the next session start clones it. On hosts that serve an empty wiki repository, memory2wiki pushes the first page `Home.md` itself.

## Conflicts

When two machines change the same notes, nothing waits for a human and no conflict marker reaches the memory folder or the wiki:

- Markdown files merge line by line as a union (`*.md merge=union`, set in the clone's `.git/info/attributes`, not in the wiki). When both sides changed the same line, both versions of the line are kept.
- Local commits are rebased onto the wiki's. If the rebase stops, it is aborted and the two are merged instead, with the same union rule.
- A note deleted on one machine and changed on the other is kept. Two versions that cannot be merged line by line (a binary file) are both kept: the wiki's version is saved beside it as `<name>.conflict-<commit>.md`, and the next session start says so.
- If the merge still fails, it is aborted, local commits are kept and not pushed, and the next session start says where to resolve it.
- A sync interrupted in the middle of a rebase or merge is undone by the next run. Notes written meanwhile are kept and pushed, and a copy of `memory/` as it was is kept in `.git/memory2wiki-backup-<time>/`.

The price of the union: an index line changed on two machines appears twice, once per version, until you or Claude tidy it.

## Network, offline, several sessions

- **No prompts.** Git runs with terminal prompts and askpass programs off (`GIT_TERMINAL_PROMPT=0`, `GCM_INTERACTIVE=never`) and SSH in batch mode. Credentials must be available without asking (a credential helper, an SSH agent, a key without a passphrase); a wiki that needs anything else is reported as not reachable.
- **Time limits.** Each network call gets 15 seconds (set `MEMORY2WIKI_TIMEOUT` to change it; the first clone gets four times as much). The hooks themselves stop after 120 seconds at session start and 60 at the end of a turn.
- **Offline.** Commits stay local and are pushed by the next run that reaches the wiki, whether or not that turn changed memory.
- **Several sessions of one project.** One run at a time, through a lock directory, `.memory2wiki.lock`, in the project folder (`mkdir`-based, so it works on Linux and macOS). A run waits for it up to the time limit. A lock whose run is gone, or that is 10 minutes old, is taken over.

## Cases where it does nothing

| Case | Result |
|---|---|
| The repository can be read without logging in, and there is no opt-in | One line; memory stays local. |
| Whether it is public cannot be decided | One line; memory stays local this session. |
| The checkout has no `origin` remote | Memory stays local. |
| The wiki repository cannot be cloned | One line; memory stays local. |
| The memory folder already holds files and is not managed by memory2wiki | The folder is left as it is (see below). |
| `autoMemoryDirectory` is set in a Claude Code settings file | One line; Claude Code's memory is elsewhere. |
| The project folder already syncs with another repository's wiki | One line; nothing is synced. |
| The transcript path is not an absolute path under Claude Code's `projects/` folder (a Windows path, for example), or the memory folder would lie inside the checkout | Nothing at all. It never commits or pushes in your code repository. |

## Existing memory

A memory folder that already holds files is never touched. To move it into the wiki:

```bash
cd ~/.claude/projects/<project>
mv memory memory.local
# start a Claude Code session in the checkout: memory2wiki clones the wiki into memory/. Then:
cp -n memory.local/*.md memory/
# and merge memory.local/MEMORY.md into memory/MEMORY.md by hand
```

## Without the plugin system

Copy `plugins/memory2wiki/hooks/memory2wiki.sh` to `.claude/hooks/` in the repository, and add to `.claude/settings.json`:

```json
{
  "hooks": {
    "SessionStart": [{ "hooks": [{ "type": "command", "command": "bash \"$CLAUDE_PROJECT_DIR/.claude/hooks/memory2wiki.sh\" start", "timeout": 120 }] }],
    "Stop": [{ "hooks": [{ "type": "command", "command": "bash \"$CLAUDE_PROJECT_DIR/.claude/hooks/memory2wiki.sh\" stop", "timeout": 60 }] }]
  }
}
```

Committed, this enrolls everyone who opens the repository with Claude Code and accepts its workspace trust prompt.

## Data and removal

In `~/.claude/projects/<project>/`: `.git` (the wiki clone, with `info/exclude` and `info/attributes`) and memory2wiki's state in it (`memory2wiki-ok`, `memory2wiki-notes`, `memory2wiki-backup-*`). `.memory2wiki.lock` exists only while a run is going on. Uninstalling the plugin stops the hooks; delete `~/.claude/projects/<project>/.git` to stop tracking, and the memory files stay where they are. The wiki keeps its history: removing a note removes it from the wiki's pages, not from its history.

## Tested

- **Linux** (Ubuntu 24.04, bash 5.2, git 2.43): `tests/test-hooks.sh`, against local bare repositories and a local HTTP server that plays a public repository, one that asks for a login, one that never answers, and a closed port. Not against a wiki on a real host.
- **macOS**: written for bash 3.2 and the BSD tools (no `timeout` needed, a `mkdir` lock), but not tested.
- **Windows**: not supported. A Windows-style transcript path is refused, so it does nothing.

On a local repository, a turn with no memory change takes about 30 ms and a turn with one about 80 ms. Against a real host, a turn that changed memory adds one fetch and one push round trip, and each session start one anonymous `ls-remote`.

## Tests

```bash
bash tests/test-hooks.sh   # needs git; the HTTP-server checks also need python3
```

## License

MIT
