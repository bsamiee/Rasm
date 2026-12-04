#!/usr/bin/env -S uv run --locked --script
# /// script
# requires-python = ">=3.15"
# dependencies = ["aiohttp", "anyio", "cyclopts", "msgspec", "psutil", "rich"]
#
# [tool.uv]
# prerelease = "allow"
# ///
"""Reports what a built Claude Code mod draws, calls, and refuses on every surface."""

from contextlib import asynccontextmanager, contextmanager
from enum import StrEnum
from functools import cache
from itertools import groupby, pairwise
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
from typing import Annotated
lazy from collections import Counter
lazy from collections.abc import AsyncGenerator, Generator, Iterable, Iterator, Mapping, Sequence
lazy from difflib import SequenceMatcher
lazy from fnmatch import fnmatchcase
lazy from functools import partial
lazy import shlex
lazy import shutil
lazy import tempfile
lazy from uuid import uuid4

import anyio
import cyclopts
import msgspec
lazy from aiohttp import web
lazy from anyio.abc import ByteSendStream
lazy from anyio.streams.buffered import BufferedByteReceiveStream
lazy from cyclopts import Parameter, Token
lazy from cyclopts.types import ExistingDirectory
lazy from cyclopts.validators import Number
lazy import psutil
lazy from rich.ansi import AnsiDecoder
lazy from rich.cells import cell_len
lazy from rich.console import Console
lazy from rich.style import Style

# --- [TYPES] ----------------------------------------------------------------------------

type _Row = tuple[tuple[str, str], ...]


class _Layout(StrEnum):
    FULLSCREEN = "1"
    MAIN = "0"


# --- [CONSTANTS] ------------------------------------------------------------------------

_RECORDER = Path(__file__).resolve().parent / "preview-recorder"
_REMOTE = ("desktop", "vscode", "mobile")
_SURFACES = ("terminal", *_REMOTE)
_REPLY = "PREVIEW-REPLY"
_QUIET = 0.5
_ANSWER = 10.0
_CUT = 400
_ENTRY = re.compile(r'\d{4}-\d\d-\d\dT\S+ \[(?P<level>[A-Z]+)\] (?:(?P<quoted>"(?:[^"\\]|\\.)*")\n?$|(?P<text>.*))', re.DOTALL)
_RECORD = re.compile(rf"\[{_RECORDER.name}\] \$\.ui\.log \(to debug\): PREVIEW \d+ (?P<more>[01]) (?P<chunk>.*)", re.DOTALL)
_MODULE = re.compile(r"hooks module (?P<plugin>\S+)@inline (?P<verdict>(?:loaded|failed to load|reloaded).*)", re.DOTALL)
_BROKE = re.compile(r"\b(?:skipped|refused|threw|failed|did not load)\b")
_MEASURES = re.compile(r" in \d+(?:\.\d+)?ms|\(\d+ more times?\)|plugin-toast-\S+")

# --- [MODELS] ---------------------------------------------------------------------------

# --- [REPORT]


class _Fact(msgspec.Struct, frozen=True):
    text: str
    parts: tuple[_Fact, ...] = ()
    fault: bool = False

    def lines(self, depth: int = 0, /) -> Iterator[str]:
        yield f"{'  ' * depth}{self.text}\n"
        for part in self.parts:
            yield from part.lines(depth + 1)

    def faults(self) -> Iterator[str]:
        if self.fault:
            yield self.text
        for part in self.parts:
            yield from part.faults()


# --- [PLAN]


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

    @property
    def raised(self) -> frozendict[str, tuple[str, ...]]:
        text = "".join(path.read_text(encoding="utf-8") for path in (self.work / "copy" / ".claude-plugin" / "types" / "claude-code").glob("index.d.ts"))
        return frozendict({
            hit["component"]: tuple(surface for surface in _SURFACES if hit["surfaces"] is None or surface in hit["surfaces"])
            for hit in re.finditer(r"Raised on (?:every attached surface|the (?P<surfaces>[a-z, ]+?) surfaces? only)\.\s*\*/\s*(?P<component>\w+)\??:", text)
        })

    @property
    def environment(self) -> dict[str, str]:
        login = {key: os.environ[key] for key in ("HOME", "LANG", "LOGNAME", "PATH", "SHELL", "TMPDIR", "USER") if key in os.environ}
        return {"LANG": "en_US.UTF-8", **login, "CLAUDE_CODE_SANDBOXED": "1", "ANTHROPIC_BASE_URL": self.model}

    def command(self, log: Path, /) -> tuple[str, ...]:
        plugins = (part for folder in (_RECORDER.name, "copy") for part in ("--plugin-dir", str(self.work / folder)))
        return ("claude", "--setting-sources", "project", "--strict-mcp-config", "--settings", str(self.work / "settings.json"), *plugins, "--debug-file", str(log))

    def sites(self, panes: Iterable[str], heard: frozenset[str] | None, /) -> tuple[tuple[str, str], ...]:
        raised = tuple(component for component in self.raised if heard is None or component in heard)
        found = [(component, request) for components, request in self.hooks for component in components or raised]
        opened = tuple(("Pane", pane) for pane in panes if any(component == "Pane" for component, _ in found))
        return tuple(dict.fromkeys((*(site for site in found if site != ("Pane", "") or not opened), *opened)))


