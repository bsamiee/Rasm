"""The native material library of this machine, opened with its listing, and the pixels it forms on a Metal queue or in the memory of the processor."""

from collections.abc import Buffer, Callable, Iterable, Mapping
from contextlib import AbstractContextManager, nullcontext
import ctypes
from functools import cache
from pathlib import Path
from typing import Self
from weakref import WeakKeyDictionary, WeakValueDictionary

from expression import Ok
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.bindings import listing as declarations
from rasm.bindings.errors import NativeFailure
from rasm.bindings.library import Handle, library_file, NativeLibrary
from rasm.bindings.listing import named, Record
from rasm.bindings.metal import Pixels, Queue, Texture
from rasm.bindings.values import Records
from rasm.records.faults import keyed, Outcome
from rasm.textures.materials.listing import Listing, SHIPPED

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


class MaterialLibrary(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """An opened material library.

    Designs are read, edited and written without a `device`. Threads can form and read different surfaces
    of one library at a time.
    """

    listing: Listing
    native: NativeLibrary
    device: Outcome[Device]
    handle: Handle

    @classmethod
    def open(cls, library: Path | None = None, shaders: Iterable[Path] = (), /, *, archives: Path | None = None, kept: int = 0, queue: Queue | None = None) -> Outcome[Self]:
        """Opens the library this package holds for the machine, or another.

        Shaders are those beside the library under its name, or others given in their place, each with its
        listing beside it. They run on `queue`, which other libraries can share, their compiled pipelines
        kept in the folder `archives` between launches and up to `kept` bytes of what one call prepares
        for the next. A library without shaders forms materials on the processor. A machine that can form
        none still opens designs, and compiling one answers why.

        Returns:
            Library, or a fault for a missing or unreadable file or a listing of another build.
        """
        path = library or library_file(SHIPPED.parent, SHIPPED.stem)
        beside = path.with_name(f"{path.stem.removeprefix('lib')}.metallib")
        stated = tuple(shaders)
        sources = stated or (beside,) * beside.is_file()

        def loaded(listing: Listing, /) -> Outcome[Self]:
            records = Records(listing=declarations.Listing(interface=listing.interface), resolved={"material_property": lambda name: listing.channel(name).map(lambda channel: channel.property)})
            device = Device.metal(queue) if sources else Device.processor(records)
            refusals = listing.interface.cases.get("material_refusal", {})

            def failure(operation: str, status: str, error: object, /) -> NativeFailure:
                told = ctypes.POINTER(records.types.structure("material_error")).from_buffer_copy(error) if isinstance(error, Buffer) else None
                if not told:
                    return NativeFailure(operation=operation, status=status, message=f"It answered {status.replace('_', ' ')}")
                held = told.contents
                limits = (held.least, held.most) if held.refusal == refusals.get("outside") else (None, None)
                read = "invalid" if held.refusal else {"stalled": "timed_out"}.get(status, status)
                return NativeFailure(operation=operation, status=read, message=held.message.decode(), control=held.place.decode() or None, least=limits[0], most=limits[1])

            def opened(native: NativeLibrary, /) -> Outcome[Self]:
                source = records.types.structure("material_shaders")
                files = (source * len(sources))(*(source(path=bytes(file)) for file in sources))
                address = device.map(lambda held: held.queue).default_value(None)
                opening = records.record("scheduling_opening", {"kept": kept, **({} if archives is None else {"archives": str(archives)})})
                made = opening.bind(lambda opening: native.create("library_open", path, int(listing.interface.digest, 16), address, files, len(sources), opening))
                return made.map(lambda handle: cls(listing=listing, native=native, device=device, handle=handle))

            pool = device.map(lambda held: held.pool).default_value(nullcontext)
            return NativeLibrary.load(path, records, failure, files=sources, pool=pool).bind(opened)

        return Listing.read(file.with_suffix(".json") for file in stated or (beside,)).bind(loaded)


# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def _queue() -> Outcome[Queue]:
    return Queue.open()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["MaterialLibrary"]
