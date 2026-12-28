"""Scoped access to native image buffers."""

from collections.abc import Buffer, Callable
from contextlib import AbstractContextManager, ExitStack
from functools import partial
import os
from pathlib import Path

from expression import Error, Ok
import imbuf
import numpy
from numpy.typing import NDArray

from rasm.datablocks.errors import BlenderReason
from rasm.records.faults import Fault, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------

type Region = tuple[tuple[int, int], tuple[int, int]]

# --- [OPERATIONS] -----------------------------------------------------------------------


def with_imbuf[T](source: Path | Buffer, use: Callable[[imbuf.types.ImBuf], Outcome[T]], /) -> Outcome[T]:
    """Decodes a source and releases its native buffer after use."""
    match source:
        case Path() if not source.is_absolute():
            return Error(Fault.of(Reason.INVALID, source, member="absolute image path"))
        case Path() if not source.is_file():
            return Error(Fault.of(Reason.ABSENT, source.parent, member=source.name))
        case Path():
            acquire = partial(imbuf.load, os.fspath(source))
        case _:
            acquire = partial(imbuf.load_from_buffer, source)
    try:
        with ExitStack() as lifetime:
            image = acquire()
            lifetime.callback(image.free)
            return use(image)
    except (BufferError, OSError, RuntimeError, TypeError, ValueError) as error:
        return Error(Fault.of(BlenderReason.REFUSED, source, error))


def load_imbuf(source: Path | Buffer, region: Region | None = None) -> Outcome[NDArray[numpy.float32]]:
    """Copies float32 pixels in native row order from a file or encoded buffer."""

    def copied(image: imbuf.types.ImBuf) -> Outcome[NDArray[numpy.float32]]:
        image.convert_buffer_type("FLOAT")
        match image.with_buffer(region=region):
            case AbstractContextManager() as access:
                with access as data:
                    return Ok(numpy.array(data, dtype=numpy.float32, copy=True))
            case refused:
                raise TypeError(refused)

    return with_imbuf(source, copied)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Region", "load_imbuf", "with_imbuf"]