# --- [VALIDATION]


class _Module(msgspec.Struct, frozen=True):
    hooks: tuple[dict[str, object], ...] = ()


class _Part(msgspec.Struct, frozen=True):
    errors: tuple[dict[str, object], ...] = ()
    warnings: tuple[dict[str, object], ...] = ()
    modules: tuple[_Module, ...] = ()


class _Validation(msgspec.Struct, frozen=True):
    success: bool
    manifest: _Part
    contents: tuple[_Part, ...] = ()


# --- [RECORDS]


class _Link(msgspec.Struct, frozen=True):
    plugin: str
    outcome: str
    reason: str | None = None


class _Record(msgspec.Struct, frozen=True):
    order: int
    event: str
    origin: str
    args: Mapping[str, object]
    answer: object = None
    rewrote: Mapping[str, object] = frozendict()
    links: tuple[_Link, ...] = ()

    @property
    def site(self) -> str:
        component = str(self.args.get("component", self.event))
        return f"{component} {self.args.get('requestId')}" if component == "Pane" else component


class _Entry(msgspec.Struct, frozen=True):
    level: str
    text: str


# --- [REQUESTS]


class _Block(msgspec.Struct, frozen=True):
    type: str
    text: str = ""


class _Message(msgspec.Struct, frozen=True):
    role: str
    content: str | tuple[_Block, ...]

    @property
    def blocks(self) -> tuple[_Block, ...]:
        return (_Block("text", self.content),) if isinstance(self.content, str) else self.content


class _Request(msgspec.Struct, frozen=True):
    stream: bool = False
    messages: tuple[_Message, ...] = ()
    tools: tuple[msgspec.Raw, ...] | None = None


# --- [SERVICES] -------------------------------------------------------------------------


class _Log:
    """Reads a debug log forward into entries and recorder records."""

    def __init__(self, stream: anyio.AsyncFile[str], name: str, /) -> None:
        self.stream, self.name, self.pending, self.chunks = stream, name, "", ""
        self.entries: list[_Entry | _Record] = []
        self.active = float("-inf")

    async def read(self, *, final: bool = False) -> None:
        whole = re.split(r"\n(?=\d{4}-\d\d-\d\dT)", self.pending + await self.stream.read())
        self.pending = "" if final else whole.pop()
        for hit in filter(None, map(_ENTRY.match, whole)):
            text = msgspec.json.decode(hit["quoted"], type=str) if hit["quoted"] else hit["text"].rstrip("\n")
            chunk = _RECORD.match(text)
            self.active = anyio.current_time() if chunk or self.name in text else self.active
            if chunk is None:
                self.entries.append(_Entry(hit["level"], text))
                continue
            self.chunks += chunk["chunk"]
            if chunk["more"] == "0":
                self.entries.append(msgspec.json.decode(self.chunks, type=_Record))
                self.chunks = ""


class _Terminal:
    """Drives one tmux session through its control client."""

    def __init__(self, commands: ByteSendStream, output: BufferedByteReceiveStream, log: _Log, /) -> None:
        self.commands, self.output, self.log = commands, output, log
        self.drawn, self.exited = float("-inf"), False

    @property
    def last(self) -> float:
        return max(self.drawn, self.log.active)

    async def send(self, *command: str) -> None:
        try:
            await self.commands.send(f"{shlex.join(command)}\n".encode())
        except anyio.BrokenResourceError:
            self.exited = True

    async def read(self, seconds: float, /) -> None:
        with anyio.move_on_after(seconds):
            while not self.exited:
                try:
                    line = await self.output.receive_until(b"\n", sys.maxsize)
                except anyio.IncompleteRead:
                    self.exited = True
                else:
                    self.drawn = anyio.current_time() if line.startswith(b"%output") else self.drawn

    async def settle(self, since: float, limit: float, /, *, quiet: float = _QUIET, until: re.Pattern[str] | None = None) -> str:
        mark = len(self.log.entries)
        with anyio.CancelScope(deadline=since + limit):
            while not self.exited:
                await self.read(0.05)
                await self.log.read()
                heard = until is None or any(until.search(entry.text) for entry in self.log.entries[mark:] if isinstance(entry, _Entry))
                if self.last > since and anyio.current_time() - self.last >= quiet and heard:
                    return "settled"
        return "unsettled" if self.last > since else "unchanged"

    async def act(self, step: _Step, /) -> None:
        for n, command in enumerate(step.sends):
            if n > 0:
                await self.settle(anyio.current_time(), 2.0, quiet=0.15)
            await self.send(*command)


