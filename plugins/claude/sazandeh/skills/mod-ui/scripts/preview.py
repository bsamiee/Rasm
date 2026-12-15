#!/usr/bin/env -S uv run --locked --script
# /// script
# requires-python = ">=3.15"
# dependencies = ["expression", "anyio", "httptools", "msgspec", "wcwidth"]
#
# [tool.uv]
# prerelease = "allow"
# ///
"""Reports what a built Claude Code mod draws, calls, and refuses on every surface."""

from contextlib import asynccontextmanager, AsyncExitStack, contextmanager, ExitStack
from enum import StrEnum
from functools import cache, partial, reduce
import os
from pathlib import Path
import re
import sys
from typing import final
lazy import argparse
lazy from collections import Counter
lazy from collections.abc import AsyncGenerator, Callable, Generator, Iterable, Iterator, Sequence
lazy import ctypes
lazy from difflib import SequenceMatcher
lazy from fnmatch import fnmatchcase
lazy from itertools import accumulate, groupby, islice, pairwise
lazy import shlex
lazy import shutil
lazy import signal
lazy import subprocess
lazy import tempfile
lazy from types import TracebackType
lazy from uuid import uuid4

from expression import Error, Ok, Result
from expression.extra.result import catch
import msgspec
lazy import anyio
lazy from anyio.abc import ByteSendStream, SocketAttribute, SocketStream
lazy import anyio.functools
lazy from anyio.itertools import count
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


@final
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


def _handled[E: BaseException](errors: type[E] | tuple[type[E], ...], handle: Callable[[E], object] = lambda _: None, /) -> ExitStack[bool]:
    def on_exit(_: type[BaseException] | None, error: BaseException | None, __: TracebackType | None) -> bool:
        match error:
            case _ if isinstance(error, errors):
                handle(error)
                return True
            case _:
                return False

    stack = ExitStack[bool]()
    stack.push(on_exit)
    return stack


class _Log:
    """Reads a debug log forward into entries and recorder records."""

    def __init__(self, stream: anyio.AsyncFile[str], name: str, /) -> None:
        self.stream, self.name, self.pending, self.chunks, self.entries, self.active = stream, name, "", list[str](), list[tuple[str, str] | _Record](), float("-inf")

    async def read(self, *, final: bool = False) -> None:
        match await self.stream.read(), final:
            case "", False:
                return
            case data, _:
                whole = re.split(r"\n(?=\d{4}-\d\d-\d\dT)", self.pending + data)
                self.pending = "" if final else whole.pop()
                pieces = tuple(
                    (hit["level"], text, _RECORD.match(text))
                    for line in whole
                    if (hit := _ENTRY.match(line)) is not None
                    for text in (_DECODE_STR.decode(hit["quoted"]) if hit["quoted"] else hit["text"].rstrip("\n"),)
                )
                folded = tuple(
                    accumulate(
                        pieces,
                        lambda held, piece: (
                            ((), (_DECODE_RECORD.decode("".join((*held[0], piece[2]["chunk"]))),))
                            if piece[2] is not None and piece[2]["more"] == "0"
                            else ((*held[0], piece[2]["chunk"]), ())
                            if piece[2] is not None
                            else (held[0], ((piece[0], piece[1]),))
                        ),
                        initial=(tuple(self.chunks), tuple(self.entries[:0])),
                    )
                )
                self.chunks = list(folded[-1][0])
                self.entries.extend(entry for _, emitted in folded for entry in emitted)
                self.active = anyio.current_time() if any(chunk or self.name in text for _, text, chunk in pieces) else self.active


class _Terminal:
    """Drives one tmux session through its control client."""

    def __init__(self, commands: ByteSendStream, output: BufferedByteReceiveStream, log: _Log, /) -> None:
        self.commands, self.output, self.log, self.drawn, self.done = commands, output, log, float("-inf"), anyio.Event()

    async def send(self, *command: str) -> None:
        with _handled(anyio.BrokenResourceError, lambda _: self.done.set()):
            await self.commands.send(f"{shlex.join(command)}\n".encode())

    async def pump(self) -> None:
        async def stopping() -> bool:
            match self.done.is_set():
                case True:
                    return True
                case False:
                    line = await self.output.receive_until(b"\n", sys.maxsize)
                    self.drawn = anyio.current_time() if line.startswith(b"%output") else self.drawn
                    return False

        with _handled((anyio.IncompleteRead, anyio.EndOfStream, anyio.BrokenResourceError, anyio.ClosedResourceError), lambda _: self.done.set()):
            await anext(n async for n in count() if await stopping())

    async def settle(self, since: float, limit: float, /, *, quiet: float = _QUIET, until: re.Pattern[str] | None = None) -> str:
        seen, heard = len(self.log.entries), until is None

        async def quiet_after_activity() -> bool:
            nonlocal seen, heard
            with anyio.move_on_after(0.05):
                await self.done.wait()
            await self.log.read()
            match heard, until:
                case False, re.Pattern():
                    heard, seen = any(until.search(e[1]) for e in self.log.entries[seen:] if isinstance(e, tuple)), len(self.log.entries)
                case _:
                    pass
            last = max(self.drawn, self.log.active)
            return last > since and anyio.current_time() - last >= quiet and heard

        with anyio.CancelScope(deadline=since + limit):
            result = await anext((settled async for _ in count() if (settled := not self.done.is_set() and await quiet_after_activity()) or self.done.is_set()), None)
            match result:
                case True:
                    return "settled"
                case _:
                    pass
        return "unsettled" if max(self.drawn, self.log.active) > since else "unchanged"


