#!/usr/bin/env python3
"""Claude Code settings between Macs (SETTINGS in the config; off unless chosen).

SETTINGS=off | all | a list of parts. "all" is ALL below; the parts of EXPLICIT travel only if named:
plugins (caches, big), settings.local.json, and .env — files that look like secrets, inside the parts
chosen. Each file is one object, ss:settings/<path under ~/.claude>, a tree of its own: the session trees,
the storage format and older versions of sessync know nothing of it.

Unlike transcripts these files are rewritten in place, so a file is one of two versions and never merged.
STATE keeps the sha256 of what was last the same here and in the storage, for a three-way comparison:
  - changed on one side only — it goes to the other;
  - changed on both — the newer one keeps the name, the other becomes <file>.conflictN on this Mac;
  - no state yet and the two differ — the storage's version keeps the name (a Mac that joins must not
    overwrite the settings of the others), this Mac's own becomes the copy;
  - deleted on one side, unchanged on the other — deleted there, after a copy to ss:trash/<date>/settings/;
    changed on the other — the change wins and the file comes back;
  - more than --max-delete percent deleted at once — exit code 3, nothing is changed (deletes --undo / --apply).
A part that is no longer chosen is forgotten in STATE, never deleted anywhere.
Just before writing, the storage is listed again, and what another Mac has changed since waits for the next
run. A window stays between that list and rclone copy (seconds): a storage has no "write if unchanged" that
rclone could use. Two Macs that send the same file in it — the last one wins there, and the other takes that
version with its next sync: its own is replaced without a conflict copy.

settings.json is not the same file on every Mac. In the storage it has no hooks of sessync (their path
depends on how it was installed) and no cleanupPeriodDays (each Mac keeps its own, sessync raises it);
paths under the home folder are under the storage's home folder. When it arrives, this Mac's own come back in, and
the previous file is kept as settings.json.bak-sessync-<time> (the last BACKUPS of them). Without anything of the user's in it, it
counts as absent.

Links: a part that is itself a link (a dotfiles folder) is followed, a link inside a part is not: it is
neither sent nor written through. The executable bit doesn't travel; a new file that starts with "#!" gets it.

  settings.py parts VALUE                     the value as it is kept in the config; code 2 — a mistake in it
  settings.py show VALUE CFG                  "files bytes", then what is left out: reason, path
  settings.py git CFG                         the git repository that already keeps ~/.claude, if there is one
  settings.py sync VALUE CFG REMOTE STATE --home H --canon H --work DIR --trash REMOTE …
                                              prints "sent received bytes-sent bytes-received"
  settings.py put KEY FILE CFG --home H --canon H    sessync restore: a file from the trash; code 4 — exists
"""
import argparse
import fnmatch
import hashlib
import json
import os
import re
import shutil
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # run with -I: lib/ is not on the path
import engine  # noqa: E402
from engine import Fail, listing, log, mtime_of, rclone, tx, unsafe  # noqa: E402

ALL = ("CLAUDE.md", "settings.json", "keybindings.json", "skills", "agents", "commands", "rules", "hooks",
       "output-styles")
EXPLICIT = ("plugins", "settings.local.json", ".env")
FOLDERS = ("skills", "agents", "commands", "rules", "hooks", "output-styles", "plugins")
JUNK_DIRS = (".git", "node_modules", ".venv", "venv", "__pycache__")
JUNK = (".DS_Store", "*.sessync.tmp", "*.bak-sessync-*", "*.pyc", "*.conflict[0-9]", "*.conflict[0-9][0-9]")
SECRET = (".env", ".env.*", "*.env", ".envrc", ".netrc", ".npmrc", ".pypirc", "*.pem", "*.key", "*.p12", "id_rsa*",
          "id_dsa*", "id_ecdsa*", "id_ed25519*", "*credentials*.json", "client_secret*.json", "token.json", "*.token", "secrets",
          "secrets.*")
BACKUPS = 10   # copies of settings.json (.bak-sessync-<time>) that stay
OURS = re.compile(r"(cc-sync|sessync) hook")


