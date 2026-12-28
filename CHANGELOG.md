# Changelog

## Unreleased

- Claude Code's settings can travel too, if you choose so: `sessync settings off`, `all`, or parts (`sessync settings
  skills CLAUDE.md`); `sessync setup` asks, the config keeps the choice (`SETTINGS=`), `sessync status` shows it.
  **The default is off: an existing installation doesn't change.** `plugins`, `settings.local.json` and files with
  secrets (`.env`…) travel only if named. In `settings.json` the sessync hooks and `cleanupPeriodDays` stay each Mac's
  own, home-folder paths are translated. A file changed on two Macs leaves a copy (`<file>.conflict1`), a deleted one
  goes to the trash, more than half gone at once stops with `sessync deletes`. Setup warns if `~/.claude` is in git.
  The storage format is the same: the settings are a separate tree that older versions don't see.
- Another storage (`sessync setup --storage`, or a new encryption password for one that was set up again) no longer
  loses what is not in it yet. Before, a session or a setting that only this Mac had counted as deleted on another Mac
  and was removed here, without a copy in the trash. Now the first sync with it joins both sides: sessions, prompt
  history and settings, nothing is deleted here or there, also if it is interrupted. Sessions forgotten with
  `sessync forget` stay forgotten. The same address with other keys changes nothing. An emptied storage is filled again.
- sessync knows a storage by an id kept inside it, not only by its address and password. If the storage was emptied and
  another Mac filled it again, if an rclone name leads to another account now, or if the address was changed before this
  update, the first sync joins both sides and deletes nothing. The first updated Mac makes the id; the others keep
  their state. The storage format is the same, older versions don't see the id. The README says what stays in the old
  storage: the trash, the originals of slimmed sessions, unfinished deletions.
- `sessync forget`: a session that is only on this Mac, not in the storage nor in its trash (never synced, or brought
  back with `sessync restore` before a move to another storage), is copied to the trash before it is deleted here; if
  that fails, it stays until the next sync. Before, it was gone for good. `forget --now` still leaves no copy, on any
  Mac and after a move: a second mark (`forgotten/<id>.now`) says so. Older versions don't see that mark, and a session
  they forgot with `--now` has none: another Mac that still has it may put a copy in the trash.
- `sessync forget` no longer loses lines written on a Mac after its last sync when the trash already has a shorter
  copy (the session was brought back and continued, or another Mac moved to a new storage first). The copy is compared
  by length and signature, not by name: what it lacks is added to the trash, also on the other Macs, and
  `sessync restore` brings back every line; a version that differs is kept as `<file>.conflict1`. While sync is off or
  fails, a session that the storage may not have whole is no longer deleted at once: it waits for the next sync.
  The storage format is the same. `forget --now` still leaves no copy, and with sync off its prompts are not kept.
- `sessync forget` no longer loses a line written while the session is being deleted: right before a file goes, its
  size and time are compared with what was checked. Changed — it stays, the command (or the sync) ends with an error
  and the next sync finishes it. `sessync forget` now also ends with an error code when the sync failed and the
  session stays here. Not for `--now`: no copy is wanted.
- `sessync forget`: a link inside a session's folder that leads elsewhere on another Mac is kept too, as
  `<link>.conflict1` in the trash; before, only its name was compared.
- `sessync forget <id> --now` after a forget with sync off deletes the prompts kept on this Mac for the trash.
- Settings: when `settings.json` is a link to a file with another name, its previous version is kept too; only the last
  10 such copies (`.bak-sessync-…`) stay. A `secrets` folder, `*.token`, `id_dsa` and `id_ecdsa` count as secrets.
- For your own status lines: `error` can now hold two more messages, about the settings only (the sessions are
  synced then, `last` is fresh); `conflicts` and the numbers in `last` include settings files when they are synced.
- One project in different folders on different Macs: `~/work = WORK` in the config of one Mac and
  `~/Projects = WORK` on the other, and a session from `~/work/site` opens from `~/Projects/site`; the
  prompt history is translated the same way. The longest folder wins. What is already in the storage
  moves to the name without loss or duplicates, also after an interruption. Paths that Claude Code
  shortens with a hash work inside a named folder. The first pair raises the storage format to 5:
  **update sessync on all Macs first** — versions 3.2.2 and older stop. Without pairs nothing changes.
- `sessync conflicts --delete` no longer says «Копии удалены» when a copy could not be removed. It names each file
  it failed on with the reason, keeps the conflict mark, and exits with code 1; copies that were removed stay removed.
- A sync no longer reports «sent 0, received 0» (in its summary, the log and `last`) when bash cannot create a
  temporary file (a full disk) although files did travel.

## 3.2.2 — 2026-12-20

- `sessync slim on` no longer holds up syncing. Automatic slimming runs only in background syncs (the timer, Claude
  Code hooks), never in `sessync` by hand or in a sync run again because one was asked for meanwhile. After at least
  one session it starts no new one once 2 minutes have passed, or as soon as another sync is waiting (a closing
  session, `claude -r`, `sessync` by hand); that sync then runs right after. The rest is slimmed in the next syncs.
  Before, one sync could slim up to 20 sessions (2 GB) in a row and hold the lock all that time.

## 3.2.1 — 2026-12-20

- `sessync slim` is several times faster: on a real storage a 140 MB session took 41 s instead of 7–10 min. The time went to the network, not to slimming: each original was
  uploaded and then downloaded back to be checked. Now the compressed original is checked here (it unpacks to the
  same bytes) and in the storage with `rclone cryptcheck`, which compares the storage's checksum without a download;
  a storage that gives no checksum is read back as before. Originals are compressed with zstd (`-9 --long=27`,
  all cores): about a second for 150 MB instead of 30 s with xz, and 15–20 % smaller. Originals written by 3.2.0
  (`.xz`) are read as before; without zstd an original is still written as `.xz`.
- `sessync find --raw` finds what slimming cut. The session's text without pictures stays on this Mac as a
  zstd-compressed copy (2–6 % of the session, `~/.cache/sessync/full/`), and ripgrep searches it as it is. A Mac
  that takes a slimmed session from another Mac makes the copy from its own original; `sessync slim index` makes
  the copies for sessions slimmed before (it downloads their originals once). `sessync forget` deletes the copy.
- zstd is a new dependency (`install.sh`, the Homebrew formula).

## 3.2.0 — 2026-12-20

- `sessync slim` makes old sessions lighter. Long tool output and input keep their first 1200 and last 400
  characters with a note, pictures become a text note; every line, uuid and the whole conversation stay, so
  `claude -r` and `sessync find` work as before. A typical old session gets 2–7 times smaller. Off unless turned
  on: `sessync slim --dry-run` shows what it would do, `slim run [N]` slims the N biggest sessions untouched for
  30 days, `slim on [DAYS]` does it during syncs (20 per run at most), `slim off`.
- Before a session is slimmed, its original goes to the storage (`originals/<date>/`, xz) and is read back and
  compared; the slimmed file is checked against it. The local file is replaced only if unchanged and not open,
  and keeps its time. Originals stay a year (`ORIGINALS_DAYS`), slimmed versions for good. `sessync original <id>`
  downloads one. `sessync forget` takes the original away too (to the trash, or at once with `--now`).
- Other Macs take a slimmed session with their next sync and keep the lines they appended to it meanwhile; a
  session open there waits until it closes.
- Storage format 4, written only by a Mac that slims: install 3.2 on all your Macs before turning slimming on —
  3.1 stops on format 4. A storage where nobody slims stays at format 3.

## 3.1.3 — 2026-11-22

- A file rewritten whole while a sync runs (a subagent's `.meta.json` that Claude Code rewrites as the subagent
  starts or finishes) no longer stops the whole run with "the file got shorter during the sync" and "did not
  finish (code 1)" in the status line. Such a file is left for the next run, and the rest goes as usual. A grown
  file was cut to the planned size before; now it isn't sent at all until the next run.

## 3.1.2 — 2026-11-22

- A failed upload no longer leaves conflict copies on a single Mac. When some files of a run failed to upload
  (a network error), the others did reach the storage, but none were recorded as sent. A file rewritten whole
  (a subagent's `.meta.json`) that changed again before the next run then met this Mac's own upload as another
  Mac's change, and a `.conflict1` copy appeared ("conflicts: 1" in the status line). Now, after such a failure,
  the whole files the storage holds with the size and time this Mac gave them are recorded as sent.

## 3.1.1 — 2026-11-21

- S3 storage is reached over HTTP/1.1 (`RCLONE_DISABLE_HTTP2`). Some S3 services close HTTP/2 connections with
  GOAWAY right after an upload's body was sent; rclone can't retry such a request, so the same files failed on
  every run ("http2: Transport received Server's graceful shutdown GOAWAY after Request.Body was written") and
  the status showed "did not finish (code 1)". Other rclone remotes are not changed.
- The sync lock holds the pid of its holder and is taken over only when that process is gone. Before, a lock
  older than 120 minutes was treated as left behind: a first run after moving project folders that took more than
  two hours got a second sync started next to it, in the same work folder. A process that lost the lock no longer
  removes it on exit. A lock left by an older version is still taken over after 120 minutes. A sync running for
  more than 3 hours is shown in the status line ("a sync has been running for more than 3 h"), and a lock held for
  a day is taken over even with its holder alive: a hung sync must not stop the archive silently.

## 3.1.0 — 2026-11-20

- A file other than a session that changed on two Macs (a subagent's `.meta.json`, a tool result) keeps the
  **newer** version under its name, not the bigger one: such files are rewritten whole, and the bigger
  version could be the older state (a subagent shown as still running after it finished). The other version
  stays next to it as `<name>.conflict1`, as before; with the same time on both Macs the bigger one wins.
  The storage now keeps such a file's own modification time.
- `sessync find` masks what looks like a key in its output: `sk-…`, `ghp_…`, `github_pat_…`, `AKIA…`, long base64
  and hex, values of `password=`, `token=`, `secret=`. `--no-mask` shows the text as it is. The mask is for the
  case when the output goes to a place that should not see secrets; it is not a guarantee that nothing is left.

## 3.0.2 — 2026-10-15

- A background session (`claude --bg`) is kept open under its own process, not the shared `claude daemon`:
  before, each new background session replaced the previous one's record, and the last one stayed
  "open" while the daemon lived, so `sessync forget` and lines from other Macs waited for it. Records
  left under the daemon's pid are removed by the hook.

## 3.0.1 — 2026-10-14

- Notifications go through [terminal-notifier](https://github.com/julienXX/terminal-notifier) 3 when it is
  installed (`brew install terminal-notifier`): on macOS 26 notifications sent with `osascript` are
  unreliable. Without it, sessync notifies as before. Repeated notifications replace the previous one.

## 3.0.0 — 2026-10-11

- `sessync forget <id>` deletes a session everywhere, for a conversation that was never meant to be
  kept: here and in the storage, on your other Macs with their next sync, its prompts in the prompt
  history on every Mac (with the text pasted into them), what Claude Code keeps of it outside the
  projects folder (`session-env`, `file-history`, `todos`, `debug`, `security`, its temporary
  folder), its text in the search index. The conversation and its prompts wait in the storage trash
  for `TRASH_DAYS` (30): `sessync restore <id>` brings them back on any Mac, and the other Macs get
  the session again. `--now` deletes it for good at once, its copies in the trash too. Inside a
  session, `! sessync forget` forgets that session once you leave it; until then it is not synced.
  `--cancel` changes your mind while nothing is deleted yet. `sessync status` shows sessions
  waiting for it, `sessync trash` marks forgotten ones.
- Storage format 3: marks of forgotten sessions (`forgotten/<id>`), and another Mac's prompt
  history follows its storage version even when it got shorter. sessync 2.x stops with "the storage
  is in a newer format — update sessync" instead of bringing forgotten prompts back: update every
  Mac.
- Fix: hooks start without `/usr/sbin` in `PATH`, so there sessync could not read the hardware UUID,
  and this Mac's prompt history went to a second file named without it.
- The engine's work folder — copies of what travelled, session text among them — is deleted at the
  end of every run instead of staying until the next one.

## 2.1.1 — 2026-10-11

- `claude -r` waits about a second instead of up to 20: the start hook checks only the resumed
  session against the storage (6 s at most), and the whole sync goes on in the background.
  `RESUME_CHECK=off` in the config turns the check off.
- The warning names the other Mac also when its lines went to the storage whole: the name comes from
  that Mac's prompt history, whose lines name their session.
- sessync keeps its own list of open sessions, from the hooks' input (documented by Claude Code),
  next to Claude Code's internal registry: if that one changes, open sessions are still left alone.
- A branch is made only if the session's lines carry its id the way sessync expects; otherwise the
  other version is kept as a copy, as before 2.1.0.

## 2.1.0 — 2026-10-11

- A session continued on two Macs between syncs now splits the way Claude Code's own `/branch`
  does: one branch keeps the session, the other becomes a session of its own, "<title> (Branch)",
  that `/resume`, `claude -r` and `sessync find` see. Before, the other version was a
  `<id>.jsonl.conflict1` copy that Claude Code didn't show. Every Mac makes the same branch, and a
  Mac whose branch already became a session appends to it instead of splitting again. A
  continuation of only Claude Code's service lines (a session opened and closed) is not worth a
  branch and is dropped. Other files still get `.conflictN` copies.
- The file of a session open in `claude` on this Mac is no longer changed: Claude Code works from
  what it read, and lines put under it would split the conversation inside the file, with one
  branch hidden. Lines from another Mac wait until the session closes; the end hook waits for
  `claude` to exit, then syncs.
- `claude -r` on a Mac with an older copy of the session: the start hook syncs first (Claude's first
  answer waits for hooks anyway, 20 s at most) and shows a warning with the command to open the
  latest version.
- `sessync` run by hand while a sync is running waits for it and then syncs, instead of leaving.
- `sessync conflicts` and `sessync status` list the sessions that split.
- Notifications pass their text to `osascript` as an argument, not inside the script.

## 2.0.1 — 2026-10-10

- Security: nothing is written outside `~/.claude/projects`. A path from the storage with `..` is
  skipped; a file is not written through a link to a folder elsewhere (links arrive from the storage
  as they are), checked right before each write, so a link received in the same sync counts too;
  a file that is itself a link here is not written through. Writing such things into the storage
  takes the encryption password, so this closes the way from one compromised Mac to the others.
  `sessync restore` checks the same.

## 2.0.0 — 2026-10-10

The tool is now **sessync** and is ready for other people's Macs.

- Homebrew: `brew install latark/tap/sessync`.
- One command: `sessync` (sync), `sessync find` (was `cc-find`), `sessync status`, … `install.sh`
  replaces the old `cc-sync`/`cc-find` links and hooks.
- English interface; Russian when the system language is Russian (`LANGUAGE=` in the config).
- Settings in `~/.config/sessync/config`, state in `~/.local/state/sessync/`, search index in
  `~/.cache/sessync/find` — no longer inside `~/.claude`. The status-line files keep their format.
- `sessync setup` asks where to keep the sessions: Cloudflare R2, Backblaze B2, Amazon S3, any
  S3-compatible service, or any rclone remote (Google Drive, Dropbox, OneDrive, SFTP, WebDAV…).
  No provider is assumed by default.
- Different user names on different Macs: the storage remembers the first Mac's home folder, and
  project folders (and project paths in the prompt history) are mapped between home folders.
- `sessync hooks install | remove`; the hook calls the installed command (Homebrew or
  `~/.local/bin`). `sessync setup` offers to add them.
- `sessync setup` and `sessync export` are tested in a terminal, for every kind of storage.
- `SESSYNC_PYTHON` picks the Python interpreter.
- Removed: the migration from 1.3 (rclone bisync).

## 1.4.1 — 2026-10-10

- A new base also removes tails that are off the chain.
- An attachment changed the same way on two Macs is not a conflict.
- Sessions verified after the move to 1.4 are checked by size and time from then on.
- Temporary files of interrupted runs are cleaned up after an hour.

## 1.4.0 — 2026-10-10

- Own sync engine instead of rclone bisync: a transcript is a base plus appended tails, so only new
  lines travel, Litestream-style. Tails are folded when a session goes quiet; a new base is sent when
  the tails grow as big as the base.
- Storage format 2 (in the check file); older versions stop on it.

## 1.3.0 and earlier

- rclone bisync with crypt, the trash, the mass-deletion stop (`deletes --undo/--apply`), retention
  fix, prompt-history merge, search, status line, `export` to the Passwords app.