class _Headless:
    """Speaks stream-json with one headless session and keeps its interface pushes."""

    def __init__(self, commands: ByteSendStream, output: BufferedByteReceiveStream, /) -> None:
        self.commands, self.output, self.pushes = commands, output, list[dict[str, object]]()

    async def send(self, message: dict[str, object], kind: str, /, *, request_id: str | None = None) -> dict[str, object]:
        def matches(reply: dict[str, object], /) -> bool:
            return reply.get("type") == kind and (request_id is None or (isinstance(response := reply.get("response"), dict) and response.get("request_id") == request_id))

        await self.commands.send(_ENCODE_JSON.encode(message) + b"\n")
        with anyio.move_on_after(_ANSWER):
            return await anext(reply async for _ in count() if matches(reply := await self.read()))
        return {}

    async def read(self) -> dict[str, object]:
        msg = _DECODE_DICT.decode(await self.output.receive_until(b"\n", sys.maxsize))
        self.pushes += [msg] if msg.get("type") == "system" and isinstance(s := msg.get("subtype"), str) and s.startswith("ui_") else []
        return msg

    async def quiet(self) -> None:
        async def gap() -> bool:
            with anyio.move_on_after(_QUIET) as held:
                await self.read()
            return held.cancelled_caught

        with anyio.move_on_after(_ANSWER):
            await anext(n async for n in count() if await gap())

    async def ask(self, subtype: str, /, **request: object) -> dict[str, object]:
        req_id = uuid4().hex
        heard = await self.send({"type": "control_request", "request_id": req_id, "request": {"subtype": subtype, **request}}, "control_response", request_id=req_id)
        match heard.get("response"):
            case {"subtype": "success", "response": dict(inner)}:
                return msgspec.convert(inner, dict[str, object])
            case {"error": error}:
                return {"error": error}
            case _:
                return {"error": " ".join(_leaves(heard)) or f"no answer seconds={_ANSWER:g}"}


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [PARSING]


def _spoken(text: str, /) -> str:
    return _DECODE_STR.decode(f'"{re.sub(r'(?<!\\)((?:\\\\)*)"', r'\1\\"', text)}"')


def _values(match: object, /) -> tuple[str, ...]:
    return () if not isinstance(match, dict) else (v,) if isinstance(v := match.get("is"), str) else tuple(x for i in a for x in _values(i)) if isinstance(a := match.get("anyOf"), list) else ()


def _leaves(value: object, path: str = "", /) -> Iterator[str]:
    match value:
        case dict() | frozendict():
            yield from (leaf for key, part in value.items() for leaf in _leaves(part, f"{path}.{key}" if path else str(key)))
        case list() | tuple():
            yield from (leaf for key, part in enumerate(value) for leaf in _leaves(part, f"{path}.{key}" if path else str(key)))
        case _:
            yield f"{path}={value if isinstance(value, str) else _ENCODE_JSON.encode(value).decode()}"


def _jsx(node: object, /) -> str:
    match node:
        case {"type": str(kind)}:
            attrs = "".join(f" {x}" for x in _leaves(node.get("props") or {}))
            held = "".join(map(_jsx, children)) if isinstance(children := node.get("children"), list) else ""
            return f"<{kind}{attrs}>{held}</{kind}>" if held else f"<{kind}{attrs}/>"
        case str():
            return node
        case _:
            return _ENCODE_JSON.encode(node).decode()


def _drawn(node: object, /) -> Iterator[str]:
    yield from ((node,) if isinstance(node, str) else (t for ch in c for t in _drawn(ch)) if isinstance(node, dict) and isinstance(c := node.get("children"), list) else ())


def _labeled(label: str, leaves: Iterable[str], /) -> str:
    return f"{s[:400]} cut={len(s) - 400}" if len(s := (f"{label}: {', '.join(leaves)}".removesuffix(": ") if label else ", ".join(leaves)).replace("\n", "\\n")) > 400 else s


def _grouped(rows: Iterable[tuple[str, str, str]], /, *, fault: bool = False) -> tuple[_Fact, ...]:
    keyed = tuple(((label, value), surface) for label, surface, value in rows)
    return tuple(
        _Fact(_labeled(f"{label} {' '.join(dict.fromkeys(surface for held, surface in keyed if held == (label, value)))}", (value,)), fault=fault)
        for label, value in dict.fromkeys(held for held, _ in keyed)
    )


# --- [SCREEN]


