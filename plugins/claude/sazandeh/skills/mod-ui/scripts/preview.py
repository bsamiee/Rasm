#!/usr/bin/env -S uv run --locked --script
# /// script
# requires-python = ">=3.15"
# dependencies = ["anyio", "cyclopts", "expression", "httptools", "msgspec", "psutil", "types-psutil", "wcwidth"]
#
# [tool.uv]
# prerelease = "allow"
# ///
"""Reports what a built Claude Code mod draws, calls, and refuses on every surface."""

from contextlib import asynccontextmanager, AsyncExitStack
from enum import StrEnum
from functools import partial
import os
from pathlib import Path
import re
import sys
from typing import Annotated, final, Self
lazy from collections import Counter
lazy from collections.abc import AsyncGenerator, Iterable, Iterator, Sequence
lazy from difflib import SequenceMatcher
lazy from fnmatch import fnmatchcase
lazy from itertools import accumulate, chain, groupby, islice, pairwise
lazy import shlex
lazy import shutil
lazy import signal
lazy import subprocess
lazy from uuid import uuid4

from cyclopts import App, Parameter, validators
from cyclopts.types import ExistingDirectory, PositiveInt
from expression import Error, Ok, Result
from expression.collections import seq
from expression.extra.result import catch
import msgspec
lazy import anyio
lazy from anyio.abc import ByteSendStream, Process, SocketAttribute, SocketStream
lazy import anyio.functools
lazy from anyio.itertools import count
lazy import anyio.lowlevel
lazy from anyio.streams.buffered import BufferedByteReceiveStream
lazy import httptools
lazy import psutil
lazy import wcwidth

# --- [TYPES] ----------------------------------------------------------------------------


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
_LOG_BOUNDARY = re.compile(r"\n(?=\d{4}-\d\d-\d\dT)")
_ENTRY = re.compile(r'\d{4}-\d\d-\d\dT\S+ \[(?P<level>[A-Z]+)\] (?:(?P<quoted>"(?:[^"\\]|\\.)*")\n?$|(?P<text>.*))', re.DOTALL)
_RECORD = re.compile(rf"\[{_RECORDER_NAME}\] \$\.ui\.log \(to debug\): PREVIEW \d+ (?P<more>[01]) (?P<chunk>.*)", re.DOTALL)
_MODULE = re.compile(r"hooks module (?P<plugin>\S+)@inline (?P<verdict>(?:loaded|failed to load|reloaded).*)", re.DOTALL)
_BROKE = re.compile(r"\b(?:skipped|refused|threw|failed|did not load)\b")
_MEASURES = re.compile(r" in \d+(?:\.\d+)?ms|\(\d+ more times?\)|plugin-toast-\S+")

# --- [MODELS] ---------------------------------------------------------------------------

# --- [REPORT]


class _Fact(msgspec.Struct, frozen=True, cache_hash=True):
    text: str
    parts: tuple[_Fact, ...] = ()
    fault: bool = False

    def lines(self, depth: int = 0, /) -> Iterator[str]:
        return chain((f"{'  ' * depth}{self.text}\n",), chain.from_iterable(part.lines(depth + 1) for part in self.parts))

    def faults(self) -> Iterator[str]:
        return chain((self.text,) if self.fault else (), chain.from_iterable(map(_Fact.faults, self.parts)))


# --- [STEPS]


class _Step(msgspec.Struct, frozen=True, kw_only=True):
    label: str
    typed: str = ""
    sends: tuple[tuple[str, ...], ...] = ()
    until: re.Pattern[str] | None = None

    @classmethod
    def parsed(cls, raw: str, /) -> _Step:
        kind, _, value = raw.partition(":")
        match kind, value.split():
            case "key", [_, *_]:
                return cls(label=raw, sends=tuple(("send-keys", *keys.split()) for keys in re.sub(r"(?<=\bEscape)\s+", "\n", value).splitlines()))
            case "resize", [columns, rows] if all(part.isascii() and part.isdecimal() for part in (columns, rows)):
                return cls(label=raw, sends=(("resize-window", "-x", columns, "-y", rows),))
            case "wait", [_, *_]:
                match catch(lambda: re.compile(value), exception=re.PatternError)():
                    case Ok(ok=until):
                        return cls(label=raw, until=until)
                    case Error(error=error):
                        raise ValueError(f"{raw}: {error}") from error
            case "call", [tool, *_]:
                _DECODE_DICT.decode(value.removeprefix(tool))
                return cls.entered(raw, raw)
            case "say", [_, *_]:
                _spoken(value)
                return cls.entered(raw, raw)
            case "type", [_, *_]:
                return cls.entered(raw, value)
            case _:
                raise ValueError(f"{raw}: key:KEYS, type:TEXT, wait:REGEX, resize:COLUMNS ROWS, call:TOOL JSON, say:TEXT")

    @classmethod
    def entered(cls, raw: str, typed: str, /) -> _Step:
        return cls(label=raw, typed=typed, sends=(("send-keys", "-l", typed), ("send-keys", "Enter")))


# --- [RECORDS]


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

    def facts(self, name: str, /) -> Iterator[_Fact]:
        links, own = tuple(link for link in self.links if link.plugin == name), name in {self.origin, self.args.get("plugin")}
        match self.event, self.answer, own:
            case event, _, True if event != "ui.render":
                yield _Fact(_labeled(event.removeprefix("ui."), (*_leaves(self.args), *(() if self.answer is None else _leaves({"answer": self.answer})))))
            case event, answer, False if event != "ui.render" and answer is not None and links:
                yield _Fact(_labeled(f"answer {event.removeprefix('ui.')}", (*_leaves(self.args), *_leaves({"answer": answer}))))
            case "ui.render", answer, _ if answer is not None and (own or links):
                yield _Fact(_labeled(f"draw {self.site}", (_jsx(answer),)))
            case "ui.render", _, _ if self.rewrote and links:
                yield _Fact(_labeled(f"rewrite {self.site}", _leaves(self.rewrote)))
        yield from (
            _Fact(_labeled(f"fault {self.site}", filter(None, (link.outcome, link.reason))), fault=True) for link in links if link.outcome in {"caught", "expired", "kept", "rejected", "skipped"}
        )


