#!/usr/bin/env -S uv run --locked --script
# /// script
# requires-python = ">=3.15"
# dependencies = ["anyio", "httptools", "msgspec", "wcwidth"]
#
# [tool.uv]
# prerelease = "allow"
# ///
"""Reports what a built Claude Code mod draws, calls, and refuses on every surface."""

from contextlib import asynccontextmanager, contextmanager
from enum import StrEnum
from functools import cache, partial
import os
from pathlib import Path
import re
import sys
lazy import argparse
lazy from collections import Counter
lazy from collections.abc import AsyncGenerator, Generator, Iterable, Iterator, Sequence
lazy import ctypes
lazy from difflib import SequenceMatcher
lazy from fnmatch import fnmatchcase
lazy from itertools import groupby, islice, pairwise
lazy import shlex
lazy import shutil
lazy import signal
lazy import subprocess
lazy import tempfile
lazy from uuid import uuid4

import msgspec
lazy import anyio
lazy from anyio.abc import ByteSendStream, SocketAttribute, SocketStream
lazy import anyio.lowlevel
lazy from anyio.streams.buffered import BufferedByteReceiveStream
lazy import httptools
lazy import wcwidth

# --- [TYPES] ----------------------------------------------------------------------------

type _Row = tuple[tuple[str, str], ...]
type _SgrState = tuple[frozenset[int], str, str]


class _Layout(StrEnum):
    FULLSCREEN = "1"
    MAIN = "0"


# --- [CONSTANTS] ------------------------------------------------------------------------

_RECORDER_NAME = "preview-recorder"
_REMOTE = ("desktop", "vscode", "mobile")
_SURFACES = ("terminal", *_REMOTE)
_REPLY = "PREVIEW-REPLY"
_QUIET = 0.5
_ANSWER = 10.0
_ATTRS = frozendict({1: "bold", 2: "dim", 3: "italic", 4: "underline", 5: "blink", 6: "blink2", 7: "reverse", 8: "conceal", 9: "strike", 21: "underline2", 51: "frame", 52: "encircle", 53: "overline"})
_SGR_OFF = frozendict({22: (1, 2), 23: (3,), 24: (4, 21), 25: (5, 6), 27: (7,), 28: (8,), 29: (9,), 54: (51, 52), 55: (53,)})
_SGR_FG = frozendict({39: "", **{30 + i: f"color({i})" for i in range(8)}, **{90 + i: f"color({i + 8})" for i in range(8)}})
_SGR_BG = frozendict({49: "", **{40 + i: f"color({i})" for i in range(8)}, **{100 + i: f"color({i + 8})" for i in range(8)}})
_EMPTY_SGR: _SgrState = (frozenset(), "", "")
_ENTRY = re.compile(r'\d{4}-\d\d-\d\dT\S+ \[(?P<level>[A-Z]+)\] (?:(?P<quoted>"(?:[^"\\]|\\.)*")\n?$|(?P<text>.*))', re.DOTALL)
_RECORD = re.compile(rf"\[{_RECORDER_NAME}\] \$\.ui\.log \(to debug\): PREVIEW \d+ (?P<more>[01]) (?P<chunk>.*)", re.DOTALL)
_MODULE = re.compile(r"hooks module (?P<plugin>\S+)@inline (?P<verdict>(?:loaded|failed to load|reloaded).*)", re.DOTALL)
_BROKE = re.compile(r"\b(?:skipped|refused|threw|failed|did not load)\b")
_MEASURES = re.compile(r" in \d+(?:\.\d+)?ms|\(\d+ more times?\)|plugin-toast-\S+")
_SSE_HEAD = b'event: message_start\ndata: {"type":"message_start","message":{"id":"msg_preview","type":"message","role":"assistant","model":"preview","content":[],"usage":{"input_tokens":1,"output_tokens":1}}}\n\n'
_SSE_TAIL = b'event: content_block_stop\ndata: {"type":"content_block_stop","index":0}\n\nevent: message_delta\ndata: {"type":"message_delta","delta":{"stop_reason":"%b"},"usage":{"output_tokens":1}}\n\nevent: message_stop\ndata: {"type":"message_stop"}\n\n'

# --- [MODELS] ---------------------------------------------------------------------------

# --- [RECORDS]


class _Fact(msgspec.Struct, frozen=True, cache_hash=True):
    text: str
    parts: tuple[_Fact, ...] = ()
    fault: bool = False

    def lines(self, depth: int = 0, /) -> Iterator[str]:
        yield from (f"{'  ' * depth}{self.text}\n", *(line for part in self.parts for line in part.lines(depth + 1)))

    def faults(self) -> Iterator[str]:
        yield from (*((self.text,) if self.fault else ()), *(text for part in self.parts for text in part.faults()))


class _Step(msgspec.Struct, frozen=True, kw_only=True):
    label: str
    typed: str = ""
    sends: tuple[tuple[str, ...], ...] = ()
    until: re.Pattern[str] | None = None


class _Plan(msgspec.Struct, frozen=True):
    work: Path
    name: str
    steps: tuple[_Step, ...]
    size: tuple[int, int]
    limit: float
    model: str
    watch: str
    hooks: tuple[tuple[tuple[str, ...], str], ...]
    raised: frozendict[str, tuple[str, ...]]

    @property
    def environment(self) -> dict[str, str]:
        login = {key: os.environ[key] for key in ("HOME", "LANG", "LOGNAME", "PATH", "SHELL", "TMPDIR", "USER") if key in os.environ}
        return {"LANG": "en_US.UTF-8", **login, "CLAUDE_CODE_SANDBOXED": "1", "ANTHROPIC_BASE_URL": self.model}

    def command(self, log: Path, /) -> tuple[str, ...]:
        plugins = (part for folder in (_RECORDER_NAME, "copy") for part in ("--plugin-dir", str(self.work / folder)))
        return ("claude", "--setting-sources", "project", "--strict-mcp-config", "--settings", str(self.work / "settings.json"), *plugins, "--debug-file", str(log))

    def sites(self, panes: Iterable[str], heard: frozenset[str] | None, /) -> tuple[tuple[str, str], ...]:
        found = [(c, req) for cs, req in self.hooks for c in cs or tuple(c for c in self.raised if heard is None or c in heard)]
        opened = tuple(("Pane", p) for p in panes) if any(c == "Pane" for c, _ in found) else ()
        return tuple(dict.fromkeys((*(s for s in found if s != ("Pane", "") or not opened), *opened)))