@cache
def _apply_sgr(state: _SgrState, seq: str, /) -> _SgrState:
    match seq.startswith("\x1b[") and seq.endswith("m"), seq[2:-1]:
        case False, _:
            return state
        case True, "":
            return _EMPTY_SGR
        case True, body:
            parts = body.split(";")

    def applied(held: tuple[int, _SgrState], entry: tuple[int, str], /) -> tuple[int, _SgrState]:
        next_index, (flags, fg, bg) = held
        i, token = entry
        match i < next_index:
            case True:
                return held
            case _:
                pass
        colon = token.startswith(("38:", "48:"))
        code = int(token[:2]) if colon else 0 if not token else int(token) if token.isascii() and token.isdecimal() else -1
        match code:
            case 0:
                return i + 1, _EMPTY_SGR
            case 38 | 48:
                rest = token.split(":")[1:] if colon else parts[i + 1 : i + 5]
                spec = [rest[0], *rest[2:]] if colon and len(rest) >= 5 and rest[0] == "2" else rest
                values = [int(x) for x in spec[1 : (2 if spec[:1] == ["5"] else 4)] if x.isascii() and x.isdecimal() and int(x) <= 255]
                color = f"color({values[0]})" if spec[:1] == ["5"] and len(values) == 1 else f"#{values[0]:02x}{values[1]:02x}{values[2]:02x}" if spec[:1] == ["2"] and len(values) == 3 else ""
                skip = 0 if colon else 2 if spec[:1] == ["5"] else 4 if spec[:1] == ["2"] else 0
                return i + skip + 1, (flags, color or fg if code == 38 else fg, color or bg if code == 48 else bg)
            case _:
                attrs = flags | {code} if code in _ATTRS else flags.difference(_SGR_OFF.get(code, ()))
                return i + 1, (attrs, _SGR_FG.get(code, fg), _SGR_BG.get(code, bg))

    return reduce(applied, enumerate(parts), (0, state))[1]


@cache
def _format_look(state: _SgrState, /, *, blank: bool) -> str:
    flags, fg, bg = state
    flags, fg = (flags & {4, 9}, "") if blank and 7 not in flags else (flags, fg)
    return " ".join((*(name for code, name in _ATTRS.items() if code in flags), *((fg,) if fg else ()), *((f"on {bg}",) if bg else ())))


# --- [REPORT]


def _recorded(record: _Record, name: str, /) -> Iterator[_Fact]:
    links, own = [k for k in record.links if k.plugin == name], name in {record.origin, record.args.get("plugin")}
    match record.event, record.answer, own:
        case event, _, True if event != "ui.render":
            yield _Fact(_labeled(event.removeprefix("ui."), (*_leaves(record.args), *(() if record.answer is None else _leaves({"answer": record.answer})))))
        case "ui.render", answer, _ if answer is not None and (own or links):
            yield _Fact(_labeled(f"draw {record.site}", (_jsx(answer),)))
        case "ui.render", _, _ if record.rewrote and links:
            yield _Fact(_labeled(f"rewrite {record.site}", _leaves(record.rewrote)))
    yield from (_Fact(_labeled(f"fault {record.site}", filter(None, (k.outcome, k.reason))), fault=True) for k in links if k.outcome in {"caught", "expired", "kept", "rejected", "skipped"})


def _engine(entries: Iterable[tuple[str, str] | _Record], name: str, /) -> tuple[_Fact, ...]:
    named = re.compile(rf"(?<![\w-]){re.escape(name)}(?![\w-])")

    def fact(level: str, text: str, /) -> _Fact | None:
        own = text.removeprefix(f"[{name}] ")
        match level, _MODULE.match(text), re.match(r"\$\.ui\.log(?: \(to (?P<to>debug)\))?: ", own):
            case _, re.Match() as h, _ if h["plugin"] == name:
                return _Fact(_labeled("load", (h["verdict"],)), fault=h["verdict"].startswith("failed"))
            case _, _, re.Match() as h if own != text:
                return _Fact(_labeled(f"log {h['to'] or ''}".strip(), (_MEASURES.sub("", own[h.end() :]),)), fault=re.search(r"\blevel=(?:WARN|ERROR|FATAL)\b| hook failed: ", own) is not None)
            case _ if own != text:
                return _Fact(_labeled("", (_MEASURES.sub("", own),)))
            case "ERROR" | "WARN", _, _ if named.search(text):
                return _Fact(_labeled(level.lower(), (_MEASURES.sub("", text),)), fault=True)
            case _:
                return None

    counted = Counter(row for entry in entries if isinstance(entry, tuple) and (row := fact(*entry)) is not None)
    return tuple(_Fact(f"{fact.text}{f' times={times}' if times > 1 else ''}", fault=fact.fault) for fact, times in counted.items())


def _panes(push: dict[str, object], name: str, /) -> tuple[str, ...]:
    match push:
        case {"subtype": "ui_panes", "panes": list(panes)}:
            return tuple(pid for pane in panes if isinstance(pane, dict) and pane.get("plugin") == name and isinstance(pid := pane.get("id"), str))
        case _:
            return ()


# --- [COMPOSITION] ----------------------------------------------------------------------

# --- [RESOURCES]


@contextmanager
def _workspace(name: str, /) -> Generator[Path]:
    def purge(*paths: Path) -> tuple[tuple[subprocess.CompletedProcess[bytes], Result[None, FileNotFoundError]], ...]:
        return tuple((subprocess.run(("claude", "purge", str(path), "--yes"), capture_output=True, check=False), catch(shutil.rmtree, exception=FileNotFoundError)(path)) for path in paths)

    def alive(pid: int, /) -> bool:
        match sys.platform:
            case "win32":
                k32 = getattr(ctypes, "WinDLL", ctypes.CDLL)("kernel32")
                match k32.OpenProcess(0x1000, 0, pid):
                    case 0:
                        return False
                    case handle:
                        with ExitStack() as cleanup:
                            cleanup.callback(k32.CloseHandle, handle)
                            code = ctypes.c_ulong()
                            return bool(k32.GetExitCodeProcess(handle, ctypes.byref(code))) and code.value == 259
            case _:
                match catch(os.kill, exception=OSError)(pid, 0):
                    case Ok() | Error(error=PermissionError()):
                        return True
                    case Error():
                        return False

    root = Path(tempfile.gettempdir()).resolve() / "mod-preview"
    purge(
        *(
            left
            for left in root.glob("*")
            for _, delimiter, token in (left.name.rpartition("-"),)
            if delimiter and token.isascii() and token.isdecimal()
            for pid in (int(token),)
            if pid <= 0 or not alive(pid)
        )
    )
    work = root / f"{name}-{os.getpid()}"
    work.mkdir(parents=True)
    with ExitStack() as cleanup:
        cleanup.callback(purge, work)
        yield work


