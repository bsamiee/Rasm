"""Results of a command on the standard streams, and the exit status of a fault."""

from collections.abc import AsyncGenerator, AsyncIterator, Callable, Iterator, Mapping
from contextlib import aclosing, nullcontext
from enum import StrEnum
import os
from pathlib import Path
import sys
from types import MappingProxyType
from typing import Final

from expression import Error, Ok
import msgspec
import sysexits

from rasm.cli.settings import Format
from rasm.records.faults import Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

_STATUSES: Final[Mapping[StrEnum, int]] = MappingProxyType({
    Reason.UNMET: 1,
    Reason.OUTSIDE: sysexits.EX_DATAERR,
    Reason.INVALID: sysexits.EX_DATAERR,
    Reason.ABSENT: sysexits.EX_DATAERR,
    Reason.UNREADABLE: sysexits.EX_NOINPUT,
    Reason.UNWRITABLE: sysexits.EX_CANTCREAT,
})

# --- [OPERATIONS] -----------------------------------------------------------------------


def exit_status(reason: StrEnum, statuses: Mapping[StrEnum, int], /) -> int:
    """Returns the status a program gives a reason, else the one every program does, else `EX_SOFTWARE`."""
    return statuses.get(reason, _STATUSES.get(reason, sysexits.EX_SOFTWARE))


async def write_results(result: object, form: Format | None, refused: Callable[[Fault], None], /) -> Outcome[int]:
    """Writes each value a command returns as a line on standard output, and each distinct fault as one on standard error, when it arrives.

    Nothing is awaited between two items of a generator, and it is closed in the task that reads it, so it can yield from inside its own task group and an error of one of its steps comes out as raised.

    Args:
        result: Value, tuple, iterator, or async iterator, bare or as an `Outcome`, whose items can be outcomes themselves.
        form: Form of a value, text on a terminal and JSON lines elsewhere when `None`.
        refused: Called with each distinct fault.

    Returns:
        The status an integer or truth value states, else zero, or every distinct fault in the order they arrived.
    """
    chosen = form or (Format.TEXT if sys.stdout.isatty() else Format.JSONL)
    held: dict[str, Fault] = {}

    def write(*items: object) -> bool:
        fresh = {fault.message: fault for item in items if isinstance(item, Error) for fault in item.error if fault.message not in held}
        held.update(fresh)
        reading = _written(tuple(value for item in items if not isinstance(item, Error) and (value := item.ok if isinstance(item, Ok) else item) is not None), chosen)
        sys.stderr.writelines(f"{message}\n" for message in fresh)
        for fault in fresh.values():
            refused(fault)
        return reading

    match result.ok if isinstance(result, Ok) else result:
        case bool() as met:
            return Ok(int(not met))
        case int() as status:
            return Ok(status)
        case tuple() as items:
            write(*items)
        case AsyncIterator() as items:
            async with aclosing(items) if isinstance(items, AsyncGenerator) else nullcontext():
                async for item in items:
                    if not write(item):
                        break
        case Iterator() as items:
            for item in items:
                if not write(item):
                    break
        case item:
            write(item)

    match tuple(held.values()):
        case (first, *rest):
            return Error((first, *rest))
        case _:
            return Ok(0)


def _written(values: tuple[object, ...], form: Format, /) -> bool:
    """Writes one line per value, and tells whether standard output still has a reader."""
    try:
        match form:
            case Format.TEXT:
                sys.stdout.writelines(f"{value}\n" for value in values)
            case Format.JSONL:
                sys.stdout.flush()
                sys.stdout.buffer.write(msgspec.json.Encoder(enc_hook=str).encode_lines(values))
        sys.stdout.flush()
    except BrokenPipeError:
        with Path(os.devnull).open("wb") as discarded:
            os.dup2(discarded.fileno(), sys.stdout.fileno())
        return False
    return True


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
