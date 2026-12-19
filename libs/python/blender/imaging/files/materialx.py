"""Render MaterialX node graph outputs in texture space with Metal."""

from collections.abc import Callable, Mapping
from ctypes import c_float
from functools import cache, partial
from importlib import import_module
from math import prod
from pathlib import Path
import sys
from typing import override

from expression import Error, Ok, Some
from expression.collections import seq
from MaterialX import PyMaterialXCore
from MaterialX.PyMaterialXCore import (
    createDocument,
    createValidName,
    Document,
    ExceptionFoundCycle,
    FILENAME_TYPE_STRING,
    Input,
    LinearUnitConverter,
    Matrix44,
    Node,
    NodeDef,
    NodeGraph,
    Output,
    UnitConverterRegistry,
    Vector2,
)
from MaterialX.PyMaterialXFormat import ExceptionFileMissing, ExceptionParseError, FilePath, FileSearchPath, loadLibraries, readFromXmlFileBase, XmlReadOptions
from MaterialX.PyMaterialXGenMsl import MslShaderGenerator
from MaterialX.PyMaterialXGenShader import DefaultColorManagementSystem, GenContext, HW_PUBLIC_UNIFORMS, PIXEL_STAGE, UnitSystem
from MaterialX.PyMaterialXRender import BaseType, ExceptionRenderError, Image, ImageLoader
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO

from rasm.imaging.color.identifiers import named_space
from rasm.imaging.color.processors import REC709_SCENE, space_processor
from rasm.imaging.files.buffers import applied, unassociated
from rasm.imaging.files.formats import Storage
from rasm.imaging.files.images import display_pixels, headers, opened, read_pixels
from rasm.imaging.files.multilayer import Layer, Multilayer, Pass, PassRole
from rasm.records.faults import accumulated, completed, Fault, Outcome, Reason

if sys.platform == "darwin":
    from MaterialX.PyMaterialXRenderMsl import MslRenderer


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


def _pixels(image: Image, /) -> NDArray[numpy.float32]:
    shape = (image.getHeight(), image.getWidth(), image.getChannelCount())
    address = image.getResourceBuffer()
    if not address:
        raise MemoryError(shape)
    return numpy.frombuffer((c_float * prod(shape)).from_address(address), dtype=numpy.float32).reshape(shape)


def _texture(path: Path, layer: str, width: int, encoding: str | None, target: str, config: PyOpenColorIO.Config, /) -> Outcome[NDArray[numpy.float32]]:
    options = OpenImageIO.ImageSpec()
    options.attribute("oiio:UnassociatedAlpha", 1)

    def decoded(reader: OpenImageIO.ImageInput) -> Outcome[NDArray[numpy.float32]]:
        file = Multilayer(path=path, parts=dict(headers(reader)))
        layers = file.layers

        def names(item: Layer) -> tuple[str, str]:
            spec = file.parts[item.part]
            return item.name, spec.get_string_attribute("oiio:subimagename") or spec.get_string_attribute("name")

        groups = tuple(map(names, layers))
        wanted = (layer,) if layer else ("default", "rgba")
        matches = next((found for label in wanted if (found := tuple(item for group, item in zip(groups, layers, strict=True) if label in group))), layers if not layer and len(layers) == 1 else ())
        match matches:
            case (selected,):
                spec = file.parts[selected.part]
            case _:
                return Error(Fault.of(Reason.OUTSIDE, path, groups, member=layer or "one default or rgba layer"))

        if (layer or len(layers) > 1) and len(selected.channels) != width:
            return Error(Fault.of(Reason.OUTSIDE, path, selected.channels, member=f"{width} components in {layer}"))
        if spec.deep or spec.depth != 1:
            return Error(Fault.of(Reason.OUTSIDE, path, spec.depth, member="flat two-dimensional texture"))

        count = width if encoding is None else max(width, 3)
        indices = tuple(spec.channelindex(selected.qualified(channel)) for channel in selected.channels)
        alpha = spec.alpha_channel
        channels = (*indices[:count], *(index for index in (alpha,) if encoding is not None and index in indices[count:]))

        def converted(data: NDArray[numpy.float32]) -> Outcome[NDArray[numpy.float32]]:
            plane = data[..., :count]
            stored = plane.shape[-1]
            padding = tuple(float(index == 3) for index in range(stored, count))
            values = numpy.concatenate((plane, numpy.broadcast_to(numpy.asarray(padding, dtype=numpy.float32), (*plane.shape[:2], len(padding)))), axis=-1) if padding else plane
            if encoding is None:
                return Ok(values)
            tag = spec.get_string_attribute("colorInteropID") or spec.get_string_attribute("oiio:ColorSpace")
            fallback = target if config.filepathOnlyMatchesDefaultRule(str(path)) else config.getColorSpaceFromFilepath(str(path))[0]
            return space_processor(config, encoding or tag or fallback, target).map(lambda cpu: applied(cpu, values, straight=True, alpha_channel=-1)[..., :width])

        def placed(data: NDArray[numpy.float32]) -> Outcome[NDArray[numpy.float32]]:
            straight = unassociated(data, alpha_channel=channels.index(alpha)) if encoding is not None and alpha in channels and not spec.get_int_attribute("oiio:UnassociatedAlpha") else data
            return converted(straight).bind(partial(display_pixels, spec))

        return read_pixels(path, reader, spec, subimage=selected.part, channels=Some(channels)).bind(placed)

    return opened(path, decoded, options=Some(options))


