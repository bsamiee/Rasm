"""The Metal queue libraries compute on together, with textures and buffers from and to NumPy."""

from collections.abc import Callable, Iterator, Mapping
from contextlib import AbstractContextManager
import ctypes
from functools import cache
from importlib import import_module
from itertools import count
import math
from queue import SimpleQueue
import sys
from types import ModuleType
from typing import Final, Protocol, Self

from expression import Error, Ok
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.bindings.errors import NativeReason
from rasm.records.faults import Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

_VERSIONS: Final = count(1)

# --- [TYPES] ----------------------------------------------------------------------------

type Scalar = numpy.float32 | numpy.float16 | numpy.uint32 | numpy.uint8
type Pixels = NDArray[Scalar]


class _Object(Protocol):
    """Value of the Objective-C runtime, whose methods PyObjC answers by their selectors."""

    def __getattr__(self, selector: str, /) -> "Callable[[*tuple[object, ...]], _Object]": ...
    def __index__(self) -> int: ...
    def __iter__(self) -> "Iterator[_Object]": ...
    def newCommandAllocator(self) -> "_Object | None": ...
    def newCommandBuffer(self) -> "_Object | None": ...
    def newBufferWithBytes_length_options_(self, data: object, length: int, options: int, /) -> "_Object | None": ...
    def newBufferWithLength_options_(self, length: int, options: int, /) -> "_Object | None": ...
    def newTextureWithDescriptor_(self, descriptor: "_Object", /) -> "_Object | None": ...
    def newResidencySetWithDescriptor_error_(self, descriptor: "_Object", error: None, /) -> "tuple[_Object | None, _Object | None]": ...
    def computeCommandEncoder(self) -> "_Object | None": ...
    def error(self) -> "_Object | None": ...
    def parentTexture(self) -> "_Object | None": ...
    def buffer(self) -> "_Object | None": ...
    def heap(self) -> "_Object | None": ...


class Texture(msgspec.Struct, frozen=True, kw_only=True, eq=False, weakref=True):
    """Pixels a library reads or fills, for as long as this lives.

    - `shape`: Rows, columns and lanes, with slices first where the texture is a volume or an array of pictures
    - `layered`: Whether its slices are such pictures, which a shader reads one by one
    - `version`: Tells pixels nothing writes again from those a library may, which it states as 0
    - `read`: Copies the pixels out in that shape and the texture's own number type
    """

    native: int
    backing: object
    shape: tuple[int, ...]
    layered: bool = False
    version: int = 0
    read: Callable[[], Pixels]