class _Link(msgspec.Struct, frozen=True, gc=False):
    plugin: str
    outcome: str
    reason: str | None = None


class _Record(msgspec.Struct, frozen=True):
    order: int
    event: str
    origin: str
    args: frozendict[str, object]
    answer: object = None
    rewrote: frozendict[str, object] = frozendict()
    links: tuple[_Link, ...] = ()

    @property
    def site(self) -> str:
        return f"{c} {self.args.get('requestId')}" if (c := str(self.args.get("component", self.event))) == "Pane" else c


# --- [CODECS]

_ENCODE_JSON = msgspec.json.Encoder()
_DECODE_STR = msgspec.json.Decoder(str)
_DECODE_DICT = msgspec.json.Decoder(dict[str, object])
_DECODE_RECORD = msgspec.json.Decoder(_Record)

# --- [SERVICES] -------------------------------------------------------------------------


class _HttpCollector:
    """Collects parsed HTTP/1.1 requests from httptools callbacks."""

    def __init__(self) -> None:
        self.buf, self.expect, self.completed = bytearray(), 0, list[tuple[bytes, bytes, bool]]()
        self.on_body = self.buf.extend
        self.parser = httptools.HttpRequestParser(self)

    def on_header(self, name: bytes, value: bytes) -> None:
        self.expect = 1 if name.lower() == b"expect" and value.strip().lower() == b"100-continue" else self.expect

    def on_headers_complete(self) -> None:
        self.expect = 2 if self.expect == 1 else 0

    def on_message_complete(self) -> None:
        self.completed.append((bytes(self.buf), self.parser.get_method(), self.parser.should_keep_alive()))
        self.buf.clear()
        self.expect = 0


class _Log:
    """Reads a debug log forward into entries and recorder records."""

    def __init__(self, stream: anyio.AsyncFile[str], name: str, /) -> None:
        self.stream, self.name, self.pending, self.chunks, self.entries, self.active = stream, name, "", list[str](), list[tuple[str, str] | _Record](), float("-inf")

    async def read(self, *, final: bool = False) -> None:
        if not (data := await self.stream.read()) and not final:
            return
        whole = re.split(r"\n(?=\d{4}-\d\d-\d\dT)", self.pending + data)
        self.pending = "" if final else whole.pop()
        for hit in filter(None, map(_ENTRY.match, whole)):
            text = _DECODE_STR.decode(hit["quoted"]) if hit["quoted"] else hit["text"].rstrip("\n")
            chunk = _RECORD.match(text)
            self.active = anyio.current_time() if chunk or self.name in text else self.active
            if chunk is None:
                self.entries.append((hit["level"], text))
            elif chunk["more"] == "0":
                self.entries.append(_DECODE_RECORD.decode("".join((*self.chunks, chunk["chunk"]))))
                self.chunks.clear()
            else:
                self.chunks.append(chunk["chunk"])


class _Terminal:
    """Drives one tmux session through its control client."""

    def __init__(self, commands: ByteSendStream, output: BufferedByteReceiveStream, log: _Log, /) -> None:
        self.commands, self.output, self.log, self.drawn, self.done = commands, output, log, float("-inf"), anyio.Event()

    async def send(self, *command: str) -> None:
        try:
            await self.commands.send(f"{shlex.join(command)}\n".encode())
        except anyio.BrokenResourceError:
            self.done.set()

    async def pump(self) -> None:
        while not self.done.is_set():
            try:
                line = await self.output.receive_until(b"\n", sys.maxsize)
                self.drawn = anyio.current_time() if line.startswith(b"%output") else self.drawn
            except anyio.IncompleteRead, anyio.EndOfStream, anyio.BrokenResourceError, anyio.ClosedResourceError:
                self.done.set()

    async def settle(self, since: float, limit: float, /, *, quiet: float = _QUIET, until: re.Pattern[str] | None = None) -> str:
        seen, heard = len(self.log.entries), until is None
        with anyio.CancelScope(deadline=since + limit):
            while not self.done.is_set():
                with anyio.move_on_after(0.05):
                    await self.done.wait()
                await self.log.read()
                if not heard and until is not None:
                    heard, seen = any(until.search(e[1]) for e in self.log.entries[seen:] if isinstance(e, tuple)), len(self.log.entries)
                if (last := max(self.drawn, self.log.active)) > since and anyio.current_time() - last >= quiet and heard:
                    return "settled"
        return "unsettled" if max(self.drawn, self.log.active) > since else "unchanged"


class _Headless:
    """Speaks stream-json with one headless session and keeps its interface pushes."""

    def __init__(self, commands: ByteSendStream, output: BufferedByteReceiveStream, /) -> None:
        self.commands, self.output, self.pushes = commands, output, list[dict[str, object]]()

    async def send(self, message: dict[str, object], kind: str, /, *, request_id: str | None = None) -> dict[str, object]:
        await self.commands.send(_ENCODE_JSON.encode(message) + b"\n")
        with anyio.move_on_after(_ANSWER):
            while (h := await self.read()).get("type") != kind or (request_id is not None and (not isinstance(r := h.get("response"), dict) or r.get("request_id") != request_id)):
                pass
            return h
        return {}

    async def read(self) -> dict[str, object]:
        msg = _DECODE_DICT.decode(await self.output.receive_until(b"\n", sys.maxsize))
        self.pushes += [msg] if msg.get("type") == "system" and isinstance(s := msg.get("subtype"), str) and s.startswith("ui_") else []
        return msg

    async def quiet(self) -> None:
        with anyio.move_on_after(_ANSWER):
            gap = anyio.CancelScope()
            while not gap.cancelled_caught:
                with anyio.move_on_after(_QUIET) as gap:
                    await self.read()

    async def ask(self, subtype: str, /, **request: object) -> dict[str, object]:
        req_id = uuid4().hex
        heard = await self.send({"type": "control_request", "request_id": req_id, "request": {"subtype": subtype, **request}}, "control_response", request_id=req_id)
        if isinstance(resp := heard.get("response"), dict) and resp.get("subtype") == "success" and isinstance(inner := resp.get("response"), dict):
            return inner
        return {"error": resp["error"]} if isinstance(resp := heard.get("response"), dict) and "error" in resp else {"error": " ".join(_leaves(heard)) or f"no answer seconds={_ANSWER:g}"}


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [PARSING]


