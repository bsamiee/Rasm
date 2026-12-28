"""Pixels a native library forms materials in, on a Metal queue or in the memory of the processor."""

from collections.abc import Callable, Mapping
from contextlib import AbstractContextManager, nullcontext
import ctypes
from functools import cache
from typing import Self
from weakref import WeakKeyDictionary, WeakValueDictionary

from expression import Ok
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.bindings.listing import named, Record
from rasm.bindings.metal import Pixels, Queue, Texture
from rasm.bindings.values import Records
from rasm.records.faults import keyed, Outcome

# --- [TYPES] ----------------------------------------------------------------------------


class Device(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Where a library forms materials.

    - `queue`: Address of the queue its operations run on, `None` for the processor
    - `upload`: Texture of rows, columns and lanes of single floats or 32 bits unsigned
    - `create`: Empty texture of rows, columns and lanes of single floats
    - `pool`: Drains what a call leaves to the host's object runtime
    """

    queue: int | None = None
    upload: Callable[[Pixels], Outcome[Texture]]
    create: Callable[[tuple[int, int, int]], Outcome[Texture]]
    pool: Callable[[], AbstractContextManager[object]] = nullcontext
    pictures: "WeakValueDictionary[object, Texture]" = msgspec.field(default_factory=WeakValueDictionary)
    domains: "WeakKeyDictionary[object, Mapping[str, Texture]]" = msgspec.field(default_factory=WeakKeyDictionary)

    @classmethod
    def metal(cls, queue: Queue | None = None, /) -> Outcome[Self]:
        """Takes a queue, by default one the process keeps, so everything on it holds one order and one share of the GPU."""

        def held(queue: Queue, /) -> Self:
            return cls(queue=queue.native, upload=queue.upload, create=lambda shape: queue.create((*shape[:2], 4 if shape[2] == 3 else shape[2]), numpy.float32), pool=queue.pool)

        return (_queue() if queue is None else Ok(queue)).map(held)

    @classmethod
    def processor(cls, records: Records, /) -> Outcome[Self]:
        """Takes the memory of this process, where a library reads and writes arrays in place."""

        def held(record: Record, /) -> Self:
            memory, scalars = records.types.structure("texture_memory"), records.listing.interface.cases[record.members["scalar"].type]

            def placed(plane: Pixels, /) -> Outcome[Texture]:
                rows, columns, lanes = plane.shape
                view = memory(first=plane.ctypes.data, width=columns, height=rows, lanes=lanes, scalar=scalars[plane.dtype.name])
                return Ok(Texture(native=ctypes.addressof(view), backing=(view, plane), shape=plane.shape, copied=lambda: plane))

            return cls(upload=placed, create=lambda shape: placed(numpy.empty(shape, numpy.float32)))

        return named(records.listing.interface.records, "texture_memory", "listing").map(held)

    def picture(self, key: object, read: Callable[[], Outcome[Pixels]], /) -> Outcome[Texture]:
        """Finds the texture of an image, read and uploaded where nothing alive holds one under `key`."""
        held = self.pictures.get(key)
        return read().bind(self.uploaded).map(lambda made: self.pictures.setdefault(key, made)) if held is None else Ok(held)

    def held(self, owner: object, planes: Mapping[str, Pixels], /) -> Outcome[Mapping[str, Texture]]:
        """Uploads the planes of a value once, for as long as that value lives."""
        known = self.domains.get(owner)
        return keyed((name, self.uploaded(plane)) for name, plane in planes.items()).map(lambda made: self.domains.setdefault(owner, made)) if known is None else Ok(known)

    def uploaded(self, values: NDArray[numpy.generic], /) -> Outcome[Texture]:
        """Uploads a plane, integers as 32 bits unsigned and all else as single floats, the array itself where it is one without gaps."""
        rows, columns = values.shape[:2]
        kind = numpy.uint32 if numpy.issubdtype(values.dtype, numpy.integer) else numpy.float32
        return self.upload(numpy.ascontiguousarray(values, kind).reshape(rows, columns, -1))


# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def _queue() -> Outcome[Queue]:
    return Queue.open()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