# --- [SCREEN]


class _Style(msgspec.Struct, frozen=True):
    flags: frozenset[int] = frozenset()
    fg: str = ""
    bg: str = ""

    def colored(self, target: str, mode: str, values: Sequence[str], /) -> _Style:
        held = tuple(int(part) for part in values[: 1 if mode == "5" else 3] if part.isascii() and part.isdecimal() and int(part) <= 255)
        color = f"color({held[0]})" if mode == "5" and len(held) == 1 else f"#{held[0]:02x}{held[1]:02x}{held[2]:02x}" if mode == "2" and len(held) == 3 else ""
        return msgspec.structs.replace(self, fg=color or self.fg) if target == "38" else msgspec.structs.replace(self, bg=color or self.bg)

    def styled(self, params: Sequence[str], /) -> _Style:
        match params:
            case ["38" | "48" as target, "5" | "2" as mode, *rest]:
                return self.colored(target, mode, rest).styled(rest[1 if mode == "5" else 3 :])
            case [head, *rest] if (colon := head.split(":"))[0] in {"38", "48"} and len(colon) > 1:
                return self.colored(colon[0], colon[1], colon[3:] if colon[1] == "2" and len(colon) >= 6 else colon[2:]).styled(rest)
            case [head, *rest] if not head or (head.isascii() and head.isdecimal() and int(head) == 0):
                return _Style().styled(rest)
            case [head, *rest] if head.isascii() and head.isdecimal() and (code := int(head)):
                return _Style(self.flags | {code} if code in _ATTRS else self.flags.difference(_SGR_OFF.get(code, ())), _SGR_FG.get(code, self.fg), _SGR_BG.get(code, self.bg)).styled(rest)
            case [_, *rest]:
                return self.styled(rest)
            case _:
                return self

    def look(self, *, blank: bool) -> str:
        flags, fg = (self.flags & {4, 9}, "") if blank and 7 not in self.flags else (self.flags, self.fg)
        return " ".join((*(name for code, name in _ATTRS.items() if code in flags), *filter(None, (fg, self.bg and f"on {self.bg}"))))


type _Cells = tuple[tuple[str, str], ...]


class _Line(msgspec.Struct, frozen=True):
    """One painted row of glyph and look cells, with the style its last escape leaves for the next row."""

    style: _Style = _Style()
    cells: _Cells = ()

    def then(self, line: str, /) -> _Line:
        segments = tuple(wcwidth.iter_sequences(line.rsplit("\r", 1)[-1]))
        styles = tuple(
            accumulate(
                segments, lambda style, segment: style.styled(segment[0][2:-1].split(";")) if segment[1] and segment[0].startswith("\x1b[") and segment[0].endswith("m") else style, initial=self.style
            )
        )
        return _Line(
            styles[-1],
            tuple(
                cell
                for (text, escape), style in zip(segments, styles[1:], strict=True)
                if not escape
                for looks in ((style.look(blank=False), style.look(blank=True)),)
                for cell in (
                    ((glyph, looks[glyph == " "]) for glyph in text)
                    if text.isascii() and text.isprintable()
                    else (
                        cell
                        for glyph in wcwidth.iter_graphemes(text)
                        for look in (looks[not glyph.strip()],)
                        for cell in ((glyph, look), *(("", look),) * (wcwidth.width(glyph, control_codes="ignore") - 1))
                    )
                )
            ),
        )


class _Shot(msgspec.Struct, frozen=True):
    label: str
    settled: str
    since: float
    ended: float
    end: int
    rows: tuple[_Cells, ...] = ()


class _Seen(msgspec.Struct, frozen=True):
    """What one terminal run has shown up to a step, and the report of that step."""

    name: str
    entries: tuple[tuple[str, str] | _Record, ...]
    shown: frozendict[str, tuple[_Fact, ...]] = frozendict()
    rows: tuple[_Cells, ...] = ()
    mark: int = 0
    fact: _Fact = _Fact("")

    def after(self, shot: _Shot, /) -> _Seen:
        taken = self.entries[self.mark : shot.end]
        records = tuple(entry for entry in taken if isinstance(entry, _Record))
        drawn = frozendict({r.site: found for r in sorted(records, key=lambda r: r.order) if r.event == "ui.render" and (found := tuple(r.facts(self.name)))})
        events = (*(fact for r in records if r.event != "ui.render" for fact in r.facts(self.name)), *(fact for site, found in drawn.items() if self.shown.get(site) != found for fact in found))
        codes = tuple(code for code in SequenceMatcher(a=self.rows, b=shot.rows, autojunk=False).get_opcodes() if code[0] != "equal")
        changed = tuple(
            (index, spans)
            for _, start_a, stop_a, start, stop in codes
            for offset, index in enumerate(range(start, stop), start_a)
            for row, held in ((shot.rows[index], self.rows[offset] if offset < stop_a else ()),)
            for inked in (tuple(x for x, (glyph, look) in enumerate(row) if glyph.strip() or look),)
            for moved in (tuple(x for x in inked if held[x : x + 1] != row[x : x + 1]),)
            for breaks in (tuple(n for n, (left, right) in enumerate(pairwise(moved), 1) if right - left > 3),)
            if (
                spans := tuple(
                    (
                        first,
                        "".join(glyph for glyph, _ in row[first : last + 1]).rstrip() or "(blank)",
                        ", ".join(
                            f"{xs[0]}{f'-{xs[-1]}' if len(xs) > 1 else ''} {look}"
                            for look, run in groupby((x for x in inked if first <= x <= last), key=lambda x: row[x][1])
                            if look
                            for xs in (tuple(run),)
                        ),
                    )
                    for head, tail in pairwise((0, *breaks, len(moved)))
                    if head < tail
                    for first, last in ((moved[head], moved[tail - 1]),)
                )
            )
        )
        scrolled = sum(max(0, stop_a - start_a - stop + start) for _, start_a, stop_a, start, stop in codes)
        folded = ((tuple(index for _, (index, _) in run), spans) for (_, spans), run in groupby(enumerate(changed), key=lambda item: (item[1][0] - item[0], item[1][1])))
        screen = (
            (
                _Fact(f"rows: changed={len(changed)} of={len(shot.rows)}{f' scrolled={scrolled}' if scrolled else ''}"),
                *(_Fact(f"{ix[0] + 1:02}{f'-{ix[-1] + 1:02}' if len(ix) > 1 else ''} @{at} {text}", (_Fact(look),) if look else ()) for ix, spans in folded for at, text, look in spans),
            )
            if shot.rows
            else ()
        )
        summary = _Fact(f"step {shot.label}: {shot.settled} seconds={shot.ended - shot.since:.2f}", (*events, *_engine(taken, self.name), *screen))
        return _Seen(self.name, self.entries, self.shown | drawn, shot.rows, shot.end, summary)