def _spoken(text: str, /) -> str:
    return _DECODE_STR.decode(f'"{re.sub(r'(?<!\\)((?:\\\\)*)"', r'\1\\"', text)}"')


def _values(match: object, /) -> tuple[str, ...]:
    return () if not isinstance(match, dict) else (v,) if isinstance(v := match.get("is"), str) else tuple(x for i in a for x in _values(i)) if isinstance(a := match.get("anyOf"), list) else ()


def _leaves(value: object, path: str = "", /) -> Iterator[str]:
    if isinstance(value, (dict, frozendict, list, tuple)):
        yield from (leaf for k, v in (value.items() if isinstance(value, (dict, frozendict)) else enumerate(value)) for leaf in _leaves(v, f"{path}.{k}" if path else str(k)))
    else:
        yield f"{path}={value if isinstance(value, str) else _ENCODE_JSON.encode(value).decode()}"


def _jsx(node: object, /) -> str:
    if isinstance(node, dict) and isinstance(kind := node.get("type"), str):
        attrs, held = "".join(f" {x}" for x in _leaves(node.get("props") or {})), "".join(map(_jsx, ch)) if isinstance(ch := node.get("children"), list) else ""
        return f"<{kind}{attrs}>{held}</{kind}>" if held else f"<{kind}{attrs}/>"
    return node if isinstance(node, str) else _ENCODE_JSON.encode(node).decode()


def _drawn(node: object, /) -> Iterator[str]:
    yield from ((node,) if isinstance(node, str) else (t for ch in c for t in _drawn(ch)) if isinstance(node, dict) and isinstance(c := node.get("children"), list) else ())


def _labeled(label: str, leaves: Iterable[str], /) -> str:
    return f"{s[:400]} cut={len(s) - 400}" if len(s := (f"{label}: {', '.join(leaves)}".removesuffix(": ") if label else ", ".join(leaves)).replace("\n", "\\n")) > 400 else s


def _grouped(rows: Iterable[tuple[str, str, str]], /, *, fault: bool = False) -> tuple[_Fact, ...]:
    held: dict[tuple[str, str], dict[str, None]] = {}
    for label, surface, value in rows:
        held.setdefault((label, value), {})[surface] = None
    return tuple(_Fact(_labeled(f"{label} {' '.join(surfaces)}", (value,)), fault=fault) for (label, value), surfaces in held.items())


# --- [SCREEN]


@cache
def _apply_sgr(state: _SgrState, seq: str, /) -> _SgrState:
    if not (seq.startswith("\x1b[") and seq.endswith("m")):
        return state
    flags, fg, bg = state if (body := seq[2:-1]) else _EMPTY_SGR
    parts, i = body.split(";") if body else [], 0
    while i < len(parts):
        tok, colon = (t := parts[i]), t.startswith(("38:", "48:"))
        code = int(tok[:2]) if colon else 0 if not tok else int(tok) if tok.isascii() and tok.isdecimal() else -1
        if code == 0:
            flags, fg, bg = _EMPTY_SGR
        elif code in {38, 48}:
            rest = tok.split(":")[1:] if colon else parts[i + 1 : i + 5]
            spec = [rest[0], *rest[2:]] if colon and len(rest) >= 5 and rest[0] == "2" else rest
            ok = [int(x) for x in spec[1 : (2 if spec[:1] == ["5"] else 4)] if x.isascii() and x.isdecimal() and int(x) <= 255]
            c = f"color({ok[0]})" if spec[:1] == ["5"] and len(ok) == 1 else f"#{ok[0]:02x}{ok[1]:02x}{ok[2]:02x}" if spec[:1] == ["2"] and len(ok) == 3 else ""
            fg, bg = (c or fg if code == 38 else fg), (c or bg if code == 48 else bg)
            i += 0 if colon else 2 if spec[:1] == ["5"] else 4 if spec[:1] == ["2"] else 0
        else:
            flags = flags | {code} if code in _ATTRS else flags.difference(_SGR_OFF[code]) if code in _SGR_OFF else flags
            fg, bg = _SGR_FG.get(code, fg), _SGR_BG.get(code, bg)
        i += 1
    return flags, fg, bg


@cache
def _format_look(state: _SgrState, /, *, blank: bool) -> str:
    flags, fg, bg = state
    flags, fg = (flags & {4, 9}, "") if blank and 7 not in flags else (flags, fg)
    return " ".join((*(name for code, name in _ATTRS.items() if code in flags), *((fg,) if fg else ()), *((f"on {bg}",) if bg else ())))


def _decode_screen(text: str, /) -> tuple[_Row, ...]:
    rows, state = list[_Row](), _EMPTY_SGR
    for raw_line in text.removesuffix("\n").split("\n") if text else ():
        cells: list[tuple[str, str]] = []
        for seg, is_seq in wcwidth.iter_sequences(raw_line.rsplit("\r", 1)[-1]):
            if is_seq:
                state = _apply_sgr(state, seg)
                continue
            looks = (_format_look(state, blank=False), _format_look(state, blank=True))
            if seg.isascii() and seg.isprintable():
                cells.extend((ch, looks[ch == " "]) for ch in seg)
            else:
                cells.extend(cell for g in wcwidth.iter_graphemes(seg) for lk in (looks[not g.strip()],) for cell in ((g, lk), *(("", lk),) * (wcwidth.width(g, control_codes="ignore") - 1)))
        rows.append(tuple(cells))
    return tuple(rows)


