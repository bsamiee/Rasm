"""The native material library, with the textures and records its operations take."""

from collections.abc import Callable, Iterable, Mapping
import ctypes
from importlib import import_module
from pathlib import Path
from typing import Self

from expression import Error
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.records.faults import Fault, Outcome, Reason
from rasm.textures.materials.interface import Field, Native
from rasm.textures.materials.listing import found, Listing, Plane, SHIPPED

# --- [TYPES] ----------------------------------------------------------------------------


class Texture(msgspec.Struct, frozen=True, eq=False):
    """Pixels the device and the host share, for as long as this lives."""

    address: int
    read: Callable[[], Plane]
    write: Callable[[NDArray[numpy.float32 | numpy.uint32]], None]


class MaterialLibrary(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """An opened shader library, its pipelines compiled on first use.

    `texture` allocates pixels of rows and columns by scalar kind and lanes, three lanes taking the storage of four.
    """

    listing: Listing
    native: Native
    texture: Callable[[tuple[int, int], str, int], Texture]
    handle: "ctypes._Pointer[ctypes.Structure]"

    @classmethod
    def open(cls, library: Path | None = None, shaders: Iterable[Path] = (), /, *, archives: Path | None = None) -> Outcome[Self]:
        """Opens the native library and shaders this package holds, or others with their listings beside them, keeping compiled pipelines in the folder `archives` between launches.

        Returns:
            Library, or a fault for an unreadable file, shaders built from another interface or a host they refuse.
        """
        native_path, paths = library or SHIPPED.with_name(f"lib{SHIPPED.stem}.dylib"), tuple(shaders) or (SHIPPED,)

        def loaded(listing: Listing, /) -> Outcome[Self]:
            try:
                metal, objc = import_module("Metal"), import_module("objc")
            except ImportError as error:
                return Error(Fault.of(Reason.UNREADABLE, native_path, error))
            device = metal.MTLCreateSystemDefaultDevice()
            if device is None:
                return Error(Fault.of(Reason.ABSENT, "host", member="Metal device"))

            pixels = {
                ("f", 1): metal.MTLPixelFormatR32Float,
                ("f", 2): metal.MTLPixelFormatRG32Float,
                ("f", 3): metal.MTLPixelFormatRGBA32Float,
                ("f", 4): metal.MTLPixelFormatRGBA32Float,
                ("u", 1): metal.MTLPixelFormatR32Uint,
            }

            def shared(shape: tuple[int, int], scalar: str, lanes: int, /) -> Texture:
                rows, columns = shape
                whole = metal.MTLRegionMake2D(0, 0, columns, rows)
                with objc.autorelease_pool():
                    descriptor = metal.MTLTextureDescriptor.texture2DDescriptorWithPixelFormat_width_height_mipmapped_(pixels[scalar, lanes], columns, rows, objc.NO)
                    descriptor.setStorageMode_(metal.MTLStorageModeShared)
                    descriptor.setUsage_(metal.MTLTextureUsageShaderRead | metal.MTLTextureUsageShaderWrite)
                    texture = device.newTextureWithDescriptor_(descriptor)

                def read() -> Plane:
                    values = numpy.empty((rows, columns, 4 if lanes == 3 else lanes), numpy.float32)
                    with objc.autorelease_pool():
                        texture.getBytes_bytesPerRow_fromRegion_mipmapLevel_(values, values.strides[0], whole, 0)
                    return numpy.ascontiguousarray(values[..., :lanes])

                def write(values: NDArray[numpy.float32 | numpy.uint32], /) -> None:
                    with objc.autorelease_pool():
                        texture.replaceRegion_mipmapLevel_withBytes_bytesPerRow_(whole, 0, values, values.strides[0])

                return Texture(objc.pyobjc_id(texture), read, write)

            def opened(native: Native, /) -> Outcome[Self]:
                source = native.structure("material_shaders")
                sources = (source * len(paths))(*(source(path=bytes(path)) for path in paths))
                stored = None if archives is None else bytes(archives)
                made = native.made("material_library", "library_open", native_path, int(listing.interface.digest, 16), objc.pyobjc_id(device), sources, len(paths), stored)
                return made.map(lambda handle: cls(listing=listing, native=native, texture=shared, handle=handle))

            return Native.load(native_path, listing.interface, objc.autorelease_pool).bind(opened)

        return Listing.read(path.with_suffix(".json") for path in paths).bind(loaded)

    def uploaded(self, values: "NDArray[numpy.generic[object]]", /) -> Texture:
        """Returns a texture of a plane, integers as 32 bits unsigned, all else as single floats, and a missing fourth lane as 1."""
        rows, columns = values.shape[:2]
        lanes = values.size // (rows * columns)
        whole = numpy.pad(values, ((0, 0), (0, 0), (0, 1)), constant_values=1) if lanes == 3 else values
        source = numpy.ascontiguousarray(whole, numpy.uint32 if numpy.issubdtype(values.dtype, numpy.integer) else numpy.float32)
        texture = self.texture((rows, columns), source.dtype.kind, lanes)
        texture.write(source)
        return texture

    def bound(self, values: Mapping[str, object], /) -> Mapping[str, object]:
        """Returns the members of a record with a texture in place of each plane, which its caller holds while the record is in use."""

        def held(value: object, /) -> object:
            match value:
                case numpy.ndarray():
                    return self.uploaded(value)
                case Mapping():
                    return self.bound({str(name): member for name, member in value.items()})
                case _:
                    return value

        return {name: held(value) for name, value in values.items()}

    def record(self, kind: str, values: Mapping[str, object], /) -> ctypes.Structure:
        """Builds a native record by member, which keeps the records its pointers reach. Text names a case or a property."""
        interface = self.listing.interface
        members = interface.records[kind].members

        def stored(member: Field, value: object, /) -> object:
            match value:
                case Texture(address=address):
                    return address
                case Mapping():
                    record = self.record(member.type, {str(name): held for name, held in value.items()})
                    return ctypes.pointer(record) if member.pointer else record
                case str() if member.type == "material_property":
                    return found(self.listing.channels, value, "listing").property
                case str():
                    return found(interface.cases[member.type], value, member.type)
                case tuple() if (member.pointer or member.count > 1) and member.type in interface.records:
                    records = (self.record(member.type, {str(name): held for name, held in item.items()}) for item in value if isinstance(item, Mapping))
                    return (self.native.structure(member.type) * (len(value) if member.pointer else member.count))(*records)
                case _:
                    return value

        return self.native.structure(kind)(**{name: stored(found(members, name, kind), value) for name, value in values.items()})


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["MaterialLibrary"]