# --- [WIRE]


class _Manifest(msgspec.Struct, frozen=True):
    name: str


class _Matcher(msgspec.Struct, frozen=True):
    has: frozendict[str, object] | None = None


class _Hook(msgspec.Struct, frozen=True):
    pattern: str = ""
    matcher: _Matcher | None = None

    @property
    def site(self) -> tuple[tuple[str, ...], str]:
        match self.matcher:
            case _Matcher(has=frozendict() as has):
                return _values(has.get("component")), "".join(_values(has.get("requestId"))[:1])
            case _:
                return (), ""


class _Module(msgspec.Struct, frozen=True):
    hooks: tuple[_Hook, ...] = ()


class _Part(msgspec.Struct, frozen=True):
    errors: tuple[frozendict[str, object], ...] = ()
    warnings: tuple[frozendict[str, object], ...] = ()
    modules: tuple[_Module, ...] = ()


class _Validation(msgspec.Struct, frozen=True):
    success: bool
    manifest: _Part
    contents: tuple[_Part, ...] = ()

    @property
    def hooks(self) -> tuple[tuple[tuple[str, ...], str], ...]:
        return tuple(hook.site for part in (self.manifest, *self.contents) for module in part.modules for hook in module.hooks if fnmatchcase("ui.render", hook.pattern))

    def fact(self, seconds: float, /) -> _Fact:
        parts = (self.manifest, *self.contents)
        told = (
            *(_Fact(_labeled("error", _leaves(found)), fault=True) for part in parts for found in part.errors),
            *(_Fact(_labeled("warning", _leaves(found))) for part in parts for found in part.warnings),
        )
        return _Fact(f"validate: {'passed' if self.success else 'failed'} seconds={seconds:.1f}", told, fault=not self.success and not any(fact.fault for fact in told))


class _Block(msgspec.Struct, frozen=True):
    type: str = ""
    text: str = ""


class _Message(msgspec.Struct, frozen=True):
    role: str
    content: str | tuple[_Block, ...]


class _Request(msgspec.Struct, frozen=True):
    messages: tuple[_Message, ...] = ()
    tools: tuple[object, ...] | None = None
    stream: bool = False


# --- [CODECS]

_ENCODE_JSON = msgspec.json.Encoder()
_DECODE_STR = msgspec.json.Decoder(str)
_DECODE_DICT = msgspec.json.Decoder(dict[str, object])
_DECODE_RECORD = msgspec.json.Decoder(_Record)
_DECODE_MANIFEST = msgspec.json.Decoder(_Manifest)
_DECODE_VALIDATION = msgspec.json.Decoder(_Validation)
_DECODE_REQUEST = msgspec.json.Decoder(_Request)
_DECODE_MARK = msgspec.json.Decoder(tuple[str, str, str, object])

# --- [SERVICES] -------------------------------------------------------------------------


class _Requests:
    """Collects the HTTP/1.1 requests httptools parses from one connection."""

    def __init__(self) -> None:
        self.body, self.expects, self.waiting, self.completed = bytearray(), False, False, list[tuple[bytes, bytes, bool]]()
        self.on_body = self.body.extend
        self.parser = httptools.HttpRequestParser(self)

    def on_header(self, name: bytes, value: bytes) -> None:
        self.expects = self.expects or (name.lower() == b"expect" and value.strip().lower() == b"100-continue")

    def on_headers_complete(self) -> None:
        self.waiting, self.expects = self.expects, False

    def on_message_complete(self) -> None:
        self.completed.append((bytes(self.body), self.parser.get_method(), self.parser.should_keep_alive()))
        self.body.clear()
        self.waiting = False


class _Log:
    """Reads a debug log forward into entries and recorder records."""

    def __init__(self, stream: anyio.AsyncFile[str], name: str, /) -> None:
        self.stream, self.name, self.pending = stream, name, ""
        self.partial = ""
        self.entries: list[tuple[str, str] | _Record] = []
        self.active = float("-inf")

    def append(self, hit: re.Match[str], /) -> None:
        text = _DECODE_STR.decode(hit["quoted"]) if hit["quoted"] else hit["text"].rstrip("\n")
        match _RECORD.match(text):
            case re.Match() as chunk:
                record = self.partial + chunk["chunk"]
                match chunk["more"]:
                    case "1":
                        self.partial = record
                    case _:
                        self.entries.append(_DECODE_RECORD.decode(record))
                        self.partial = ""
                self.active = anyio.current_time()
            case None:
                self.entries.append((hit["level"], text))
                self.active = anyio.current_time() if self.name in text else self.active

    async def read(self, *, final: bool = False) -> None:
        whole = _LOG_BOUNDARY.split(self.pending + await self.stream.read())
        lines, self.pending = (whole, "") if final else (whole[:-1], whole[-1])
        seq.iter(self.append)(hit for line in lines if (hit := _ENTRY.match(line)) is not None)


