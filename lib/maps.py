"""Folder names shared by all Macs: `~/work = WORK` in the config (sessync 3.3, storage format 5).

Claude Code names a project folder after the absolute path (every character except letters and digits
becomes "-"), so one project under ~/work on one Mac and ~/Projects on another would be two. A pair
gives the folder a name; in the storage everything under it lies as @NAME<rest>:
    ~/work/app  →  -Users-alice-work-app  →  @WORK-app  →  -Users-alice-Projects-app
and in the prompt history the project is @NAME/app. Claude Code's own names start with "-", so the
two never meet. The longest folder wins: ~/work/site = SITE inside ~/work = WORK is @SITE.

The storage remembers which folders a name stands for (folders/<NAME>/<path>, under the storage's
home): so project folders sent before the pair was written are recognized and moved on any Mac, and
a Mac without a pair for a name uses the folder of the Mac that named it first.

A folder name doesn't say where the path had slashes: -Users-alice-work-old is ~/work/old or
~/work-old. The transcripts do — their "cwd". Names over 200 characters Claude Code cuts and ends
with a hash; there the whole path comes from "cwd" too.
"""
import hashlib
import json
import os
import re
import sys
import urllib.parse

RU = os.environ.get("SESSYNC_LANG") == "ru"
CUT = 200          # Claude Code: a longer folder name is its first 200 characters, "-" and a hash
REST = 150         # a longer rest is shortened in the storage: object names have a limit
NAME_RE = re.compile(r"^[A-Za-z0-9_]+$")
CWD_RE = re.compile(rb'"cwd":("(?:[^"\\]|\\.)*")')
HEAD = 1 << 20     # how much of a transcript is searched for "cwd"


def tx(en, ru):
    return ru if RU else en


def enc(path):
    """A path as Claude Code writes it in a folder name (JavaScript: per UTF-16 unit)."""
    return re.sub(r"[^A-Za-z0-9]", lambda m: "-" * (2 if ord(m[0]) > 0xFFFF else 1), path)


def short(path):
    """The project folder name of a path, the long one cut the way Claude Code does under Node."""
    e = enc(path)
    if len(e) <= CUT:
        return e
    h, raw = 0, path.encode("utf-16-le", "surrogatepass")
    for i in range(0, len(raw), 2):
        h = (h * 31 + raw[i] + (raw[i + 1] << 8)) & 0xFFFFFFFF
    n, out = abs(h - (1 << 32) if h >> 31 else h), ""
    while n:
        n, d = divmod(n, 36)
        out = "0123456789abcdefghijklmnopqrstuvwxyz"[d] + out
    return f"{e[:CUT]}-{out or '0'}"


def under(path, top):
    """The rest of path after the folder top ("" — the folder itself), None — not in it."""
    if path == top:
        return ""
    return path[len(top):] if path.startswith(top + "/") else None


def swap(path, a, b):
    rest = under(path, a)
    return path if rest is None else b + rest


def cwds_in(data):
    out = []
    for m in CWD_RE.finditer(data):
        try:
            p = json.loads(m[1])
        except ValueError:
            continue
        if p.startswith("/") and p not in out:
            out.append(p)
    return out


def cwds_of(folder, limit=8):
    """The working folders the transcripts of a project folder were recorded in."""
    out, n = [], 0
    for dp, dns, fns in os.walk(folder):
        dns.sort()
        for fn in sorted(fns):
            if not fn.endswith(".jsonl"):
                continue
            try:
                with open(os.path.join(dp, fn), "rb") as f:
                    found = cwds_in(f.read(HEAD))
            except OSError:
                continue
            out += [p for p in found if p not in out]
            n += bool(found)
            if n >= limit:
                return out
    return out