@asynccontextmanager
async def _model(bodies: list[bytes], /) -> AsyncGenerator[str]:
    def reply(body: bytes) -> tuple[bytes, bytes]:
        match body:
            case b"":
                return b"application/json", b"{}"
            case _:
                pass
        bodies.append(body)
        asked = _DECODE_DICT.decode(body)
        match asked.get("stream"):
            case value if not value:
                return b"application/json", b'{"input_tokens":1}'
            case _:
                pass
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
        return (
            b"text/event-stream",
            b'event: message_start\ndata: {"type":"message_start","message":{"id":"msg_preview","type":"message","role":"assistant","model":"preview","content":[],"usage":{"input_tokens":1,"output_tokens":1}}}\n\n'
            + b"event: content_block_start\ndata: %b\n\nevent: content_block_delta\ndata: %b\n\n" % pair
            + b'event: content_block_stop\ndata: {"type":"content_block_stop","index":0}\n\nevent: message_delta\ndata: {"type":"message_delta","delta":{"stop_reason":"%b"},"usage":{"output_tokens":1}}\n\nevent: message_stop\ndata: {"type":"message_stop"}\n\n'
            % (b"tool_use" if tool else b"end_turn"),
        )

    async def serve(stream: SocketStream) -> None:
        collector = _HttpCollector()

        async def transmitted(request: tuple[bytes, bytes, bool], /) -> bool:
            body, method, keep = request
            ctype, payload = reply(body)
            head = b"HTTP/1.1 200 OK\r\nContent-Type: %b\r\nContent-Length: %d\r\nConnection: %b\r\n\r\n" % (ctype, len(payload), b"keep-alive" if keep else b"close")
            await stream.send(head if method == b"HEAD" else head + payload)
            return keep

        async def closed(chunk: bytes, /) -> bool:
            collector.parser.feed_data(chunk)
            completed, collector.completed = collector.completed, []
            match await anext((request for request in completed if not await transmitted(request)), None), collector.expect:
                case tuple(), _:
                    return True
                case None, 2:
                    collector.expect = 0
                    await stream.send(b"HTTP/1.1 100 Continue\r\n\r\n")
                case _:
                    pass
            return False

        async with stream:
            with _handled((anyio.EndOfStream, anyio.BrokenResourceError, anyio.ClosedResourceError, OSError, httptools.HttpParserError)):
                await anext((chunk async for chunk in stream if not chunk or await closed(chunk)), b"")

    async with await anyio.create_tcp_listener(local_host="127.0.0.1", local_port=0) as listener, anyio.create_task_group() as group:
        with ExitStack() as cleanup:
            cleanup.callback(group.cancel_scope.cancel)
            group.start_soon(listener.serve, serve)
            yield f"http://127.0.0.1:{listener.extra_attributes[SocketAttribute.local_port]()}"


# --- [STAGES]


