"""Command results on the standard streams and the exit status of each fault reason."""

from enum import StrEnum
import sys
from typing import BinaryIO, TextIO

lazy from expression import Error, Ok
lazy import msgspec
lazy import sysexits

lazy from rasm.records.faults import Outcome, Reason

# --- [OPERATIONS] -----------------------------------------------------------------------


def reason_status(reason: StrEnum, /) -> int:
    """Return a process status for a fault reason, including faults from other packages."""
    match reason:
        case Reason.OUTSIDE | Reason.INVALID | Reason.ABSENT | Reason.UNMET:
            return sysexits.EX_DATAERR
        case Reason.UNREADABLE:
            return sysexits.EX_NOINPUT
        case Reason.UNWRITABLE:
            return sysexits.EX_CANTCREAT
        case _:
            return sysexits.EX_SOFTWARE


def exited(result: Outcome[object] | None, /, *, stdout: BinaryIO | None = None, stderr: TextIO | None = None) -> int:
    """Write JSON lines or distinct fault messages to the supplied streams, which default to standard output and error.

    A tuple supplies one JSON line per item.

    Returns:
        The integer carried by a success, the first fault's status on failure, or zero.
    """
    match result:
        case None:
            return 0
        case Ok(int(status)):
            return status
        case Ok(value):
            (sys.stdout.buffer if stdout is None else stdout).write(msgspec.json.Encoder().encode_lines(value if isinstance(value, tuple) else (value,)))
            return 0
        case Error(faults):
            (sys.stderr if stderr is None else stderr).writelines(dict.fromkeys(f"{fault.message}\n" for fault in faults))
            return reason_status(faults[0].reason)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["exited", "reason_status"]