def parse(value):
    """The chosen parts, in a fixed order; Fail — a word that is not a part."""
    words = [w.rstrip("/") for w in re.split(r"[\s,]+", value or "") if w]
    if not words or words == ["off"]:
        return []
    chosen = set()
    for w in words:
        if w == "all":
            chosen.update(ALL)
        elif w in ALL or w in EXPLICIT:
            chosen.add(w)
        else:
            raise Fail(tx("no such part of the settings: ", "нет такой части настроек: ") + w + tx("; there are: ", "; есть: ")
                       + "off, all, " + ", ".join(ALL + EXPLICIT))
    if chosen == {".env"}:
        raise Fail(tx(".env goes only with other parts: it is about the files inside them",
                      ".env — только вместе с другими частями: это файлы внутри них"))
    return [p for p in ALL + EXPLICIT if p in chosen]


def kept(parts):
    """The parts as they are written to the config."""
    if not parts:
        return "off"
    if set(ALL) <= set(parts):
        parts = ["all"] + [p for p in parts if p not in ALL]
    return ",".join(parts)


def match(name, patterns):
    return any(fnmatch.fnmatchcase(name.lower(), p.lower()) for p in patterns)


def why_not(key, parts):
    """Why a path is not synced with these parts: "part", "junk", "secret"; None — it is."""
    comps = key.split("/")
    top = comps[0]
    if unsafe(key) or "\n" in key or top not in parts or top == ".env" or (len(comps) > 1) != (top in FOLDERS):
        return "part"
    if any(c in JUNK_DIRS for c in comps[:-1]) or match(comps[-1], JUNK):
        return "junk"
    if ".env" not in parts and any(match(c, SECRET) for c in comps[1:]):
        return "secret"
    return None


def is_json(key):
    """Files that are compared and translated as JSON: Claude Code's own, with paths in them."""
    return key in ("settings.json", "settings.local.json") or bool(re.match(r"^plugins/[^/]+\.json$", key))


def swap(x, a, b):
    """Paths under the home folder a → under b, in every string: only a whole path, not /Users/ann in /Users/anna."""
    if a == b:
        return x
    if isinstance(x, str):
        return re.sub(r"(?<![\w.-])" + re.escape(a) + r"(?![\w.-])", lambda _: b, x)
    if isinstance(x, list):
        return [swap(v, a, b) for v in x]
    if isinstance(x, dict):
        return {swap(k, a, b): swap(v, a, b) for k, v in x.items()}
    return x


def split_hooks(d):
    """settings.json's hooks → (the user's, sessync's own), both {event: [group, …]}."""
    rest, own = {}, {}
    hooks = d.get("hooks")
    for event, groups in (hooks.items() if isinstance(hooks, dict) else ()):
        if not isinstance(groups, list):
            rest[event] = groups
            continue
        for g in groups:
            hs = g.get("hooks") if isinstance(g, dict) else None
            if not isinstance(hs, list):
                rest.setdefault(event, []).append(g)
                continue
            mine = [h for h in hs if isinstance(h, dict) and OURS.search(str(h.get("command") or ""))]
            other = [h for h in hs if h not in mine]
            if other or not mine:
                rest.setdefault(event, []).append(dict(g, hooks=other))
            if mine:
                own.setdefault(event, []).append(dict(g, hooks=mine))
    return rest, own


def dump(d):
    return (json.dumps(d, ensure_ascii=False, indent=2) + "\n").encode("utf-8", "surrogatepass")


def load(data, key):
    try:
        d = json.loads(data.decode("utf-8"))
    except ValueError:
        d = None
    if not isinstance(d, dict):
        raise Fail(key + tx(": an error in the JSON — left alone", ": ошибка в JSON — не трогаю"))
    return d


def to_storage(key, data, home, canon):
    """A file here → its bytes in the storage; None — nothing of the user's in it (settings.json)."""
    if not is_json(key):
        return data
    d = load(data, key)
    if key == "settings.json":
        rest, own = split_hooks(d)
        if own:
            d["hooks"] = rest
        if not d.get("hooks", True):
            del d["hooks"]
        d.pop("cleanupPeriodDays", None)
        if not d:
            return None
    return dump(swap(d, home, canon))