async def _run_layout(plan: _Plan, watch_env: dict[str, str], layout: _Layout, /) -> tuple[_Fact, list[_Record]]:
    began, label, socket, path = anyio.current_time(), (lb := layout.name.lower()), f"{lb}.sock", plan.work / f"{lb}.log"
    opts = "set -g destroy-unattached on ; set -g default-terminal tmux-256color ; set -g focus-events on ; set -g window-size manual ; set -g bell-action none ; set -g status off ;"
    session = ("new-session", "-x", str(plan.size[0]), "-y", str(plan.size[1]), "-e", f"CLAUDE_CODE_NO_FLICKER={layout.value}", "-e", "COLORTERM=truecolor")
    command = ("tmux", "-u", "-S", socket, "-f", os.devnull, "-C", *opts.split(), *session, "--", *plan.command(path))
    facts, exited = list[_Fact](), False

    def decoded(held: tuple[_SgrState, _Row], raw_line: str, /) -> tuple[_SgrState, _Row]:
        segments = tuple(wcwidth.iter_sequences(raw_line.rsplit("\r", 1)[-1]))
        states = tuple(accumulate(segments, lambda state, token: _apply_sgr(state, token[0]) if token[1] else state, initial=held[0]))
        cells = tuple(
            cell
            for (segment, escape), state in zip(segments, islice(states, 1, None), strict=True)
            if not escape
            for looks in ((_format_look(state, blank=False), _format_look(state, blank=True)),)
            for cell in (
                ((glyph, looks[glyph == " "]) for glyph in segment)
                if segment.isascii() and segment.isprintable()
                else (
                    cell
                    for glyph in wcwidth.iter_graphemes(segment)
                    for look in (looks[not glyph.strip()],)
                    for cell in ((glyph, look), *(("", look),) * (wcwidth.width(glyph, control_codes="ignore") - 1))
                )
            )
        )
        return states[-1], cells

    def differences(row: _Row, held: _Row, /) -> tuple[tuple[int, str, str], ...]:
        inked = [x for x, (glyph, look) in enumerate(row) if glyph.strip() or look]
        moved = [x for x in inked if held[x : x + 1] != row[x : x + 1]]
        breaks = [n for n, (left, right) in enumerate(pairwise(moved), 1) if right - left > 3]
        return tuple(
            (
                first,
                "".join(glyph for glyph, _ in row[first : last + 1]).rstrip() or "(blank)",
                ", ".join(
                    f"{xs[0]}{f'-{xs[-1]}' if len(xs) > 1 else ''} {look}" for look, grp in groupby((x for x in inked if first <= x <= last), key=lambda x: row[x][1]) if look for xs in (tuple(grp),)
                ),
            )
            for h, t in pairwise((0, *breaks, len(moved)))
            if h < t
            for first, last in ((moved[h], moved[t - 1]),)
        )

    async with await anyio.open_file(path, "w+", errors="replace") as stream, await anyio.open_process(command, cwd=plan.work, env=plan.environment, stderr=subprocess.DEVNULL) as process:
        match process.stdin, process.stdout:
            case (None, _) | (_, None):
                raise ValueError(command)
            case commands, output:
                log = _Log(stream, plan.name)
                terminal = _Terminal(commands, BufferedByteReceiveStream(output), log)
        taken: tuple[tuple[str, str, float, int, tuple[_Row, ...]], ...] = ()
        since = began

        async def watched() -> None:
            zellij = ("zellij", "--session", plan.watch)
            viewer = ("tmux", "-S", socket, "attach", "-f", "read-only,ignore-size")
            opened = await anyio.run_process((*zellij, "run", "--close-on-exit", "--cwd", str(plan.work), "--name", f"preview {plan.name} {socket}", "--", *viewer), env=watch_env, check=False)
            match opened.returncode, opened.stdout:
                case code, _ if code:
                    facts.append(_Fact(_labeled("watch", (f"exit={code}", opened.stderr.decode().strip()))))
                case _, data if pane_id := data.decode().strip():
                    await anyio.run_process((*zellij, "action", "mute-pane", "--pane-id", pane_id), env=watch_env, check=False)
                case _:
                    pass

        async with anyio.create_task_group() as group:

            async def closed() -> None:
                nonlocal exited
                with anyio.CancelScope(shield=True):
                    await terminal.send("send-keys", "C-c", "C-c")
                    with anyio.move_on_after(5.0):
                        await terminal.done.wait()
                    exited = terminal.done.is_set()
                    match exited:
                        case False:
                            await terminal.send("kill-server")
                        case _:
                            pass
                    group.cancel_scope.cancel()
                    await log.read(final=True)

            async def captured(step: _Step, /) -> tuple[str, str, float, int, tuple[_Row, ...]]:
                nonlocal since

                async def sent(_: None, entry: tuple[int, tuple[str, ...]], /) -> None:
                    n, command = entry
                    await (terminal.settle(anyio.current_time(), 2.0, quiet=0.15) if n else anyio.lowlevel.checkpoint())
                    await terminal.send(*command)

                await anyio.functools.reduce(sent, enumerate(step.sends), None)
                settled = await terminal.settle(since, plan.limit, until=step.until)
                painted = await anyio.run_process(("tmux", "-S", socket, "capture-pane", "-p", "-e", "-N"), cwd=plan.work, check=False)
                text = painted.stdout.decode(errors="replace")
                rows = tuple(row for _, row in islice(accumulate(text.removesuffix("\n").split("\n") if text else (), decoded, initial=(_EMPTY_SGR, ())), 1, None))
                result = (step.label, settled, anyio.current_time() - since, len(log.entries), rows)
                since = anyio.current_time()
                return result

            group.start_soon(terminal.pump)
            async with AsyncExitStack() as cleanup:
                cleanup.push_async_callback(closed)
                match plan.watch:
                    case str() if plan.watch:
                        await watched()
                    case _:
                        pass
                taken = tuple([await captured(step) for step in (_Step(label="start", until=re.compile(r"session\.start: raised|hooks modules not loaded")), *plan.steps)])
        exit_row = ("exit", "settled" if exited else "killed", anyio.current_time() - since, len(log.entries), ())
    missing = () if any((h := _MODULE.match(e[1])) and h["plugin"] == plan.name for e in log.entries if isinstance(e, tuple)) else (_Fact("load: none", fault=True),)

    def reported(
        held: tuple[dict[str, tuple[_Fact, ...]], tuple[_Row, ...], int, _Fact], snapshot: tuple[str, str, float, int, tuple[_Row, ...]], /
    ) -> tuple[dict[str, tuple[_Fact, ...]], tuple[_Row, ...], int, _Fact]:
        shown, before, mark, _ = held
        name, settled, seconds, end, rows = snapshot
        entries = log.entries[mark:end]
        relevant = [entry for entry in entries if isinstance(entry, _Record)]
        drawn = {r.site: found for r in sorted(relevant, key=lambda r: r.order) if r.event == "ui.render" and (found := tuple(_recorded(r, plan.name)))}
        events = (*(f for r in relevant if r.event != "ui.render" for f in _recorded(r, plan.name)), *(f for site, found in drawn.items() if shown.get(site) != found for f in found))
        codes = [c for c in SequenceMatcher(a=before, b=rows, autojunk=False).get_opcodes() if c[0] != "equal"]
        changed = [
            (index, spans) for _, oa, os_, start, stop in codes for offset, index in enumerate(range(start, stop), oa) if (spans := differences(rows[index], before[offset] if offset < os_ else ()))
        ]
        scrolled = sum(max(0, os_ - oa - e + s) for _, oa, os_, s, e in codes)
        folded = (([i for _, (i, _) in grp], spans) for (_, spans), grp in groupby(enumerate(changed), key=lambda item: (item[1][0] - item[0], item[1][1])))
        screen = (
            (
                _Fact(f"rows: changed={len(changed)} of={len(rows)}{f' scrolled={scrolled}' if scrolled else ''}"),
                *(_Fact(f"{ix[0] + 1:02}{f'-{ix[-1] + 1:02}' if len(ix) > 1 else ''} @{s} {t}", (_Fact(lk),) if lk else ()) for ix, sp in folded for s, t, lk in sp),
            )
            if rows
            else ()
        )
        report = _Fact(f"step {name}: {settled} seconds={seconds:.2f}", (*events, *_engine(entries, plan.name), *screen))
        return shown | drawn, rows, end, report

    reports = (report for *_, report in islice(accumulate((*taken, exit_row), reported, initial=({}, (), 0, _Fact(""))), 1, None))
    return _Fact(f"live {label}: steps={len(plan.steps)} seconds={anyio.current_time() - began:.1f}", (*facts, *missing, *reports)), [e for e in log.entries if isinstance(e, _Record)]