class _Terminal:
    """Drives one tmux session through its control client, from the first draw to its exit."""

    def __init__(self, process: Process, log: _Log, plan: _Plan, socket: str, began: float, /) -> None:
        self.commands, self.output = _piped(process)
        self.log, self.plan, self.socket, self.began = log, plan, socket, began
        self.drawn, self.done, self.exited, self.stack = float("-inf"), anyio.Event(), False, AsyncExitStack()

    async def __aenter__(self) -> Self:
        group = await self.stack.enter_async_context(anyio.create_task_group())
        self.stack.callback(group.cancel_scope.cancel)
        self.stack.push_async_callback(self.closed)
        group.start_soon(self.pump)
        return self

    async def __aexit__(self, *_: object) -> None:
        await self.stack.aclose()

    async def closed(self) -> None:
        with anyio.CancelScope(shield=True):
            await self.send("send-keys", "C-c", "C-c")
            with anyio.move_on_after(5.0):
                await self.done.wait()
            self.exited = self.done.is_set()
            await (anyio.lowlevel.checkpoint() if self.exited else self.send("kill-server"))

    async def send(self, *command: str) -> None:
        try:
            await self.commands.send(f"{shlex.join(command)}\n".encode())
        except anyio.BrokenResourceError:
            self.done.set()

    async def pump(self) -> None:
        async def ended() -> bool:
            try:
                line = await self.output.receive_until(b"\n", sys.maxsize)
            except anyio.IncompleteRead, anyio.EndOfStream, anyio.BrokenResourceError, anyio.ClosedResourceError:
                return True
            self.drawn = anyio.current_time() if line.startswith(b"%output") else self.drawn
            return line.startswith(b"%exit")

        await anext(n async for n in count() if await ended())
        self.done.set()

    async def settle(self, since: float, limit: float, /, *, quiet: float = _QUIET, until: re.Pattern[str] | None = None) -> str:
        mark = len(self.log.entries)

        async def polled() -> str | None:
            finished = self.done.is_set()
            with anyio.move_on_after(0.05):
                await self.done.wait()
            await self.log.read()
            now, last = anyio.current_time(), max(self.drawn, self.log.active)
            heard = until is None or any(until.search(entry[1]) for entry in self.log.entries[mark:] if isinstance(entry, tuple))
            match finished or now >= since + limit, last > since:
                case False, True if now - last >= quiet and heard:
                    return "settled"
                case False, _:
                    return None
                case True, True:
                    return "unsettled"
                case True, False:
                    return "unchanged"

        return await anext(outcome async for _ in count() if (outcome := await polled()) is not None)

    async def sent(self, _: None, entry: tuple[int, tuple[str, ...]], /) -> None:
        index, command = entry
        await (self.settle(anyio.current_time(), 2.0, quiet=0.15) if index else anyio.lowlevel.checkpoint())
        await self.send(*command)

    async def captured(self, taken: tuple[_Shot, ...], step: _Step, /) -> tuple[_Shot, ...]:
        since = taken[-1].ended if taken else self.began
        await anyio.functools.reduce(self.sent, enumerate(step.sends), None)
        settled = await self.settle(since, self.plan.limit, until=step.until)
        painted = (await anyio.run_process(("tmux", "-S", self.socket, "capture-pane", "-p", "-e", "-N"), cwd=self.plan.work, check=False)).stdout.decode(errors="replace")
        lines = islice(accumulate(painted.removesuffix("\n").split("\n") if painted else (), _Line.then, initial=_Line()), 1, None)
        return (*taken, _Shot(step.label, settled, since, anyio.current_time(), len(self.log.entries), tuple(line.cells for line in lines)))


class _Headless:
    """Speaks stream-json with one headless session and keeps its interface pushes."""

    def __init__(self, process: Process, /) -> None:
        self.commands, self.output = _piped(process)
        self.pushes = list[dict[str, object]]()

    async def read(self) -> dict[str, object]:
        message = _DECODE_DICT.decode(await self.output.receive_until(b"\n", sys.maxsize))
        self.pushes += [message] if message.get("type") == "system" and str(message.get("subtype")).startswith("ui_") else []
        return message

    async def send(self, message: dict[str, object], kind: str, /, *, request_id: str | None = None) -> dict[str, object]:
        def answers(reply: dict[str, object], /) -> bool:
            match reply:
                case {"type": heard, "response": {"request_id": answered}} if heard == kind:
                    return request_id in {None, answered}
                case {"type": heard}:
                    return heard == kind and request_id is None
                case _:
                    return False

        await self.commands.send(_ENCODE_JSON.encode(message) + b"\n")
        with anyio.move_on_after(_ANSWER):
            return await anext(reply async for _ in count() if answers(reply := await self.read()))
        return {}

    async def quiet(self) -> None:
        async def gap() -> bool:
            with anyio.move_on_after(_QUIET) as waited:
                await self.read()
            return waited.cancelled_caught

        with anyio.move_on_after(_ANSWER):
            await anext(n async for n in count() if await gap())

    async def ask(self, subtype: str, /, **request: object) -> dict[str, object]:
        asked = uuid4().hex
        heard = await self.send({"type": "control_request", "request_id": asked, "request": {"subtype": subtype, **request}}, "control_response", request_id=asked)
        match heard.get("response"):
            case {"subtype": "success", "response": dict(inner)}:
                return msgspec.convert(inner, dict[str, object])
            case {"error": error}:
                return {"error": error}
            case _:
                return {"error": " ".join(_leaves(heard)) or f"no answer seconds={_ANSWER:g}"}


