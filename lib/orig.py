"""Originals of slimmed sessions and their local text copies (sessync slim).

An original goes to the storage compressed: zstd -9 --long=27 when the zstd command is there (a
multi-threaded pass takes about a second for 150 MB, and the file is smaller than xz -3 makes it),
xz otherwise — and originals written by 3.2.0 are .xz. The name says which: <file>.zst or <file>.xz.

A text copy is the original without its pictures (base64 runs), compressed with zstd: 2–6 % of the
session, kept in ~/.cache/sessync/full/<file>.zst, so `sessync find --raw` searches what slimming
cut (ripgrep reads .zst with -z) without going to the storage.
"""
import hashlib
import lzma
import os
import re
import shutil
import subprocess

EXTS = (".zst", ".xz")                       # the order to look for an original in
ZSTD_PACK = ["-q", "-T0", "-9", "--long=27"]
ZSTD_TEXT = ["-q", "-T0", "-12", "--long=27"]
ZSTD_UNPACK = ["-q", "-d", "-c", "--long=27"]
B64_RE = re.compile(rb"[A-Za-z0-9+/=]{2000,}")   # pictures and other binary payloads in a line
CHUNK = 1 << 20


def zstd_bin():
    if os.environ.get("SESSYNC_NO_ZSTD"):    # tests: a Mac without zstd
        return None
    return shutil.which("zstd")


def _read(src, end):
    with open(src, "rb") as f:
        left = end
        while left > 0:
            chunk = f.read(min(left, CHUNK))
            if not chunk:
                raise EOFError(src)
            left -= len(chunk)
            yield chunk


def _pipe(args, chunks, dst):
    """Feed chunks into a command, its stdout into dst."""
    with open(dst, "wb") as o:
        p = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=o)
        try:
            for chunk in chunks:
                p.stdin.write(chunk)
        finally:
            p.stdin.close()
            code = p.wait()
    if code != 0:
        raise OSError(f"{args[0]}: code {code}")


def pack(src, end, dst_base):
    """The first end bytes of src, compressed into dst_base + ext. → (ext, sha256 of those bytes)."""
    h = hashlib.sha256()

    def hashed():
        for chunk in _read(src, end):
            h.update(chunk)
            yield chunk

    z = zstd_bin()
    if z:
        ext = ".zst"
        _pipe([z, *ZSTD_PACK, "-c"], hashed(), dst_base + ext)
    else:
        ext = ".xz"
        c = lzma.LZMACompressor(preset=3)
        with open(dst_base + ext, "wb") as o:
            for chunk in hashed():
                o.write(c.compress(chunk))
            o.write(c.flush())
    return ext, h.digest()


def unpack(path):
    """The bytes of a compressed original, in chunks; by its extension."""
    if path.endswith(".zst"):
        z = zstd_bin() or shutil.which("zstd")
        if not z:
            raise OSError("zstd is needed to read this original: brew install zstd")
        p = subprocess.Popen([z, *ZSTD_UNPACK, path], stdout=subprocess.PIPE)
        try:
            while True:
                chunk = p.stdout.read(CHUNK)
                if not chunk:
                    break
                yield chunk
        finally:
            p.stdout.close()
            code = p.wait()
        if code != 0:
            raise OSError(f"zstd: code {code}")
    else:
        d = lzma.LZMADecompressor()
        with open(path, "rb") as f:
            while True:
                chunk = f.read(CHUNK)
                if not chunk:
                    break
                yield d.decompress(chunk)


def digest(path):
    h = hashlib.sha256()
    for chunk in unpack(path):
        h.update(chunk)
    return h.digest()


def unpack_to(path, dst):
    with open(dst, "wb") as o:
        for chunk in unpack(path):
            o.write(chunk)


def _lines(chunks):
    rest = b""
    for chunk in chunks:
        rest += chunk
        *whole, rest = rest.split(b"\n")
        for line in whole:
            yield line + b"\n"
    if rest:
        yield rest


def text_copy(chunks, dst):
    """A searchable copy without pictures, zstd-compressed, written whole or not at all.
    → its size, or None when there is no zstd here (no copy then)."""
    z = zstd_bin()
    if not z:
        return None
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    tmp = dst + ".sessync.tmp"
    try:
        _pipe([z, *ZSTD_TEXT, "-c"], (B64_RE.sub(b"", line) for line in _lines(chunks)), tmp)
    except BaseException:
        if os.path.exists(tmp):
            os.remove(tmp)
        raise
    os.replace(tmp, dst)
    return os.path.getsize(dst)


def text_copy_of(src, end, dst):
    return text_copy(_read(src, end), dst)


def rx_glob(s):
    """A name as an rclone filter matches only itself."""
    return re.sub(r"([\\*?\[\]{}])", r"\\\1", s)
