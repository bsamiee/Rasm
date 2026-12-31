"""The native material library of this machine, opened with its listing, and the pixels it forms on a Metal queue or in the memory of the processor."""

from collections.abc import Callable, Iterable, Mapping
import ctypes
from dataclasses import dataclass, field
from functools import cache
from pathlib import Path
import sys
from typing import override, Self
from weakref import WeakKeyDictionary, WeakValueDictionary

from expression import Ok
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.bindings.library import NativeLibrary
import rasm.bindings.listing
from rasm.bindings.metal import Pixels, Queue, Texture
from rasm.bindings.values import Records
from rasm.records.faults import keyed, Outcome
from rasm.textures.materials.listing import Listing, Plane, SHIPPED

# --- [TYPES] ----------------------------------------------------------------------------


class LampResponse(msgspec.Struct, frozen=True, eq=False):
    """Native operation that computes fluorescence gains and a spectral color matrix for a lamp."""

    function: Callable[[float, int, object, object, object], None]

    def __call__(self, temperature: float, bodies: Plane, /) -> tuple[Plane, Plane]:
        """Computes gains for rows of RGB, yield, center and width, and the 7 by 3 spectral matrix at `temperature` in kelvin."""
        packed = numpy.ascontiguousarray(bodies, numpy.float32).reshape(-1, 6)
        gains, colors = numpy.empty((len(packed), 3), numpy.float32), numpy.empty((7, 3), numpy.float32)
        self.function(temperature, len(packed), *(plane.ctypes.data_as(ctypes.POINTER(ctypes.c_float)) for plane in (packed, gains, colors)))
        return gains.reshape((*bodies.shape[:-1], 3)), colors


class _Memory(msgspec.Struct, frozen=True, eq=False):
    """Memory of this process, whose arrays a library without shaders reads and writes in place."""

    records: Records

    def upload(self, values: Pixels, /) -> Outcome[Texture]:
        rows, columns, lanes = values.shape
        record = self.records.record("shading_texture_memory", {"first": values.ctypes.data, "width": columns, "height": rows, "lanes": lanes, "scalar": values.dtype.name})
        return record.map(lambda view: Texture(native=ctypes.addressof(view), backing=(view, values), shape=values.shape, read=lambda: values))

    def create(self, shape: tuple[int, ...], scalar: "numpy.typing.DTypeLike", /) -> Outcome[Texture]:
        return self.upload(numpy.empty(shape, scalar))