def _screen(rows: tuple[_Row, ...], before: tuple[_Row, ...], /) -> tuple[_Fact, ...]:
    codes = [c for c in SequenceMatcher(a=before, b=rows, autojunk=False).get_opcodes() if c[0] != "equal"]
    changed: list[tuple[int, list[tuple[int, str, str]]]] = []
    for row, index, held in ((rows[i], i, before[o] if o < os_ else ()) for _, oa, os_, s, e in codes for o, i in enumerate(range(s, e), oa)):
        inked = [x for x, (glyph, look) in enumerate(row) if glyph.strip() or look]
        if not (moved := [x for x in inked if held[x : x + 1] != row[x : x + 1]]):
            continue
        breaks = [n for n, (left, right) in enumerate(pairwise(moved), 1) if right - left > 3]
        spans: list[tuple[int, str, str]] = []
        for first, last in ((moved[h], moved[t - 1]) for h, t in pairwise((0, *breaks, len(moved)))):
            looks = groupby((x for x in inked if first <= x <= last), key=lambda x: row[x][1])
            styled = (f"{xs[0]}{f'-{xs[-1]}' if len(xs) > 1 else ''} {look}" for look, grp in looks if look for xs in (tuple(grp),))
            spans.append((first, "".join(glyph for glyph, _ in row[first : last + 1]).rstrip() or "(blank)", ", ".join(styled)))
        changed.append((index, spans))
    scrolled = sum(max(0, os_ - oa - e + s) for _, oa, os_, s, e in codes)
    folded = (([i for _, (i, _) in grp], spans) for (_, spans), grp in groupby(enumerate(changed), key=lambda item: (item[1][0] - item[0], item[1][1])))
    head = _Fact(f"rows: changed={len(changed)} of={len(rows)}{f' scrolled={scrolled}' if scrolled else ''}")
    return (head, *(_Fact(f"{ix[0] + 1:02}{f'-{ix[-1] + 1:02}' if len(ix) > 1 else ''} @{s} {t}", (_Fact(lk),) if lk else ()) for ix, sp in folded for s, t, lk in sp))


# --- [REPORT]


def _recorded(record: _Record, name: str, /) -> Iterator[_Fact]:
    links, own = [k for k in record.links if k.plugin == name], name in {record.origin, record.args.get("plugin")}
    if record.event != "ui.render" and own:
        yield _Fact(_labeled(record.event.removeprefix("ui."), (*_leaves(record.args), *(() if record.answer is None else _leaves({"answer": record.answer})))))
    elif record.event == "ui.render" and record.answer is not None and (own or links):
        yield _Fact(_labeled(f"draw {record.site}", (_jsx(record.answer),)))
    elif record.event == "ui.render" and record.rewrote and links:
        yield _Fact(_labeled(f"rewrite {record.site}", _leaves(record.rewrote)))
    yield from (_Fact(_labeled(f"fault {record.site}", filter(None, (k.outcome, k.reason))), fault=True) for k in links if k.outcome in {"caught", "expired", "kept", "rejected", "skipped"})


def _engine(entries: Iterable[tuple[str, str] | _Record], name: str, /) -> tuple[_Fact, ...]:
    counted, named = Counter[_Fact](), re.compile(rf"(?<![\w-]){re.escape(name)}(?![\w-])")
    for level, text in (entry for entry in entries if isinstance(entry, tuple)):
        own = text.removeprefix(f"[{name}] ")
        match level, _MODULE.match(text), re.match(r"\$\.ui\.log(?: \(to (?P<to>debug)\))?: ", own):
            case _, re.Match() as h, _ if h["plugin"] == name:
                counted[_Fact(_labeled("load", (h["verdict"],)), fault=h["verdict"].startswith("failed"))] += 1
            case _, _, re.Match() as h if own != text:
                counted[_Fact(_labeled(f"log {h['to'] or ''}".strip(), (_MEASURES.sub("", own[h.end() :]),)), fault=re.search(r"\blevel=(?:WARN|ERROR|FATAL)\b| hook failed: ", own) is not None)] += 1
            case _ if own != text:
                counted[_Fact(_labeled("", (_MEASURES.sub("", own),)))] += 1
            case "ERROR" | "WARN", _, _ if named.search(text):
                counted[_Fact(_labeled(level.lower(), (_MEASURES.sub("", text),)), fault=True)] += 1
    return tuple(_Fact(f"{fact.text}{f' times={times}' if times > 1 else ''}", fault=fact.fault) for fact, times in counted.items())


def _panes(push: dict[str, object], name: str, /) -> tuple[str, ...]:
    if push.get("subtype") == "ui_panes" and isinstance(panes := push.get("panes"), list):
        return tuple(pid for pane in panes if isinstance(pane, dict) and pane.get("plugin") == name and isinstance(pid := pane.get("id"), str))
    return ()


# --- [COMPOSITION] ----------------------------------------------------------------------

# --- [RESOURCES]


def _pid_exists(pid: int, /) -> bool:
    if pid <= 0:
        return False
    if sys.platform == "win32":
        k32 = getattr(ctypes, "WinDLL", ctypes.CDLL)("kernel32")
        if not (handle := k32.OpenProcess(0x1000, 0, pid)):
            return False
        try:
            return bool(k32.GetExitCodeProcess(handle, ctypes.byref(code := ctypes.c_ulong()))) and code.value == 259
        finally:
            k32.CloseHandle(handle)
    try:
        os.kill(pid, 0)
    except OSError as error:
        return isinstance(error, PermissionError)
    return True


@contextmanager
def _workspace(name: str, /) -> Generator[Path]:
    def purge(path: Path) -> None:
        subprocess.run(("claude", "purge", str(path), "--yes"), capture_output=True, check=False)
        try:
            shutil.rmtree(path)
        except FileNotFoundError:
            return

    root = Path(tempfile.gettempdir()).resolve() / "mod-preview"
    for left in root.glob("*"):
        if (tail := left.name.rpartition("-"))[1] and tail[2].isascii() and tail[2].isdecimal() and not _pid_exists(int(tail[2])):
            purge(left)
    work = root / f"{name}-{os.getpid()}"
    work.mkdir(parents=True)
    try:
        yield work
    finally:
        purge(work)