class _Plan(msgspec.Struct, frozen=True):
    work: Path
    name: str
    steps: tuple[_Step, ...]
    size: tuple[int, int]
    limit: float
    watch: str
    outside: frozendict[str, str]
    environment: frozendict[str, str]
    hooks: tuple[tuple[tuple[str, ...], str], ...]
    raised: frozendict[str, tuple[str, ...]]

    def command(self, log: Path, /) -> tuple[str, ...]:
        plugins = (part for folder in (_RECORDER_NAME, "copy") for part in ("--plugin-dir", str(self.work / folder)))
        return ("claude", "--setting-sources", "project", "--strict-mcp-config", "--settings", str(self.work / "settings.json"), *plugins, "--debug-file", str(log))

    def sites(self, panes: Iterable[str], heard: frozenset[str] | None, /) -> tuple[tuple[str, str], ...]:
        found = tuple((c, req) for cs, req in self.hooks for c in cs or tuple(c for c in self.raised if heard is None or c in heard))
        opened = tuple(("Pane", p) for p in panes) if any(c == "Pane" for c, _ in found) else ()
        return tuple(dict.fromkeys((*(s for s in found if s != ("Pane", "") or not opened), *opened)))

    async def watched(self, socket: str, /) -> tuple[_Fact, ...]:
        """Opens a muted read-only zellij pane on one terminal run, a refused pane as its fact."""
        zellij = ("zellij", "--session", self.watch)
        viewer = ("tmux", "-S", socket, "attach", "-f", "read-only,ignore-size")
        opened = await anyio.run_process((*zellij, "run", "--close-on-exit", "--cwd", str(self.work), "--name", f"preview {self.name} {socket}", "--", *viewer), env=self.outside, check=False)
        match opened.returncode, opened.stdout.decode().strip(), opened.stderr.decode().strip():
            case 0, "", _:
                return ()
            case 0, pane, _:
                await anyio.run_process((*zellij, "action", "mute-pane", "--pane-id", pane), env=self.outside, check=False)
                return ()
            case code, _, refusal:
                return (_Fact(_labeled("watch", (f"exit={code}", refusal))),)

    async def live(self, layout: _Layout, /) -> tuple[_Fact, tuple[_Record, ...]]:
        began, label = anyio.current_time(), layout.name.lower()
        socket, path = f"{label}.sock", self.work / f"{label}.log"
        session = ("new-session", "-x", str(self.size[0]), "-y", str(self.size[1]), "-e", f"CLAUDE_CODE_NO_FLICKER={layout.value}", "-e", "COLORTERM=truecolor")
        options = "set -g destroy-unattached on ; set -g default-terminal tmux-256color ; set -g focus-events on ; set -g window-size manual ; set -g bell-action none ; set -g status off ;"
        command = ("tmux", "-u", "-S", socket, "-f", os.devnull, "-C", *options.split(), *session, "--", *self.command(path))
        steps = (_Step(label="start", until=re.compile(r"session\.start: raised|hooks modules not loaded")), *self.steps)
        async with await anyio.open_file(path, "w+", errors="replace") as stream:
            log = _Log(stream, self.name)
            async with await anyio.open_process(command, cwd=self.work, env=self.environment, stderr=subprocess.DEVNULL) as process, _Terminal(process, log, self, socket, began) as terminal:
                viewed = await self.watched(socket) if self.watch else ()
                taken = await anyio.functools.reduce(terminal.captured, steps, tuple[_Shot, ...]())
            await log.read(final=True)
        shots = (*taken, _Shot("exit", "settled" if terminal.exited else "killed", taken[-1].ended, anyio.current_time(), len(log.entries)))
        loaded = any((hit := _MODULE.match(entry[1])) and hit["plugin"] == self.name for entry in log.entries if isinstance(entry, tuple))
        reports = (seen.fact for seen in islice(accumulate(shots, _Seen.after, initial=_Seen(self.name, tuple(log.entries))), 1, None))
        summary = f"live {label}: steps={len(self.steps)} seconds={anyio.current_time() - began:.1f}"
        return _Fact(summary, (*viewed, *(() if loaded else (_Fact("load: none", fault=True),)), *reports)), tuple(entry for entry in log.entries if isinstance(entry, _Record))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [TEXT]


def _spoken(text: str, /) -> str:
    return _DECODE_STR.decode(f'"{re.sub(r'(?<!\\)((?:\\\\)*)"', r'\1\\"', text)}"')


def _values(match: object, /) -> tuple[str, ...]:
    match match:
        case {"is": str(value)}:
            return (value,)
        case {"anyOf": list(options)}:
            return tuple(value for option in options for value in _values(option))
        case _:
            return ()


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
    match node:
        case str():
            yield node
        case {"children": list(children)}:
            yield from (text for child in children for text in _drawn(child))
        case _:
            yield from ()


def _labeled(label: str, leaves: Iterable[str], /) -> str:
    return f"{s[:400]} cut={len(s) - 400}" if len(s := (f"{label}: {', '.join(leaves)}".removesuffix(": ") if label else ", ".join(leaves)).replace("\n", "\\n")) > 400 else s


def _grouped(rows: Iterable[tuple[str, str, str]], /, *, fault: bool = False) -> tuple[_Fact, ...]:
    keyed = tuple(((label, value), surface) for label, surface, value in rows)
    return tuple(
        _Fact(_labeled(f"{label} {' '.join(dict.fromkeys(surface for held, surface in keyed if held == (label, value)))}", (value,)), fault=fault)
        for label, value in dict.fromkeys(held for held, _ in keyed)
    )


# --- [ENGINE]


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


def _piped(process: Process, /) -> tuple[ByteSendStream, BufferedByteReceiveStream]:
    match process.stdin, process.stdout:
        case (None, _) | (_, None):
            raise ValueError(process)
        case stdin, stdout:
            return stdin, BufferedByteReceiveStream(stdout)


def _reported(name: str, began: float, facts: tuple[_Fact, ...], /) -> int:
    faults = {fault for fact in facts for fault in fact.faults()}
    sys.stdout.write(f"preview {name}: {f'failed faults={len(faults)}' if faults else 'passed'} seconds={anyio.current_time() - began:.1f}\n")
    sys.stdout.writelines(line for fact in facts for line in fact.lines())
    return 1 if faults else 0


# --- [RESOURCES]


@asynccontextmanager
async def _workspace(name: str, /) -> AsyncGenerator[Path]:
    async def purged(path: anyio.Path, /) -> None:
        with anyio.CancelScope(shield=True):
            await anyio.run_process(("claude", "purge", str(path), "--yes"), check=False)
            await anyio.to_thread.run_sync(catch(shutil.rmtree, exception=FileNotFoundError), path)

    root = await anyio.Path(await anyio.gettempdir()).resolve() / "mod-preview"
    await anyio.gather(*[
        purged(left)
        async for left in root.glob("*")
        for _, dash, token in (left.name.rpartition("-"),)
        if dash and token.isascii() and token.isdecimal()
        for pid in (int(token),)
        if pid <= 0 or not psutil.pid_exists(pid)
    ])
    work = root / f"{name}-{os.getpid()}"
    await work.mkdir(parents=True)
    async with AsyncExitStack() as cleanup:
        cleanup.push_async_callback(purged, work)
        yield Path(work)