class _Headless:
    """Speaks stream-json with one headless session and keeps its interface pushes."""

    def __init__(self, commands: ByteSendStream, output: BufferedByteReceiveStream, /) -> None:
        self.commands, self.output = commands, output
        self.pushes: list[dict[str, object]] = []

    async def send(self, message: dict[str, object], kind: str, /) -> dict[str, object]:
        await self.commands.send(msgspec.json.encode(message) + b"\n")
        with anyio.move_on_after(_ANSWER):
            while (heard := await self.read()).get("type") != kind:
                pass
            return heard
        return {}

    async def read(self) -> dict[str, object]:
        message = msgspec.json.decode(await self.output.receive_until(b"\n", sys.maxsize), type=dict[str, object])
        if message.get("type") == "system" and str(message.get("subtype")).startswith("ui_"):
            self.pushes.append(message)
        return message

    async def quiet(self) -> None:
        with anyio.move_on_after(_ANSWER):
            gap = anyio.CancelScope()
            while not gap.cancelled_caught:
                with anyio.move_on_after(_QUIET) as gap:
                    await self.read()

    async def ask(self, subtype: str, /, **request: object) -> dict[str, object]:
        match await self.send({"type": "control_request", "request_id": uuid4().hex, "request": {"subtype": subtype, **request}}, "control_response"):
            case {"response": {"subtype": "success", "response": dict(response)}}:
                return response
            case {"response": {"error": error}}:
                return {"error": error}
            case answer:
                return {"error": " ".join(_leaves(answer)) or f"no answer seconds={_ANSWER:g}"}

    async def say(self, text: str, /) -> None:
        await self.send({"type": "user", "message": {"role": "user", "content": text}}, "result")
        await self.quiet()


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [STEPS]


def _spoken(text: str, /) -> str:
    return msgspec.json.decode(f'"{text.replace('"', '\\"')}"', type=str)


def _steps(_: object, tokens: Sequence[Token], /) -> tuple[_Step, ...]:
    steps: list[_Step] = []
    for token in tokens:
        kind, _, value = token.value.partition(":")
        typed, until = value if kind == "type" else token.value, None
        sends: tuple[tuple[str, ...], ...] = (("send-keys", "-l", typed), ("send-keys", "Enter"))
        match kind, value.split():
            case "key", [_, *_]:
                typed, sends = "", tuple(("send-keys", *keys.split()) for keys in re.sub(r"(?<=\bEscape)\s+", "\n", value).splitlines())
            case "resize", [columns, rows] if columns.isdecimal() and rows.isdecimal():
                typed, sends = "", (("resize-window", "-x", columns, "-y", rows),)
            case "wait", [_, *_]:
                try:
                    typed, sends, until = "", (), re.compile(value)
                except re.PatternError as error:
                    raise ValueError(f"wait: {error}") from error
            case "call", [tool, *_]:
                msgspec.json.decode(value.removeprefix(tool), type=dict[str, object])
            case "say", [_, *_]:
                _spoken(value)
            case "type", [_, *_]:
                pass
            case _:
                raise ValueError("step: key:KEYS, type:TEXT, wait:REGEX, resize:COLUMNS ROWS, call:TOOL JSON, say:TEXT")
        steps.append(_Step(label=token.value, typed=typed, sends=sends, until=until))
    return tuple(steps)


# --- [VALIDATION]


def _values(match: object, /) -> tuple[str, ...]:
    match match:
        case {"is": str(value)}:
            return (value,)
        case {"anyOf": list(held)}:
            return tuple(value for inner in held for value in _values(inner))
        case _:
            return ()


# --- [TEXT]


def _cut(text: str, /) -> str:
    flat = text.replace("\n", "\\n")
    return flat if len(flat) <= _CUT else f"{flat[:_CUT]} cut={len(flat) - _CUT}"


def _leaves(value: object, path: str = "", /) -> Iterator[str]:
    match value:
        case dict() | list() | tuple():
            for key, held in value.items() if isinstance(value, dict) else enumerate(value):
                yield from _leaves(held, f"{path}.{key}" if path else str(key))
        case str():
            yield f"{path}={value}"
        case _:
            yield f"{path}={msgspec.json.encode(value).decode()}"


def _jsx(node: object, /) -> str:
    match node:
        case {"type": str(kind), **element}:
            attributes = "".join(f" {leaf}" for leaf in _leaves(element.get("props") or {}))
            children = element.get("children")
            held = "".join(map(_jsx, children)) if isinstance(children, list) else ""
            return f"<{kind}{attributes}>{held}</{kind}>" if held else f"<{kind}{attributes}/>"
        case str():
            return node
        case _:
            return msgspec.json.encode(node).decode()


def _drawn(node: object, /) -> Iterator[str]:
    match node:
        case str():
            yield node
        case {"children": list(children)}:
            for child in children:
                yield from _drawn(child)
        case _:
            pass


def _labeled(label: str, leaves: Iterable[str], /) -> str:
    return _cut(f"{label}: {', '.join(leaves)}".removesuffix(": "))


def _grouped(rows: Iterable[tuple[str, str, str]], /, *, fault: bool = False) -> tuple[_Fact, ...]:
    held: dict[tuple[str, str], dict[str, None]] = {}
    for label, surface, value in rows:
        held.setdefault((label, value), {})[surface] = None
    return tuple(_Fact(_labeled(f"{label} {' '.join(surfaces)}", (value,)), fault=fault) for (label, value), surfaces in held.items())


