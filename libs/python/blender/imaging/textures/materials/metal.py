"""Material synthesis on an independent Metal device and queue."""

from collections.abc import Callable, Collection, Iterable, Mapping
from functools import cache, partial, reduce
from importlib import import_module
from itertools import pairwise
from mmap import mmap, PAGESIZE
from pathlib import Path
from types import MappingProxyType
from typing import Literal, Self

from expression import Error, Ok
import msgspec
import numpy
import numpy.dtypes
from numpy.typing import NDArray

from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.textures.materials.maps import MaterialMaps, Plane

# --- [TYPES] ----------------------------------------------------------------------------

type _FieldDType = numpy.dtype[numpy.float32 | numpy.uint32 | numpy.void]

# --- [SERVICES] -------------------------------------------------------------------------


class _Metal:
    def __init__(self, path: Path) -> None:
        self.objc, foundation, self.api = map(import_module, ("objc", "Foundation", "Metal"))
        api = self.api
        with self.objc.autorelease_pool():
            url = foundation.NSURL.fileURLWithPath_(str(path.resolve()))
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
        self.scalars: dict[object, _FieldDType] = {
            api.MTLDataTypeFloat: numpy.dtypes.Float32DType(),
            api.MTLDataTypeUInt: numpy.dtypes.UInt32DType(),
            api.MTLDataTypeFloat2: _as_void(numpy.dtype((numpy.float32, 2))),
            api.MTLDataTypeFloat4: _as_void(numpy.dtype((numpy.float32, 4))),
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
            self.record = _as_void(self._layout((), self.pattern.bufferDataSize())["record"])
            self.outputs = {
                field.name: field.required
                for field in msgspec.structs.fields(MaterialMaps)
                if field.name in self.textures and (field.name != "coat_transmission" or "glaze" in (self.record.names or ()))
            }
            lanes = self.pipeline.threadExecutionWidth()
            self.group = api.MTLSizeMake(lanes, self.pipeline.maxTotalThreadsPerThreadgroup() // lanes, 1)

    def _layout(self, path: tuple[int, ...], size: int) -> numpy.dtype[numpy.void]:
        gpu = self.gpu
        structure = reduce(lambda parent, index: parent.members()[index].structType(), path, self.pattern.bufferStructType())
        members = tuple(structure.members())
        offsets = tuple(member.offset() for member in members)

        def field(index: int, extent: int) -> _FieldDType:
            member = members[index]
            match member.dataType():
                case gpu.api.MTLDataTypeStruct:
                    return self._layout((*path, index), extent)
                case gpu.api.MTLDataTypeArray:
                    series = member.arrayType()
                    element = gpu.scalars[series.elementType()]
                    if series.stride() != element.itemsize:
                        element = _as_void(numpy.dtype({"names": ["value"], "formats": [element], "itemsize": series.stride()}))
                    return _as_void(numpy.dtype((element, series.arrayLength())))
                case kind:
                    return gpu.scalars[kind]

        return _as_void(
            numpy.dtype({
                "names": tuple(str(member.name()) for member in members),
                "formats": tuple(field(index, end - start) for index, (start, end) in enumerate(pairwise((*offsets, size)))),
                "offsets": offsets,
                "itemsize": size,
            })
        )

    def descriptor(self, key: str, shape: tuple[int, int], usage: int) -> object:
        api = self.gpu.api
        rows, columns = shape
        pixel_format = self.gpu.formats[self.textures[key].textureDataType()]
        descriptor = api.MTLTextureDescriptor.texture2DDescriptorWithPixelFormat_width_height_mipmapped_(pixel_format, columns, rows, self.gpu.objc.NO)
        descriptor.setStorageMode_(api.MTLStorageModeShared)
        descriptor.setUsage_(usage)
        return descriptor

    def draw(self, record: NDArray[numpy.void], tail: bytes, shape: tuple[int, int], inputs: Mapping[str, Plane | NDArray[numpy.uint32]], layers: Collection[str]) -> MaterialMaps:
        rows, columns = shape
        gpu = self.gpu
        api = gpu.api
        with gpu.objc.autorelease_pool():
            command = gpu.queue.commandBuffer()
            encoder = command.computeCommandEncoder()
            encoder.setComputePipelineState_(self.pipeline)
            payload = record.tobytes() + tail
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
                name: numpy.ndarray((*shape, *channels.shape), channels.base, buffer=mmap(-1, length), strides=(stride, channels.itemsize, channels.base.itemsize))
                for name, required in self.outputs.items()
                if required or name in layers
            }

            def writable(key: str, plane: Plane) -> object:
                buffer = gpu.device.newBufferWithBytesNoCopy_length_options_deallocator_(plane.base, length, api.MTLResourceStorageModeShared, None)
                if buffer is None:
                    raise MemoryError(key, length)
                return buffer.newTextureWithDescriptor_offset_bytesPerRow_(self.descriptor(key, shape, api.MTLTextureUsageShaderWrite), 0, stride)

            def uploaded(key: str, source: Plane | NDArray[numpy.uint32]) -> object:
                texture = gpu.device.newTextureWithDescriptor_(self.descriptor(key, shape, api.MTLTextureUsageShaderRead))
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
            return MaterialMaps(clear_coat=record["finish"]["clear_coat"].item(), **planes)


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
        layers: Collection[Literal["coating", "coat_transmission"]] = ("coating", "coat_transmission"),
        **parameters: object,
    ) -> Outcome[MaterialMaps]:
        """Evaluates on a top-first raster from a planar pitch or projected XYZ meters and coverage.

        Source is straight scene-linear Rec.709 RGBA. Chart labels separate
        projected footprints at UV seams. A finish projected_scale
        multiplies positions into pattern space, heights staying in meters.
        Layers select optional coat planes, and coat transmission bakes for
        glazed patterns alone. Pass folds, courses and chips as rows and weave
        as a row-major boolean matrix.

        Returns:
            Registered material maps or a fault from authoring or execution.
        """
        try:
            settings = {"projected_scale": 1.0, **finish, "scale": meters_per_texel or 0.0}
            member, spacing = ("meters_per_texel", settings["scale"]) if positions is None else ("projected_scale", settings["projected_scale"])
            inputs: dict[str, Plane | NDArray[numpy.uint32]] = {
                **({} if positions is None else {"positions": numpy.ascontiguousarray(positions, numpy.float32)}),
                **({} if source is None else {"source": numpy.ascontiguousarray(source, numpy.float32)}),
                **({} if charts is None else {"charts": numpy.ascontiguousarray(charts, numpy.uint32)}),
            }
            registered = min(shape) > 0 and (charts is None or positions is not None) and all(plane.shape == (shape if key == "charts" else (*shape, 4)) for key, plane in inputs.items())
            kernel = self._compile(pattern)
            return combined(
                lambda _, payload: kernel.draw(*payload, shape, inputs, layers),
                _met(pattern, ((f"positive {member}", _positive(spacing), spacing), ("registered input planes", registered, shape))),
                _payload(pattern, kernel.record, settings, parameters, sourced=source is not None),
            )
        except (AttributeError, IndexError, KeyError, MemoryError, OSError, OverflowError, RuntimeError, TypeError, ValueError) as error:
            return Error(Fault.of(Reason.FAILED, pattern, error))


