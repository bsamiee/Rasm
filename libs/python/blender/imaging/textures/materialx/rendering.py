"""Render MaterialX node graph outputs in texture space with Metal."""

from collections.abc import Mapping
from ctypes import c_float
from functools import cache
from importlib import import_module
from itertools import starmap
from math import prod
from pathlib import Path
import sys
from typing import override, Protocol, runtime_checkable

from expression import Error, Ok
from expression.collections import seq
from MaterialX.PyMaterialXCore import createValidName, Document, FILENAME_TYPE_STRING, LinearUnitConverter, Matrix44, Output, TypedValue_float, UnitConverterRegistry, Vector2
from MaterialX.PyMaterialXFormat import ExceptionFileMissing, ExceptionParseError, FilePath
from MaterialX.PyMaterialXGenMsl import MslShaderGenerator
from MaterialX.PyMaterialXGenShader import DefaultColorManagementSystem, GenContext, HW_PUBLIC_UNIFORMS, PIXEL_STAGE, UnitSystem
from MaterialX.PyMaterialXRender import BaseType, Image, ImageHandler, ImageLoader, ShaderRenderer
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.rasters.color.identifiers import named_space
from rasm.rasters.color.processors import REC709_SCENE, space_processor
from rasm.rasters.files.buffers import applied
from rasm.rasters.files.formats import Storage
from rasm.rasters.files.multilayer import Multilayer, Pass, PassRole
from rasm.records.faults import accumulated, completed, Fault, Outcome, Reason
from rasm.textures.materialx.documents import materialx_document, materialx_library, materialx_search
from rasm.textures.materialx.preparation import bind_texture_node, expand_graph, limited_octaves, linearize_literals, reachable_nodes, read_texture

# --- [TYPES] ----------------------------------------------------------------------------


class _Textures(ImageLoader):
    def __init__(self) -> None:
        super().__init__()
        self.images: dict[str, Image] = {}

    @override
    def supportedExtensions(self) -> set[str]:
        return {self.EXR_EXTENSION}

    @override
    def loadImage(self, arg0: FilePath) -> Image | None:
        return self.images.get(arg0.asString())

    def register(self, values: NDArray[numpy.float32], /) -> str:
        height, width, channels = values.shape
        image = Image.create(width, height, channels, BaseType.FLOAT)
        image.createResourceBuffer()
        numpy.copyto(_pixels(image), values)
        name = f"{len(self.images)}.{self.EXR_EXTENSION}"
        self.images[name] = image
        return name


@runtime_checkable
class _TextureSpace(Protocol):
    """Texture-space drawing a native backend adds to `ShaderRenderer`."""

    def createImageHandler(self, loader: ImageLoader, /) -> ImageHandler: ...
    def renderTextureSpace(self, start: Vector2, end: Vector2, /) -> None: ...
    def captureImage(self, image: Image, /) -> Image: ...


# --- [OPERATIONS] -----------------------------------------------------------------------


def baked(
    document: Path | Document,
    destination: Path,
    outputs: Mapping[Pass, str],
    /,
    *,
    size: tuple[int, int],
    origin: tuple[float, float] = (0.0, 0.0),
    extent: tuple[float, float] = (1.0, 1.0),
    search: tuple[Path, ...] = (),
    tile: int | None = None,
    distance_unit: str = "meter",
    color_space: str | None = None,
    storage: Storage | None = None,
    config: PyOpenColorIO.Config | None = None,
) -> Outcome[Path]:
    """Samples MaterialX outputs from a file or document on a planar UV chart and writes their OpenEXR parts.

    A tile selects filenames through UDIM or UVTILE substitution. The chart sets the
    coordinates used by the shader. Color texels enter scene-linear space before
    filtering, and color parts convert to the requested encoding after evaluation.
    Numeric components, signed values, and alpha retain their authored interpretation.
    A node whose implementation the document brings along runs as written, so its loops have to end.

    Returns:
        Published EXR path or a fault from graph, texture, or output processing.
    """
    match sys.platform:
        case "darwin":
            pass
        case platform:
            return Error(Fault.of(Reason.OUTSIDE, platform, member="Metal"))

    def copied(held: Document) -> Document:
        document = held.copy()
        if library := held.getDataLibrary():
            document.setDataLibrary(copied(library))
        return document

    try:
        with import_module("objc").autorelease_pool():
            source = document.copy() if isinstance(document, Document) else materialx_document(document, search=search)
            library = copied(source.getDataLibrary() or materialx_library())
            source.setDataLibrary(library)
            folder = Path(source.getSourceUri()).parent
            paths = materialx_search((folder, *search))
            color_config = config or PyOpenColorIO.Config.CreateFromBuiltinConfig("cg-config-latest")
            authored = source.getActiveColorSpace()
            working = (
                named_space(color_config, authored or REC709_SCENE)
                .filter(lambda space: space.getEncoding() == "scene-linear")
                .or_else_with(lambda: named_space(color_config, PyOpenColorIO.ROLE_SCENE_LINEAR))
            )
            working_name = working.map(PyOpenColorIO.ColorSpace.getName).default_value(REC709_SCENE)

            generator = MslShaderGenerator.create()
            context = GenContext(generator)
            context.registerSourceCodeSearchPath(paths)
            generator.registerTypeDefs(source)
            conversion = DefaultColorManagementSystem.create(generator.getTarget())
            conversion.loadLibrary(source)
            generator.setColorManagementSystem(conversion)
            registry, units = UnitConverterRegistry.create(), UnitSystem.create(generator.getTarget())
            for definition in library.getUnitTypeDefs():
                registry.addUnitConverter(definition, LinearUnitConverter.create(definition))
            units.loadLibrary(library)
            units.setUnitConverterRegistry(registry)
            generator.setUnitSystem(units)
            options = context.getOptions()
            options.fileTextureVerticalFlip = True
            options.targetDistanceUnit = distance_unit
            options.targetColorSpaceOverride = working.map(PyOpenColorIO.ColorSpace.getInteropID).filter(bool).default_value(working_name)

            def declared(item: Pass, path: str) -> Outcome[Output]:
                output = source.getDescendant(path)
                if not isinstance(output, Output):
                    return Error(Fault.of(Reason.ABSENT, document, member=path))
                kind = context.getTypeDesc(output.getType())
                if len(item.channels) != kind.getSize() or not (output.getType() == TypedValue_float.TYPE or kind.isFloat2() or kind.isFloat3() or kind.isFloat4()):
                    return Error(Fault.of(Reason.OUTSIDE, path, output.getType(), member=f"{len(item.channels)} float components"))
                return Ok(output)

            match accumulated(starmap(declared, outputs.items())):
                case Error(faults):
                    return Error(faults)
                case Ok(registered):
                    expand_graph(source, library, context, paths, tile, registered)
            loader = _Textures()
            nodes = reachable_nodes(registered)
            selected = dict(zip(outputs, registered, strict=True))

            @cache
            def texture(path: Path, layer: str, width: int, encoding: str | None) -> Outcome[str]:
                return read_texture(path, layer, width, encoding, working_name, color_config).map(loader.register)

            return (
                limited_octaves(nodes, context)
                .bind(lambda _: linearize_literals(nodes, color_config, working_name))
                .bind(lambda _: completed(bind_texture_node(node, context, texture) for node in nodes))
                .bind(
                    lambda _: _capture(
                        destination, selected, context, loader, color_config, working_name, color_space or authored or working_name, storage or Storage(), size=size, origin=origin, extent=extent
                    )
                )
            )
    except (ExceptionFileMissing, ExceptionParseError, ImportError, LookupError, MemoryError, OSError, PyOpenColorIO.Exception, RuntimeError, TypeError, ValueError) as error:
        return Error(Fault.of(Reason.FAILED, document, error.with_traceback(None)))


