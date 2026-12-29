"""Results and faults of a command on the standard streams, and the exit status they come to."""

from bisect import bisect_right
from collections.abc import AsyncGenerator, AsyncIterator, Callable, Generator, Iterator, Mapping, Sequence
from contextlib import aclosing, closing, contextmanager, ExitStack, nullcontext
from dataclasses import dataclass, field
from enum import StrEnum
import inspect
from io import BufferedRandom, BufferedWriter
from itertools import accumulate
import json
import os
from pathlib import Path
import select
import signal
import sys
import threading
from types import FrameType, MappingProxyType
from typing import Final, TextIO

import anyio
from expression import Error, Ok
import msgspec
import sysexits

from rasm.cli.settings import Format
from rasm.records.faults import Fault, Faults, Reason

# --- [VALUES] ---------------------------------------------------------------------------

_JSON: Final = msgspec.json.Encoder(enc_hook=str)
_STATUSES: Final[Mapping[StrEnum, int]] = MappingProxyType({
    Reason.UNMET: 1,
    Reason.OUTSIDE: sysexits.EX_DATAERR,
    Reason.INVALID: sysexits.EX_DATAERR,
    Reason.ABSENT: sysexits.EX_DATAERR,
    Reason.UNREADABLE: sysexits.EX_NOINPUT,
    Reason.UNWRITABLE: sysexits.EX_CANTCREAT,
})

# --- [TYPES] ----------------------------------------------------------------------------


@dataclass(slots=True, kw_only=True)
class Output:
    """What one command writes: each result on standard output, each fault on standard error, and what stopped the results.

    Attributes:
        form: Form of a result, text on a terminal and JSON lines elsewhere when `None`.
        reported: Called with each fault written.
        faults: Number of faults written.
        first: First reported fault, which decides the exit status and the span's error.
        refusal: Error standard output refused a result with, after which it takes none.
    """

    form: Format | None = None
    reported: Callable[[Fault], None] = lambda _: None
    faults: int = field(default=0, init=False)
    first: Fault | None = field(default=None, init=False)
    refusal: OSError | None = field(default=None, init=False)
    _lines: tuple[int, bytes | tuple[bytes, ...], Sequence[int | None]] = field(default=(0, b"", ()), init=False)

    @property
    def written(self) -> int:
        """Results standard output took whole, counted from the bytes it took, so an interrupt finds the count right wherever it lands."""
        before, lines, taken = self._lines
        size = sum(filter(None, taken))
        return before + (lines.count(b"\n", 0, size) if isinstance(lines, bytes) else bisect_right(tuple(accumulate(map(len, lines))), size))

    def deliver(self, returned: object, /, *, backend: str) -> int:
        """Writes what a command returned, each item when it arrives, until standard output refuses one.

        What has to be awaited gets an event loop of its own, so plain code meets an interrupt at once and can run a loop itself.

        Args:
            returned: Value, tuple, iterator, or async iterator, bare or as an `Outcome`, whose items can be outcomes themselves, or a coroutine giving one.
            backend: Event loop of a coroutine or async iterator, as AnyIO names it.

        Returns:
            The status an integer or truth value states, else zero.
        """
        result = returned.ok if isinstance(returned, Ok) else returned
        return anyio.run(self._awaited, result, backend=backend) if inspect.iscoroutine(result) or isinstance(result, AsyncIterator) else self._settled(result)

    def report(self, faults: Faults, /) -> None:
        """Writes one line on standard error for each distinct fault of one item, and counts and logs each, also where an interrupt ends the writing."""
        distinct = {fault.message: fault for fault in faults}
        with _uninterrupted():
            try:
                if sys.stderr is not None:
                    _refused(sys.stderr, "".join(f"{message}\n" for message in distinct).encode(sys.stderr.encoding, "backslashreplace"), [])
            finally:
                if self.first is None:
                    self.first = faults[0]
                self.faults += len(distinct)
                for fault in distinct.values():
                    self.reported(fault)

    def status(self, stated: int, statuses: Mapping[StrEnum, int], /) -> int:
        """Returns the status of a command that ran to its end: what cut its results short, else its first fault, else the one it stated.

        A reason has the status the program gives it, else the one it has in every program, else `EX_SOFTWARE`. A reader that left gives the status of a program its closed pipe ended.
        """
        match self.refusal:
            case BrokenPipeError():
                return 128 + 13
            case OSError():
                reason: StrEnum = Reason.UNWRITABLE
            case None if self.first is not None:
                reason = self.first.reason
            case None:
                return stated
        return statuses.get(reason, _STATUSES.get(reason, sysexits.EX_SOFTWARE))

    async def _awaited(self, returned: object, /) -> int:
        """Reads a coroutine or async iterator.

        Nothing is awaited between two items of a generator, and it is closed in the task that reads it, so it can yield from inside its own task group and an error of one of its steps comes out as raised.

        Returns:
            The status an integer or truth value states, else zero.
        """
        result = await returned if inspect.iscoroutine(returned) else returned
        match result.ok if isinstance(result, Ok) else result:
            case AsyncIterator() as items:
                async with aclosing(items) if isinstance(items, AsyncGenerator) else nullcontext():
                    async for item in items:
                        if not self._write(item):
                            break
                return 0
            case held:
                return self._settled(held)

    def _settled(self, result: object, /) -> int:
        match result:
            case bool(met):
                return int(not met)
            case int(status):
                return status
            case tuple(items):
                self._write(*items)
            case Iterator() as items:
                with closing(items) if isinstance(items, Generator) else nullcontext():
                    for item in items:
                        if not self._write(item):
                            break
            case item:
                self._write(item)
        return 0

    def _write(self, *items: object) -> bool:
        """Writes the results among items as lines, then the faults among them, and tells whether standard output takes more."""
        values = tuple(value for item in items if not isinstance(item, Error) and (value := item.ok if isinstance(item, Ok) else item) is not None)
        if values and sys.stdout is not None:
            lines, taken = self._encoded(values, sys.stdout), list[int | None]()
            before = self.written
            self._lines = before, lines, taken
            self.refusal = _refused(sys.stdout, lines if isinstance(lines, bytes) else b"".join(lines), taken)
            if self.refusal is None:
                self._lines = before + len(values), b"", ()
            elif not isinstance(self.refusal, BrokenPipeError):
                self.report(Fault.of(Reason.UNWRITABLE, "standard output", self.refusal))
        for item in items:
            match item:
                case Error((Fault() as first, *rest)):
                    self.report((first, *(fault for fault in rest if isinstance(fault, Fault))))
                case Error(cause):
                    self.report(Fault.of(Reason.FAILED, "command", cause))
                case _:
                    pass
        return self.refusal is None

    def _encoded(self, values: tuple[object, ...], stream: TextIO, /) -> bytes | tuple[bytes, ...]:
        """Returns one JSON-lines buffer, or separate text results whose contents can themselves hold line breaks."""
        if self.form is Format.TEXT or (self.form is None and stream.isatty()):
            return tuple(f"{value}\n".encode(stream.encoding, "backslashreplace") for value in values)
        try:
            return _JSON.encode_lines(values)
        except UnicodeEncodeError:
            return b"".join(f"{json.dumps(msgspec.to_builtins(value, enc_hook=str))}\n".encode() for value in values)  # ruff: ignore[banned-api]