def read_pairs(conf, home):
    """The pairs of a config → ({NAME: folder}, [what is wrong])."""
    pairs, bad = {}, []
    try:
        with open(conf, encoding="utf-8") as f:
            lines = f.read().splitlines()
    except FileNotFoundError:
        lines = []
    for line in lines:
        line = line.strip()
        if line[:1] not in ("~", "/"):
            continue
        path, eq, name = line.rpartition("=")
        path, name = path.strip(), name.strip()
        if not eq or not NAME_RE.match(name):
            bad.append(tx("a name of letters, digits and _ is needed after =: ",
                          "после = нужно имя из латинских букв, цифр и _: ") + line)
            continue
        if path == "~" or path.startswith("~/"):
            path = home + path[1:]
        if not path.startswith("/") or "/../" in path + "/" or "/./" in path + "/" or not path.strip("/"):
            bad.append(tx("a folder ~/… or /… is needed before =: ", "перед = нужна папка ~/… или /…: ") + line)
            continue
        path = re.sub(r"/+", "/", path).rstrip("/")
        real = os.path.realpath(path)   # Claude Code records the real path
        if os.path.isdir(path) and real != swap(path, home, os.path.realpath(home)):
            path = real
        if name in pairs and pairs[name] != path:
            bad.append(tx(f"two folders named {name} on one Mac: ", f"две папки с именем {name} на одном Mac: ") + line)
        elif path in [p for n, p in pairs.items() if n != name]:
            bad.append(tx("this folder already has a name: ", "у этой папки уже есть имя: ") + line)
        else:
            pairs[name] = path
    return pairs, bad


