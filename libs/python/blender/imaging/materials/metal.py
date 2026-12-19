"""Material synthesis on an independent Metal device and queue."""

from collections.abc import Callable, Mapping
from functools import cache, partial, reduce
from importlib import import_module
from pathlib import Path
from types import MappingProxyType
from typing import Self

from expression import Error, Ok
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.imaging.materials.maps import MaterialMaps, Plane
from rasm.records.faults import Fault, Outcome, Reason


class _Metal:
    def __init__(self, path: Path) -> None:
        self.api = api = import_module("Metal")
        self.objc = import_module("objc")
        url = import_module("Foundation").NSURL.fileURLWithPath_(str(path.resolve()))
        self.device = api.MTLCreateSystemDefaultDevice()
        self.library, failure = self.device.newLibraryWithURL_error_(url, None)
        if failure is not None:
            raise OSError(str(failure))
        self.compiler, failure = self.device.newCompilerWithDescriptor_error_(api.MTL4CompilerDescriptor.new(), None)
        if failure is not None:
            raise RuntimeError(str(failure))
        self.queue = self.device.newCommandQueue()
        prefix = "bake_"
        self.functions = {str(name).removeprefix(prefix): name for name in self.library.functionNames() if name.startswith(prefix)}
        self.scalars = {
            api.MTLDataTypeFloat: numpy.dtype(numpy.float32),
            api.MTLDataTypeUInt: numpy.dtype(numpy.uint32),
            api.MTLDataTypeFloat2: numpy.dtype((numpy.float32, 2)),
            api.MTLDataTypeFloat4: numpy.dtype((numpy.float32, 4)),
        }


