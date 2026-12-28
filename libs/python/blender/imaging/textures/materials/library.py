"""The native material library of this machine, opened with its listing and the device it forms materials on."""

from collections.abc import Buffer, Iterable
from contextlib import nullcontext
import ctypes
from pathlib import Path
from typing import Self

import msgspec

from rasm.bindings import listing as declarations
from rasm.bindings.errors import NativeFailure
from rasm.bindings.library import Handle, library_file, NativeLibrary
from rasm.bindings.metal import Queue
from rasm.bindings.values import Records
from rasm.records.faults import Outcome
from rasm.textures.materials.devices import Device
from rasm.textures.materials.listing import Listing, SHIPPED

# --- [TYPES] ----------------------------------------------------------------------------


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
    def open(cls, library: Path | None = None, shaders: Iterable[Path] = (), /, *, archives: Path | None = None, queue: Queue | None = None) -> Outcome[Self]:
        """Opens the library this package holds for the machine, or another.

        Shaders are those beside the library under its name, or others given in their place, each with its
        listing beside it. They run on `queue`, which other libraries can share, their compiled pipelines
        kept in the folder `archives` between launches. A library without shaders forms materials on the
        processor. A machine that can form none still opens designs, and compiling one answers why.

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
                address, stored = device.map(lambda held: held.queue).default_value(None), None if archives is None else bytes(archives)
                made = native.create("library_open", path, int(listing.interface.digest, 16), address, files, len(sources), stored)
                return made.map(lambda handle: cls(listing=listing, native=native, device=device, handle=handle))

            pool = device.map(lambda held: held.pool).default_value(nullcontext)
            return NativeLibrary.load(path, records, failure, files=sources, pool=pool).bind(opened)

        return Listing.read(file.with_suffix(".json") for file in stated or (beside,)).bind(loaded)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["MaterialLibrary"]
