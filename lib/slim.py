"""sessync slim: a lighter copy of an old transcript — the conversation stays, bulky leftovers go.

A transcript of a long session is mostly what Claude Code keeps for itself: tool output (twice — in
the tool_result block and again in the toolUseResult field), pasted and read images as base64, the
recorded API requests (api-request*), hook output and other attachments. The conversation itself —
your messages, Claude's answers and thinking, which tools were called with what — is a small part.

slim_line keeps every line and every field, and only shortens what is long:
  - an image (base64) becomes a short text block that says what was there;
  - a string longer than LIMIT characters keeps its start and end, with a note in between.
Never shortened: the text blocks of user and assistant messages (the conversation), thinking blocks
(they are signed), ids and links between lines (uuid, parentUuid, tool_use_id), queued prompts
(attachment queued_command), and lines that are not JSON. A line that needs no change stays byte for
byte the same. The result depends only on the input, so every Mac gets the same bytes.

check() compares the two versions line by line before anything is replaced: the same number of
lines, each one JSON where the original was, the same ids and links, the same conversation text.
"""
import hashlib
import json

VERSION = 1      # of the rules: recorded in the storage's mark
LIMIT = 3000     # characters: a longer string is shortened
HEAD, TAIL = 1200, 400
NOTE = "[… sessync slim: {n} characters cut — the original is kept for a year: sessync original {sid} …]"
KEEP_ATTACH = ("queued_command",)
IMAGE_MARK = "[sessync slim: image "
KEEP_TYPES = ("queue-operation", "custom-title", "ai-title", "summary", "last-prompt")  # whole: prompts, titles
TEXT_TYPES = ("user", "assistant")


def _cut(s, sid):
    if len(s) <= LIMIT:
        return s
    return s[:HEAD] + "\n" + NOTE.format(n=len(s) - HEAD - TAIL, sid=sid) + "\n" + s[-TAIL:]


def _image(v):
    """{"type": "image", "source": {"type": "base64", …}} — the picture itself."""
    if not isinstance(v, dict) or v.get("type") != "image":
        return None
    src = v.get("source")
    if isinstance(src, dict) and src.get("type") == "base64" and isinstance(src.get("data"), str):
        return src.get("media_type") or "image", len(src["data"]) * 3 // 4
    return None


def _walk(v, sid):
    """Long strings shortened and images replaced anywhere inside v."""
    if isinstance(v, str):
        return _cut(v, sid)
    if isinstance(v, list):
        return [_walk(x, sid) for x in v]
    if isinstance(v, dict):
        img = _image(v)
        if img:
            return {"type": "text", "text": f"{IMAGE_MARK}{img[0]}, {img[1] // 1024} KB removed; "
                                            f"the original is kept for a year: sessync original {sid}]"}
        return {k: _walk(x, sid) for k, x in v.items()}
    return v


def _content(blocks, sid):
    """The content of a user or assistant message: text and thinking stay, the rest is shortened."""
    if not isinstance(blocks, list):
        return blocks
    out = []
    for b in blocks:
        if isinstance(b, dict) and b.get("type") in ("text", "thinking", "redacted_thinking"):
            out.append(b)
        elif isinstance(b, dict) and b.get("type") == "tool_use":
            out.append({k: (_walk(x, sid) if k == "input" else x) for k, x in b.items()})
        elif isinstance(b, dict) and b.get("type") == "tool_result":
            out.append({k: (_walk(x, sid) if k == "content" else x) for k, x in b.items()})
        else:
            out.append(_walk(b, sid))
    return out


def slim_obj(d, sid):
    t = d.get("type")
    if t in KEEP_TYPES:
        return d
    if t == "attachment" and isinstance(d.get("attachment"), dict) \
            and d["attachment"].get("type") in KEEP_ATTACH:
        return d
    out = {}
    for k, v in d.items():
        if k == "message" and t in TEXT_TYPES and isinstance(v, dict):
            out[k] = {mk: (_content(mv, sid) if mk == "content" else mv) for mk, mv in v.items()}
        elif k in ("uuid", "parentUuid", "sessionId", "type", "timestamp", "leafUuid", "logicalParentUuid"):
            out[k] = v
        else:
            out[k] = _walk(v, sid)
    return out