# --- [OPERATIONS] -----------------------------------------------------------------------


def _as_void(value: object) -> numpy.dtype[numpy.void]:
    match value:
        case dtype if isinstance(dtype, numpy.dtypes.VoidDType):
            return dtype
        case _:
            raise TypeError(value)


def _positive(value: object) -> bool:
    limits = numpy.finfo(numpy.float32)
    span = numpy.asarray(value, numpy.float64)
    return bool(numpy.all((limits.tiny <= span) & (span <= limits.max)))


def _met(pattern: str, requirements: Iterable[tuple[str, bool, object]]) -> Outcome[None]:
    return accumulated(Ok(None) if held else Error(Fault.of(Reason.OUTSIDE, pattern, value, member=member)) for member, held, value in requirements).map(lambda _: None)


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
    record[list(values)] = tuple(_record(_as_void(layout[key]), {str(field): item for field, item in value.items()})[()] if isinstance(value, Mapping) else value for key, value in values.items())
    return record


def _payload(pattern: str, layout: numpy.dtype[numpy.void], finish: Mapping[str, object], parameters: Mapping[str, object], *, sourced: bool) -> Outcome[tuple[NDArray[numpy.void], bytes]]:
    names = frozenset(layout.names or ())
    film = finish.get("film", {})
    settings = {
        "opacity": 1.0,
        "dielectric_f0": 0.04,
        "projection": (0.0, 0.0, 0.0, 1.0),
        "roughness": 0.5,
        "metalness": float("groove_spacing" in names),
        "clear_coat": float("glaze" in names),
        "coat_roughness": 0.18,
        **finish,
        "film": {"refractive_index": 1.0, "substrate_index": 1.0, **film} if isinstance(film, Mapping) else film,
    }
    defaults = {
        "sourced": "base" not in parameters,
        "masked": sourced and "half_extent" not in parameters,
        "body": parameters.get("glaze", (0.0, 0.0, 0.0, 0.0)),
        "body_roughness": settings["roughness"],
        "glaze_roughness": settings["coat_roughness"],
        "face_pitch": parameters.get("mortar_width", 0.0),
        "aggregate_roughness": settings["roughness"],
        "chip_roughness": settings["roughness"],
    }
    weave = _weave(layout, parameters.get("weave", ((True, False), (False, True)))) if "warp_on_top" in names else {}
    widths = {"folds": 4, "courses": 2, "chips": 4}
    rows = {field: numpy.asarray(parameters[field], numpy.float32) for field in widths if field in names and field in parameters}
    values = (
        {key: value for key, value in defaults.items() if key in names}
        | {key: value for key, value in parameters.items() if key != "weave" or not weave}
        | weave
        | {field: len(items) for field, items in rows.items()}
    )
    periods = {"scale", "laid", "ring_spacing", "vein_scale", "flow_scale", "pitch", "smallest_chip", "largest_chip", "groove_spacing", "board", "slab", "panel", "module", "threads", "tile"}
    spans = names & (periods | ({"half_extent"} if not values.get("masked") else set()) | ({"crackle_scale"} if values.get("crackle") and values.get("crackle_width") else set()))
    sizes = numpy.asarray(tuple(values.get(key, 0.0) for key in ("smallest_chip", "largest_chip")), numpy.float64)
    courses = rows.get("courses")
    return _met(
        pattern,
        (
            *((f"positive {key}", _positive(values.get(key, 0.0)), values.get(key)) for key in sorted(spans)),
            *((f"finite {field}", not len(items) or (items.shape == (len(items), widths[field]) and bool(numpy.isfinite(items).all())), items) for field, items in rows.items()),
            ("a source plane", sourced or not any(values.get(key) for key in ("sourced", "masked", "relief", "variation")), None),
            ("ordered chip sizes", bool(sizes[0] <= sizes[1]), sizes),
            ("chips at a nonzero density", "chips" not in names or bool(values.get("chips")) or not values.get("density"), rows.get("chips")),
            ("courses in a patterned bond alone", bool(values.get("courses")) == (pattern == "masonry_patterned"), courses),
            ("positive course widths", courses is None or not len(courses) or _positive(courses[:, 1]), courses),
        ),
    ).map(lambda _: (_record(layout, values | {"finish": settings}), b"".join(items.tobytes() for items in rows.values())))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["MaterialLibrary"]