@asynccontextmanager
async def _model(bodies: list[bytes], /) -> AsyncGenerator[str]:
    def reply(body: bytes) -> tuple[bytes, bytes]:
        if not body:
            return b"application/json", b"{}"
        bodies.append(body)
        if not (asked := _DECODE_DICT.decode(body)).get("stream"):
            return b"application/json", b'{"input_tokens":1}'
        raw = asked.get("messages")
        msgs = [(r, c) for m in (raw if isinstance(raw, list) else ()) if isinstance(m, dict) and isinstance(r := m.get("role"), str) and isinstance(c := m.get("content"), (str, list))]
        items = [(r, b) for r, c in msgs for b in ([{"type": "text", "text": c}] if isinstance(c, str) else c) if isinstance(b, dict)]
        blocks = [(r, bt, t if isinstance(t := b.get("text"), str) else "") for r, b in items if isinstance(bt := b.get("type"), str)]
        texts = [t for r, _, t in blocks if r == "user" and t.startswith(("call:", "say:"))]
        done = sum(r == "assistant" and (bt == "tool_use" or (bt == "text" and t != _REPLY)) for r, bt, t in blocks)
        kind, _, given = (texts[done] if asked.get("tools") is not None and done < len(texts) else "").partition(":")
        tool, _, given = given.partition(" ") if kind == "call" else ("", "", (_spoken(given) if kind == "say" else "") or _REPLY)
        blk = {"type": "tool_use", "id": f"toolu_{uuid4().hex}", "name": tool, "input": {}} if tool else {"type": "text", "text": ""}
        dlt = {"type": "input_json_delta", "partial_json": given} if tool else {"type": "text_delta", "text": given}
        pair = (_ENCODE_JSON.encode({"type": "content_block_start", "index": 0, "content_block": blk}), _ENCODE_JSON.encode({"type": "content_block_delta", "index": 0, "delta": dlt}))
        return b"text/event-stream", _SSE_HEAD + b"event: content_block_start\ndata: %b\n\nevent: content_block_delta\ndata: %b\n\n" % pair + _SSE_TAIL % (b"tool_use" if tool else b"end_turn")

    async def serve(stream: SocketStream) -> None:
        c = _HttpCollector()
        async with stream:
            try:
                while chunk := await stream.receive():
                    c.parser.feed_data(chunk)
                    completed, c.completed = c.completed, []
                    for body, method, keep in completed:
                        ctype, payload = reply(body)
                        head = b"HTTP/1.1 200 OK\r\nContent-Type: %b\r\nContent-Length: %d\r\nConnection: %b\r\n\r\n" % (ctype, len(payload), b"keep-alive" if keep else b"close")
                        await stream.send(head if method == b"HEAD" else head + payload)
                        if not keep:
                            return
                    if c.expect == 2:
                        c.expect = 0
                        await stream.send(b"HTTP/1.1 100 Continue\r\n\r\n")
            except anyio.EndOfStream, anyio.BrokenResourceError, anyio.ClosedResourceError, OSError, httptools.HttpParserError:
                return

    async with await anyio.create_tcp_listener(local_host="127.0.0.1", local_port=0) as listener, anyio.create_task_group() as group:
        group.start_soon(listener.serve, serve)
        try:
            yield f"http://127.0.0.1:{listener.extra_attributes[SocketAttribute.local_port]()}"
        finally:
            group.cancel_scope.cancel()


# --- [STAGES]


async def _run_layout(plan: _Plan, watch_env: dict[str, str], layout: _Layout, /) -> tuple[_Fact, list[_Record]]:
    began, label, socket, path = anyio.current_time(), (lb := layout.name.lower()), f"{lb}.sock", plan.work / f"{lb}.log"
    opts = "set -g destroy-unattached on ; set -g default-terminal tmux-256color ; set -g focus-events on ; set -g window-size manual ; set -g bell-action none ; set -g status off ;"
    session = ("new-session", "-x", str(plan.size[0]), "-y", str(plan.size[1]), "-e", f"CLAUDE_CODE_NO_FLICKER={layout.value}", "-e", "COLORTERM=truecolor")
    command = ("tmux", "-u", "-S", socket, "-f", os.devnull, "-C", *opts.split(), *session, "--", *plan.command(path))
    facts, taken, exited = list[_Fact](), list[tuple[str, str, float, int, tuple[_Row, ...]]](), False
    async with await anyio.open_file(path, "w+", errors="replace") as stream, await anyio.open_process(command, cwd=plan.work, env=plan.environment, stderr=subprocess.DEVNULL) as process:
        if process.stdin is None or process.stdout is None:
            raise ValueError(command)
        log, since = _Log(stream, plan.name), began
        terminal = _Terminal(process.stdin, BufferedByteReceiveStream(process.stdout), log)
        async with anyio.create_task_group() as group:
            group.start_soon(terminal.pump)
            try:
                if plan.watch:
                    z, v = ("zellij", "--session", plan.watch), ("tmux", "-S", socket, "attach", "-f", "read-only,ignore-size")
                    opened = await anyio.run_process((*z, "run", "--close-on-exit", "--cwd", str(plan.work), "--name", f"preview {plan.name} {socket}", "--", *v), env=watch_env, check=False)
                    if opened.returncode:
                        facts.append(_Fact(_labeled("watch", (f"exit={opened.returncode}", opened.stderr.decode().strip()))))
                    elif pane_id := opened.stdout.decode().strip():
                        await anyio.run_process((*z, "action", "mute-pane", "--pane-id", pane_id), env=watch_env, check=False)
                for act in (_Step(label="start", until=re.compile(r"session\.start: raised|hooks modules not loaded")), *plan.steps):
                    for n, cmd in enumerate(act.sends):
                        await (terminal.settle(anyio.current_time(), 2.0, quiet=0.15) if n else anyio.lowlevel.checkpoint())
                        await terminal.send(*cmd)
                    settled = await terminal.settle(since, plan.limit, until=act.until)
                    painted = await anyio.run_process(("tmux", "-S", socket, "capture-pane", "-p", "-e", "-N"), cwd=plan.work, check=False)
                    taken.append((act.label, settled, anyio.current_time() - since, len(log.entries), _decode_screen(painted.stdout.decode(errors="replace"))))
                    since = anyio.current_time()
            finally:
                with anyio.CancelScope(shield=True):
                    await terminal.send("send-keys", "C-c", "C-c")
                    with anyio.move_on_after(5.0):
                        await terminal.done.wait()
                    if not (exited := terminal.done.is_set()):
                        await terminal.send("kill-server")
                    group.cancel_scope.cancel()
                    await log.read(final=True)
        taken.append(("exit", "settled" if exited else "killed", anyio.current_time() - since, len(log.entries), ()))
    facts += [] if any((h := _MODULE.match(e[1])) and h["plugin"] == plan.name for e in log.entries if isinstance(e, tuple)) else [_Fact("load: none", fault=True)]
    shown, rows, mark = dict[str, tuple[_Fact, ...]](), tuple[_Row, ...](), 0
    for name, settled, seconds, end, screen in taken:
        held = [e for e in log.entries[mark:end] if isinstance(e, _Record)]
        drawn = {r.site: found for r in sorted(held, key=lambda r: r.order) if r.event == "ui.render" and (found := tuple(_recorded(r, plan.name)))}
        events = (*(f for r in held if r.event != "ui.render" for f in _recorded(r, plan.name)), *(f for s, found in drawn.items() if shown.get(s) != found for f in found))
        facts.append(_Fact(f"step {name}: {settled} seconds={seconds:.2f}", (*events, *_engine(log.entries[mark:end], plan.name), *(_screen(screen, rows) if screen else ()))))
        shown, rows, mark = shown | drawn, screen, end
    return _Fact(f"live {label}: steps={len(plan.steps)} seconds={anyio.current_time() - began:.1f}", tuple(facts)), [e for e in log.entries if isinstance(e, _Record)]