def _located(paths: FileSearchPath, folder: str, value: str, /) -> FilePath:
    local = FileSearchPath()
    local.append(FilePath(str(Path(folder).parent)))
    local.append(paths)
    name = FilePath(value)
    found = local.find(name)
    return found if found.isAbsolute() else FilePath(str((Path(folder).parent / found.asString()).resolve()))


def _read(source: Document, path: FilePath, paths: FileSearchPath, /) -> None:
    def included(held: Document, name: FilePath, search: FileSearchPath, options: XmlReadOptions) -> None:
        found = search.find(name)
        options.parentXIncludes = (found.asString(), *options.parentXIncludes)
        readFromXmlFileBase(held, found, search, options)

    options = XmlReadOptions()
    options.readXIncludeFunction = included
    readFromXmlFileBase(source, path, paths, options)


def _prepare_file(paths: FileSearchPath, tile: int | None, port: Input, /) -> None:
    resolver = port.createStringResolver()
    if tile is not None:
        row, column = divmod(tile - 1001, 10)
        resolver.setUdimString(str(tile))
        resolver.setUvTileString(f"u{column + 1}_v{row + 1}")
    path = _located(paths, port.getActiveSourceUri(), port.getResolvedValueString(resolver))
    port.setSourceUri(port.getActiveSourceUri())
    port.setColorSpace(port.getActiveColorSpace())
    port.setFilePrefix("")
    port.setValueString(path.asString())


def _bind(node: Node, context: GenContext, register: Callable[[Path, str, int, str | None], Outcome[str]], working_space: str, /) -> Outcome[None]:
    definition = node.getDeclaration(context.getShaderGenerator().getTarget())
    if not isinstance(definition, NodeDef) or definition.getNodeGroup() not in {"texture2d", "texture3d"}:
        return Ok(None)

    def authored(name: str) -> Input | None:
        return node.getActiveInput(name) or definition.getActiveInput(name)

    def value(name: str) -> str:
        port = authored(name)
        return port.getValueString() if port is not None else ""

    fields = tuple(port for port in definition.getActiveInputs() if port.getType() == FILENAME_TYPE_STRING)
    default = authored("default")
    if not fields or default is None:
        return Ok(None)
    files = tuple(node.getActiveInput(port.getName()) or port for port in fields)
    if any(file.getConnectedOutput() or file.getConnectedNode() for file in files):
        return Error(Fault.of(Reason.OUTSIDE, node.getNamePath(), member="static texture filenames"))
    if not any(file.getValueString() for file in files):
        node.addInput("in", node.getType()).copyContentFrom(default)
        seq.iter(node.removeInput)(port.getName() for port in node.getInputs() if port.getName() != "in")
        node.removeAttribute(node.NODE_DEF_ATTRIBUTE)
        node.setCategory("dot")
        return Ok(None)
    if value("filtertype") == "cubic":
        return Error(Fault.of(Reason.OUTSIDE, node.getNamePath(), "cubic", member="Metal texture filters"))
    width = context.getTypeDesc(node.getType()).getSize()
    if "constant" in {value("uaddressmode"), value("vaddressmode")}:
        colors = tuple(float(value) for value in default.getValueString().split(",") if value)
        black_or_white = any(colors == (level,) * min(width, 3) + (1.0,) * max(width - 3, 0) for level in (0.0, 1.0))
        if default.getConnectedNode() or default.hasInterfaceName() or not black_or_white:
            return Error(Fault.of(Reason.OUTSIDE, node.getNamePath(), default.getValueString(), member="opaque black or white Metal border"))

    def bound(file: Input) -> Outcome[None]:
        if not file.getValueString():
            return Error(Fault.of(Reason.ABSENT, node.getNamePath(), member=file.getName()))
        encoding = file.getActiveColorSpace() if node.isColorType() else None
        space = None if encoding in {"data", "none", "raw"} else encoding

        def registered_image(name: str) -> None:
            port = node.getInput(file.getName()) or node.addInput(file.getName(), file.getType())
            port.setFilePrefix("")
            port.setValueString(name)
            port.setColorSpace("data" if space is None else working_space)

        return register(Path(file.getValueString()), value("layer"), width, space).map(registered_image)

    return completed(map(bound, files)).map(lambda _: None)


