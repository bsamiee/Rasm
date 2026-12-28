"""The Metal queue libraries compute on together, with textures and buffers from and to NumPy."""

from collections.abc import Callable, Iterator, Mapping
from contextlib import AbstractContextManager
import ctypes
from importlib import import_module
from itertools import count
from types import ModuleType
from typing import Final, Protocol, Self

from expression import Error, Ok, option
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.bindings.errors import NativeFailure
from rasm.records.faults import Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

_VERSIONS: Final = count(1)

# --- [TYPES] ----------------------------------------------------------------------------

type Scalar = numpy.float32 | numpy.float16 | numpy.uint32 | numpy.uint8
type Pixels = NDArray[Scalar]


class _Object(Protocol):
    """Value of the Objective-C runtime, whose methods PyObjC answers by their selectors."""

    def __getattr__(self, selector: str, /) -> "Callable[..., _Object]": ...
    def __index__(self) -> int: ...
    def __iter__(self) -> "Iterator[_Object]": ...


class Texture(msgspec.Struct, frozen=True, kw_only=True, eq=False, weakref=True):
    """Pixels on the GPU, for as long as this lives.

    `shape` is rows, columns and lanes, with slices first where the texture is a volume. `version` tells pixels nothing writes again from those a library may, which it states as 0.
    """

    native: int
    backing: object
    shape: tuple[int, ...]
    version: int = 0
    copied: Callable[[], Pixels]

    def read(self) -> Pixels:
        """Copies the pixels out as rows, columns and lanes in the texture's own number type, slices first where it has depth."""
        return self.copied()