# --- [COMMAND]


async def _run(bundle: Path, steps: tuple[_Step, ...], layouts: tuple[_Layout, ...], size: tuple[int, int], limit: float, watch: str, /) -> int:
    began, source, manifest_path = anyio.current_time(), (src := await anyio.Path(bundle).resolve()), src / ".claude-plugin" / "plugin.json"
    loaded = await anyio.to_thread.run_sync(catch(Path.read_bytes, exception=OSError), Path(manifest_path))
    match loaded.map(catch(_DECODE_DICT.decode, exception=msgspec.DecodeError)):
        case Ok(ok=Ok(ok={"name": str(name)})):
            pass
        case Error(error=error) | Ok(ok=Error(error=error)):
            sys.stderr.write(f"error: {manifest_path}: {error}\n")
            return 1
        case _:
            sys.stderr.write(f"error: {manifest_path}: missing plugin name\n")
            return 1
    checked = await anyio.run_process(("claude", "plugin", "validate", "--json", str(source)), check=False)
    match catch(_DECODE_DICT.decode, exception=msgspec.DecodeError)(checked.stdout):
        case Ok(ok={"success": bool(ok), "manifest": dict(manifest_part)} as val):
            pass
        case result:
            detail = (checked.stderr or checked.stdout).decode(errors="replace").strip() or (result.error if isinstance(result, Error) else "invalid validation payload")
            sys.stderr.write(f"error: claude plugin validate exit={checked.returncode}: {detail}\n")
            return 1
    parts = (manifest_part, *(p for p in cs if isinstance(p, dict))) if isinstance(cs := val.get("contents"), list) else (manifest_part,)
    told = tuple(_Fact(_labeled(k[:-1], _leaves(f)), fault=k == "errors") for k in ("errors", "warnings") for p in parts if isinstance(xs := p.get(k), list) for f in xs)
    facts = [_Fact(f"validate: {'passed' if ok else 'failed'} seconds={anyio.current_time() - began:.1f}", told, fault=not ok and not any(fact.fault for fact in told))]
    mods = [m for p in parts if isinstance(ms := p.get("modules"), list) for m in ms if isinstance(m, dict)]
    hs = [h for mod in mods if isinstance(ms := mod.get("hooks"), list) for h in ms if isinstance(h, dict) and isinstance(pat := h.get("pattern"), str) and fnmatchcase("ui.render", pat)]
    hooks = tuple((_values(k.get("component")), "".join(_values(k.get("requestId"))[:1])) if isinstance(m := h.get("matcher"), dict) and isinstance(k := m.get("has"), dict) else ((), "") for h in hs)
    match ok:
        case True:
            read = catch(partial(Path.read_text, encoding="utf-8"), exception=FileNotFoundError)
            dts = (await anyio.to_thread.run_sync(read, Path(source, ".claude-plugin", "types", "claude-code", "index.d.ts"))).default_value("")
            pat = r"Raised on (?:every attached surface|the (?P<surfaces>[a-z, ]+?) surfaces? only)\.\s*\*/\s*(?P<component>\w+)\??:"
            raised, bodies = frozendict({h["component"]: tuple(s for s in _SURFACES if h["surfaces"] is None or s in h["surfaces"]) for h in re.finditer(pat, dts)}), list[bytes]()
            timed = any(not cs or "TurnDuration" in cs for cs, _ in hooks)
            settings = {
                "remoteControlAtStartup": False,
                "spinnerTipsEnabled": False,
                "promptSuggestionEnabled": False,
                "enabledPlugins": {"cc-plugin-promos@builtin": False},
                "showTurnDuration": timed,
            }
            outside = {key: value for key, value in os.environ.items() if not key.startswith("ZELLIJ")} if watch else {}

            async def ready() -> bool:
                listed = await anyio.run_process(("zellij", "--session", watch, "action", "list-panes"), env=outside, check=False)
                match b"terminal_" in listed.stdout:
                    case True:
                        return True
                    case False:
                        await anyio.sleep(0.05)
                        return False

            with _workspace(name) as work:
                async with _model(bodies) as model:
                    plan = _Plan(work, name, steps, size, limit, model, watch, hooks, raised)
                    await anyio.gather(
                        anyio.to_thread.run_sync(shutil.copytree, Path(source), work / "copy"),
                        anyio.to_thread.run_sync(shutil.copytree, Path(await anyio.Path(__file__).resolve()).parent / _RECORDER_NAME, work / _RECORDER_NAME),
                        anyio.to_thread.run_sync(partial(shutil.copytree, Path(source), work / "kit", ignore=shutil.ignore_patterns("*.test.ts", "*.test.tsx"))),
                        (anyio.Path(work) / "settings.json").write_bytes(_ENCODE_JSON.encode(settings)),
                    )
                    match watch:
                        case str() if watch:
                            await anyio.run_process(("zellij", "delete-session", watch), env=outside, check=False)
                            await anyio.run_process(("zellij", "attach", "--create-background", watch), env=outside, check=False)
                            with anyio.move_on_after(_ANSWER):
                                await anext(n async for n in count() if await ready())
                        case _:
                            pass
                    results = await anyio.amap(partial(_run_layout, plan, outside), layouts) if layouts else []
                    live, records = [fact for fact, _ in results], [record for _, batch in results for record in batch]
                    renders = [record for record in records if record.event == "ui.render"]
                    props, panes = (
                        {r.site: msgspec.convert(passed, dict[str, object]) for r in renders if isinstance(passed := r.args.get("props"), dict)},
                        tuple(str(r.args["id"]) for r in records if r.event == "ui.open" and r.origin == name),
                    )
                    heard = frozenset(str(record.args.get("component")) for record in renders if any(link.plugin == name for link in record.links)) if live else None
                    session_began, path = anyio.current_time(), work / "session.log"
                    command = (*plan.command(path), "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--no-session-persistence")
                    session_trees, rewrites, refused, ended = list[tuple[str, str, object]](), list[tuple[str, str, str]](), list[tuple[str, str, str]](), list[tuple[str, str, str]]()
                    async with await anyio.open_file(path, "w+", errors="replace") as stream, await anyio.open_process(command, cwd=work, env=plan.environment, stderr=subprocess.DEVNULL) as process:
                        match process.stdin, process.stdout:
                            case (None, _) | (_, None):
                                raise ValueError(command)
                            case stdin, stdout:
                                session = _Headless(stdin, BufferedByteReceiveStream(stdout))

                        async def closed() -> None:
                            with anyio.CancelScope(shield=True):
                                await stdin.aclose()
                                with anyio.move_on_after(_ANSWER):
                                    await process.wait()
                                await process.aclose()

                        async def prompted(_: None, typed: str, /) -> None:
                            await session.send({"type": "user", "message": {"role": "user", "content": typed}}, "result")
                            await session.quiet()

                        async def captured(_: None, target: tuple[str, str, str], /) -> None:
                            component, request, surface = target
                            site = f"{component} {request}".rstrip()
                            given = props.get(site, {})
                            match await session.ask("ui_render", surface=surface, client_id=surface, component=component, instance_id=request or component, props=given):
                                case {"tree": tree, "rewritten": rewritten, "props": dict(made)}:
                                    session_trees.append((site, f"session/{surface}", tree))
                                    rewrites.extend(
                                        (f"rewrite {site}", surface, ", ".join(_leaves(changed))) for changed in ({k: v for k, v in made.items() if rewritten and given.get(k) != v},) if changed
                                    )
                                case answer:
                                    refused.append((f"refused {site}", surface, " ".join(_leaves(answer))))

                        async with AsyncExitStack() as cleanup:
                            cleanup.push_async_callback(closed)
                            with _handled((anyio.BrokenResourceError, anyio.IncompleteRead), lambda error: ended.append(("session", "ended", str(error)))):
                                viewport = {"columns": size[0], "rows": size[1], "isFullscreen": True}
                                ended.extend([
                                    ("refused attach", s, " ".join(_leaves(a))) for s in _REMOTE if "error" in (a := await session.ask("ui_attach", surface=s, client_id=s, viewport=viewport))
                                ])
                                await session.quiet()
                                await anyio.functools.reduce(prompted, (step.typed for step in steps if step.typed), None)
                                panes = (*panes, *(pane for push in session.pushes for pane in _panes(push, name)))
                                await anyio.functools.reduce(
                                    captured, ((*site, surface) for site in plan.sites(panes, heard) for surface in _REMOTE if surface in raised.get(site[0], _SURFACES)), None
                                )

                        await stream.seek(0)
                        await (log := _Log(stream, name)).read(final=True)

                    def described(push: dict[str, object], /) -> str:
                        match push:
                            case {"subtype": "ui_panes", "shown_id": shown} if held := _panes(push, name):
                                return _labeled("panes", (*held, f"shown={shown}"))
                            case {"subtype": str(kind), "plugin": plugin, "type": _, "uuid": _, "session_id": _, "written_at": _} if kind != "ui_log" and plugin == name:
                                return _labeled(kind.removeprefix("ui_"), _leaves({k: v for k, v in push.items() if k not in {"subtype", "plugin", "type", "uuid", "session_id", "written_at"}}))
                            case _:
                                return ""

                    pushed = dict.fromkeys(filter(None, map(described, session.pushes)))
                    no_types = () if raised else (_Fact("types: none in the bundle, refusals not counted"),)
                    session_parts = (*no_types, *map(_Fact, pushed), *_grouped(ended, fault=True), *_grouped(rewrites), *_grouped(refused, fault=bool(raised)), *_engine(log.entries, name))
                    session_report = _Fact(f"session: pushes={len(session.pushes)} seconds={anyio.current_time() - session_began:.1f}", session_parts)
                    mount_began, kit = anyio.current_time(), work / "kit"
                    table = [(c, req, raised.get(c, _SURFACES), props.get(f"{c} {req}".rstrip(), {})) for c, req in plan.sites(panes, heard)]
                    test = (
                        f"const NAME = {_ENCODE_JSON.encode(name).decode()}, SITES = {_ENCODE_JSON.encode(table).decode()};\n"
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
                    mounted, finals = (
                        [(s, f"mount/{u}", t) for k, s, u, t in marked if k == "tree"],
                        {r.site: _jsx(r.answer) for r in renders if r.answer is not None and r.args.get("plugin") in {name, None}},
                    )
                    mount_parts = (
                        *_grouped((label, surface, "" if value is None else ", ".join(_leaves(value))) for kind, label, surface, value in marked if kind == "press"),
                        *_grouped(((label, surface, str(value)) for kind, label, surface, value in marked if kind == "refused"), fault=True),
                        *(_Fact(_labeled("fault" if broke else "kit", (_MEASURES.sub("", line),)), fault=broke) for line in reported if name in line for broke in (_BROKE.search(line) is not None,)),
                        *(_Fact(_labeled("kit", (line,))) for line in (islice(filter(str.strip, output), 12) if ran.returncode != 0 and not marked else ())),
                    )
                    mount = _Fact(
                        f"mount: trees={len(mounted)} of={sum(len(s) for _, _, s, _ in table)} kit={'passed' if ran.returncode == 0 else 'failed'} seconds={anyio.current_time() - mount_began:.1f}",
                        mount_parts,
                    )
                    trees = _grouped((s, w, "same as live" if finals.get(s) == t else t) for s, w, t in sorted((s, w, _jsx(t)) for s, w, t in (*mounted, *session_trees)))
                    sent, own = [b.decode(errors="replace") for b in bodies], [r for r in records if name in {r.origin, r.args.get("plugin")}]
                    texts = {t for r in own for t in _drawn(r.answer)} | {v for r in own if r.origin == name for v in r.args.values() if isinstance(v, str)}
                    model_report = _Fact(
                        f"model: requests={len(sent)} bytes={sum(map(len, bodies))}", tuple(_Fact(_labeled("reads", (t,))) for t in sorted(texts) if len(t) >= 6 and any(t in b for b in sent))
                    )
                    facts += (*live, mount, session_report, *((_Fact("trees", trees),) if trees else ()), model_report)
        case _:
            pass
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
    match not ns.bundle.is_dir() or any(n <= 0 for n in ns.size) or ns.limit <= _QUIET:
        case True:
            parser.error(f"invalid arguments: bundle={ns.bundle} size={ns.size[0]}x{ns.size[1]} limit={ns.limit} (need dir, size>0, limit>{_QUIET})")
        case _:
            pass

    def parsed(raw: str, /) -> _Step:
        kind, _, val = raw.partition(":")
        match kind, val.split():
            case "key", [_, *_]:
                return _Step(label=raw, sends=tuple(("send-keys", *k.split()) for k in re.sub(r"(?<=\bEscape)\s+", "\n", val).splitlines()))
            case "resize", [c, r] if c.isascii() and c.isdecimal() and r.isascii() and r.isdecimal():
                return _Step(label=raw, sends=(("resize-window", "-x", c, "-y", r),))
            case "wait", [_, *_]:
                match catch(lambda: re.compile(val), exception=re.PatternError)():
                    case Ok(ok=until):
                        return _Step(label=raw, until=until)
                    case Error(error=error):
                        return parser.error(str(error))
            case (("call" | "say" | "type"), [head, *_]):
                match kind:
                    case "call":
                        _DECODE_DICT.decode(val.removeprefix(head))
                    case "say":
                        _spoken(val)
                    case _:
                        pass
                typed = val if kind == "type" else raw
                return _Step(label=raw, typed=typed, sends=(("send-keys", "-l", typed), ("send-keys", "Enter")))
            case _:
                return parser.error("step: key:KEYS, type:TEXT, wait:REGEX, resize:COLUMNS ROWS, call:TOOL JSON, say:TEXT")

    match catch(tuple[_Step, ...], exception=msgspec.DecodeError)(map(parsed, ns.step)):
        case Error(error=error):
            parser.error(str(error))
        case Ok(ok=steps):
            layouts = () if ns.empty_layout else tuple(_Layout) if ns.layout is None else tuple(dict.fromkeys(_Layout[item.upper()] for item in ns.layout))
            signal.signal(signal.SIGTERM, signal.getsignal(signal.SIGINT))
            with _handled(KeyboardInterrupt):
                return anyio.run(_run, ns.bundle, steps, layouts, (ns.size[0], ns.size[1]), ns.limit, ns.watch)
    return 130


if __name__ == "__main__":
    sys.exit(main())
