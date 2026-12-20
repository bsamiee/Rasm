"""Region reads from Blender image buffers."""

from collections.abc import Buffer
from contextlib import AbstractContextManager, ExitStack
from functools import partial
import os
from pathlib import Path

from expression import Error, Ok
import imbuf
import numpy
from numpy.typing import NDArray

from rasm.datablocks.errors import HostReason
from rasm.records.faults import Fault, Outcome, Reason

type Region = tuple[tuple[int, int], tuple[int, int]]


def load_imbuf(source: Path | Buffer, region: Region | None = None) -> Outcome[NDArray[numpy.float32]]:
    """Decodes a file or encoded buffer into a bottom-up float32 array, optionally over a pixel region."""
    match source:
        case Path() if not source.is_absolute():
            return Error(Fault.of(Reason.INVALID, source, "path must be resolved and absolute"))
        case Path() if not source.is_file():
            return Error(Fault.of(Reason.ABSENT, source.parent, member=source.name))
        case Path():
            subject, acquire = source, partial(imbuf.load, os.fsdecode(source))
        case _:
            subject, acquire = imbuf.load_from_buffer, partial(imbuf.load_from_buffer, source)
    try:
        with ExitStack() as lifetime:
            ibuf = acquire()
            lifetime.callback(ibuf.free)
            ibuf.convert_buffer_type("FLOAT")
            match ibuf.with_buffer(region=region):
                case AbstractContextManager() as buffer:
                    view = lifetime.enter_context(buffer)
                    return Ok(numpy.array(view, dtype=numpy.float32, copy=True))
                case _:
                    return Error(Fault.of(HostReason.REFUSED, subject, member=imbuf.types.ImBuf.with_buffer))
    except (BufferError, OSError, RuntimeError, TypeError, ValueError) as error:
        return Error(Fault.of(HostReason.REFUSED, subject, error))


# --- [EXPORTS] -------------------------------------------------------------------------

__all__ = ["Region", "load_imbuf"]
