"""Results and faults of a command on the standard streams, and the exit status they come to."""

from collections.abc import AsyncGenerator, AsyncIterator, Callable, Generator, Iterator, Mapping
from contextlib import aclosing, closing, nullcontext
from dataclasses import dataclass, field
from enum import StrEnum
import inspect
import json
import os
from pathlib import Path
import sys
from types import MappingProxyType
from typing import Final, TextIO

import anyio
from expression import Error, Ok
import msgspec
import sysexits

from rasm.cli.settings import Format
from rasm.records.faults import Fault, Faults, Reason

# --- [VALUES] ---------------------------------------------------------------------------

_CLOSED_PIPE: Final = 128 + 13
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
        written: Results standard output took.
        faults: Faults written, in the order they came.
        refusal: Error standard output refused a result with, after which it takes none.
    """

    form: Format | None = None
    reported: Callable[[Fault], None] = lambda _: None
    written: int = 0
    faults: list[Fault] = field(default_factory=list)
    refusal: OSError | None = None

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
        """Writes one line on standard error for each distinct fault of one item."""
        distinct = {fault.message: fault for fault in faults}
        self.faults.extend(distinct.values())
        if sys.stderr is not None:
            _refused(sys.stderr, "".join(f"{message}\n" for message in distinct).encode(sys.stderr.encoding, "backslashreplace"))
        for fault in distinct.values():
            self.reported(fault)

    def status(self, stated: int, statuses: Mapping[StrEnum, int], /) -> int:
        """Returns the status of a command that ran to its end: what cut its results short, else its first fault, else the one it stated.

        A reason has the status the program gives it, else the one it has in every program, else `EX_SOFTWARE`. A reader that left gives the status of a program its closed pipe ended.
        """
        match self.refusal:
            case BrokenPipeError():
                return _CLOSED_PIPE
            case OSError():
                reason: StrEnum = Reason.UNWRITABLE
            case None if self.faults:
                reason = self.faults[0].reason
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
            case bool() as met:
                return int(not met)
            case int() as status:
                return status
            case tuple() as items:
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
            match _refused(sys.stdout, self._encoded(values, sys.stdout)):
                case None:
                    self.written += len(values)
                case error:
                    self.refusal = error
                    if not isinstance(error, BrokenPipeError):
                        self.report(Fault.of(Reason.UNWRITABLE, "standard output", error))
        for item in items:
            match item:
                case Error((Fault() as first, *rest)):
                    self.report((first, *(fault for fault in rest if isinstance(fault, Fault))))
                case Error(cause):
                    self.report(Fault.of(Reason.FAILED, "command", cause))
                case _:
                    pass
        return self.refusal is None

    def _encoded(self, values: tuple[object, ...], stream: TextIO, /) -> bytes:
        """Returns one line per value, with an escape for each character the terminal has no code for and each byte of a file name that is no UTF-8."""
        match self.form or (Format.TEXT if stream.isatty() else Format.JSONL):
            case Format.TEXT:
                return "".join(f"{value}\n" for value in values).encode(stream.encoding, "backslashreplace")
            case Format.JSONL:
                try:
                    return msgspec.json.Encoder(enc_hook=str).encode_lines(values)
                except UnicodeEncodeError:
                    return "".join(f"{json.dumps(msgspec.to_builtins(value, enc_hook=str))}\n" for value in values).encode()  # ruff: ignore[banned-api]


# --- [OPERATIONS] -----------------------------------------------------------------------


def _refused(stream: TextIO, lines: bytes, /) -> OSError | None:
    """Writes to a standard stream, which discards what it still holds and takes once it refused, so the interpreter does not fail on it again as it ends.

    Returns:
        The error that refused the lines.
    """
    try:
        stream.flush()
        stream.buffer.write(lines)
        stream.buffer.flush()
    except OSError as error:
        with Path(os.devnull).open("wb") as discarded:
            os.dup2(discarded.fileno(), stream.fileno())
        return error
    return None


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