def slim_line(line, sid):
    """One line (bytes, with its \\n) → the line to write."""
    if len(line) <= LIMIT:  # nothing in it can be long: fast path, and the same bytes
        return line
    try:
        d = json.loads(line)
    except ValueError:
        return line
    if not isinstance(d, dict):
        return line
    s = slim_obj(d, sid)
    if s == d:
        return line
    end = b"\n" if line.endswith(b"\n") else b""
    return json.dumps(s, ensure_ascii=False, separators=(",", ":")).encode("utf-8") + end


def slim_file(src, dst, end, sid):
    """Bytes [0, end) of src (whole lines) → dst. Returns the size of dst."""
    n = 0
    with open(src, "rb") as f, open(dst, "wb") as o:
        left = end
        while left > 0:
            line = f.readline(left)
            if not line:
                raise ValueError("shorter than expected")
            left -= len(line)
            out = slim_line(line, sid)
            o.write(out)
            n += len(out)
    return n


def _ids(d):
    """What ties the lines together and what the conversation says — must survive slimming."""
    keep = [d.get(k) for k in ("type", "uuid", "parentUuid", "sessionId", "timestamp", "isSidechain",
                                "isMeta", "leafUuid", "logicalParentUuid")]
    m = d.get("message") if d.get("type") in TEXT_TYPES else None
    talk = []
    if isinstance(m, dict):
        talk.append(m.get("role"))
        c = m.get("content")
        if isinstance(c, str):
            talk.append(c)
        elif isinstance(c, list):
            for b in c:
                if not isinstance(b, dict):
                    talk.append(repr(b))
                    continue
                bt = b.get("type")
                if bt == "text" and str(b.get("text", "")).startswith(IMAGE_MARK):
                    talk.append("image")  # the picture this module replaced
                elif bt in ("text", "thinking", "redacted_thinking"):
                    talk.append(json.dumps(b, ensure_ascii=False, sort_keys=True))
                elif bt == "tool_use":
                    talk.append(("tool_use", b.get("id"), b.get("name")))
                elif bt == "tool_result":
                    talk.append(("tool_result", b.get("tool_use_id"), b.get("is_error")))
                else:
                    talk.append(bt)
    if d.get("type") == "attachment" and isinstance(d.get("attachment"), dict):
        a = d["attachment"]
        talk.append(a.get("type"))
        if a.get("type") in KEEP_ATTACH:
            talk.append(json.dumps(a, ensure_ascii=False, sort_keys=True))
    if d.get("type") == "queue-operation":
        talk.append(json.dumps(d, ensure_ascii=False, sort_keys=True))
    return keep, talk


def check(orig, slim, end):
    """None — slim is a faithful lighter copy of bytes [0, end) of orig; else what is wrong."""
    h = hashlib.sha256()
    with open(orig, "rb") as a, open(slim, "rb") as b:
        n, left = 0, end
        while left > 0:
            x = a.readline(left)
            left -= len(x)
            y = b.readline()
            n += 1
            if not x or not y:
                return f"line {n}: one version ends earlier"
            if x == y:
                continue
            if x.endswith(b"\n") != y.endswith(b"\n"):
                return f"line {n}: line end differs"
            try:
                dx, dy = json.loads(x), json.loads(y)
            except ValueError:
                return f"line {n}: changed but not JSON"
            if not isinstance(dx, dict) or not isinstance(dy, dict) or list(dx) != list(dy):
                return f"line {n}: fields differ"
            if _ids(dx) != _ids(dy):
                return f"line {n}: ids or conversation differ"
            h.update(y)
        if b.read(1):
            return "the light version has extra lines"
    return None