def _capture(
    destination: Path,
    selected: Mapping[Pass, Output],
    context: GenContext,
    loader: _Textures,
    config: PyOpenColorIO.Config,
    working: str,
    delivery: str,
    storage: Storage,
    /,
    *,
    size: tuple[int, int],
    origin: tuple[float, float],
    extent: tuple[float, float],
) -> Outcome[Path]:
    renderer: object = import_module("MaterialX.PyMaterialXRenderMsl").MslRenderer.create(*size, BaseType.FLOAT)
    if not (isinstance(renderer, ShaderRenderer) and isinstance(renderer, _TextureSpace)):
        return Error(Fault.of(Reason.UNMET, type(renderer), member="texture-space rendering"))
    renderer.initialize()
    camera = renderer.getCamera()
    seq.iter(lambda apply: apply(Matrix44.IDENTITY))((camera.setWorldMatrix, camera.setViewMatrix, camera.setProjectionMatrix))
    textures = renderer.createImageHandler(loader)
    renderer.setImageHandler(textures)
    image = Image.create(*size, 4, BaseType.FLOAT)
    image.createResourceBuffer()
    start = Vector2(*origin)
    end = start + Vector2(*extent)
    generator = context.getShaderGenerator()
    pool = import_module("objc").autorelease_pool
    color = {item for item, output in selected.items() if output.isColorType() and item.role is PassRole.COLOR}
    identifier = named_space(config, delivery).map(PyOpenColorIO.ColorSpace.getInteropID).filter(bool)
    fields = identifier.map(lambda name: {"colorInteropID": name}).default_value({"oiio:ColorSpace": delivery})

    @cache
    def processor() -> Outcome[PyOpenColorIO.CPUProcessor]:
        return space_processor(config, working, delivery)

    def sampled(item: Pass) -> Outcome[NDArray[numpy.float32]]:
        output, channels = selected[item], len(item.channels)
        path = output.getNamePath()
        try:
            with pool():
                program = generator.generate(createValidName(path), output, context)
                block = program.getStage(PIXEL_STAGE).getUniformBlock(HW_PUBLIC_UNIFORMS)
                missing = next((port for port in block if port.getType().getName() == FILENAME_TYPE_STRING and port.getValueString() not in loader.images), None)
                if missing is not None:
                    return Error(Fault.of(Reason.UNMET, path, missing.getValueString(), member=missing.getPath() or "bound texture resource"))
                renderer.createProgram(program)
                renderer.renderTextureSpace(start, end)
                values = _pixels(renderer.captureImage(image))[..., :channels]
                return processor().map(lambda cpu: applied(cpu, values, straight=True)) if item in color else Ok(values.copy(order="C"))
        except (LookupError, MemoryError, RuntimeError, TypeError, ValueError) as error:
            return Error(Fault.of(Reason.FAILED, path, error.with_traceback(None)))

    try:
        return Multilayer.written(destination, tuple((item,) for item in selected), storage, size, {}, sampled, part_fields={(item,): fields for item in color})
    finally:
        textures.clearImageCache()


def _pixels(image: Image, /) -> NDArray[numpy.float32]:
    shape = (image.getHeight(), image.getWidth(), image.getChannelCount())
    address = image.getResourceBuffer()
    if not address:
        raise MemoryError(shape)
    return numpy.frombuffer((c_float * prod(shape)).from_address(address), dtype=numpy.float32).reshape(shape)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["baked"]