# --- [SCREEN]


@cache
def _look(style: Style, /, *, blank: bool) -> str:
    seen = Style(bgcolor=style.bgcolor, underline=style.underline, strike=style.strike) if blank and style.reverse is not True else style
    drawn = seen.without_color + Style.from_color(*(None if color is None or color.is_default else color for color in (seen.color, seen.bgcolor)))
    return "" if drawn == Style() else str(drawn)


def _screen(rows: tuple[_Row, ...], before: tuple[_Row, ...], /) -> tuple[_Fact, ...]:
    codes = [code for code in SequenceMatcher(a=before, b=rows, autojunk=False).get_opcodes() if code[0] != "equal"]
    paired = ((index, before[old] if old < old_stop else ()) for _, old_start, old_stop, start, stop in codes for old, index in enumerate(range(start, stop), old_start))
    changed: list[tuple[int, list[tuple[int, str, str]]]] = []
    for index, held in paired:
        row, spans = rows[index], list[tuple[int, str, str]]()
        inked = [x for x, (glyph, look) in enumerate(row) if glyph.strip() or look]
        moved = [x for x in inked if held[x : x + 1] != row[x : x + 1]]
        breaks = [n for n, (left, right) in enumerate(pairwise(moved), 1) if right - left > 2 + 1]
        for first, last in ((moved[head], moved[tail - 1]) for head, tail in pairwise((0, *breaks, len(moved))) if moved):
            looks = groupby((x for x in inked if first <= x <= last), key=lambda x: row[x][1])
            styled = (f"{xs[0]}{f'-{xs[-1]}' if len(xs) > 1 else ''} {look}" for look, group in looks if look for xs in (tuple(group),))
            spans.append((first, "".join(glyph for glyph, _ in row[first : last + 1]).rstrip() or "(blank)", ", ".join(styled)))
        changed += [(index, spans)] if spans else []
    scrolled = sum(max(0, old_stop - old_start - stop + start) for _, old_start, old_stop, start, stop in codes)
    folded = (([index for _, (index, _) in group], spans) for (_, spans), group in groupby(enumerate(changed), key=lambda item: (item[1][0] - item[0], item[1][1])))
    return (
        _Fact(f"rows: changed={len(changed)} of={len(rows)}{f' scrolled={scrolled}' if scrolled else ''}"),
        *(
            _Fact(f"{indices[0] + 1:02}{f'-{indices[-1] + 1:02}' if len(indices) > 1 else ''} @{start} {text}", (_Fact(looks),) if looks else ())
            for indices, spans in folded
            for start, text, looks in spans
        ),
    )


# --- [REPORT]


def _recorded(record: _Record, name: str, /) -> Iterator[_Fact]:
    links = [link for link in record.links if link.plugin == name]
    own = name in {record.origin, record.args.get("plugin")}
    if record.event != "ui.render" and own:
        answer = () if record.answer is None else _leaves({"answer": record.answer})
        yield _Fact(_labeled(record.event.removeprefix("ui."), (*_leaves(record.args), *answer)))
    elif record.event == "ui.render" and record.answer is not None and (own or links):
        yield _Fact(_labeled(f"draw {record.site}", (_jsx(record.answer),)))
    elif record.event == "ui.render" and record.rewrote and links:
        yield _Fact(_labeled(f"rewrite {record.site}", _leaves(record.rewrote)))
    for link in links:
        if link.outcome in {"caught", "expired", "kept", "rejected", "skipped"}:
            yield _Fact(_labeled(f"fault {record.site}", filter(None, (link.outcome, link.reason))), fault=True)


def _engine(entries: Iterable[_Entry | _Record], name: str, /) -> tuple[_Fact, ...]:
    counted = Counter[_Fact]()
    for entry in (entry for entry in entries if isinstance(entry, _Entry)):
        own = entry.text.removeprefix(f"[{name}] ")
        match entry.level, _MODULE.match(entry.text), re.match(r"\$\.ui\.log(?: \(to (?P<to>debug)\))?: ", own):
            case _, re.Match() as hit, _ if hit["plugin"] == name:
                counted[_Fact(_labeled("load", (hit["verdict"],)), fault=hit["verdict"].startswith("failed"))] += 1
            case _, _, re.Match() as hit if own != entry.text:
                fault = re.search(r"\blevel=(?:WARN|ERROR|FATAL)\b| hook failed: ", own) is not None
                counted[_Fact(_labeled(f"log {hit['to'] or ''}".strip(), (_MEASURES.sub("", own[hit.end() :]),)), fault=fault)] += 1
            case _ if own != entry.text:
                counted[_Fact(_cut(_MEASURES.sub("", own)))] += 1
            case "ERROR" | "WARN" as level, _, _ if re.search(rf"(?<![\w-]){re.escape(name)}(?![\w-])", entry.text):
                counted[_Fact(_labeled(level.lower(), (_MEASURES.sub("", entry.text),)), fault=True)] += 1
            case _:
                pass
    return tuple(_Fact(f"{fact.text}{f' times={times}' if times > 1 else ''}", fault=fact.fault) for fact, times in counted.items())