async def _run_remote(plan: _Plan, props: dict[str, dict[str, object]], panes: tuple[str, ...], heard: frozenset[str] | None, /) -> tuple[_Fact, list[tuple[str, str, object]], tuple[str, ...]]:
    began, path, raised = anyio.current_time(), plan.work / "session.log", plan.raised
    command = (*plan.command(path), "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--no-session-persistence")
    trees, rewrites, refused, faults = list[tuple[str, str, object]](), list[tuple[str, str, str]](), list[tuple[str, str, str]](), list[tuple[str, str, str]]()
    async with await anyio.open_file(path, "w+", errors="replace") as stream, await anyio.open_process(command, cwd=plan.work, env=plan.environment, stderr=subprocess.DEVNULL) as process:
        if process.stdin is None or process.stdout is None:
            raise ValueError(command)
        session = _Headless(process.stdin, BufferedByteReceiveStream(process.stdout))
        try:
            vp = {"columns": plan.size[0], "rows": plan.size[1], "isFullscreen": True}
            faults += [("refused attach", s, " ".join(_leaves(a))) for s in _REMOTE if "error" in (a := await session.ask("ui_attach", surface=s, client_id=s, viewport=vp))]
            await session.quiet()
            for typed in (step.typed for step in plan.steps if step.typed):
                await session.send({"type": "user", "message": {"role": "user", "content": typed}}, "result")
                await session.quiet()
            panes = (*panes, *(pane for push in session.pushes for pane in _panes(push, plan.name)))
            for component, request, surface in ((*site, surface) for site in plan.sites(panes, heard) for surface in _REMOTE if surface in raised.get(site[0], _SURFACES)):
                site, given = (s := f"{component} {request}".rstrip()), props.get(s, {})
                match await session.ask("ui_render", surface=surface, client_id=surface, component=component, instance_id=request or component, props=given):
                    case {"tree": tree, "rewritten": rewritten, "props": dict(made)}:
                        trees.append((site, f"session/{surface}", tree))
                        rewrites += [(f"rewrite {site}", surface, ", ".join(_leaves(ch)))] if (ch := {k: v for k, v in made.items() if rewritten and given.get(k) != v}) else []
                    case answer:
                        refused.append((f"refused {site}", surface, " ".join(_leaves(answer))))
        except (anyio.BrokenResourceError, anyio.IncompleteRead) as error:
            faults.append(("session", "ended", str(error)))
        finally:
            with anyio.CancelScope(shield=True):
                await process.stdin.aclose()
                with anyio.move_on_after(_ANSWER):
                    await process.wait()
                await process.aclose()
        await stream.seek(0)
        await (log := _Log(stream, plan.name)).read(final=True)
    pushed: dict[str, None] = {}
    for push in session.pushes:
        if push.get("subtype") == "ui_panes" and "shown_id" in push and (held := _panes(push, plan.name)):
            pushed[_labeled("panes", (*held, f"shown={push['shown_id']}"))] = None
        elif isinstance(kind := push.get("subtype"), str) and push.get("plugin") == plan.name and kind != "ui_log" and {"type", "uuid", "session_id", "written_at"} <= push.keys():
            pushed[_labeled(kind.removeprefix("ui_"), _leaves({k: v for k, v in push.items() if k not in {"subtype", "plugin", "type", "uuid", "session_id", "written_at"}}))] = None
    no_types = () if raised else (_Fact("types: none in the bundle, refusals not counted"),)
    parts = (*no_types, *map(_Fact, pushed), *_grouped(faults, fault=True), *_grouped(rewrites), *_grouped(refused, fault=bool(raised)), *_engine(log.entries, plan.name))
    return _Fact(f"session: pushes={len(session.pushes)} seconds={anyio.current_time() - began:.1f}", parts), trees, panes


