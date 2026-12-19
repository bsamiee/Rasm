"""Material synthesis on an independent Metal device and queue."""

from collections.abc import Callable, Mapping
from functools import cache, partial, reduce
from importlib import import_module
from itertools import pairwise
from mmap import mmap, PAGESIZE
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
        with self.objc.autorelease_pool():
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
        self.formats = {api.MTLDataTypeFloat: api.MTLPixelFormatRGBA32Float, api.MTLDataTypeUInt: api.MTLPixelFormatR32Uint}
        self.row_alignment = self.device.minimumLinearTextureAlignmentForPixelFormat_(api.MTLPixelFormatRGBA32Float)


class _Kernel:
    def __init__(self, gpu: _Metal, name: str) -> None:
        self.gpu = gpu
        api = gpu.api
        with gpu.objc.autorelease_pool():
            function = api.MTL4LibraryFunctionDescriptor.new()
            function.setLibrary_(gpu.library)
            function.setName_(gpu.functions[name])
            options = api.MTL4PipelineOptions.new()
            options.setShaderReflection_(api.MTL4ShaderReflectionBindingInfo | api.MTL4ShaderReflectionBufferTypeInfo)
            descriptor = api.MTL4ComputePipelineDescriptor.new()
            descriptor.setComputeFunctionDescriptor_(function)
            descriptor.setOptions_(options)
            self.pipeline, failure = gpu.compiler.newComputePipelineStateWithDescriptor_compilerTaskOptions_error_(descriptor, None, None)
            if failure is not None:
                raise RuntimeError(str(failure))
            arguments = {str(binding.name()): binding for binding in self.pipeline.reflection().bindings()}
            self.pattern = arguments["pattern"]
            self.origin = arguments.get("dispatch_origin")
            self.textures = {key: binding for key, binding in arguments.items() if binding.type() == api.MTLBindingTypeTexture}
            self.record = self._layout((), self.pattern.bufferDataSize())["record"]
            self.outputs = tuple(field for field in msgspec.structs.fields(MaterialMaps) if field.name != "coat_transmission" or "glaze" in (self.record.names or ()))
            lanes = self.pipeline.threadExecutionWidth()
            self.group = api.MTLSizeMake(lanes, self.pipeline.maxTotalThreadsPerThreadgroup() // lanes, 1)

    def _layout(self, path: tuple[int, ...], size: int) -> numpy.dtype[numpy.void]:
        gpu = self.gpu
        structure = reduce(lambda parent, index: parent.members()[index].structType(), path, self.pattern.bufferStructType())
        members = tuple(structure.members())
        offsets = tuple(member.offset() for member in members)

        def field(index: int, extent: int) -> numpy.dtype[numpy.float32 | numpy.uint32 | numpy.void]:
            member = members[index]
            match member.dataType():
                case gpu.api.MTLDataTypeStruct:
                    return self._layout((*path, index), extent)
                case gpu.api.MTLDataTypeArray:
                    series = member.arrayType()
                    element = gpu.scalars[series.elementType()]
                    if series.stride() != element.itemsize:
                        element = numpy.dtype({"names": ["value"], "formats": [element], "itemsize": series.stride()})
                    return numpy.dtype((element, series.arrayLength()))
                case kind:
                    return gpu.scalars[kind]

        return numpy.dtype({
            "names": tuple(str(member.name()) for member in members),
            "formats": tuple(field(index, end - start) for index, (start, end) in enumerate(pairwise((*offsets, size)))),
            "offsets": offsets,
            "itemsize": size,
        })

    def texture(self, key: str, shape: tuple[int, int], usage: int) -> object:
        api = self.gpu.api
        rows, columns = shape
        pixel_format = self.gpu.formats[self.textures[key].textureDataType()]
        descriptor = api.MTLTextureDescriptor.texture2DDescriptorWithPixelFormat_width_height_mipmapped_(pixel_format, columns, rows, self.gpu.objc.NO)
        descriptor.setStorageMode_(api.MTLStorageModeShared)
        descriptor.setUsage_(usage)
        return descriptor

    def draw(self, payload: bytes, shape: tuple[int, int], inputs: Mapping[str, Plane | NDArray[numpy.uint32]], *, coating: bool) -> MaterialMaps:
        rows, columns = shape
        gpu = self.gpu
        api = gpu.api
        with gpu.objc.autorelease_pool():
            command = gpu.queue.commandBuffer()
            encoder = command.computeCommandEncoder()
            encoder.setComputePipelineState_(self.pipeline)
            uniforms = gpu.device.newBufferWithBytes_length_options_(payload, len(payload), api.MTLResourceStorageModeShared)
            if uniforms is None:
                raise MemoryError("pattern", len(payload))
            encoder.setBuffer_offset_atIndex_(uniforms, 0, self.pattern.index())
            if self.origin is not None:
                size = self.origin.bufferDataSize()
                encoder.setBytes_length_atIndex_(bytes(size), size, self.origin.index())

            region = api.MTLRegionMake2D(0, 0, columns, rows)
            channels = gpu.scalars[api.MTLDataTypeFloat4]
            stride = -(-columns * channels.itemsize // gpu.row_alignment) * gpu.row_alignment
            length = -(-rows * stride // PAGESIZE) * PAGESIZE
            planes = {
                field.name: numpy.ndarray((*shape, *channels.shape), channels.base, buffer=mmap(-1, length), strides=(stride, channels.itemsize, channels.base.itemsize))
                for field in self.outputs
                if field.required or coating
            }

            def writable(key: str, plane: Plane) -> object:
                buffer = gpu.device.newBufferWithBytesNoCopy_length_options_deallocator_(plane.base, length, api.MTLResourceStorageModeShared, None)
                if buffer is None:
                    raise MemoryError(key, length)
                return buffer.newTextureWithDescriptor_offset_bytesPerRow_(self.texture(key, shape, api.MTLTextureUsageShaderWrite), 0, stride)

            def uploaded(key: str, source: Plane | NDArray[numpy.uint32]) -> object:
                texture = gpu.device.newTextureWithDescriptor_(self.texture(key, shape, api.MTLTextureUsageShaderRead))
                if texture is None:
                    raise MemoryError(key, source.nbytes)
                texture.replaceRegion_mipmapLevel_withBytes_bytesPerRow_(region, 0, source, source.strides[0])
                return texture

            bindings = {self.textures[key].index(): writable(key, plane) for key, plane in planes.items()} | {self.textures[key].index(): uploaded(key, source) for key, source in inputs.items()}
            if None in bindings.values():
                raise MemoryError(shape)
            slots = tuple(map(bindings.get, range(max(bindings) + 1)))
            encoder.setTextures_withRange_(slots, (0, len(slots)))
            encoder.dispatchThreads_threadsPerThreadgroup_(api.MTLSizeMake(columns, rows, 1), self.group)
            encoder.endEncoding()
            command.commit()
            command.waitUntilCompleted()
            if failure := command.error():
                raise RuntimeError(str(failure))
            return MaterialMaps(**planes)


class MaterialLibrary(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """One shader library with pipelines compiled lazily on its device."""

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
        """Returns the reflected record, including its nested finish."""
        return self._compile(pattern).record

    def bake(
        self,
        pattern: str,
        shape: tuple[int, int],
        /,
        *,
        meters_per_texel: float | None = None,
        finish: Mapping[str, object] = MappingProxyType({}),
        source: Plane | None = None,
        positions: Plane | None = None,
        charts: NDArray[numpy.uint32] | None = None,
        coating: bool = True,
        **parameters: object,
    ) -> Outcome[MaterialMaps]:
        """Evaluates on a top-first raster from a planar pitch or projected XYZ meters and coverage.

        Source is straight scene-linear Rec.709 RGBA. Chart labels separate
        projected footprints at UV seams. Pass folds, courses and chips as
        rows and weave as a row-major boolean matrix.

        Returns:
            Registered material maps or a fault from authoring or execution.
        """
        try:
            pitch = 0.0 if meters_per_texel is None else meters_per_texel
            spacing = pitch if positions is None else float(finish.get("projected_scale", 1.0))
            limits = numpy.finfo(numpy.float32)
            if not limits.tiny <= spacing <= limits.max:
                return Error(Fault.of(Reason.OUTSIDE, pattern, spacing, member="meters_per_texel" if positions is None else "projected_scale"))
            if min(shape) < 1 or any(plane is not None and plane.shape != (*shape, 4) for plane in (source, positions)) or (charts is not None and (positions is None or charts.shape != shape)):
                return Error(Fault.of(Reason.OUTSIDE, pattern, shape, member="registered input planes"))

            kernel = self._compile(pattern)
            payload = _payload(pattern, kernel.record, finish, parameters, pitch, sourced=source is not None)
            inputs = {
                key: numpy.ascontiguousarray(value, dtype)
                for key, value, dtype in (("positions", positions, numpy.float32), ("source", source, numpy.float32), ("charts", charts, numpy.uint32))
                if value is not None
            }
            return Ok(kernel.draw(payload, shape, inputs, coating=coating))
        except (AttributeError, IndexError, KeyError, MemoryError, OSError, OverflowError, RuntimeError, TypeError, ValueError) as error:
            return Error(Fault.of(Reason.FAILED, pattern, error))


def _weave(layout: numpy.dtype[numpy.void], weave: object) -> dict[str, object]:
    yarns = numpy.asarray(weave, numpy.bool)
    rows, columns = yarns.shape
    words = layout["warp_on_top"]
    if not 0 < yarns.size <= words.itemsize * 8:
        raise ValueError("weave", yarns.shape)
    bits = numpy.packbits(yarns, bitorder="little").tobytes().ljust(words.itemsize, b"\0")
    return {"rows": rows, "columns": columns, "warp_share": yarns.mean(), "warp_on_top": numpy.frombuffer(bits, words.base)}


def _record(layout: numpy.dtype[numpy.void], values: Mapping[str, object]) -> NDArray[numpy.void]:
    record = numpy.zeros((), dtype=layout)
    record[list(values)] = tuple(_record(layout[key], value)[()] if isinstance(value, Mapping) else value for key, value in values.items())
    return record


def _payload(name: str, layout: numpy.dtype[numpy.void], finish: Mapping[str, object], values: dict[str, object], pitch: float, *, sourced: bool) -> bytes:
    names = set(layout.names or ())
    settings: dict[str, object] = {
        "opacity": 1.0,
        "projected_scale": 1.0,
        "dielectric_f0": 0.04,
        "projection": (0.0, 0.0, 0.0, 1.0),
        "roughness": 0.5,
        "metalness": float("groove_spacing" in names),
        "clear_coat": float("glaze" in names),
        "coat_roughness": 0.18,
        **finish,
        "scale": pitch,
    }
    film = {"thickness": 0.0, "refractive_index": 1.0, "substrate_index": 1.0, "strength": 0.0}
    authored_film = settings.get("film", film)
    settings["film"] = {**film, **authored_film} if isinstance(authored_film, Mapping) else authored_film
    defaults = {
        "sourced": "base" not in values,
        "masked": sourced and "half_extent" not in values,
        "body": values.get("glaze", (0.0, 0.0, 0.0, 0.0)),
        "body_roughness": settings["roughness"],
        "glaze_roughness": settings["coat_roughness"],
        "face_pitch": values.get("mortar_width", 0.0),
        "aggregate_roughness": settings["roughness"],
        "chip_roughness": settings["roughness"],
    }
    values = {key: defaults[key] for key in names.intersection(defaults) - values.keys()} | values
    if not sourced and any(values.get(field) for field in ("sourced", "masked", "relief", "variation")):
        raise ValueError("source")
    if "warp_on_top" in names:
        values.update(_weave(layout, values.pop("weave", ((True, False), (False, True)))))

    periods = {"scale", "laid", "ring_spacing", "vein_scale", "flow_scale", "pitch", "smallest_chip", "largest_chip", "groove_spacing"}
    required = names & (periods | {"board", "slab", "panel", "module", "threads", "tile"})
    if "half_extent" in names and not values.get("masked"):
        required.add("half_extent")
    if "crackle_scale" in names and values.get("crackle") and values.get("crackle_width"):
        required.add("crackle_scale")
    limits = numpy.finfo(numpy.float32)
    periods_m = ((name, numpy.asarray(values.get(name, 0), numpy.float64)) for name in sorted(required))
    invalid = next((key for key, span in periods_m if not numpy.all((limits.tiny <= span) & (span <= limits.max))), None)
    if invalid is not None:
        raise ValueError(invalid, values.get(invalid))
    if "largest_chip" in names and float(values["largest_chip"]) < float(values["smallest_chip"]):
        raise ValueError("largest_chip", values["largest_chip"])

    widths = {"folds": 4, "courses": 2, "chips": 4}
    tail = b""
    if parts := names.intersection(widths):
        (field,) = parts
        items = numpy.asarray(values.pop(field, ()), numpy.float32)
        if len(items) and (items.shape != (len(items), widths[field]) or not numpy.isfinite(items).all()):
            raise ValueError(field, items.shape)
        if field == "courses" and (bool(len(items)) != (name == "masonry_patterned") or (len(items) and numpy.any(items[:, 1] <= 0))):
            raise ValueError(field, name)
        if field == "chips" and not len(items) and values.get("density", 0):
            raise ValueError(field)
        values[field] = len(items)
        tail = items.tobytes()
    return _record(layout, values | {"finish": settings}).tobytes() + tail