# --- [OPERATIONS] -----------------------------------------------------------------------


def _refused(stream: TextIO, lines: bytes, taken: list[int | None], /) -> OSError | None:
    """Writes to a standard stream, waiting where a reader that shares it without blocking is behind.

    `extend` adds what a write took within the call that took it, and Python runs no signal handler in between, so `taken` holds what the reader has whenever an interrupt lands.
    An interrupt ends a write nobody reads at once. An event loop would only cancel its task and wait for the write.
    A stream that refused discards what it still holds and takes, so the interpreter does not fail on it again as it ends.

    Returns:
        The error that refused the lines.
    """
    unbuffered = held.raw if isinstance(held := stream.buffer, BufferedWriter | BufferedRandom) else held
    with _interrupting(signal.default_int_handler):
        try:
            for flush in (stream.buffer.flush, stream.flush):
                while _blocked(flush):
                    select.select((), (stream,), ())
            left = memoryview(lines)
            while left:
                taken.extend(map(unbuffered.write, (left,)))
                if (written := taken[-1]) is not None and written > 0:
                    left = left[written:]
                else:
                    select.select((), (stream,), ())
        except OSError as error:
            with Path(os.devnull).open("wb") as discarded:
                os.dup2(discarded.fileno(), stream.fileno())
            return error
    return None


def _blocked(flush: Callable[[], None], /) -> bool:
    """Tells whether a stream still holds text the command wrote itself, as its reader is behind."""
    try:
        flush()
    except BlockingIOError:
        return True
    return False


@contextmanager
def _interrupting(handler: Callable[[int, FrameType | None], object], /) -> Generator[None]:
    """Hands an interrupt to a handler while the block runs, in the main thread, which alone receives any."""
    with ExitStack() as scope:
        if threading.current_thread() is threading.main_thread() and callable(signal.getsignal(signal.SIGINT)):
            scope.callback(signal.signal, signal.SIGINT, signal.signal(signal.SIGINT, handler))
        yield


@contextmanager
def _uninterrupted() -> Generator[None]:
    """Keeps a step whole. An interrupt that arrives meanwhile takes effect right after it."""
    waiting: list[FrameType | None] = []
    try:
        with _interrupting(lambda _number, frame: waiting.append(frame)):
            yield
    finally:
        if waiting and not isinstance(handler := signal.getsignal(signal.SIGINT), int | None):
            handler(signal.SIGINT, waiting[0])


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