class _Kernel:
    def __init__(self, gpu: _Metal, name: str) -> None:
        self.gpu = gpu
        metal = gpu.api
        function = metal.MTL4LibraryFunctionDescriptor.new()
        function.setLibrary_(gpu.library)
        function.setName_(gpu.functions[name])
        options = metal.MTL4PipelineOptions.new()
        options.setShaderReflection_(metal.MTL4ShaderReflectionBindingInfo | metal.MTL4ShaderReflectionBufferTypeInfo)
        descriptor = metal.MTL4ComputePipelineDescriptor.new()
        descriptor.setComputeFunctionDescriptor_(function)
        descriptor.setOptions_(options)
        self.pipeline, error = gpu.compiler.newComputePipelineStateWithDescriptor_compilerTaskOptions_error_(descriptor, None, None)
        if error is not None:
            raise RuntimeError(str(error))
        self.arguments = {str(arg.name()): arg for arg in self.pipeline.reflection().bindings()}
        self.pattern = self.arguments["pattern"]
        self.outputs = tuple(key for key, arg in self.arguments.items() if arg.type() == metal.MTLBindingTypeTexture and arg.access() == metal.MTLBindingAccessWriteOnly)
        lanes = self.pipeline.threadExecutionWidth()
        self.group = metal.MTLSizeMake(lanes, self.pipeline.maxTotalThreadsPerThreadgroup() // lanes, 1)
        self.record = self._layout((), self.pattern.bufferDataSize())["record"]

    def _layout(self, path: tuple[int, ...], size: int) -> numpy.dtype[numpy.void]:
        root = reduce(lambda node, index: node.members()[index].structType(), path, self.pattern.bufferStructType())
        members = tuple(root.members())
        offsets = [int(m.offset()) for m in members]

        def field(index: int) -> numpy.dtype[numpy.float32 | numpy.uint32 | numpy.void]:
            member = members[index]
            kind = member.dataType()
            if kind == self.gpu.api.MTLDataTypeStruct:
                return self._layout((*path, index), (*offsets, size)[index + 1] - offsets[index])
            if kind == self.gpu.api.MTLDataTypeArray:
                series = member.arrayType()
                element = self.gpu.scalars[series.elementType()]
                if series.stride() != element.itemsize:
                    raise ValueError(member.name(), series.stride())
                return numpy.dtype((element, series.arrayLength()))
            return self.gpu.scalars[kind]

        return numpy.dtype({"names": [str(m.name()) for m in members], "formats": list(map(field, range(len(members)))), "offsets": offsets, "itemsize": size})

    def _texture(self, key: str, shape: tuple[int, int], source: Plane | NDArray[numpy.uint32] | None, bind: Callable[[object, int], None]) -> Callable[[], Plane]:
        metal = self.gpu.api
        rows, columns = shape
        region = metal.MTLRegionMake2D(0, 0, columns, rows)
        fmt = metal.MTLPixelFormatR32Uint if key == "charts" else metal.MTLPixelFormatRGBA32Float
        spec = metal.MTLTextureDescriptor.texture2DDescriptorWithPixelFormat_width_height_mipmapped_(fmt, columns, rows, self.gpu.objc.NO)
        spec.setStorageMode_(metal.MTLStorageModeShared)
        spec.setUsage_(metal.MTLTextureUsageShaderRead if source is not None else metal.MTLTextureUsageShaderWrite)
        image = self.gpu.device.newTextureWithDescriptor_(spec)
        if image is None:
            raise MemoryError(key, shape)
        if source is not None:
            image.replaceRegion_mipmapLevel_withBytes_bytesPerRow_(region, 0, source, source.strides[0])
        bind(image, self.arguments[key].index())

        def downloaded() -> Plane:
            pixels = numpy.empty((*shape, 4), dtype=numpy.float32)
            image.getBytes_bytesPerRow_fromRegion_mipmapLevel_(pixels, pixels.strides[0], region, 0)
            return pixels

        return downloaded

    def draw(self, payload: bytes, shape: tuple[int, int], inputs: Mapping[str, Plane | NDArray[numpy.uint32]], *, coating: bool) -> MaterialMaps:
        rows, columns = shape
        metal = self.gpu.api
        with self.gpu.objc.autorelease_pool():
            command = self.gpu.queue.commandBuffer()
            encoder = command.computeCommandEncoder()
            encoder.setComputePipelineState_(self.pipeline)
            buffer = self.gpu.device.newBufferWithBytes_length_options_(payload, len(payload), metal.MTLResourceStorageModeShared)
            if buffer is None:
                raise MemoryError("pattern", len(payload))
            encoder.setBuffer_offset_atIndex_(buffer, 0, self.pattern.index())
            origin = self.arguments.get("dispatch_origin")
            if origin is not None:
                encoder.setBytes_length_atIndex_(bytes(origin.bufferDataSize()), origin.bufferDataSize(), origin.index())

            selected = tuple(key for key in self.outputs if key != "coating" or coating)
            images = {key: self._texture(key, shape, inputs.get(key), encoder.setTexture_atIndex_) for key in (*selected, *inputs)}
            encoder.dispatchThreads_threadsPerThreadgroup_(metal.MTLSizeMake(columns, rows, 1), self.group)
            encoder.endEncoding()
            command.commit()
            command.waitUntilCompleted()
            if fault := command.error():
                raise RuntimeError(str(fault))

            return MaterialMaps(**{key: images[key]() for key in selected})


class MaterialLibrary(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """One shader library, with pipelines specialized lazily on its device."""

    patterns: tuple[str, ...]
    _compile: Callable[[str], _Kernel]

    @classmethod
    def open(cls, path: Path, /) -> Outcome[Self]:
        """Opens the imaging metallib on the default Metal device."""
        try:
            device = _Metal(path)
            return Ok(cls(patterns=tuple(sorted(device.functions)), _compile=cache(partial(_Kernel, device))))
        except OSError as error:
            return Error(Fault.of(Reason.UNREADABLE, path, error))
        except (ImportError, AttributeError, RuntimeError) as error:
            return Error(Fault.of(Reason.UNMET, path, error, member="Metal 4"))

    def layout(self, pattern: str, /) -> numpy.dtype[numpy.void]:
        """Returns the device's concrete material record, including its nested finish."""
        return self._compile(pattern).record

    def bake(
        self,
        pattern: str,
        shape: tuple[int, int],
        /,
        *,
        meters_per_texel: float,
        finish: Mapping[str, object] = MappingProxyType({}),
        source: Plane | None = None,
        positions: Plane | None = None,
        charts: NDArray[numpy.uint32] | None = None,
        coating: bool = True,
        **parameters: object,
    ) -> Outcome[MaterialMaps]:
        """Evaluates a material on a planar grid or a projected position atlas.

        Shape is rows then columns. Planar origin is the top-left edge, +Y down.
        Source is straight scene-linear Rec.709 RGBA. Projected positions carry
        XYZ meters and coverage, optionally separated by integer chart labels.
        Pass tabular folds, courses or chips as rows and weave as a row-major
        boolean matrix. Their wire counts and packing belong to the library.

        Returns:
            Registered unlit maps or the native allocation or execution fault.
        """
        try:
            if not 0 < meters_per_texel < numpy.inf:
                return Error(Fault.of(Reason.OUTSIDE, pattern, meters_per_texel, member="meters_per_texel"))
            kernel = self._compile(pattern)
            inputs: dict[str, Plane | NDArray[numpy.uint32]] = {
                key: numpy.ascontiguousarray(value, numpy.float32) for key, value in (("positions", positions), ("source", source)) if value is not None
            }
            if min(shape) < 1 or any(plane.shape != (*shape, 4) for plane in inputs.values()) or (charts is not None and (positions is None or charts.shape != shape)):
                return Error(Fault.of(Reason.OUTSIDE, pattern, shape, member="registered input planes"))
            if charts is not None:
                inputs["charts"] = numpy.ascontiguousarray(charts, numpy.uint32)
            payload = _payload(pattern, kernel.record, finish, parameters, meters_per_texel, sourced=source is not None)
            return Ok(kernel.draw(payload, shape, inputs, coating=coating))
        except (KeyError, AttributeError, IndexError, MemoryError, OverflowError, RuntimeError, TypeError, ValueError) as error:
            return Error(Fault.of(Reason.FAILED, pattern, error))


def _weave(layout: numpy.dtype[numpy.void], weave: object) -> dict[str, object]:
    yarns = numpy.asarray(weave, numpy.bool)
    rows, columns = yarns.shape
    capacity = layout["warp_on_top"].itemsize
    if not 0 < yarns.size <= capacity * 8:
        raise ValueError("weave", yarns.shape)
    bits = numpy.packbits(yarns, bitorder="little").tobytes().ljust(capacity, b"\0")
    return {"rows": rows, "columns": columns, "warp_share": yarns.mean(), "warp_on_top": numpy.frombuffer(bits, numpy.uint32)}


def _payload(name: str, layout: numpy.dtype[numpy.void], finish: Mapping[str, object], values: dict[str, object], pitch: float, *, sourced: bool) -> bytes:
    names = set(layout.names or ())
    record = numpy.zeros((), dtype=layout)
    settings = {"opacity": 1.0, "projected_scale": 1.0, "dielectric_f0": 0.04, "projection": (0.0, 0.0, 0.0, 1.0), "roughness": 0.5} | dict(finish) | {"scale": pitch, "lights": 0}
    if "glaze" in names:
        settings.setdefault("clear_coat", 1.0)
    if "sourced" in names:
        values["sourced"] = "base" not in values
    if not sourced and any(values.get(field) for field in ("sourced", "masked", "relief", "variation")):
        raise ValueError("source")
    if "warp_on_top" in names:
        values.update(_weave(layout, values.pop("weave")))

    widths = {"folds": 4, "courses": 2, "chips": 4}
    tail = b""
    if parts := names.intersection(widths):
        (field,) = parts
        items = numpy.asarray(values.pop(field, ()), numpy.float32)
        count = len(items)
        if count and (items.shape != (count, widths[field]) or not numpy.isfinite(items).all()):
            raise ValueError(field, items.shape)
        if field == "courses" and (bool(count) != (name == "masonry_patterned") or (count and numpy.any(items[:, 1] <= 0))):
            raise ValueError(field, name)
        if field == "chips" and not count:
            raise ValueError(field)
        values[field] = count
        tail = items.tobytes()
    record[list(values)] = tuple(values.values())
    record["finish"][list(settings)] = tuple(settings.values())
    return record.tobytes() + tail