def baked(
    document: Path,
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
    """Renders independently named MaterialX outputs to float planes in one OpenEXR.

    UV origin and extent define the planar sample domain. Tile substitution selects
    a single source image and uses the supplied chart coordinates. Color texels
    enter scene-linear space before filtering. Color passes convert to the requested
    encoding after graph evaluation. Scalar and vector textures retain
    their ordered numeric components, including signed values and independent alpha.
    Blank image filenames evaluate the authored default. Named image layers select
    matching OIIO part or channel groups. Use the standalone Metal extra.

    Returns:
        The published EXR path or the fault from graph, texture, or output processing.
    """
    if sys.platform != "darwin":
        return Error(Fault.of(Reason.OUTSIDE, sys.platform, member="Metal"))
    try:
        defaults = import_module("MaterialX.main")
        pool = import_module("objc").autorelease_pool
        color_config = config or PyOpenColorIO.Config.CreateFromBuiltinConfig("cg-config-latest")
        paths = defaults.getDefaultDataSearchPath()
        seq.iter(lambda folder: paths.prepend(FilePath(str(folder.resolve()))))(reversed((document.parent, *search)))
        library, source = createDocument(), createDocument()
        loadLibraries(tuple(map(FilePath, defaults.getDefaultDataLibraryFolders())), paths, library)
        _read(source, FilePath(str(document.resolve())), paths)
        source.setDataLibrary(library)
        target_space = color_space or source.getActiveColorSpace() or REC709_SCENE
        destination_space = named_space(color_config, target_space)
        linear = destination_space.filter(lambda space: space.getEncoding() == "scene-linear" or space.isData()).or_else_with(lambda: named_space(color_config, PyOpenColorIO.ROLE_SCENE_LINEAR))
        target = linear.map(PyOpenColorIO.ColorSpace.getName).default_value(target_space)
        working_space = linear.map(PyOpenColorIO.ColorSpace.getInteropID).filter(bool).default_value(target)

        generator = MslShaderGenerator.create()
        context = GenContext(generator)
        context.registerSourceCodeSearchPath(paths)
        generator.registerTypeDefs(source)
        conversion = DefaultColorManagementSystem.create(generator.getTarget())
        conversion.loadLibrary(source)
        generator.setColorManagementSystem(conversion)
        registry, units = UnitConverterRegistry.create(), UnitSystem.create(generator.getTarget())
        seq.iter(lambda definition: registry.addUnitConverter(definition, LinearUnitConverter.create(definition)))(library.getUnitTypeDefs())
        units.loadLibrary(library)
        units.setUnitConverterRegistry(registry)
        generator.setUnitSystem(units)
        options = context.getOptions()
        options.fileTextureVerticalFlip = True
        options.targetDistanceUnit = distance_unit
        options.targetColorSpaceOverride = working_space

        def declared(path: str) -> Outcome[Output]:
            output = source.getDescendant(path)
            return Ok(output) if isinstance(output, Output) else Error(Fault.of(Reason.ABSENT, document, member=path))

        def render(registered: tuple[Output, ...]) -> Outcome[Path]:
            resolved = dict(zip(outputs, registered, strict=True))
            seq.iter(partial(_prepare_file, paths, tile))(port for port in source.traverseTree() if isinstance(port, Input) and port.getType() == FILENAME_TYPE_STRING and port.getValueString())

            def compound(node: Node) -> bool:
                implementation = node.getImplementation(generator.getTarget())
                return isinstance(implementation, NodeGraph) and implementation.getDocument() == source and len(implementation.getActiveOutputs()) == 1

            def inherited_files(node: Node) -> None:
                declaration = node.getDeclaration(generator.getTarget())
                if declaration is not None:
                    for port in declaration.getActiveInputs():
                        if port.getType() == FILENAME_TYPE_STRING and port.getValueString() and node.getActiveInput(port.getName()) is None:
                            node.addInput(port.getName(), port.getType()).copyContentFrom(port)

            seq.iter(inherited_files)(node for node in source.traverseTree() if isinstance(node, Node) and compound(node))
            seq.iter(lambda graph: graph.flattenSubgraphs(generator.getTarget(), compound))((source, *(graph for graph in source.getNodeGraphs() if graph.getNodeDef() is None)))
            loader = _Textures()

            @cache
            def texture(path: Path, layer: str, width: int, encoding: str | None, /) -> Outcome[str]:
                return _texture(path, layer, width, encoding, target, color_config).map(loader.register)

            nodes = {node.getNamePath(): node for output in resolved.values() for edge in output.traverseGraph() if isinstance(node := edge.getUpstreamElement(), Node)}

            def capture(_: tuple[None, ...]) -> Outcome[Path]:
                renderer = MslRenderer.create(*size, BaseType.FLOAT)
                renderer.initialize()
                camera = renderer.getCamera()
                seq.iter(lambda apply: apply(Matrix44.IDENTITY))((camera.setWorldMatrix, camera.setViewMatrix, camera.setProjectionMatrix))
                textures = renderer.createImageHandler(loader)
                renderer.setImageHandler(textures)
                target_image = Image.create(*size, 4, BaseType.FLOAT)
                target_image.createResourceBuffer()
                start = Vector2(*origin)
                end = start + Vector2(*extent)

                def sampled(item: Pass) -> Outcome[NDArray[numpy.float32]]:
                    output = resolved[item]
                    channels = len(item.channels)
                    kind = context.getTypeDesc(output.getType())
                    if not (1 <= channels <= 4 and kind.getSize() == channels and kind.getBaseType() == context.getTypeDesc("float").getBaseType()):
                        return Error(Fault.of(Reason.OUTSIDE, item, output.getType(), member=output.getNamePath()))
                    try:
                        with pool():
                            program = generator.generate(createValidName(output.getNamePath()), output, context)
                            block = program.getStage(PIXEL_STAGE).getUniformBlock(HW_PUBLIC_UNIFORMS)
                            missing = next((port for port in block if port.getType().getName() == FILENAME_TYPE_STRING and port.getValueString() not in loader.images), None)
                            if missing is not None:
                                return Error(Fault.of(Reason.UNREADABLE, missing.getValueString(), member=missing.getPath()))
                            renderer.createProgram(program)
                            renderer.renderTextureSpace(start, end)
                            image = renderer.captureImage(target_image)
                            values = _pixels(image)[..., :channels]
                            if item.role is PassRole.COLOR and output.isColorType():
                                return space_processor(color_config, target, target_space).map(lambda cpu: applied(cpu, values, straight=True))
                            return Ok(values.copy(order="C"))
                    except (ExceptionRenderError, MemoryError, PyMaterialXCore.Exception, RuntimeError, TypeError, ValueError) as error:
                        return Error(Fault.of(Reason.FAILED, output.getNamePath(), error.with_traceback(None)))

                try:
                    return Multilayer.written(destination, tuple((item,) for item in outputs), storage or Storage(), size, {}, sampled)
                finally:
                    textures.clearImageCache()

            return completed(_bind(node, context, texture, working_space) for node in nodes.values()).bind(capture)

        with pool():
            return accumulated(map(declared, outputs.values())).bind(render)
    except (
        ExceptionFileMissing,
        ExceptionFoundCycle,
        ExceptionParseError,
        ExceptionRenderError,
        ImportError,
        MemoryError,
        OSError,
        PyMaterialXCore.Exception,
        PyOpenColorIO.Exception,
        RuntimeError,
        TypeError,
        ValueError,
    ) as error:
        return Error(Fault.of(Reason.FAILED, document, error.with_traceback(None)))


__all__ = ["baked"]