def to_here(key, data, home, canon, now):
    """The storage's bytes → the file here; now — what is here (settings.json: its own hooks and retention stay)."""
    if not is_json(key):
        return data
    d = swap(load(data, key), canon, home)
    if key == "settings.json":
        old = load(now, key) if now else {}
        d.pop("cleanupPeriodDays", None)
        if "cleanupPeriodDays" in old:
            d["cleanupPeriodDays"] = old["cleanupPeriodDays"]
        rest, _ = split_hooks(d)   # hooks of sessync never come from the storage
        for event, groups in split_hooks(old)[1].items():
            rest[event] = (rest[event] if isinstance(rest.get(event), list) else []) + groups
        d.pop("hooks", None)
        if rest:
            d["hooks"] = rest
    return dump(d)


def digest(key, data):
    """sha256 of the storage form. JSON — of its content: the order of keys and spaces don't count."""
    if is_json(key):
        data = json.dumps(load(data, key), sort_keys=True).encode()
    return hashlib.sha256(data).hexdigest()


def path_of(cfg, key):
    """Where a file is here; a part that is a link itself — where it leads."""
    top, _, rest = key.partition("/")
    p = os.path.realpath(os.path.join(cfg, top))
    return os.path.join(p, rest) if rest else p


def read(path):
    try:
        with open(path, "rb") as f:
            return f.read()
    except (FileNotFoundError, NotADirectoryError):
        return None


def blocked(cfg, key):
    """This path can't be read or written here as a plain file: a dangling link, a link inside a part, a
    folder where the file should be or a file where a folder should."""
    top, _, rest = key.partition("/")
    p = os.path.join(cfg, top)
    if os.path.islink(p) and not os.path.exists(p):
        return True
    p = os.path.realpath(p)
    comps = rest.split("/") if rest else []
    for c in comps:
        if os.path.lexists(p) and not os.path.isdir(p):
            return True
        p = os.path.join(p, c)
        if os.path.islink(p):
            return True
    return os.path.lexists(p) and not os.path.isfile(p)


def scan(cfg, parts, left=None):
    """The files of the chosen parts here: {key: path}. left — a list for what is left out: (reason, key)."""
    found = {}

    def fail(e):   # a folder that can't be read is not a folder whose files were deleted
        if not isinstance(e, FileNotFoundError):
            raise e

    def skip(reason, key):
        if left is not None and reason not in ("junk", "part"):
            left.append((reason, key))

    for part in parts:
        p = path_of(cfg, part)
        if part == ".env":
            continue
        if part not in FOLDERS:
            if os.path.isfile(p):
                found[part] = p
            continue
        for d, dirs, files in os.walk(p, onerror=fail):
            rel = os.path.relpath(d, p)
            rel = part if rel == "." else part + "/" + rel
            for n in list(dirs):
                if n in JUNK_DIRS:
                    dirs.remove(n)
                elif os.path.islink(os.path.join(d, n)):
                    dirs.remove(n)
                    skip("link", rel + "/" + n)
            for n in files:
                key, q = rel + "/" + n, os.path.join(d, n)
                reason = why_not(key, parts) or ("link" if os.path.islink(q) else None if os.path.isfile(q) else "junk")
                if reason:
                    skip(reason, key)
                else:
                    found[key] = q
    return found


def back_up(path):
    """A copy next to the file, and only the last BACKUPS copies stay (install and sessync's own count too)."""
    shutil.copy2(path, path + time.strftime(".bak-sessync-%Y%m%d-%H%M%S"))
    d, name = os.path.split(path)
    old = re.compile(re.escape(name) + r"\.bak-sessync-\d{8}-\d{6}")
    for n in sorted(n for n in os.listdir(d) if old.fullmatch(n))[:-BACKUPS]:
        try:
            os.unlink(os.path.join(d, n))
        except OSError as e:
            log(tx("settings: an old copy stays: ", "настройки: старая копия осталась: ") + str(e))