class Buffer(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Rows a library reads or wrote, for as long as this lives. `read` copies them out as an array."""

    native: int
    backing: object
    read: "Callable[[], NDArray[numpy.generic[object]]]"


class Volume(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Texture in three dimensions, with the native record that places it and states what it holds."""

    texture: Texture
    native: ctypes.Structure

    @property
    def origin(self) -> tuple[float, float, float]:
        """Origin of the volume in meters."""
        place = self.native.place.origin
        return float(place.x), float(place.y), float(place.z)

    @property
    def extent(self) -> tuple[float, float, float]:
        """Extent of the volume along each axis in meters."""
        size = self.native.extent
        return float(size.x), float(size.y), float(size.z)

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
    """Command queue every library opens on. They share its order, so what one writes the next reads with no copy between, and the memory it allows.

    `room` answers a library how many bytes it may allocate now, `None` leaving that to the library.
    """

    metal: ModuleType
    address_of: Callable[[_Object], int]
    object_at: Callable[[int], _Object]
    pool: Callable[[], AbstractContextManager[object]]
    device: _Object
    commands: _Object
    formats: Mapping[int, tuple[type[Scalar], int]]
    room: Callable[[int | None, int], int] | None

    @classmethod
    def open(cls, *, memory: int | None = None) -> Outcome[Self]:
        """Opens a queue on the GPU of this Mac.

        Args:
            memory: Bytes of the GPU this process may hold, what it made itself included. The libraries on the queue allocate nothing past it and count what each keeps between calls, which `kept` bounds as one opens. A texture made here is not held to it. Left out, it is what the device recommends.

        Returns:
            Queue, or a fault for a Python without PyObjC or a machine without Metal 4.
        """
        absent = Fault.of(Reason.ABSENT, "this machine", member="Metal 4 device")
        try:
            metal, objc = import_module("Metal"), import_module("objc")
        except ImportError as error:
            return Error(Fault.of(Reason.UNMET, "this Python", error, member="rasm-bindings[metal]") if sys.platform == "darwin" else absent)
        device = metal.MTLCreateSystemDefaultDevice()
        if device is None or not device.supportsFamily_(metal.MTLGPUFamilyMetal4) or (commands := device.newMTL4CommandQueue()) is None:
            return Error(absent)
        kinds: tuple[tuple[str, type[Scalar]], ...] = (("8Unorm", numpy.uint8), ("16Float", numpy.float16), ("32Float", numpy.float32), ("32Uint", numpy.uint32))
        formats = {getattr(metal, f"MTLPixelFormat{order}{name}"): (scalar, len(order)) for name, scalar in kinds for order in ("R", "RG", "RGBA")}

        room = None if memory is None else ctypes.CFUNCTYPE(ctypes.c_uint64, ctypes.c_void_p, ctypes.c_uint64)(lambda _context, _bytes: max(memory - int(device.currentAllocatedSize()), 0))
        return Ok(
            cls(
                metal=metal,
                address_of=objc.pyobjc_id,
                object_at=lambda address: objc.objc_object(c_void_p=address),
                pool=objc.autorelease_pool,
                device=device,
                commands=commands,
                formats=formats,
                room=room,
            )
        )

    @staticmethod
    @cache
    def shared() -> "Outcome[Queue]":
        """Answers the one queue this process keeps, for libraries whose caller has none of its own."""
        return Queue.open()

    @property
    def native(self) -> int:
        """Address of the queue, which a library opens on."""
        return self.address_of(self.commands)

    @property
    def name(self) -> str:
        """Name of the GPU."""
        return str(self.device.name())

    # --- [CALLS]

    def failure(self, error: object, /) -> Mapping[str, object]:
        """Reads and releases the `NSError` a call left, its domain naming what opens the keys of its details."""
        if not isinstance(error, ctypes.c_void_p) or error.value is None:
            return {}
        held = self._object(error.value)
        opening, info = str(held.domain()).removesuffix("Status"), held.userInfo()
        details = {str(key).removeprefix(opening).casefold(): str(info.objectForKey_(key)) for key in info if str(key).startswith(opening)}
        return {"message": str(held.localizedDescription()), **details}

    # --- [RESOURCES]

    def upload(self, values: "NDArray[numpy.generic[object]]", /, *, layered: bool = False) -> Outcome[Texture]:
        """Copies pixels into a texture, whose number type and lanes are the array's.

        Args:
            values: Rows and columns with or without lanes, or slices, rows, columns and lanes for a volume. A missing fourth lane is 1, as for a picture without transparency.
            layered: Whether the slices are an array of pictures in place of a volume.

        Returns:
            Texture, or an `OUTSIDE` fault for numbers or lanes no texture holds.
        """
        lanes = values[..., None] if values.ndim == 2 else values
        whole = numpy.pad(lanes, ((0, 0),) * (lanes.ndim - 1) + ((0, 1),), constant_values=1) if lanes.shape[-1] == 3 else lanes
        return self._made(whole.shape, whole.dtype, numpy.ascontiguousarray(whole), layered=layered)

    def upload_rows(self, values: "NDArray[numpy.generic[object]]", /) -> Outcome[Buffer]:
        """Copies an array of any kind into a buffer, a fault where memory ran out."""
        rows = numpy.ascontiguousarray(values)
        with self.pool():
            held = self.device.newBufferWithBytes_length_options_(rows, rows.nbytes, self.metal.MTLResourceStorageModeShared)
        if held is None:
            return Error(Fault.of(NativeReason.OUT_OF_MEMORY, f"buffer of {rows.nbytes} bytes"))
        return Ok(self._rows(self.address_of(held), held, held, rows.dtype))

    def create(self, shape: tuple[int, ...], scalar: "numpy.typing.DTypeLike" = numpy.float16, /) -> Outcome[Texture]:
        """Makes an empty texture of rows, columns and lanes, slices first for a volume, for a library to fill again and again. Three lanes get a fourth."""
        *sides, lanes = shape
        return self._made((*sides, 4 if lanes == 3 else lanes), numpy.dtype(scalar), None)

    def texture(self, address: int, /, *, keeper: object | None = None, pages: int | None = None) -> Outcome[Texture]:
        """Reads what a library wrote at an address.

        Args:
            address: Texture a library handed over.
            keeper: Object that owns the texture, held while the result lives. Without one the caller owns it, and it is released with the result.
            pages: Address of the placement heap backing a sparse texture.

        Returns:
            Texture, or an `OUTSIDE` fault for a format of packed bits.
        """
        held = self._object(address, keeper)
        return self._texture(held, (held, keeper), pages=self.object_at(pages) if pages is not None else None)

    def buffer(self, address: int, kind: "numpy.dtype[numpy.generic[object]]", /, *, keeper: object) -> Buffer:
        """Reads rows of a kind a library wrote at an address, whose owner `keeper` holds them while the result lives."""
        held = self._object(address, keeper)
        return self._rows(address, held, (held, keeper), kind)

    # --- [STEPS]

    def _object(self, address: int, keeper: object | None = None, /) -> _Object:
        """Finds an object a library handed over, and takes over its reference where no `keeper` owns it."""
        held = self.object_at(address)
        if keeper is None:
            held.release()
        return held

    def _made(self, shape: tuple[int, ...], scalar: "numpy.dtype[numpy.generic[object]]", pixels: "NDArray[numpy.generic[object]] | None", /, *, layered: bool = False) -> Outcome[Texture]:
        *slices, rows, columns, lanes = shape
        solid, count, row = bool(slices) and not layered, math.prod(slices), columns * lanes * scalar.itemsize
        layers, depth = (1, count) if solid else (count, 1)
        code = next((code for code, (kind, held) in self.formats.items() if held == lanes and numpy.dtype(kind) == scalar), None)
        if code is None:
            return Error(Fault.of(Reason.OUTSIDE, "texture", f"{lanes} lanes of {scalar}", member="1, 2 or 4 lanes of uint8, float16, float32 or uint32"))
        with self.pool():
            descriptor = self.metal.MTLTextureDescriptor.new()
            descriptor.setPixelFormat_(code)
            descriptor.setWidth_(columns)
            descriptor.setHeight_(rows)
            if solid or layered:
                descriptor.setTextureType_(self.metal.MTLTextureType3D if solid else self.metal.MTLTextureType2DArray)
                descriptor.setDepth_(depth)
                descriptor.setArrayLength_(layers)
            descriptor.setStorageMode_(self.metal.MTLStorageModeShared)
            descriptor.setUsage_(self.metal.MTLTextureUsageShaderRead | self.metal.MTLTextureUsageShaderWrite | (0 if solid else self.metal.MTLTextureUsageRenderTarget))
            texture = self.device.newTextureWithDescriptor_(descriptor)
            if texture is None:
                return Error(Fault.of(NativeReason.OUT_OF_MEMORY, f"texture of {' x '.join(map(str, shape))}"))
            region = self.metal.MTLRegionMake3D(0, 0, 0, columns, rows, depth)
            for layer, picture in enumerate(() if pixels is None else pixels.reshape(layers, depth, rows, columns, lanes)):
                texture.replaceRegion_mipmapLevel_slice_withBytes_bytesPerRow_bytesPerImage_(region, 0, layer, picture, row, row * rows if solid else 0)
        return self._texture(texture, texture, version=0 if pixels is None else next(_VERSIONS))

    def _rows(self, address: int, held: _Object, backing: object, kind: "numpy.dtype[numpy.generic[object]]", /) -> Buffer:
        size = int(held.length()) // kind.itemsize * kind.itemsize

        def copy(encoder: _Object, target: _Object, /) -> object:
            return encoder.copyFromBuffer_sourceOffset_toBuffer_destinationOffset_size_(held, 0, target, 0, size)

        def read() -> "NDArray[numpy.generic[object]]":
            if not size:
                return numpy.empty(0, kind)
            data = bytearray(held.contents().as_buffer(size)) if int(held.storageMode()) == self.metal.MTLStorageModeShared else self._copied(size, held, backing, copy)
            return numpy.frombuffer(data, kind)

        return Buffer(native=address, backing=backing, read=read)

    def _texture(self, texture: _Object, backing: object, /, *, version: int = 0, pages: _Object | None = None) -> Outcome[Texture]:
        kind, code, storage, layers, depth, rows, columns = (
            int(held()) for held in (texture.textureType, texture.pixelFormat, texture.storageMode, texture.arrayLength, texture.depth, texture.height, texture.width)
        )
        found = self.formats.get(code)
        if found is None:
            return Error(Fault.of(Reason.OUTSIDE, "texture", code, member="a pixel format of whole lanes"))
        scalar, lanes = found
        solid, layered = kind == self.metal.MTLTextureType3D, kind == self.metal.MTLTextureType2DArray
        shape = (*((layers * depth,) if layered or solid else ()), rows, columns, lanes)
        row = columns * lanes * numpy.dtype(scalar).itemsize
        plane = row * rows

        def read() -> Pixels:
            region = self.metal.MTLRegionMake3D(0, 0, 0, columns, rows, depth)
            if storage == self.metal.MTLStorageModeShared:
                pixels: Pixels = numpy.empty(shape, scalar)
                for layer, picture in enumerate(pixels.reshape(layers, depth, rows, columns, lanes)):
                    texture.getBytes_bytesPerRow_bytesPerImage_fromRegion_mipmapLevel_slice_(picture, row, plane if solid else 0, region, 0, layer)
                return pixels

            def copy(encoder: _Object, target: _Object, /) -> None:
                for layer in range(layers):
                    encoder.copyFromTexture_sourceSlice_sourceLevel_sourceOrigin_sourceSize_toBuffer_destinationOffset_destinationBytesPerRow_destinationBytesPerImage_(
                        texture, layer, 0, region.origin, region.size, target, layer * plane, row, plane
                    )

            root = texture
            while (parent := root.parentTexture()) is not None:
                root = parent
            buffer = root.buffer()
            source = root if buffer is None else buffer
            data = self._copied(plane * layers * depth, source, backing, copy, *((texture,) if source is not texture else ()), *((pages,) if pages is not None else ()))
            return numpy.frombuffer(data, scalar).reshape(shape)

        return Ok(Texture(native=self.address_of(texture), backing=backing, shape=shape, layered=layered, version=version, read=read))

    def _copied(self, size: int, source: _Object, backing: object, copy: Callable[[_Object, _Object], object], /, *additional: _Object) -> bytearray:
        """Copies private GPU storage into a shared buffer on the Metal 4 queue."""
        with self.pool():
            target = self.device.newBufferWithLength_options_(size, self.metal.MTLResourceStorageModeShared)
            allocator = self.device.newCommandAllocator()
            commands = self.device.newCommandBuffer()
            options = self.metal.MTL4CommitOptions.alloc().init()
            resident, residency_error = self.device.newResidencySetWithDescriptor_error_(self.metal.MTLResidencySetDescriptor.alloc().init(), None)
            if target is None or allocator is None or commands is None or resident is None or options is None:
                raise RuntimeError("Metal 4 readback allocation failed" if residency_error is None else str(residency_error.localizedDescription()))
            heap = source.heap()
            allocations = (target, source if heap is None else heap, *additional)
            resident.addAllocations_count_(allocations, len(allocations))
            resident.commit()
            commands.beginCommandBufferWithAllocator_(allocator)
            commands.useResidencySet_(resident)
            encoder = commands.computeCommandEncoder()
            if encoder is None:
                commands.endCommandBuffer()
                raise RuntimeError("Metal 4 compute encoder unavailable")
            try:
                visibility = self.metal.MTL4VisibilityOptionDevice | self.metal.MTL4VisibilityOptionResourceAlias
                encoder.barrierAfterQueueStages_beforeStages_visibilityOptions_(self.metal.MTLStageAll, self.metal.MTLStageBlit, visibility)
                copy(encoder, target)
            finally:
                encoder.endEncoding()
                commands.endCommandBuffer()
            done = SimpleQueue[_Object]()
            lease = [self, allocator, commands, resident, backing, allocations]

            def finished(feedback: _Object, /) -> None:
                done.put(feedback)
                lease.clear()

            options.addFeedbackHandler_(finished)
            self.commands.commit_count_options_((commands,), 1, options)
            error = done.get().error()
            if error is not None:
                raise RuntimeError(str(error.localizedDescription()))
            return bytearray(target.contents().as_buffer(size))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Buffer", "Pixels", "Queue", "Texture", "Volume"]