def _panes(push: dict[str, object], name: str, /) -> tuple[str, ...]:
    match push:
        case {"subtype": "ui_panes", "panes": list(panes)}:
            return tuple(pane["id"] for pane in panes if pane["plugin"] == name)
        case _:
            return ()


# --- [COMPOSITION] ----------------------------------------------------------------------

# --- [RESOURCES]


def _purge(work: Path, /) -> None:
    subprocess.run(("claude", "purge", str(work), "--yes"), capture_output=True, check=False)
    try:
        shutil.rmtree(work)
    except FileNotFoundError:
        return


@contextmanager
def _workspace(name: str, /) -> Generator[Path]:
    root = Path(tempfile.gettempdir()).resolve() / "mod-preview"
    for left in root.glob("*"):
        if not psutil.pid_exists(int(left.name.rpartition("-")[2])):
            _purge(left)
    work = root / f"{name}-{os.getpid()}"
    work.mkdir(parents=True)
    try:
        yield work
    finally:
        _purge(work)


async def _served(bodies: list[bytes], request: web.Request, /) -> web.Response:
    body = await request.read()
    if not body:
        return web.json_response({})
    bodies.append(body)
    asked = msgspec.json.decode(body, type=_Request)
    if not asked.stream:
        return web.json_response({"input_tokens": 1})
    blocks = [(message.role, block) for message in asked.messages for block in message.blocks]
    texts = [block.text for role, block in blocks if role == "user" and block.text.startswith(("call:", "say:"))]
    answered = sum(role == "assistant" and (block.type == "tool_use" or (block.type == "text" and block.text != _REPLY)) for role, block in blocks)
    kind, _, given = (texts[answered] if asked.tools is not None and answered < len(texts) else "").partition(":")
    tool, _, given = given.partition(" ") if kind == "call" else ("", "", _spoken(given) or _REPLY)
    block: dict[str, object] = {"type": "tool_use", "id": f"toolu_{uuid4().hex}", "name": tool, "input": {}} if tool else {"type": "text", "text": ""}
    delta = {"type": "input_json_delta", "partial_json": given} if tool else {"type": "text_delta", "text": given}
    message = {"id": "msg_preview", "type": "message", "role": "assistant", "model": "preview", "content": (), "usage": {"input_tokens": 1, "output_tokens": 1}}
    events: tuple[dict[str, object], ...] = (
        {"type": "message_start", "message": message},
        {"type": "content_block_start", "index": 0, "content_block": block},
        {"type": "content_block_delta", "index": 0, "delta": delta},
        {"type": "content_block_stop", "index": 0},
        {"type": "message_delta", "delta": {"stop_reason": "tool_use" if tool else "end_turn"}, "usage": {"output_tokens": 1}},
        {"type": "message_stop"},
    )
    stream = b"".join(b"event: %b\ndata: %b\n\n" % (str(event["type"]).encode(), msgspec.json.encode(event)) for event in events)
    return web.Response(body=stream, content_type="text/event-stream")


@asynccontextmanager
async def _model(bodies: list[bytes], /) -> AsyncGenerator[str]:
    application = web.Application(client_max_size=0)
    application.router.add_route("*", "/{path:.*}", partial(_served, bodies))
    runner = web.AppRunner(application, access_log=None, shutdown_timeout=0)
    await runner.setup()
    try:
        await web.TCPSite(runner, "127.0.0.1", 0).start()
        host, port = runner.addresses[0]
        yield f"http://{host}:{port}"
    finally:
        await runner.cleanup()


# --- [STAGES]