def write(path, data, seen, backup=False):
    """data into path, only if what is there is still what was seen (None — nothing). False — it changed.
    backup — keep the previous file (settings.json; path is where a link leads, its name may be another)."""
    if read(path) != seen:
        return False
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".sessync.tmp"
    with open(tmp, "wb") as f:
        f.write(data)
    if seen is not None:
        shutil.copymode(path, tmp)
    elif data.startswith(b"#!"):
        os.chmod(tmp, 0o700)
    if backup and seen is not None:
        back_up(path)
    os.replace(tmp, path)
    return True


def keep_copy(path, data):
    """data next to path as <file>.conflictN; the copy that already holds it, if an interrupted run left one."""
    n = 1
    while True:
        p = f"{path}.conflict{n}"
        if not os.path.lexists(p):
            break
        if read(p) == data:
            return p
        n += 1
    with open(p, "xb") as f:
        f.write(data)
    return p


class Sync:
    def __init__(self, a, parts):
        self.a, self.parts = a, parts
        self.cfg, self.work = a.cfg, a.work
        try:
            with open(a.state, encoding="utf-8") as f:
                self.st = json.load(f)["files"]
        except FileNotFoundError:
            self.st = {}
        self.st = {k: v for k, v in self.st.items() if why_not(k, parts) is None}
        self.up = self.down = self.bup = self.bdown = 0
        self.held = False

    def save(self):
        tmp = self.a.state + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump({"files": self.st}, f)
        os.replace(tmp, self.a.state)

    def list(self):
        return {it["Path"]: [it["Size"], it["ModTime"]] for it in listing(self.a.remote)
                if why_not(it["Path"], self.parts) is None}

    def hold(self, key, why):
        log(tx("settings: skipped ", "настройки: пропущено ") + f"{key}: {why}")

    def names(self, keys):
        lst = os.path.join(self.work, "names.txt")
        with open(lst, "w", encoding="utf-8") as f:
            f.write("".join(k + "\n" for k in keys))
        return lst

    def run(self):
        shutil.rmtree(self.work, ignore_errors=True)
        os.makedirs(self.work)
        try:
            return self.sync()
        finally:
            shutil.rmtree(self.work, ignore_errors=True)

    def sync(self):
        a = self.a
        remote = self.list()
        here, raw, skip = {}, {}, set()   # sha of the storage form; bytes as they are; keys left for another time
        for key, path in scan(self.cfg, self.parts).items():
            data = read(path)
            if data is None:
                continue
            raw[key] = data
            try:
                x = to_storage(key, data, a.home, a.canon)
                if x is not None:
                    here[key] = digest(key, x)
            except Fail as e:
                self.hold(key, e)
                skip.add(key)
        for key in set(remote) | set(self.st):
            if key not in raw and blocked(self.cfg, key):
                self.hold(key, tx("a link or a folder is in its place here", "на его месте здесь ссылка или папка"))
                skip.add(key)

        # What changed in the storage since the last run is downloaded and compared by its content
        there, inc = {}, os.path.join(self.work, "in")
        for key, rid in remote.items():
            st = self.st.get(key)
            if st and st[1] == rid:
                there[key] = st[0]
        need = [k for k in remote if k not in there and k not in skip]
        if need:
            rclone("copy", a.remote, inc, "--files-from-raw", self.names(need), "--no-traverse")
        for key in need:
            data = read(os.path.join(inc, key))
            try:
                if data is None:   # deleted meanwhile
                    skip.add(key)
                else:
                    there[key] = digest(key, data)
            except Fail as e:
                self.hold(key, e)
                skip.add(key)

        put, get, conflict, del_there, del_here = [], [], [], [], []
        known = len(self.st)
        for key in sorted((set(here) | set(remote) | set(self.st)) - skip):
            l, r = here.get(key), there.get(key)
            s = self.st[key][0] if key in self.st else None
            if l == r:
                if l is None:
                    self.st.pop(key, None)
                else:
                    self.st[key] = [l, remote[key]]
            elif l is None:
                (get if s is None or r != s or a.mode == "resync" else del_there).append(key)
            elif r is None:
                (put if s is None or l != s or a.mode == "resync" else del_here).append(key)
            elif s == l:
                get.append(key)
            elif s == r:
                put.append(key)
            else:
                conflict.append((key, s is not None and self.newer_here(key, remote[key])))

        if a.mode != "apply" and known:   # the engine's log line: sessync deletes reads it
            for side, keys in (("Path1", del_there), ("Path2", del_here)):
                if len(keys) * 100 > a.max_delete * known:
                    log(f"ERROR : too many deletes (>{a.max_delete}%, {len(keys)} of {known}) on {side}. "
                        "Run with --force if desired.")
                    if side == "Path1" and a.deleted_out:
                        with open(a.deleted_out, "a", encoding="utf-8") as f:
                            f.write("".join(k + "\n" for k in keys))
                    return 3

        # Files are replaced in place: just before writing to the storage, look again — another Mac may
        # have written since. Such files wait for the next run
        up = put + [k for k, mine in conflict if mine] + del_there
        if up:
            again = self.list()
            moved = {k for k in up if again.get(k) != remote.get(k)}
            put = [k for k in put if k not in moved]
            del_there = [k for k in del_there if k not in moved]
            conflict = [c for c in conflict if c[0] not in moved]

        for key, mine in conflict:
            path = path_of(self.cfg, key)
            other = self.fetched(key, raw.get(key)) if mine else raw[key]
            copy = keep_copy(path, other)
            if a.conflicts_out:
                with open(a.conflicts_out, "a", encoding="utf-8") as f:
                    f.write(copy + "\n")
            log(tx("settings: changed on two Macs: ", "настройки: менялось на двух Mac: ") + key
                + tx(", the other version: ", ", другая версия: ") + copy)
            (put if mine else get).append(key)

        self.receive(get, raw, need, inc, there, remote)
        self.send(put, raw, here)
        self.delete_there(del_there)
        self.delete_here(del_here, raw)
        self.save()
        print(self.up, self.down, self.bup, self.bdown)
        return 0

    def newer_here(self, key, rid):
        t = mtime_of(rid[1])
        return t is not None and os.stat(path_of(self.cfg, key)).st_mtime > t

    def fetched(self, key, now):
        """The storage's version (downloaded for the comparison) as the file would be here."""
        return to_here(key, read(os.path.join(self.work, "in", key)), self.a.home, self.a.canon, now)

    def receive(self, keys, raw, need, inc, there, remote):
        rest = [k for k in keys if k not in need]   # unchanged in the storage: brought back (deletes --undo)
        if rest:
            rclone("copy", self.a.remote, inc, "--files-from-raw", self.names(rest), "--no-traverse")
        for key in keys:
            if read(os.path.join(inc, key)) is None:
                continue
            data = self.fetched(key, raw.get(key))
            if not write(path_of(self.cfg, key), data, raw.get(key), key == "settings.json"):
                continue   # changed here during the run: compared again next time
            self.st[key] = [there[key], remote[key]]
            self.save()
            self.down += 1
            self.bdown += len(data)
            log(tx("settings: received ", "настройки: получено ") + key)

    def send(self, keys, raw, here):
        out = os.path.join(self.work, "out")
        for key in keys:
            data = to_storage(key, raw[key], self.a.home, self.a.canon)
            p = os.path.join(out, key)
            os.makedirs(os.path.dirname(p), exist_ok=True)
            with open(p, "wb") as f:
                f.write(data)
            self.bup += len(data)
        if not keys:
            return
        rclone("copy", out, self.a.remote, "--no-check-dest")
        for key in keys:
            # No size and time of the object: another Mac may write right after this one. The next run
            # reads it once and compares the content
            self.st[key] = [here[key], None]
            log(tx("settings: sent ", "настройки: отправлено ") + key)
        self.up += len(keys)

    def delete_there(self, keys):
        if not keys:
            return
        lst = self.names(keys)
        rclone("copy", self.a.remote, self.a.trash, "--files-from-raw", lst, "--no-traverse", "--ignore-times")
        rclone("delete", self.a.remote, "--files-from-raw", lst)
        for key in keys:
            self.st.pop(key, None)
            log(tx("settings: deleted here, moved to the trash: ", "настройки: удалено здесь, убрано в корзину: ") + key)

    def delete_here(self, keys, raw):
        for key in keys:
            path = path_of(self.cfg, key)
            if key == "settings.json":   # this Mac's hooks and retention stay
                if not write(path, to_here(key, b"{}", self.a.home, self.a.canon, raw[key]), raw[key], True):
                    continue
            else:
                if read(path) != raw[key]:
                    continue
                os.unlink(path)
                d, top = os.path.dirname(path), path_of(self.cfg, key.split("/")[0])
                while d.startswith(top + os.sep):
                    try:
                        os.rmdir(d)
                    except OSError:
                        break
                    d = os.path.dirname(d)
            self.st.pop(key, None)
            log(tx("settings: deleted on another Mac (sessync trash): ", "настройки: удалено на другом Mac (sessync trash): ") + key)