@asynccontextmanager
async def _model() -> AsyncGenerator[tuple[str, list[bytes]]]:
    bodies = list[bytes]()

    def reply(body: bytes, /) -> tuple[bytes, bytes]:
        asked = _DECODE_REQUEST.decode(body)
        blocks = tuple((message.role, block.type, block.text) for message in asked.messages for block in ((_Block("text", message.content),) if isinstance(message.content, str) else message.content))
        texts = tuple(text for role, _, text in blocks if role == "user" and text.startswith(("call:", "say:")))
        done = sum(role == "assistant" and (kind == "tool_use" or (kind == "text" and text != _REPLY)) for role, kind, text in blocks)
        kind, _, given = (texts[done] if asked.tools is not None and done < len(texts) else "").partition(":")
        tool, _, given = given.partition(" ") if kind == "call" else ("", "", (_spoken(given) if kind == "say" else "") or _REPLY)
        block = {"type": "tool_use", "id": f"toolu_{uuid4().hex}", "name": tool, "input": {}} if tool else {"type": "text", "text": ""}
        delta = {"type": "input_json_delta", "partial_json": given} if tool else {"type": "text_delta", "text": given}
        started = _ENCODE_JSON.encode({"type": "content_block_start", "index": 0, "content_block": block})
        streamed = _ENCODE_JSON.encode({"type": "content_block_delta", "index": 0, "delta": delta})
        return (
            (
                b"text/event-stream",
                b'event: message_start\ndata: {"type":"message_start","message":{"id":"msg_preview","type":"message","role":"assistant","model":"preview","content":[],"usage":{"input_tokens":1,"output_tokens":1}}}\n\n'
                + b"event: content_block_start\ndata: %b\n\nevent: content_block_delta\ndata: %b\n\n" % (started, streamed)
                + b'event: content_block_stop\ndata: {"type":"content_block_stop","index":0}\n\nevent: message_delta\ndata: {"type":"message_delta","delta":{"stop_reason":"%b"},"usage":{"output_tokens":1}}\n\nevent: message_stop\ndata: {"type":"message_stop"}\n\n'
                % (b"tool_use" if tool else b"end_turn"),
            )
            if asked.stream
            else (b"application/json", b'{"input_tokens":1}')
        )

    async def serve(stream: SocketStream) -> Result[bytes, anyio.BrokenResourceError | anyio.ClosedResourceError | OSError | httptools.HttpParserError]:
        requests = _Requests()

        async def answered(request: tuple[bytes, bytes, bool], /) -> bool:
            body, method, keep = request
            bodies.extend((body,) if body else ())
            kind, payload = reply(body) if body else (b"application/json", b"{}")
            head = b"HTTP/1.1 200 OK\r\nContent-Type: %b\r\nContent-Length: %d\r\nConnection: %b\r\n\r\n" % (kind, len(payload), b"keep-alive" if keep else b"close")
            await stream.send(head if method == b"HEAD" else head + payload)
            return keep

        async def closing(chunk: bytes, /) -> bool:
            requests.parser.feed_data(chunk)
            completed, requests.completed = requests.completed, []
            match await anext((request for request in completed if not await answered(request)), None), requests.waiting:
                case tuple(), _:
                    return True
                case None, True:
                    requests.waiting = False
                    await stream.send(b"HTTP/1.1 100 Continue\r\n\r\n")
                    return False
                case _:
                    return False

        async with stream:
            try:
                return Ok(await anext((chunk async for chunk in stream if not chunk or await closing(chunk)), b""))
            except (anyio.BrokenResourceError, anyio.ClosedResourceError, OSError, httptools.HttpParserError) as error:
                return Error(error)

    async with await anyio.create_tcp_listener(local_host="127.0.0.1", local_port=0) as listener, anyio.create_task_group() as group:
        group.start_soon(listener.serve, serve)
        async with AsyncExitStack() as cleanup:
            cleanup.callback(group.cancel_scope.cancel)
            yield f"http://127.0.0.1:{listener.extra_attributes[SocketAttribute.local_port]()}", bodies


# --- [STAGES]


async def _hosted(watch: str, outside: frozendict[str, str], /) -> None:
    """Recreates the zellij session that shows each terminal run, waiting until it holds a pane."""

    async def ready() -> bool:
        listed = await anyio.run_process(("zellij", "--session", watch, "action", "list-panes"), env=outside, check=False)
        await anyio.sleep(0 if b"terminal_" in listed.stdout else 0.05)
        return b"terminal_" in listed.stdout

    await anyio.run_process(("zellij", "delete-session", watch), env=outside, check=False)
    await anyio.run_process(("zellij", "attach", "--create-background", watch), env=outside, check=False)
    with anyio.move_on_after(_ANSWER):
        await anext(n async for n in count() if await ready())