class Map:
    """home — this Mac's, canon — the storage's; pairs — of this Mac; aliases — {NAME: [folders under
    canon]}, the oldest first; root — the projects folder here; seen — folder names worked out from
    transcripts earlier: {folder here: folder in the storage}."""

    def __init__(self, home, canon, pairs, aliases, root, seen=None):
        self.home, self.canon, self.root = home.rstrip("/"), canon.rstrip("/"), root
        self.pairs, self.aliases = dict(pairs), {n: list(a) for n, a in aliases.items()}
        for n, p in self.pairs.items():
            a = self.aliases.setdefault(n, [])
            if self.canonical(p) not in a:
                a.append(self.canonical(p))
        self.here, self.unplaced = dict(self.pairs), set()
        for n in sorted(set(self.aliases) - set(self.pairs), key=lambda n: (len(self.aliases[n][0]), n)):
            p = self.resolve(self.aliases[n][0], n)
            if p in self.here.values():
                self.unplaced.add(n)     # another name has that folder here
            else:
                self.here[n] = p
        places = {}
        for n in sorted(self.aliases):   # weakest first
            for a in self.aliases[n]:
                places[self.localize(a)] = n
                places[self.resolve(a, n)] = n
        places.update({p: n for n, p in self.here.items()})
        self.places = sorted(places.items(), key=lambda x: (-len(x[0]), x[0]))
        self.sig = hashlib.sha256(json.dumps([self.places, self.home, self.canon, self.here],
                                             sort_keys=True).encode()).hexdigest()[:16]
        self.seen = dict(seen[1]) if seen and seen[0] == self.sig else {}
        self.tops, self.keys = {}, {}

    def canonical(self, path):
        return swap(path, self.home, self.canon)

    def localize(self, path):
        return swap(path, self.canon, self.home)

    def resolve(self, alias, name):
        """A folder of the storage on this Mac: inside another named folder it is where that one is here."""
        best = None
        for n, p in self.here.items():
            if n == name:
                continue
            for a in self.aliases.get(n, []):
                rest = under(alias, a)
                if rest and (best is None or len(a) > best[0]):
                    best = (len(a), p + rest)
        return best[1] if best else self.localize(alias)

    # ---- saved for the commands that work offline -----------------------------------------------
    def save(self, path):
        tmp = path + ".sessync.tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump({"home": self.home, "canon": self.canon, "pairs": self.pairs, "aliases": self.aliases,
                       "root": self.root, "seen": [self.sig, self.seen]}, f, ensure_ascii=False)
        os.replace(tmp, path)

    @classmethod
    def load(cls, path):
        """None — nothing is mapped on this Mac."""
        try:
            with open(path, encoding="utf-8") as f:
                d = json.load(f)
            return cls(d["home"], d["canon"], d["pairs"], d["aliases"], d["root"], d["seen"])
        except (OSError, ValueError, KeyError, TypeError):
            return None

    # ---- project folders ------------------------------------------------------------------------
    @staticmethod
    def rest_key(rest):
        """A path's rest inside a named folder → the rest of its name in the storage."""
        e = enc(rest)
        return e if len(e) <= REST else f"{e[:100]}-~{hashlib.sha256(e.encode()).hexdigest()[:12]}"

    def plain(self, top, a, b):
        a, b = enc(a), enc(b)
        return b + top[len(a):] if top == a or top.startswith(a + "-") else top

    def to_key(self, top, cwds=None):
        """A project folder here → in the storage. cwds() — working folders from its transcripts."""
        if top not in self.keys:
            self.keys[top] = self.work_out(top, cwds or (lambda: cwds_of(os.path.join(self.root, top))))
        return self.keys[top]

    def work_out(self, top, cwds):
        if top in self.seen:
            return self.seen[top]
        found = None
        for path, name in self.places:
            e = enc(path)
            if top == e:
                return "@" + name
            if len(top) > CUT:
                if not top.startswith((e + "-")[:CUT]):
                    continue
                found = cwds() if found is None else found
                for rest in self.rests(found):
                    if enc(path + rest)[:CUT] + "-" == top[:CUT + 1]:
                        self.seen[top] = f"@{name}{self.rest_key(rest)}"
                        return self.seen[top]
                continue
            if not top.startswith(e + "-"):
                continue
            tail = top[len(e):]
            found = cwds() if found is None else found
            ends = [p for p in found if len(p) > len(tail) and enc(p).endswith(tail) and len(enc(p)) == len(p)]
            known = {enc(q) + tail for q, n in self.places if n == name} | {
                enc(a) + tail for a in self.aliases[name]}
            slash = [p[-len(tail)] == "/" for p in [p for p in ends if enc(p) in known] or ends]
            if slash and not any(slash):
                continue                 # ~/work-old next to ~/work, not a folder in it
            if slash:
                self.seen[top] = "@" + name + self.rest_key(tail)
            return "@" + name + self.rest_key(tail)
        key = self.plain(top, self.home, self.canon)
        if found:
            self.seen[top] = key
        return key

    @staticmethod
    def rests(paths):
        for p in paths:
            for i, ch in enumerate(p):
                if ch == "/":
                    yield p[i:]

    def to_local(self, key, cwds=None):
        """A project folder in the storage → here; None — it has no place on this Mac."""
        if key in self.tops:
            return self.tops[key]
        if not key.startswith("@"):
            res = self.plain(key, self.canon, self.home)
        else:
            name, dash, tail = key[1:].partition("-")
            path = self.here.get(name)
            res = None
            if path is not None:
                tail = dash + tail
                res = enc(path) + tail
                if "-~" in tail or len(res) > CUT:
                    res = self.long_local(key, path, tail, cwds or (lambda: []))
        self.tops[key] = res
        return res

    def long_local(self, key, path, tail, cwds):
        own = next((t for t, k in self.seen.items() if k == key and t.startswith((enc(path) + "-")[:CUT])
                    and os.path.isdir(os.path.join(self.root, t))), None)
        rest = None
        for paths in ((lambda: cwds_of(os.path.join(self.root, own))) if own else list, cwds):
            rest = rest or next((r for r in self.rests(paths()) if self.rest_key(r) == tail), None)
        if rest is None:   # offline: the name worked out by an earlier sync
            return own or next((t for t, k in self.seen.items() if k == key), None)
        mine = short(path + rest)
        if len(mine) > CUT:
            # Claude Code's own folder for this path, if it has made one: its hash may differ from ours
            try:
                names = sorted(n for n in os.listdir(self.root) if n[:CUT + 1] == mine[:CUT + 1] and n != mine)
            except OSError:
                names = []
            mine = next((n for n in names if self.to_key(n) == key), mine)
        self.seen[mine] = key
        return mine

    def learn(self, keys):
        """Folders the storage already has under a name stay under it, whatever new transcripts say."""
        for key in keys:
            top = self.tops.get(key) if key.startswith("@") else None
            if top and top not in self.seen and not self.work_out(top, lambda: cwds_of(
                    os.path.join(self.root, top))).startswith("@"):
                self.seen[top] = self.keys[top] = key

    # ---- the prompt history ---------------------------------------------------------------------
    def path_key(self, path):
        if path.startswith("@"):
            return path
        for p, name in self.places:
            rest = under(path, p)
            if rest is not None:
                return "@" + name + rest
        return self.canonical(path)

    def path_local(self, path):
        if not path.startswith("@"):
            return self.localize(path)
        name, sep, rest = path[1:].partition("/")
        if name in self.here:
            return self.here[name] + sep + rest
        return self.localize(self.aliases[name][0]) + sep + rest if name in self.aliases else path

    def line_key(self, line):
        """A line of the prompt history (bytes) as the storage has it, from this Mac or the storage."""
        return self.line(line, lambda p: self.path_key(p if p.startswith("@") else self.localize(p)))

    def line_local(self, line):
        return self.line(line, lambda p: self.path_local(self.path_key(p if p.startswith("@") else self.localize(p))))

    @staticmethod
    def line(line, to):
        try:
            d = json.loads(line)
        except ValueError:
            return line
        p = d.get("project") if isinstance(d, dict) else None
        if not isinstance(p, str) or to(p) == p:
            return line
        d["project"] = to(p)
        try:
            return (json.dumps(d, ensure_ascii=False, separators=(",", ":")) + "\n").encode("utf-8")
        except UnicodeEncodeError:   # half of an emoji in the prompt
            return (json.dumps(d, separators=(",", ":")) + "\n").encode("utf-8")

    def text_key(self, line):
        return self.line_key(line.encode("utf-8")).decode("utf-8").rstrip("\n")

    def text_local(self, line):
        return self.line_local(line.encode("utf-8")).decode("utf-8").rstrip("\n")

    def folder(self, cwd, top):
        """Where a session recorded in cwd on any Mac continues here; top — its project folder here."""
        here = self.path_local(self.path_key(self.localize(cwd)))
        if enc(here) != top:
            for p in self.here.values():
                for rest in ["", *self.rests([cwd])]:
                    if enc(p + rest) == top:
                        return p + rest
        return here


def alias_name(path):
    return urllib.parse.quote(path, safe="")


def alias_path(name):
    return urllib.parse.unquote(name)


def main(argv):
    """maps.py check CONFIG — the pairs are right; otherwise code 1 and the reason in the last line.
    maps.py show MAP — "NAME<TAB>folder here" lines.
    maps.py local MAP KEY — a file of the storage → here, relative to the projects folder."""
    home = os.environ.get("HOME", "").rstrip("/")
    if argv[:1] == ["check"]:
        _, bad = read_pairs(argv[1], home)
        print("\n".join(bad), end="\n" if bad else "")
        return 1 if bad else 0
    m = Map.load(argv[1])
    if m is None:
        return 2
    if argv[0] == "show":
        for n, p in sorted(m.here.items()):
            print(f"{n}\t{p}")
        return 0
    top, sep, rest = argv[2].partition("/")
    if not top.startswith("@"):
        top = m.to_key(m.to_local(top))
    here = m.to_local(top)
    if here is None:
        print(tx("this folder has no place on this Mac: ", "у этой папки нет места на этом Mac: ") + top, file=sys.stderr)
        return 1
    print(here + sep + rest)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