def cmd_put(a):
    if why_not(a.key, ALL + EXPLICIT) is not None or blocked(a.cfg, a.key):
        raise Fail(tx("can't be put here: ", "сюда не положить: ") + a.key)
    path, new = path_of(a.cfg, a.key), read(a.file)
    now = read(path)
    if now is not None and to_storage(a.key, now, a.home, a.canon) is not None:
        return 4
    return 0 if write(path, to_here(a.key, new, a.home, a.canon, now), now,
                      a.key == "settings.json") else 4


def cmd_git(cfg):
    for p in [cfg] + [os.path.join(cfg, x) for x in ("settings.json", "CLAUDE.md", "skills")]:
        d = os.path.realpath(p)
        while d != os.path.dirname(d):
            if os.path.lexists(os.path.join(d, ".git")):
                print(d)
                return 0
            d = os.path.dirname(d)
    return 1


def main():
    os.umask(0o077)
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd")
    p = sub.add_parser("parts")
    p.add_argument("value")
    p = sub.add_parser("show")
    p.add_argument("value")
    p.add_argument("cfg")
    p = sub.add_parser("git")
    p.add_argument("cfg")
    p = sub.add_parser("sync")
    for name in ("value", "cfg", "remote", "state"):
        p.add_argument(name)
    p.add_argument("--home", required=True)
    p.add_argument("--canon", required=True)
    p.add_argument("--work", required=True)
    p.add_argument("--trash", required=True)
    p.add_argument("--mode", choices=("normal", "resync", "apply"), default="normal")
    p.add_argument("--max-delete", type=int, default=50)
    p.add_argument("--deleted-out")
    p.add_argument("--conflicts-out")
    p.add_argument("--log")
    p = sub.add_parser("put")
    for name in ("key", "file", "cfg"):
        p.add_argument(name)
    p.add_argument("--home", required=True)
    p.add_argument("--canon", required=True)
    a = ap.parse_args()
    if not a.cmd:
        ap.error(tx("a command is needed: parts, show, git, sync or put", "нужна команда: parts, show, git, sync или put"))
    engine.LOG = getattr(a, "log", None)
    if hasattr(a, "home"):
        a.home, a.canon = a.home.rstrip("/"), a.canon.rstrip("/")
    try:
        if a.cmd == "git":
            return cmd_git(a.cfg)
        if a.cmd == "put":
            return cmd_put(a)
        parts = parse(a.value)
        if a.cmd == "parts":
            print(kept(parts))
        elif a.cmd == "show":
            left = []
            found = scan(a.cfg, parts, left)
            print(len(found), sum(os.path.getsize(x) for x in found.values()))
            for reason, key in sorted(left):
                print(reason + "\t" + "".join(c if c.isprintable() else "?" for c in key))
        else:
            os.makedirs(os.path.dirname(a.state), exist_ok=True)
            return Sync(a, parts).run()
        return 0
    except (Fail, OSError, ValueError) as e:
        log(f"ERROR : settings: {e}")
        print(e, file=sys.stderr)
        return 2 if a.cmd == "parts" else 1


if __name__ == "__main__":
    sys.exit(main())