async def _remote(plan: _Plan, props: dict[str, dict[str, object]], panes: tuple[str, ...], heard: frozenset[str] | None, /) -> tuple[_Fact, list[tuple[str, str, object]], tuple[str, ...]]:
    began, path, raised = anyio.current_time(), plan.work / "session.log", plan.raised
    command = (*plan.command(path), "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--no-session-persistence")
    trees, rewrites, refused, faults = list[tuple[str, str, object]](), list[tuple[str, str, str]](), list[tuple[str, str, str]](), list[tuple[str, str, str]]()
    async with await anyio.open_file(path, "a+", errors="replace") as stream, await anyio.open_process(command, cwd=plan.work, env=plan.environment, stderr=subprocess.DEVNULL) as process:
        if process.stdin is None or process.stdout is None:
            raise ValueError(command)
        session = _Headless(process.stdin, BufferedByteReceiveStream(process.stdout))
        try:
            viewport = {"columns": plan.size[0], "rows": plan.size[1], "isFullscreen": True}
            for surface in _REMOTE:
                answer = await session.ask("ui_attach", surface=surface, client_id=surface, viewport=viewport)
                faults += [("refused attach", surface, " ".join(_leaves(answer)))] if "error" in answer else []
            await session.quiet()
            for step in plan.steps:
                if step.typed:
                    await session.say(step.typed)
            panes = (*panes, *(pane for push in session.pushes for pane in _panes(push, plan.name)))
            for component, request, surface in ((*site, surface) for site in plan.sites(panes, heard) for surface in _REMOTE if surface in raised.get(site[0], _SURFACES)):
                site = f"{component} {request}".rstrip()
                given = props.get(site, {})
                match await session.ask("ui_render", surface=surface, client_id=surface, component=component, instance_id=request or component, props=given):
                    case {"tree": tree, "rewritten": rewritten, "props": dict(made)}:
                        trees.append((site, f"session/{surface}", tree))
                        changed = {key: value for key, value in made.items() if rewritten and given.get(key) != value}
                        rewrites += [(f"rewrite {site}", surface, ", ".join(_leaves(changed)))] if changed else []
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
        log = _Log(stream, plan.name)
        await log.read(final=True)
    pushed: dict[str, None] = {}
    for push in session.pushes:
        match push:
            case {"subtype": "ui_panes", "shown_id": shown} if held := _panes(push, plan.name):
                pushed[_labeled("panes", (*held, f"shown={shown}"))] = None
            case {"subtype": str(kind), "plugin": plugin, "type": _, "uuid": _, "session_id": _, "written_at": _, **facts} if plugin == plan.name and kind != "ui_log":
                pushed[_labeled(kind.removeprefix("ui_"), _leaves(facts))] = None
            case _:
                pass
    parts = (
        *(() if raised else (_Fact("types: none in the bundle, refusals not counted"),)),
        *map(_Fact, pushed),
        *_grouped(faults, fault=True),
        *_grouped(rewrites),
        *_grouped(refused, fault=bool(raised)),
        *_engine(log.entries, plan.name),
    )
    return _Fact(f"session: pushes={len(session.pushes)} seconds={anyio.current_time() - began:.1f}", parts), trees, panes