class Volume(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Texture in three dimensions, with the native record that places it and states what it holds."""

    texture: Texture
    native: ctypes.Structure

    def read(self) -> NDArray[numpy.float32]:
        """Copies the quantity out in the unit its record states.

        Returns:
            Slices, rows and columns, with lanes last where it has more than one. A quantity carried by another, as color is by smoke, is 0 where nothing carries it.
        """
        record = self.native
        stored = self.texture.read().astype(numpy.float32, copy=False)
        held = stored[..., record.first : record.first + (record.lanes or stored.shape[-1])]
        weight = stored[..., record.weight - 1, None] if record.weight else None
        carried = held if weight is None else numpy.divide(held, weight, out=numpy.zeros_like(held), where=weight > 0)
        values = carried * record.scale + record.offset if record.scale or record.offset else carried
        return values[..., 0] if held.shape[-1] == 1 else values

    def numbered(self, slot: int, /) -> Self:
        """Returns the volume under the number a drawn record names it by, counted from 1."""
        record = type(self.native).from_buffer_copy(self.native)
        record.picture.slot = slot
        return msgspec.structs.replace(self, native=record)


class Queue(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Command queue every library opens on, whose order they share, so what one writes the next reads with no copy between."""

    metal: ModuleType
    objc: ModuleType
    device: _Object
    commands: _Object
    copies: _Object
    formats: Mapping[int, tuple[type[Scalar], int]]

    @classmethod
    def open(cls) -> Outcome[Self]:
        """Opens a queue on the GPU of this Mac."""
        try:
            metal, objc = import_module("Metal"), import_module("objc")
        except ImportError as error:
            return Error(Fault.of(Reason.UNMET, "this Python", error, member="rasm-bindings[metal]"))
        device = metal.MTLCreateSystemDefaultDevice()
        commands = None if device is None else device.newMTL4CommandQueue()
        if commands is None:
            return Error(Fault.of(Reason.ABSENT, "this machine", member="Metal 4 device"))
        formats: dict[int, tuple[type[Scalar], int]] = {
            metal.MTLPixelFormatR8Unorm: (numpy.uint8, 1),
            metal.MTLPixelFormatRGBA8Unorm: (numpy.uint8, 4),
            metal.MTLPixelFormatR16Float: (numpy.float16, 1),
            metal.MTLPixelFormatRG16Float: (numpy.float16, 2),
            metal.MTLPixelFormatRGBA16Float: (numpy.float16, 4),
            metal.MTLPixelFormatR32Float: (numpy.float32, 1),
            metal.MTLPixelFormatRG32Float: (numpy.float32, 2),
            metal.MTLPixelFormatRGBA32Float: (numpy.float32, 4),
            metal.MTLPixelFormatR32Uint: (numpy.uint32, 1),
            metal.MTLPixelFormatRG32Uint: (numpy.uint32, 2),
            metal.MTLPixelFormatRGBA32Uint: (numpy.uint32, 4),
        }
        return Ok(cls(metal=metal, objc=objc, device=device, commands=commands, copies=device.newCommandQueue(), formats=formats))

    @property
    def native(self) -> int:
        """Address of the queue, which a library opens on."""
        address: int = self.objc.pyobjc_id(self.commands)
        return address

    @property
    def name(self) -> str:
        """Name of the GPU."""
        return str(self.device.name())

    # --- [CALLS]

    def pool(self) -> AbstractContextManager[object]:
        """Drains what the calls inside leave to the Objective-C runtime."""
        drained: AbstractContextManager[object] = self.objc.autorelease_pool()
        return drained

    def failure(self, operation: str, status: str, error: object, /) -> NativeFailure:
        """Reads and releases the `NSError` a call left, its domain naming what opens the keys of its details."""
        if not isinstance(error, ctypes.c_void_p) or error.value is None:
            return NativeFailure(operation=operation, status=status, message=f"It answered {status.replace('_', ' ')}")
        held = self._adopted(error.value)
        opening = str(held.domain()).removesuffix("Status")
        info = held.userInfo()
        details = {str(key).removeprefix(opening).casefold(): str(info.objectForKey_(key)) for key in info if str(key).startswith(opening)}

        def number[N: (int, float)](kind: type[N], name: str, /) -> N | None:
            return kind(details[name]) if name in details else None

        return NativeFailure(
            operation=operation,
            status=status,
            message=str(held.localizedDescription()),
            step=number(int, "operation"),
            role=number(int, "role"),
            control=details.get("control"),
            row=number(int, "row"),
            value=number(float, "value"),
            least=number(float, "least"),
            most=number(float, "most"),
        )

    # --- [RESOURCES]

    def upload(self, values: "NDArray[numpy.generic]", /) -> Outcome[Texture]:
        """Copies pixels into a texture, whose number type and lanes are the array's.

        Args:
            values: Rows and columns with or without lanes, or slices, rows, columns and lanes for a volume. A missing fourth lane is 1, as for a picture without transparency.

        Returns:
            Texture, or an `OUTSIDE` fault for numbers or lanes no texture holds.
        """
        lanes = values[..., None] if values.ndim == 2 else values
        whole = numpy.concatenate((lanes, numpy.ones_like(lanes[..., :1])), axis=-1) if lanes.shape[-1] == 3 else lanes
        plane = numpy.ascontiguousarray(whole)

        def filled(texture: _Object, scalar: type[Scalar], /) -> Texture:
            *_, columns, _ = plane.shape
            region, row = self._region(plane.shape), columns * plane.itemsize * plane.shape[-1]
            image = row * plane.shape[1] if plane.ndim == 4 else 0
            with self.pool():
                texture.replaceRegion_mipmapLevel_slice_withBytes_bytesPerRow_bytesPerImage_(region, 0, 0, plane, row, image)
            return self._texture(texture, texture, scalar, plane.shape, next(_VERSIONS))

        return self._allocated(plane.shape, plane.dtype).map(lambda made: filled(*made))

    def create(self, shape: tuple[int, ...], scalar: "numpy.typing.DTypeLike" = numpy.float16, /) -> Outcome[Texture]:
        """Makes an empty texture of rows, columns and lanes, slices first for a volume, for a library to fill again and again."""
        return self._allocated(shape, numpy.dtype(scalar)).map(lambda made: self._texture(made[0], made[0], made[1], shape, 0))

    def texture(self, address: int, /, *, keeper: object | None = None) -> Outcome[Texture]:
        """Reads what a library wrote at an address.

        Args:
            address: Texture a library handed over.
            keeper: Object that owns the texture, held while the result lives. Without one the caller owns it, and it is released with the result.

        Returns:
            Texture, or an `OUTSIDE` fault for a format of packed bits.
        """
        held = self._adopted(address) if keeper is None else self._borrowed(address)
        code, deep = int(held.pixelFormat()), int(held.textureType()) == self.metal.MTLTextureType3D
        found = self.formats.get(code)
        if found is None:
            return Error(Fault.of(Reason.OUTSIDE, "texture", code, member="a pixel format of whole lanes"))
        scalar, lanes = found
        plane = (int(held.height()), int(held.width()), lanes)
        return Ok(self._texture(held, (held, keeper), scalar, (int(held.depth()), *plane) if deep else plane, 0))

    # --- [STEPS]

    def _borrowed(self, address: int, /) -> _Object:
        held: _Object = self.objc.objc_object(c_void_p=address)
        return held

    def _adopted(self, address: int, /) -> _Object:
        """Takes over an object a library retained for its caller."""
        held = self._borrowed(address)
        held.release()
        return held

    def _region(self, shape: tuple[int, ...], /) -> object:
        *slices, rows, columns, _ = shape
        return self.metal.MTLRegionMake3D(0, 0, 0, columns, rows, slices[0] if slices else 1)

    def _allocated(self, shape: tuple[int, ...], scalar: "numpy.dtype[numpy.generic[object]]", /) -> Outcome[tuple[_Object, type[Scalar]]]:
        *slices, rows, columns, lanes = shape
        found = next(((code, kind) for code, (kind, held) in self.formats.items() if held == lanes and numpy.dtype(kind) == scalar), None)
        if found is None:
            return Error(Fault.of(Reason.OUTSIDE, "texture", f"{lanes} lanes of {scalar}", member="1, 2 or 4 lanes of float16, float32 or uint32, and 1 or 4 of uint8"))
        code, kind = found
        with self.pool():
            descriptor = self.metal.MTLTextureDescriptor.alloc().init()
            descriptor.setTextureType_(self.metal.MTLTextureType3D if slices else self.metal.MTLTextureType2D)
            descriptor.setPixelFormat_(code)
            descriptor.setWidth_(columns)
            descriptor.setHeight_(rows)
            descriptor.setDepth_(slices[0] if slices else 1)
            descriptor.setStorageMode_(self.metal.MTLStorageModeShared)
            descriptor.setUsage_(self.metal.MTLTextureUsageShaderRead | self.metal.MTLTextureUsageShaderWrite | (0 if slices else self.metal.MTLTextureUsageRenderTarget))
            texture = self.device.newTextureWithDescriptor_(descriptor)
        return option.of_optional(texture).map(lambda texture: (texture, kind)).to_result_with(lambda: Fault.of(Reason.FAILED, "texture", f"The device has no room for {shape}"))

    def _texture(self, texture: _Object, backing: object, scalar: type[Scalar], shape: tuple[int, ...], version: int, /) -> Texture:
        *slices, rows, columns, lanes = shape
        row = columns * lanes * numpy.dtype(scalar).itemsize
        image, depth = row * rows, slices[0] if slices else 1
        origin, extent = self.metal.MTLOriginMake(0, 0, 0), self.metal.MTLSizeMake(columns, rows, depth)

        def encoded(encoder: _Object, target: _Object, /) -> None:
            encoder.copyFromTexture_sourceSlice_sourceLevel_sourceOrigin_sourceSize_toBuffer_destinationOffset_destinationBytesPerRow_destinationBytesPerImage_(
                texture, 0, 0, origin, extent, target, 0, row, image
            )

        def copied() -> Pixels:
            return numpy.frombuffer(self._copied(image * depth, encoded), scalar).reshape(shape)

        return Texture(native=self.objc.pyobjc_id(texture), backing=backing, shape=shape, version=version, copied=copied)

    def _copied(self, size: int, encode: Callable[[_Object, _Object], object], /) -> bytes:
        """Copies GPU memory a library keeps to itself into bytes, on a queue of its own as every library has finished when its call returns."""
        with self.pool():
            target = self.device.newBufferWithLength_options_(size, self.metal.MTLResourceStorageModeShared)
            commands = self.copies.commandBuffer()
            encoder = commands.blitCommandEncoder()
            encode(encoder, target)
            encoder.endEncoding()
            commands.commit()
            commands.waitUntilCompleted()
            return bytes(target.contents().as_buffer(size))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Pixels", "Queue", "Texture", "Volume"]