async def _conversed(plan: _Plan, props: dict[str, dict[str, object]], heard: frozenset[str] | None, panes: tuple[str, ...], /) -> tuple[_Fact, tuple[str, ...], tuple[tuple[str, str, object], ...]]:
    """Runs one headless session that attaches each remote surface, types each step, and renders each site, returning its fact, the panes open at its end, and its trees."""
    name, began, log = plan.name, anyio.current_time(), plan.work / "session.log"
    command = (*plan.command(log), "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--no-session-persistence")
    session_trees, rewrites, refused, ended = list[tuple[str, str, object]](), list[tuple[str, str, str]](), list[tuple[str, str, str]](), list[tuple[str, str, str]]()
    async with await anyio.open_file(log, "w+", errors="replace") as stream:
        async with await anyio.open_process(command, cwd=plan.work, env=plan.environment, stderr=subprocess.DEVNULL) as process:
            session = _Headless(process)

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
                        rewrites.extend((f"rewrite {site}", surface, ", ".join(_leaves(changed))) for changed in ({k: v for k, v in made.items() if rewritten and given.get(k) != v},) if changed)
                    case answer:
                        refused.append((f"refused {site}", surface, " ".join(_leaves(answer))))

            async def conversed() -> Result[tuple[str, ...], anyio.BrokenResourceError | anyio.IncompleteRead]:
                try:
                    viewport = {"columns": plan.size[0], "rows": plan.size[1], "isFullscreen": True}
                    ended.extend([("refused attach", s, " ".join(_leaves(a))) for s in _REMOTE if "error" in (a := await session.ask("ui_attach", surface=s, client_id=s, viewport=viewport))])
                    await session.quiet()
                    await anyio.functools.reduce(prompted, (entry.typed for entry in plan.steps if entry.typed), None)
                    opened = (*panes, *(pane for push in session.pushes for pane in _panes(push, name)))
                    await anyio.functools.reduce(captured, ((*site, surface) for site in plan.sites(opened, heard) for surface in _REMOTE if surface in plan.raised.get(site[0], _SURFACES)), None)
                    return Ok(opened)
                except (anyio.BrokenResourceError, anyio.IncompleteRead) as error:
                    return Error(error)

            conversation = await conversed()
        await stream.seek(0)
        entries = _Log(stream, name)
        await entries.read(final=True)

    def described(push: dict[str, object], /) -> str:
        match push:
            case {"subtype": "ui_panes", "shown_id": shown} if held := _panes(push, name):
                return _labeled("panes", (*held, f"shown={shown}"))
            case {"subtype": str(kind), "plugin": plugin, "type": _, "uuid": _, "session_id": _, "written_at": _} if kind != "ui_log" and plugin == name:
                return _labeled(kind.removeprefix("ui_"), _leaves({k: v for k, v in push.items() if k not in {"subtype", "plugin", "type", "uuid", "session_id", "written_at"}}))
            case _:
                return ""

    return (
        _Fact(
            f"session: pushes={len(session.pushes)} seconds={anyio.current_time() - began:.1f}",
            (
                *(() if plan.raised else (_Fact("types: none in the bundle, refusals not counted"),)),
                *map(_Fact, dict.fromkeys(filter(None, map(described, session.pushes)))),
                *_grouped((*ended, *(("session", "ended", str(error)) for error in conversation.swap().to_option().to_list())), fault=True),
                *_grouped(rewrites),
                *_grouped(refused, fault=bool(plan.raised)),
                *_engine(entries.entries, name),
            ),
        ),
        conversation.default_value(panes),
        tuple(session_trees),
    )


async def _mounted(plan: _Plan, props: dict[str, dict[str, object]], sites: tuple[tuple[str, str], ...], /) -> tuple[_Fact, tuple[tuple[str, str, object], ...]]:
    """Mounts each site on every surface it raises on through the plugin test kit, pressing each button, returning its fact and trees."""
    name, began, kit = plan.name, anyio.current_time(), anyio.Path(plan.work) / "kit"
    table = tuple((c, req, plan.raised.get(c, _SURFACES), props.get(f"{c} {req}".rstrip(), {})) for c, req in sites)
    test = (
        f"const NAME = {_ENCODE_JSON.encode(name).decode()}, SITES = {_ENCODE_JSON.encode(table).decode()};\n"
        "import { test } from 'claude-code/testing';\n"
        "const mark = (...f) => console.log('@@' + JSON.stringify(f)), keys = (n) => (n && typeof n === 'object' ? [...(n.type === 'Button' && n.props?.key ? [n.props.key] : []), ...(n.children ?? []).flatMap(keys)] : []);\n"
        "test('preview', async ($) => { for (const [component, requestId, surfaces, props] of SITES) for (const surface of surfaces) {\n"
        "  const site = [component, requestId].filter(Boolean).join(' '); let ui; try { ui = await $.ui.mount({ plugin: NAME, surface, component, requestId: requestId || undefined, props }); } catch (e) { mark('refused', `refused ${site}`, surface, String(e)); continue; }\n"
        "  const tree = await ui.drawn(); mark('tree', site, surface, tree);\n"
        "  for (const key of keys(tree)) try { mark('press', `press ${site} ${key}`, surface, (await ui.press({ key })) ?? null); } catch (e) { mark('refused', `fault press ${site} ${key}`, surface, String(e)); }\n  await ui.unmount();\n}});\n"
    )
    await (kit / "preview.test.ts").write_text(test, encoding="utf-8")
    ran = await anyio.run_process(("claude", "plugin", "test", str(kit)), check=False, stderr=subprocess.STDOUT)
    output = ran.stdout.decode(errors="replace")
    marked = tuple(_DECODE_MARK.decode(line.removeprefix("@@")) for line in output.splitlines() if line.startswith("@@["))
    engine = dict.fromkeys(line.strip() for block in output.split("the engine reported:")[1:] for line in block.split("\n\n")[0].splitlines())
    mounted = tuple((site, f"mount/{surface}", tree) for kind, site, surface, tree in marked if kind == "tree")
    return (
        _Fact(
            f"mount: trees={len(mounted)} of={sum(len(surfaces) for _, _, surfaces, _ in table)} kit={'passed' if ran.returncode == 0 else 'failed'} seconds={anyio.current_time() - began:.1f}",
            (
                *_grouped((label, surface, "" if value is None else ", ".join(_leaves(value))) for kind, label, surface, value in marked if kind == "press"),
                *_grouped(((label, surface, str(value)) for kind, label, surface, value in marked if kind == "refused"), fault=True),
                *(_Fact(_labeled("fault" if broke else "kit", (_MEASURES.sub("", line),)), fault=broke) for line in engine if name in line for broke in (_BROKE.search(line) is not None,)),
                *(_Fact(_labeled("kit", (line,))) for line in (islice(filter(str.strip, output.splitlines()), 12) if ran.returncode != 0 and not marked else ())),
            ),
        ),
        mounted,
    )


# --- [COMPOSITION] ----------------------------------------------------------------------

app = App(help=__doc__, version_flags=(), default_parameter=Parameter(show_default=False))