async def _staged(plan: _Plan, layouts: tuple[_Layout, ...], source: Path, bodies: list[bytes], /) -> tuple[_Fact, ...]:
    timed = any(not cs or "TurnDuration" in cs for cs, _ in plan.hooks)
    settings = {"remoteControlAtStartup": False, "spinnerTipsEnabled": False, "promptSuggestionEnabled": False, "enabledPlugins": {"cc-plugin-promos@builtin": False}, "showTurnDuration": timed}
    await anyio.gather(
        anyio.to_thread.run_sync(shutil.copytree, source, plan.work / "copy"),
        anyio.to_thread.run_sync(shutil.copytree, Path(await anyio.Path(__file__).resolve()).parent / _RECORDER_NAME, plan.work / _RECORDER_NAME),
        anyio.to_thread.run_sync(partial(shutil.copytree, source, plan.work / "kit", ignore=shutil.ignore_patterns("*.test.ts", "*.test.tsx"))),
        (anyio.Path(plan.work) / "settings.json").write_bytes(_ENCODE_JSON.encode(settings)),
    )
    outside = {key: value for key, value in os.environ.items() if not key.startswith("ZELLIJ")} if plan.watch else {}
    if plan.watch:
        await anyio.run_process(("zellij", "delete-session", plan.watch), env=outside, check=False)
        await anyio.run_process(("zellij", "attach", "--create-background", plan.watch), env=outside, check=False)
        with anyio.move_on_after(_ANSWER):
            while True:
                if b"terminal_" in (await anyio.run_process(("zellij", "--session", plan.watch, "action", "list-panes"), env=outside, check=False)).stdout:
                    break
                await anyio.sleep(0.05)
    results = await anyio.amap(partial(_run_layout, plan, outside), layouts) if layouts else []
    live, records = [fact for fact, _ in results], [record for _, batch in results for record in batch]
    renders = [record for record in records if record.event == "ui.render"]
    props, panes = {r.site: h for r in renders if isinstance(h := r.args.get("props"), dict)}, tuple(str(r.args["id"]) for r in records if r.event == "ui.open" and r.origin == plan.name)
    heard = frozenset(str(record.args.get("component")) for record in renders if any(link.plugin == plan.name for link in record.links)) if live else None
    session, told, panes = await _run_remote(plan, props, panes, heard)
    began, kit = anyio.current_time(), plan.work / "kit"
    table = [(c, req, plan.raised.get(c, _SURFACES), props.get(f"{c} {req}".rstrip(), {})) for c, req in plan.sites(panes, heard)]
    test = (
        f"const NAME = {_ENCODE_JSON.encode(plan.name).decode()}, SITES = {_ENCODE_JSON.encode(table).decode()};\n"
        "import { test } from 'claude-code/testing';\n"
        "const mark = (...f) => console.log('@@' + JSON.stringify(f)), keys = (n) => (n && typeof n === 'object' ? [...(n.type === 'Button' && n.props?.key ? [n.props.key] : []), ...(n.children ?? []).flatMap(keys)] : []);\n"
        "test('preview', async ($) => { for (const [component, requestId, surfaces, props] of SITES) for (const surface of surfaces) {\n"
        "  const site = [component, requestId].filter(Boolean).join(' '); let ui; try { ui = await $.ui.mount({ plugin: NAME, surface, component, requestId: requestId || undefined, props }); } catch (e) { mark('refused', `refused ${site}`, surface, String(e)); continue; }\n"
        "  const tree = await ui.drawn(); mark('tree', site, surface, tree);\n"
        "  for (const key of keys(tree)) try { mark('press', `press ${site} ${key}`, surface, (await ui.press({ key })) ?? null); } catch (e) { mark('refused', `fault press ${site} ${key}`, surface, String(e)); }\n  await ui.unmount();\n}});\n"
    )
    await (anyio.Path(kit) / "preview.test.ts").write_text(test, encoding="utf-8")
    ran = await anyio.run_process(("claude", "plugin", "test", str(kit)), check=False, stderr=subprocess.STDOUT)
    raw_out, output = (raw := ran.stdout.decode(errors="replace")), raw.splitlines()
    marked = [msgspec.json.decode(line.removeprefix("@@"), type=tuple[str, str, str, object]) for line in output if line.startswith("@@[")]
    reported = dict.fromkeys(line.strip() for block in raw_out.split("the engine reported:")[1:] for line in block.split("\n\n")[0].splitlines())
    mounted, finals = [(s, f"mount/{u}", t) for k, s, u, t in marked if k == "tree"], {r.site: _jsx(r.answer) for r in renders if r.answer is not None and r.args.get("plugin") in {plan.name, None}}
    mount_parts = (
        *_grouped((label, surface, "" if value is None else ", ".join(_leaves(value))) for kind, label, surface, value in marked if kind == "press"),
        *_grouped(((label, surface, str(value)) for kind, label, surface, value in marked if kind == "refused"), fault=True),
        *(_Fact(_labeled("fault" if broke else "kit", (_MEASURES.sub("", line),)), fault=broke) for line in reported if plan.name in line for broke in (_BROKE.search(line) is not None,)),
        *(_Fact(_labeled("kit", (line,))) for line in (islice(filter(str.strip, output), 12) if ran.returncode != 0 and not marked else ())),
    )
    mount = _Fact(f"mount: trees={len(mounted)} of={sum(len(s) for _, _, s, _ in table)} kit={'passed' if ran.returncode == 0 else 'failed'} seconds={anyio.current_time() - began:.1f}", mount_parts)
    trees = _grouped((s, w, "same as live" if finals.get(s) == t else t) for s, w, t in sorted((s, w, _jsx(t)) for s, w, t in (*mounted, *told)))
    sent, own = [b.decode(errors="replace") for b in bodies], [r for r in records if plan.name in {r.origin, r.args.get("plugin")}]
    texts = {t for r in own for t in _drawn(r.answer)} | {v for r in own if r.origin == plan.name for v in r.args.values() if isinstance(v, str)}
    model = _Fact(f"model: requests={len(sent)} bytes={sum(map(len, bodies))}", tuple(_Fact(_labeled("reads", (t,))) for t in sorted(texts) if len(t) >= 6 and any(t in b for b in sent)))
    return (*live, mount, session, *((_Fact("trees", trees),) if trees else ()), model)


# --- [COMMAND]


