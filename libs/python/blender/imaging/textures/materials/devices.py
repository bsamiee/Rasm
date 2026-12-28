"""Pixels a native library forms materials in, on a Metal device or in the memory of the processor."""

from collections.abc import Callable
from contextlib import AbstractContextManager, nullcontext
import ctypes
from importlib import import_module
from typing import Self

from expression import Error, Ok
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.records.faults import Fault, Outcome, Reason
from rasm.textures.materials.interface import Native, Record
from rasm.textures.materials.listing import named, Plane

# --- [TYPES] ----------------------------------------------------------------------------


class Texture(msgspec.Struct, frozen=True, eq=False, weakref=True):
    """Pixels a library reads or writes at `address`, which `backing` keeps for as long as this lives."""

    address: int
    backing: object
    read: Callable[[], Plane]


class Device(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Where a library forms materials.

    - `handle`: Device its operations take, `None` for the processor
    - `uploaded`: Texture of a plane of rows, columns and lanes, integers as 32 bits unsigned and all else as single floats
    - `made`: Empty texture of rows and columns by lanes of single floats
    - `pool`: Drains what a call leaves to the host's object runtime
    """

    handle: int | None = None
    uploaded: Callable[["NDArray[numpy.generic[object]]"], Texture]
    made: Callable[[tuple[int, int], int], Texture]
    pool: Callable[[], AbstractContextManager[object]] = nullcontext

    @classmethod
    def metal(cls) -> Outcome[Self]:
        """Takes the Metal device of this Mac, whose textures host and device share."""
        try:
            metal, objc = import_module("Metal"), import_module("objc")
        except ImportError as error:
            return Error(Fault.of(Reason.UNMET, "this Python", error, member="rasm-textures[bake]"))
        device = metal.MTLCreateSystemDefaultDevice()
        if device is None:
            return Error(Fault.of(Reason.ABSENT, "this machine", member="Metal device"))
        formats = {
            ("f", 1): metal.MTLPixelFormatR32Float,
            ("f", 2): metal.MTLPixelFormatRG32Float,
            ("f", 3): metal.MTLPixelFormatRGBA32Float,
            ("f", 4): metal.MTLPixelFormatRGBA32Float,
            ("u", 1): metal.MTLPixelFormatR32Uint,
        }

        def shared(shape: tuple[int, int], scalar: str, lanes: int, values: Plane | NDArray[numpy.uint32] | None = None, /) -> Texture:
            rows, columns = shape
            whole = metal.MTLRegionMake2D(0, 0, columns, rows)
            with objc.autorelease_pool():
                descriptor = metal.MTLTextureDescriptor.texture2DDescriptorWithPixelFormat_width_height_mipmapped_(formats[scalar, lanes], columns, rows, objc.NO)
                descriptor.setStorageMode_(metal.MTLStorageModeShared)
                descriptor.setUsage_(metal.MTLTextureUsageShaderRead | metal.MTLTextureUsageShaderWrite)
                texture = device.newTextureWithDescriptor_(descriptor)
                if values is not None:
                    texture.replaceRegion_mipmapLevel_withBytes_bytesPerRow_(whole, 0, values, values.strides[0])

            def read() -> Plane:
                pixels = numpy.empty((rows, columns, 4 if lanes == 3 else lanes), numpy.float32)
                with objc.autorelease_pool():
                    texture.getBytes_bytesPerRow_fromRegion_mipmapLevel_(pixels, pixels.strides[0], whole, 0)
                return numpy.ascontiguousarray(pixels[..., :lanes])

            return Texture(objc.pyobjc_id(texture), texture, read)

        def uploaded(values: "NDArray[numpy.generic[object]]", /) -> Texture:
            plane = _packed(values)
            rows, columns, lanes = plane.shape
            whole = numpy.concatenate((plane, numpy.ones((rows, columns, 1), numpy.float32)), axis=-1) if lanes == 3 else plane
            return shared((rows, columns), plane.dtype.kind, lanes, whole)

        return Ok(cls(handle=objc.pyobjc_id(device), uploaded=uploaded, made=lambda shape, lanes: shared(shape, "f", lanes), pool=objc.autorelease_pool))

    @classmethod
    def processor(cls, native: Native, /) -> Outcome[Self]:
        """Takes the memory of this process, where a library reads and writes arrays in place."""

        def held(record: Record, /) -> Self:
            pixels, scalars = native.structure("material_pixels"), native.interface.cases[record.members["scalar"].type]

            def placed(plane: "NDArray[numpy.float32 | numpy.uint32]", /) -> Texture:
                rows, columns, lanes = plane.shape
                view = pixels(first=plane.ctypes.data, row=plane.strides[0], slice=plane.nbytes, width=columns, height=rows, slices=1, lanes=lanes, scalar=scalars[plane.dtype.name])
                return Texture(ctypes.addressof(view), (view, plane), lambda: plane)

            return cls(uploaded=lambda values: placed(_packed(values)), made=lambda shape, lanes: placed(numpy.empty((*shape, lanes), numpy.float32)))

        return named(native.interface.records, "material_pixels", "listing").map(held)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _packed(values: "NDArray[numpy.generic[object]]", /) -> "NDArray[numpy.float32 | numpy.uint32]":
    """Returns a plane without gaps in its rows, the array itself where it is one."""
    rows, columns = values.shape[:2]
    return numpy.ascontiguousarray(values, numpy.uint32 if numpy.issubdtype(values.dtype, numpy.integer) else numpy.float32).reshape(rows, columns, -1)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