@app.default
async def preview(
    bundle: ExistingDirectory,
    /,
    *,
    step: Annotated[tuple[_Step, ...], Parameter(converter=lambda _, tokens: tuple(_Step.parsed(token.value) for token in tokens), metavar="KIND:VALUE", negative=())] = (),
    layout: list[_Layout] | None = None,
    size: Annotated[tuple[PositiveInt, PositiveInt], Parameter(metavar="COLUMNS ROWS")] = (120, 40),
    limit: Annotated[float, Parameter(validator=validators.Number(gt=_QUIET))] = 5.0,
    watch: str = "",
) -> int:
    """Validates a built Claude Code mod, paints terminal layouts, mounts every surface, and reports.

    Args:
        bundle: Built plugin folder holding .claude-plugin/plugin.json.
        step: KIND:VALUE step, as key:KEYS, type:TEXT, call:TOOL JSON, say:TEXT, wait:REGEX, or resize:COLUMNS ROWS.
        layout: Terminal layout run, every layout when absent and none under --empty-layout, which runs validate, mount, and session alone.
        size: Terminal columns and rows.
        limit: Seconds a step waits for activity and then quiet.
        watch: Zellij session showing each terminal run, created when absent.

    Returns:
        1 on a refused bundle or any fault, else 0.
    """
    began = anyio.current_time()
    source = Path(await anyio.Path(bundle).resolve())
    manifest = source / ".claude-plugin" / "plugin.json"
    loaded = (await anyio.to_thread.run_sync(catch(Path.read_bytes, exception=OSError), manifest)).bind(catch(_DECODE_MANIFEST.decode, exception=msgspec.DecodeError))
    checked = await anyio.run_process(("claude", "plugin", "validate", "--json", str(source)), check=False)
    match loaded, catch(_DECODE_VALIDATION.decode, exception=msgspec.DecodeError)(checked.stdout):
        case Error(error=error), _:
            sys.stderr.write(f"error: {manifest}: {error}\n")
            return 1
        case _, Error(error=error):
            sys.stderr.write(f"error: claude plugin validate exit={checked.returncode}: {(checked.stderr or checked.stdout).decode(errors='replace').strip() or error}\n")
            return 1
        case Ok(ok=_Manifest(name=name)), Ok(ok=_Validation(success=False) as validation):
            return _reported(name, began, (validation.fact(anyio.current_time() - began),))
        case Ok(ok=_Manifest(name=name)), Ok(ok=validation):
            validated, hooks = validation.fact(anyio.current_time() - began), validation.hooks
            types = await anyio.to_thread.run_sync(catch(partial(Path.read_text, encoding="utf-8"), exception=FileNotFoundError), source / ".claude-plugin" / "types" / "claude-code" / "index.d.ts")
            pattern = r"Raised on (?:every attached surface|the (?P<surfaces>[a-z, ]+?) surfaces? only)\.\s*\*/\s*(?P<component>\w+)\??:"
            raised = frozendict({hit["component"]: tuple(s for s in _SURFACES if hit["surfaces"] is None or s in hit["surfaces"]) for hit in re.finditer(pattern, types.default_value(""))})
            settings = {
                "remoteControlAtStartup": False,
                "spinnerTipsEnabled": False,
                "promptSuggestionEnabled": False,
                "enabledPlugins": {"cc-plugin-promos@builtin": False},
                "showTurnDuration": any(not components or "TurnDuration" in components for components, _ in hooks),
            }
            outside = frozendict({key: value for key, value in os.environ.items() if not key.startswith("ZELLIJ")} if watch else {})
            login = {key: os.environ[key] for key in ("HOME", "LANG", "LOGNAME", "PATH", "SHELL", "TMPDIR", "USER") if key in os.environ}
            recorder = (await anyio.Path(__file__).resolve()).parent / _RECORDER_NAME
            async with _workspace(name) as work, _model() as (model, bodies):
                environment = frozendict({"LANG": "en_US.UTF-8", **login, "CLAUDE_CODE_SANDBOXED": "1", "CLAUDE_CODE_RESTORE_CONFIG_FROM_BACKUP": "1", "ANTHROPIC_BASE_URL": model})
                plan = _Plan(work, name, step, size, limit, watch, outside, environment, hooks, raised)
                await anyio.gather(
                    anyio.to_thread.run_sync(shutil.copytree, source, work / "copy"),
                    anyio.to_thread.run_sync(shutil.copytree, recorder, work / _RECORDER_NAME),
                    anyio.to_thread.run_sync(partial(shutil.copytree, source, work / "kit", ignore=shutil.ignore_patterns("*.test.ts", "*.test.tsx"))),
                    (anyio.Path(work) / "settings.json").write_bytes(_ENCODE_JSON.encode(settings)),
                    *((_hosted(watch, outside),) if watch else ()),
                )
                live = await anyio.amap(plan.live, tuple(_Layout) if layout is None else tuple(dict.fromkeys(layout)))
                records = tuple(record for _, batch in live for record in batch)
                renders = tuple(record for record in records if record.event == "ui.render")
                props = {r.site: msgspec.convert(passed, dict[str, object]) for r in renders if isinstance(passed := r.args.get("props"), dict)}
                heard = frozenset(str(r.args.get("component")) for r in renders if any(link.plugin == name for link in r.links)) if live else None
                panes = tuple(str(r.args["id"]) for r in records if r.event == "ui.open" and r.origin == name)
                conversed_fact, opened, session_trees = await _conversed(plan, props, heard, panes)
                mounted_fact, mounted = await _mounted(plan, props, plan.sites(opened, heard))
            finals = {r.site: _jsx(r.answer) for r in renders if r.answer is not None and r.args.get("plugin") in {name, None}}
            trees = _grouped((s, w, "same as live" if finals.get(s) == t else t) for s, w, t in sorted((s, w, _jsx(t)) for s, w, t in (*mounted, *session_trees)))
            sent, own = tuple(body.decode(errors="replace") for body in bodies), tuple(r for r in records if name in {r.origin, r.args.get("plugin")})
            texts = {t for r in own for t in _drawn(r.answer)} | {v for r in own if r.origin == name for v in r.args.values() if isinstance(v, str)}
            reads = tuple(_Fact(_labeled("reads", (t,))) for t in sorted(texts) if len(t) >= 6 and any(t in body for body in sent))
            model_fact = _Fact(f"model: requests={len(sent)} bytes={sum(map(len, bodies))}", reads)
            return _reported(name, began, (validated, *(fact for fact, _ in live), mounted_fact, conversed_fact, *((_Fact("trees", trees),) if trees else ()), model_fact))


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, signal.getsignal(signal.SIGINT))
    app()