async def _run(bundle: Path, steps: tuple[_Step, ...], layouts: tuple[_Layout, ...], size: tuple[int, int], limit: float, watch: str, /) -> int:
    began, source, manifest_path = anyio.current_time(), (src := await anyio.Path(bundle).resolve()), src / ".claude-plugin" / "plugin.json"
    try:
        name: object = _DECODE_DICT.decode(await manifest_path.read_bytes()).get("name")
    except (OSError, msgspec.DecodeError) as error:
        name = error
    if not isinstance(name, str):
        sys.stderr.write(f"error: {manifest_path}: {name if isinstance(name, Exception) else 'missing plugin name'}\n")
        return 1
    checked = await anyio.run_process(("claude", "plugin", "validate", "--json", str(source)), check=False)
    try:
        val: dict[str, object] | Exception = _DECODE_DICT.decode(checked.stdout)
    except msgspec.DecodeError as error:
        val = error
    if not isinstance(val, dict) or not isinstance(ok := val.get("success"), bool) or not isinstance(manifest_part := val.get("manifest"), dict):
        detail = (checked.stderr or checked.stdout).decode(errors="replace").strip() or (val if isinstance(val, Exception) else "invalid validation payload")
        sys.stderr.write(f"error: claude plugin validate exit={checked.returncode}: {detail}\n")
        return 1
    parts = (manifest_part, *(p for p in cs if isinstance(p, dict))) if isinstance(cs := val.get("contents"), list) else (manifest_part,)
    told = tuple(_Fact(_labeled(k[:-1], _leaves(f)), fault=k == "errors") for k in ("errors", "warnings") for p in parts if isinstance(xs := p.get(k), list) for f in xs)
    facts = [_Fact(f"validate: {'passed' if ok else 'failed'} seconds={anyio.current_time() - began:.1f}", told, fault=not ok and not any(fact.fault for fact in told))]
    mods = [m for p in parts if isinstance(ms := p.get("modules"), list) for m in ms if isinstance(m, dict)]
    hs = [h for mod in mods if isinstance(ms := mod.get("hooks"), list) for h in ms if isinstance(h, dict) and isinstance(pat := h.get("pattern"), str) and fnmatchcase("ui.render", pat)]
    hooks = tuple((_values(k.get("component")), "".join(_values(k.get("requestId"))[:1])) if isinstance(m := h.get("matcher"), dict) and isinstance(k := m.get("has"), dict) else ((), "") for h in hs)
    if ok:
        try:
            dts = await (source / ".claude-plugin" / "types" / "claude-code" / "index.d.ts").read_text(encoding="utf-8")
        except FileNotFoundError:
            dts = ""
        pat = r"Raised on (?:every attached surface|the (?P<surfaces>[a-z, ]+?) surfaces? only)\.\s*\*/\s*(?P<component>\w+)\??:"
        raised, bodies = frozendict({h["component"]: tuple(s for s in _SURFACES if h["surfaces"] is None or s in h["surfaces"]) for h in re.finditer(pat, dts)}), list[bytes]()
        with _workspace(name) as work:
            async with _model(bodies) as model:
                facts += await _staged(_Plan(work, name, steps, size, limit, model, watch, hooks, raised), layouts, Path(source), bodies)
    faults = {fault for fact in facts for fault in fact.faults()}
    sys.stdout.write(f"preview {name}: {f'failed faults={len(faults)}' if faults else 'passed'} seconds={anyio.current_time() - began:.1f}\n")
    sys.stdout.writelines(line for fact in facts for line in fact.lines())
    return 1 if faults else 0


def main(argv: Sequence[str] | None = None, /) -> int:
    """Validates a built Claude Code mod, paints terminal layouts, mounts every surface, and reports."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("bundle", type=Path, help="Built plugin folder holding .claude-plugin/plugin.json.")
    parser.add_argument("--step", action="append", default=[], metavar="KIND:VALUE", help="key:KEYS, type:TEXT, call:TOOL JSON, say:TEXT, wait:REGEX, or resize:COLUMNS ROWS.")
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--layout", action="append", default=None, type=str.lower, choices=tuple(member.name.lower() for member in _Layout), help="Terminal layouts run.")
    group.add_argument("--empty-layout", action="store_true", help="Run validate, mount, and session with no terminal layout.")
    parser.add_argument("--size", nargs=2, type=int, default=[120, 40], metavar=("COLUMNS", "ROWS"), help="Terminal columns and rows.")
    parser.add_argument("--limit", type=float, default=5.0, help="Seconds a step waits for activity and then quiet.")
    parser.add_argument("--watch", default="", help="Zellij session showing each terminal run, created when absent.")
    ns = parser.parse_args(argv)
    if not ns.bundle.is_dir() or any(n <= 0 for n in ns.size) or ns.limit <= _QUIET:
        parser.error(f"invalid arguments: bundle={ns.bundle} size={ns.size[0]}x{ns.size[1]} limit={ns.limit} (need dir, size>0, limit>{_QUIET})")
    steps: list[_Step] = []
    try:
        for raw in ns.step:
            kind, _, val = raw.partition(":")
            match kind, val.split():
                case "key", [_, *_]:
                    steps.append(_Step(label=raw, sends=tuple(("send-keys", *k.split()) for k in re.sub(r"(?<=\bEscape)\s+", "\n", val).splitlines())))
                case "resize", [c, r] if c.isascii() and c.isdecimal() and r.isascii() and r.isdecimal():
                    steps.append(_Step(label=raw, sends=(("resize-window", "-x", c, "-y", r),)))
                case "wait", [_, *_]:
                    steps.append(_Step(label=raw, until=re.compile(val)))
                case (("call" | "say" | "type"), [head, *_]):
                    if kind == "call":
                        _DECODE_DICT.decode(val.removeprefix(head))
                    elif kind == "say":
                        _spoken(val)
                    typed = val if kind == "type" else raw
                    steps.append(_Step(label=raw, typed=typed, sends=(("send-keys", "-l", typed), ("send-keys", "Enter"))))
                case _:
                    parser.error("step: key:KEYS, type:TEXT, wait:REGEX, resize:COLUMNS ROWS, call:TOOL JSON, say:TEXT")
    except (msgspec.DecodeError, re.PatternError) as error:
        parser.error(str(error))
    layouts = () if ns.empty_layout else tuple(_Layout) if ns.layout is None else tuple(dict.fromkeys(_Layout[item.upper()] for item in ns.layout))
    signal.signal(signal.SIGTERM, signal.getsignal(signal.SIGINT))
    try:
        return anyio.run(_run, ns.bundle, tuple(steps), layouts, (ns.size[0], ns.size[1]), ns.limit, ns.watch)
    except KeyboardInterrupt:
        return 130


if __name__ == "__main__":
    sys.exit(main())