async def _staged(plan: _Plan, layouts: tuple[_Layout, ...], source: Path, bodies: list[bytes], /) -> tuple[_Fact, ...]:
    shutil.copytree(source, plan.work / "copy")
    shutil.copytree(_RECORDER, plan.work / _RECORDER.name)
    timed = any(not components or "TurnDuration" in components for components, _ in plan.hooks)
    settings = {"remoteControlAtStartup": False, "spinnerTipsEnabled": False, "promptSuggestionEnabled": False, "enabledPlugins": {"cc-plugin-promos@builtin": False}, "showTurnDuration": timed}
    (plan.work / "settings.json").write_bytes(msgspec.json.encode(settings))
    options = "set -g destroy-unattached on ; set -g default-terminal tmux-256color ; set -g focus-events on ; set -g window-size manual ; set -g bell-action none ; set -g status off ;"
    outside = {key: value for key, value in os.environ.items() if not key.startswith("ZELLIJ")}

    async def zellij(*command: str) -> subprocess.CompletedProcess[bytes]:
        return await anyio.run_process(("zellij", *command), env=outside, check=False)

    if plan.watch:
        await zellij("delete-session", plan.watch)
        await zellij("attach", "--create-background", plan.watch)
        with anyio.move_on_after(_ANSWER):
            while b"terminal_" not in (await zellij("--session", plan.watch, "action", "list-panes")).stdout:
                pass
    live, records = list[_Fact](), list[_Record]()
    for layout in layouts:
        began, label = anyio.current_time(), layout.name.lower()
        socket, path = f"{label}.sock", plan.work / f"{label}.log"
        session = ("new-session", "-x", str(plan.size[0]), "-y", str(plan.size[1]), "-e", f"CLAUDE_CODE_NO_FLICKER={layout.value}", "-e", "COLORTERM=truecolor")
        command = ("tmux", "-u", "-S", socket, "-f", os.devnull, "-C", *options.split(), *session, "--", *plan.command(path))
        console, facts, taken = Console(), list[_Fact](), list[tuple[str, str, float, int, tuple[_Row, ...]]]()
        async with await anyio.open_file(path, "a+", errors="replace") as stream, await anyio.open_process(command, cwd=plan.work, env=plan.environment, stderr=subprocess.DEVNULL) as process:
            if process.stdin is None or process.stdout is None:
                raise ValueError(command)
            log, since = _Log(stream, plan.name), began
            terminal = _Terminal(process.stdin, BufferedByteReceiveStream(process.stdout), log)
            try:
                if plan.watch:
                    viewer = ("tmux", "-S", socket, "attach", "-f", "read-only,ignore-size")
                    opened = await zellij("--session", plan.watch, "run", "--close-on-exit", "--cwd", str(plan.work), "--name", f"preview {plan.name} {socket}", "--", *viewer)
                    facts += [_Fact(_labeled("watch", (f"exit={opened.returncode}", opened.stderr.decode().strip())))] if opened.returncode else []
                    await zellij("--session", plan.watch, "action", "mute-pane", "--pane-id", opened.stdout.decode().strip())
                for act in (_Step(label="start", until=re.compile(r"session\.start: raised|hooks modules not loaded")), *plan.steps):
                    await terminal.act(act)
                    settled = await terminal.settle(since, plan.limit, until=act.until)
                    painted = await anyio.run_process(("tmux", "-S", socket, "capture-pane", "-p", "-e", "-N"), cwd=plan.work, check=False)
                    screen = tuple(
                        tuple(
                            (cell, _look(segment.style or Style(), blank=not glyph.strip()))
                            for segment in line.render(console)
                            for glyph in segment.text
                            for cell in (glyph, *("",) * (cell_len(glyph) - 1))
                        )
                        for line in AnsiDecoder().decode(painted.stdout.decode(errors="replace").removesuffix("\n"))
                    )
                    taken.append((act.label, settled, anyio.current_time() - since, len(log.entries), screen))
                    since = anyio.current_time()
            finally:
                with anyio.CancelScope(shield=True):
                    await terminal.send("send-keys", "C-c", "C-c")
                    await terminal.read(5.0)
                    await terminal.send("kill-server")
                    await log.read(final=True)
            taken.append(("exit", "settled" if terminal.exited else "killed", anyio.current_time() - since, len(log.entries), ()))
        loaded = any((hit := _MODULE.match(entry.text)) and hit["plugin"] == plan.name for entry in log.entries if isinstance(entry, _Entry))
        facts += [] if loaded else [_Fact("load: none", fault=True)]
        shown, rows, mark = dict[str, tuple[_Fact, ...]](), tuple[_Row, ...](), 0
        for name, settled, seconds, end, screen in taken:
            held = [entry for entry in log.entries[mark:end] if isinstance(entry, _Record)]
            drawn = {record.site: found for record in sorted(held, key=lambda record: record.order) if record.event == "ui.render" and (found := tuple(_recorded(record, plan.name)))}
            calls = (fact for record in held if record.event != "ui.render" for fact in _recorded(record, plan.name))
            draws = (fact for site, found in drawn.items() if shown.get(site) != found for fact in found)
            facts.append(_Fact(f"step {name}: {settled} seconds={seconds:.2f}", (*calls, *draws, *_engine(log.entries[mark:end], plan.name), *(_screen(screen, rows) if screen else ()))))
            shown, rows, mark = shown | drawn, screen, end
        records += (entry for entry in log.entries if isinstance(entry, _Record))
        live.append(_Fact(f"live {label}: steps={len(plan.steps)} seconds={anyio.current_time() - began:.1f}", tuple(facts)))
    renders = [record for record in records if record.event == "ui.render"]
    props = {record.site: held for record in renders if isinstance(held := record.args.get("props"), dict)}
    heard = frozenset(str(record.args.get("component")) for record in renders if any(link.plugin == plan.name for link in record.links)) if live else None
    panes = tuple(str(record.args["id"]) for record in records if record.event == "ui.open" and record.origin == plan.name)
    session, told, panes = await _remote(plan, props, panes, heard)
    began, kit, raised = anyio.current_time(), plan.work / "kit", plan.raised
    table = [(component, request, raised.get(component, _SURFACES), props.get(f"{component} {request}".rstrip(), {})) for component, request in plan.sites(panes, heard)]
    shutil.copytree(plan.work / "copy", kit, ignore=shutil.ignore_patterns("*.test.ts", "*.test.tsx"))
    test = (
        f"const NAME = {msgspec.json.encode(plan.name).decode()}, SITES = {msgspec.json.encode(table).decode()};\n"
        """import { test } from 'claude-code/testing';
const mark = (...fields) => console.log('@@' + JSON.stringify(fields));
const keys = (node) => (node && typeof node === 'object' ? [...(node.type === 'Button' && node.props?.key ? [node.props.key] : []), ...(node.children ?? []).flatMap(keys)] : []);
test('preview', async ($) => {
    for (const [component, requestId, surfaces, props] of SITES)
        for (const surface of surfaces) {
            const site = [component, requestId].filter(Boolean).join(' ');
            let ui;
            try {
                ui = await $.ui.mount({ plugin: NAME, surface, component, requestId: requestId || undefined, props });
            } catch (error) {
                mark('refused', `refused ${site}`, surface, String(error));
                continue;
            }
            const tree = await ui.drawn();
            mark('tree', site, surface, tree);
            for (const key of keys(tree)) {
                try {
                    mark('press', `press ${site} ${key}`, surface, (await ui.press({ key })) ?? null);
                } catch (error) {
                    mark('refused', `fault press ${site} ${key}`, surface, String(error));
                }
            }
            await ui.unmount();
        }
});
"""
    )
    (kit / "preview.test.ts").write_text(test, encoding="utf-8")
    ran = await anyio.run_process(("claude", "plugin", "test", str(kit)), check=False, stderr=subprocess.STDOUT)
    output = ran.stdout.decode(errors="replace").splitlines()
    marked = [msgspec.json.decode(line.removeprefix("@@"), type=tuple[str, str, str, object]) for line in output if line.startswith("@@[")]
    reported = dict.fromkeys(line.strip() for block in "\n".join(output).split("the engine reported:")[1:] for line in block.split("\n\n")[0].splitlines())
    mounted = [(site, f"mount/{surface}", tree) for kind, site, surface, tree in marked if kind == "tree"]
    parts = (
        *_grouped((label, surface, "" if value is None else ", ".join(_leaves(value))) for kind, label, surface, value in marked if kind == "press"),
        *_grouped(((label, surface, str(value)) for kind, label, surface, value in marked if kind == "refused"), fault=True),
        *(_Fact(_labeled("fault" if _BROKE.search(line) else "kit", (_MEASURES.sub("", line),)), fault=_BROKE.search(line) is not None) for line in reported if plan.name in line),
        *(_Fact(_labeled("kit", (line,))) for line in list(filter(str.strip, output))[:12] if ran.returncode != 0 and not marked),
    )
    asked = sum(len(surfaces) for _, _, surfaces, _ in table)
    mount = _Fact(f"mount: trees={len(mounted)} of={asked} kit={'passed' if ran.returncode == 0 else 'failed'} seconds={anyio.current_time() - began:.1f}", parts)
    finals = {record.site: _jsx(record.answer) for record in renders if record.answer is not None and record.args.get("plugin") in {plan.name, None}}
    trees = _grouped((site, where, "same as live" if finals.get(site) == tree else tree) for site, where, tree in sorted((site, where, _jsx(tree)) for site, where, tree in (*mounted, *told)))
    sent = [body.decode(errors="replace") for body in bodies]
    own = [record for record in records if plan.name in {record.origin, record.args.get("plugin")}]
    texts = {text for record in own for text in _drawn(record.answer)} | {value for record in own if record.origin == plan.name for value in record.args.values() if isinstance(value, str)}
    reads = tuple(_Fact(_labeled("reads", (text,))) for text in sorted(texts) if len(text) >= 6 and any(text in body for body in sent))
    model = _Fact(f"model: requests={len(sent)} bytes={sum(map(len, bodies))}", reads)
    return (*live, mount, session, *((_Fact("trees", trees),) if trees else ()), model)