@dataclass(frozen=True, slots=True, kw_only=True, eq=False)
class MaterialLibrary:
    """An opened material library, which reads, edits and writes designs on any machine.

    `device` holds the pixels materials are formed in, or says why this machine forms none. Threads can form
    and read different surfaces of one library at a time.
    """

    listing: Listing
    native: NativeLibrary[Queue | None]
    device: Outcome[Queue | _Memory]
    _pictures: "WeakValueDictionary[object, Texture]" = field(default_factory=WeakValueDictionary, init=False, repr=False)
    _domains: "WeakKeyDictionary[object, Mapping[str, Texture]]" = field(default_factory=WeakKeyDictionary, init=False, repr=False)

    @classmethod
    def open(cls, queue: Queue | None = None, /, *, path: Path = SHIPPED, shaders: Iterable[Path] = (), archives: Path | None = None, kept: int = 0) -> Outcome[Self]:
        """Opens the library of this package, or that of another path, as `NativeLibrary.open` does.

        A library with shaders forms materials on the GPU, one without on the processor. A machine that can form
        none still opens designs, and compiling one answers why.

        Args:
            queue: Queue it shares, by default the one the process keeps, so everything on it holds one order and one share of the GPU.
            path: Folder and name its files share.
            shaders: Compiled shaders in place of those beside it, each with its listing beside it, as those with stages of one's own.
            archives: Folder of its own for compiled pipelines, which makes the next start quick.
            kept: Bytes of prepared resources and scratch memory held between calls.

        Returns:
            Library, or a fault for a missing or unreadable file or a listing of another build.
        """
        path = rasm.bindings.listing.installed(path.with_suffix(".json")).with_suffix("") if path == SHIPPED else path
        beside = path.with_name(f"{path.name}.metallib")
        sources = tuple(shaders) or (beside,) * beside.is_file()

        def loaded(listing: Listing, /) -> Outcome[Self]:
            cases = {**listing.interface.cases, "material_property": {name: channel.property for name, channel in listing.channels.items()}}
            records = Records(listing=rasm.bindings.listing.Listing(interface=msgspec.structs.replace(listing.interface, cases=cases)))
            device: Outcome[Queue | _Memory]
            if sources and sys.platform == "darwin":
                shared = Queue.shared() if queue is None else Ok(queue)
                device = shared
                queue_used = shared.default_value(None)
            else:
                device = Ok(_Memory(records))
                queue_used = None
            native = _Library.open(queue_used, path=path, records=records, shaders=sources, archives=archives, kept=kept)
            return native.map(lambda native: cls(listing=listing, native=native, device=device))

        return Listing.read(file.with_suffix(".json") for file in sources or (beside,)).bind(loaded)

    @property
    def lamp_response(self) -> LampResponse:
        """Spectral response of this library's materials."""
        return LampResponse(self.native.functions["material_lamp_response"])

    def uploaded(self, values: "NDArray[numpy.generic[object]]", /) -> Outcome[Texture]:
        """Uploads a plane, integers as 32 bits unsigned and all else as single floats, the array itself where the processor reads one without gaps."""
        rows, columns = values.shape[:2]
        kind = numpy.uint32 if numpy.issubdtype(values.dtype, numpy.integer) else numpy.float32
        plane = numpy.ascontiguousarray(values, kind).reshape(rows, columns, -1)
        return self.device.bind(lambda device: device.upload(plane))

    def create(self, shape: tuple[int, int, int], /) -> Outcome[Texture]:
        """Makes an empty texture of rows, columns and lanes of single floats, which can hold a lane more."""
        return self.device.bind(lambda device: device.create(shape, numpy.float32))

    def picture(self, key: object, read: Callable[[], Outcome[Pixels]], /) -> Outcome[Texture]:
        """Finds the texture of an image, read and uploaded where nothing alive holds one under `key`."""
        held = self._pictures.get(key)
        return read().bind(self.uploaded).map(lambda made: self._pictures.setdefault(key, made)) if held is None else Ok(held)

    def held(self, owner: object, planes: Mapping[str, Pixels], /) -> Outcome[Mapping[str, Texture]]:
        """Uploads the planes of a value once, for as long as that value lives."""
        known = self._domains.get(owner)
        return keyed((name, self.uploaded(plane)) for name, plane in planes.items()).map(lambda made: self._domains.setdefault(owner, made)) if known is None else Ok(known)

    def folded(self, planes: Mapping[str, Plane], taken: tuple[float, float, float, float], names: Iterable[str], /, *, joined: bool) -> dict[str, Plane]:
        """Takes the light of layers that pictures leave out into the color, the highlight and the slope of a surface, and returns the properties `names` asks for.

        `taken` multiplies the weights of the coat, the subsurface, the transmission and the fluorescence, 1 for a layer left out and 0 for one
        with a picture of its own, and `joined` takes the haze in too. Every property of the texels is in memory meanwhile.

        Returns:
            Planes by name, the layers left out still among them where asked for.
        """
        channels, structure = self.listing.channels, self.native.records.structure
        texel, extent = structure("material_texel"), numpy.broadcast_shapes((1, 1), *(plane.shape[:2] for plane in planes.values()))
        texels = numpy.empty((*extent, ctypes.sizeof(texel) // ctypes.sizeof(ctypes.c_float)), numpy.float32)
        lanes = {name: texels[..., channel.property : channel.property + channel.lanes] for name, channel in channels.items()}
        for name, plane in {**{name: numpy.array(channel.unformed) for name, channel in self.listing.stored.items()}, **planes}.items():
            lanes[name][...] = plane
        self.native.functions["material_layers_fold"](texels.ctypes.data_as(ctypes.POINTER(texel)), extent[0] * extent[1], structure("packed_float4")(*taken), joined)
        return {name: lanes[name] for name in names}


class _Library(NativeLibrary[Queue | None], frozen=True, kw_only=True, eq=False, dict=True):
    """The functions of the library that owns the design and its errors."""

    @override
    def failure(self, error: object, /) -> Mapping[str, object]:
        """Reads and releases the error of an edit, a design or a call that forms it, which owns its texts."""
        try:
            held = self.read("material_error_read", error)
            cases = self.records.listing.interface.cases["material_refusal"]
            refusal = next((name for name, code in cases.items() if code == held.refusal and name != "none"), None)
            return {
                "message": held.message.decode(),
                "control": held.place.decode() or None,
                "row": held.row - 1 if held.row else None,
                "refusal": refusal,
                "value": held.value if refusal in {"outside", "approved"} else None,
                **({"least": held.least, "most": held.most} if refusal == "outside" else {}),
            }
        finally:
            self.functions["material_error_destroy"](error)


# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def packaged_library() -> Outcome[MaterialLibrary]:
    """Opens the library of this package once, for what is read back from files."""
    return MaterialLibrary.open()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LampResponse", "MaterialLibrary"]