# --- [COMMAND]


async def preview(
    bundle: ExistingDirectory,
    /,
    *,
    step: Annotated[tuple[_Step, ...], Parameter(converter=_steps, metavar="KIND:VALUE", negative="")] = (),
    layout: tuple[_Layout, ...] = (_Layout.FULLSCREEN, _Layout.MAIN),
    size: Annotated[tuple[int, int], Parameter(validator=Number(gt=0), negative="")] = (120, 40),
    limit: Annotated[float, Parameter(validator=Number(gt=_QUIET))] = 5.0,
    watch: str = "",
) -> int:
    """Report what a built Claude Code mod draws, calls, and refuses on every surface.

    Args:
        bundle: Built plugin folder holding .claude-plugin/plugin.json.
        step: key:KEYS as tmux names them, type:TEXT, call:TOOL JSON or say:TEXT the model answers with, wait:REGEX over the debug log, resize:COLUMNS ROWS.
        layout: Terminal layouts run, none under --empty-layout.
        size: Terminal columns and rows.
        limit: Seconds a step waits for activity and then quiet.
        watch: Zellij session showing each terminal run, created when absent.

    Returns:
        1 on a validation error or a fault, 130 on an interrupt, else 0.
    """
    signal.signal(signal.SIGTERM, signal.getsignal(signal.SIGINT))
    began = anyio.current_time()
    source = await anyio.Path(bundle).resolve()
    name = str(msgspec.json.decode(await (source / ".claude-plugin" / "plugin.json").read_bytes(), type=dict[str, object])["name"])
    checked = await anyio.run_process(("claude", "plugin", "validate", "--json", str(source)), check=False)
    validation = msgspec.json.decode(checked.stdout, type=_Validation)
    parts = (validation.manifest, *validation.contents)
    told = (
        *(_Fact(_labeled("error", _leaves(finding)), fault=True) for part in parts for finding in part.errors),
        *(_Fact(_labeled("warning", _leaves(finding))) for part in parts for finding in part.warnings),
    )
    facts = [_Fact(f"validate: {'passed' if validation.success else 'failed'} seconds={anyio.current_time() - began:.1f}", told)]
    hooks: list[tuple[tuple[str, ...], str]] = []
    for hook in (hook for part in parts for module in part.modules for hook in module.hooks if fnmatchcase("ui.render", str(hook["pattern"]))):
        match hook["matcher"]:
            case {"has": dict(keys)}:
                hooks.append((_values(keys.get("component")), "".join(_values(keys.get("requestId"))[:1])))
            case _:
                hooks.append(((), ""))
    if validation.success:
        bodies: list[bytes] = []
        with _workspace(name) as work:
            async with _model(bodies) as model:
                plan = _Plan(work, name, step, size, limit, model, watch, tuple(hooks))
                facts += await _staged(plan, layout, Path(source), bodies)
    faults = {fault for fact in facts for fault in fact.faults()}
    sys.stdout.write(f"preview {name}: {f'failed faults={len(faults)}' if faults else 'passed'} seconds={anyio.current_time() - began:.1f}\n")
    sys.stdout.writelines(line for fact in facts for line in fact.lines())
    return 1 if faults else 0


if __name__ == "__main__":
    cyclopts.run(preview)
