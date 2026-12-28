"""Outputs of a MaterialX node graph rendered in texture space with Metal, from a copy of the document prepared for it."""

from collections.abc import Callable, Iterable, Mapping
from ctypes import c_float
from functools import cache, partial
from importlib import import_module
from itertools import starmap
from math import prod
from pathlib import Path
import sys
from typing import Final, override, Protocol, runtime_checkable

from expression import Error, Ok, option, Some
from expression.collections import seq
from MaterialX.PyMaterialXCore import (
    Color3,
    Color4,
    createValidName,
    Document,
    FILENAME_TYPE_STRING,
    GraphElement,
    Input,
    LinearUnitConverter,
    Matrix44,
    Node,
    NodeDef,
    NodeGraph,
    Output,
    TypedValue_float,
    UDIM_TOKEN,
    UnitConverterRegistry,
    UV_TILE_TOKEN,
    Vector2,
)
from MaterialX.PyMaterialXFormat import ExceptionFileMissing, ExceptionParseError, FilePath, FileSearchPath
from MaterialX.PyMaterialXGenMsl import MslShaderGenerator
from MaterialX.PyMaterialXGenShader import DefaultColorManagementSystem, GenContext, HW_PUBLIC_UNIFORMS, PIXEL_STAGE, UnitSystem
from MaterialX.PyMaterialXRender import BaseType, Image, ImageHandler, ImageLoader, ShaderRenderer
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO

from rasm.rasters.color.processors import named_space, REC709_SCENE, space_processor
from rasm.rasters.files.buffers import applied, rgba, unassociated
from rasm.rasters.files.formats import Storage
from rasm.rasters.files.images import display_pixels, headers, opened, read_pixels
from rasm.rasters.files.multilayer import Multilayer, Pass, PassRole
from rasm.records.faults import accumulated, completed, Fault, Outcome, Reason
from rasm.textures.materialx.documents import data_library, read_document, resolved_filename, search_path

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


# --- [VALUES] ---------------------------------------------------------------------------

_MOST_OCTAVES: Final = 256

# --- [OPERATIONS] -----------------------------------------------------------------------


def bake_outputs(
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
            source = document.copy() if isinstance(document, Document) else read_document(document, search=search)
            library = copied(source.getDataLibrary() or data_library())
            source.setDataLibrary(library)
            folder = Path(source.getSourceUri()).parent
            paths = search_path((folder, *search))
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
    renderer: ShaderRenderer = import_module("MaterialX.PyMaterialXRenderMsl").MslRenderer.create(*size, BaseType.FLOAT)
    if not isinstance(renderer, _TextureSpace):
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


def reachable_nodes(outputs: Iterable[Output], /) -> tuple[Node, ...]:
    """Returns distinct upstream nodes reachable from `outputs` in graph traversal order."""
    return tuple({node.getNamePath(): node for output in outputs for edge in output.traverseGraph() if isinstance(node := edge.getUpstreamElement(), Node)}.values())


def read_texture(path: Path, layer: str, width: int, encoding: str | None, target: str, config: PyOpenColorIO.Config, /) -> Outcome[NDArray[numpy.float32]]:
    """Reads a flat two-dimensional texture layer on its display window, converting color encodings into `target`."""
    options = OpenImageIO.ImageSpec()
    options.attribute("oiio:UnassociatedAlpha", 1)

    def decoded(reader: OpenImageIO.ImageInput) -> Outcome[NDArray[numpy.float32]]:
        parts = dict(headers(reader))
        layers = Multilayer(path=path, parts=parts).layers
        names = tuple((item, {item.name, parts[item.part].get_string_attribute("oiio:subimagename") or parts[item.part].get_string_attribute("name")}) for item in layers)
        matches = next((found for name in ((layer,) if layer else ("default", "rgba")) if (found := tuple(item for item, aliases in names if name in aliases))), () if layer else layers)
        match matches:
            case (selected,):
                spec = parts[selected.part]
            case _:
                return Error(Fault.of(Reason.OUTSIDE, path, tuple(name for _, aliases in names for name in sorted(aliases)), member=layer or "one default or rgba layer"))
        if (layer or len(layers) > 1) and len(selected.channels) != width:
            return Error(Fault.of(Reason.OUTSIDE, path, selected.channels, member=f"{width} components in {layer or selected.name}"))
        if spec.deep or spec.depth != 1:
            return Error(Fault.of(Reason.OUTSIDE, path, spec.depth, member="flat two-dimensional texture"))

        encoded = (
            (
                spec.get_string_attribute("colorInteropID")
                or spec.get_string_attribute("oiio:ColorSpace")
                or (target if config.filepathOnlyMatchesDefaultRule(str(path)) else config.getColorSpaceFromFilepath(str(path))[0])
            )
            if encoding is not None and not encoding
            else encoding
        )
        numeric = encoded is None or named_space(config, encoded).filter(PyOpenColorIO.ColorSpace.isData).is_some()
        indices = tuple(spec.channelindex(selected.qualified(channel)) for channel in selected.channels)
        count, alpha = min(width, len(indices)), spec.alpha_channel
        channels = (*indices[:count], *((alpha,) if not numeric and alpha in indices[count:] else ()))
        plane = read_pixels(path, reader, spec, subimage=selected.part, channels=Some(channels))
        if encoded is None or numeric:
            return plane.bind(partial(display_pixels, spec))

        declared_alpha = channels.index(alpha) if alpha in channels else -1
        associated = declared_alpha >= 0 and not spec.get_int_attribute("oiio:UnassociatedAlpha")
        alpha_channel = 3 if declared_alpha < 0 and width == len(channels) == 4 else declared_alpha

        def converted(cpu: PyOpenColorIO.CPUProcessor, data: NDArray[numpy.float32]) -> NDArray[numpy.float32]:
            straight = unassociated(data, alpha_channel=alpha_channel) if associated else data
            return applied(cpu, rgba(straight, alpha_channel=alpha_channel), straight=True)[..., :width]

        return space_processor(config, encoded, target).bind(lambda cpu: plane.map(partial(converted, cpu))).bind(partial(display_pixels, spec))

    return opened(path, decoded, options=Some(options))


def _connected(port: Input, /) -> bool:
    return bool(port.getNodeName() or port.getNodeGraphString() or port.getOutputString())


def limited_octaves(nodes: Iterable[Node], context: GenContext, /) -> Outcome[None]:
    """Adds up the octaves of fractal noise one pixel evaluates, twice in noise of 2 or 4 lanes, against what one GPU command finishes in time.

    Returns:
        Fault naming the file and node where another node drives the count, or the largest node where the sum is too high.
    """

    def counted(node: Node, port: Input, /) -> Outcome[tuple[int, str]]:
        place = f"{node.getActiveSourceUri()}:{node.getNamePath()}"
        match port.getValue():
            case int(count) if not _connected(port):
                return Ok((max(count, 0) * (2 - context.getTypeDesc(node.getType()).getSize() % 2), place))
            case _:
                return Error(Fault.of(Reason.OUTSIDE, place, port.getNodeName() or port.getNodeGraphString() or port.getValueString(), member="a constant count of octaves"))

    def summed(counts: tuple[tuple[int, str], ...], /) -> Outcome[None]:
        octaves = sum(count for count, _ in counts)
        return Ok(None) if octaves <= _MOST_OCTAVES else Error(Fault.of(Reason.OUTSIDE, max(counts)[1], octaves, member=f"at most {_MOST_OCTAVES} octaves of noise for one pixel"))

    stated = ((node, next((port for owner in (node, node.getNodeDef()) if owner is not None and (port := owner.getInput("octaves")) is not None), None)) for node in nodes)
    return completed(counted(node, option.of_optional(port.getInterfaceInput()).default_value(port)) for node, port in stated if port is not None).bind(summed)


def _texture_definition(node: Node, target: str, /) -> NodeDef | None:
    definition = node.getDeclaration(target)
    return definition if isinstance(definition, NodeDef) and definition.getNodeGroup() in {"texture2d", "texture3d"} else None


def expand_graph(source: Document, library: Document, context: GenContext, paths: FileSearchPath, tile: int | None, outputs: tuple[Output, ...], /) -> None:
    """Anchors filename and color ports, bridges subgraph outputs, and flattens texture-bearing subgraphs."""
    target = context.getShaderGenerator().getTarget()

    def anchored(port: Input) -> None:
        if port.getType() == FILENAME_TYPE_STRING and port.getValueString():
            port.setSourceUri(port.getActiveSourceUri())
            port.setColorSpace(port.getActiveColorSpace())
            port.setValueString(resolved_filename(port, paths, tile=tile))
            port.setFilePrefix("")
        if port.isColorType() and port.hasValueString():
            port.setColorSpace(port.getActiveColorSpace())

    libraries = seq.unfold(lambda held: option.of_optional(held).map(lambda document: (document, document.getDataLibrary())))(library)
    seq.iter(anchored)(port for document in (source, *libraries) for port in document.traverseTree() if isinstance(port, Input))

    def bridge(graph: GraphElement, output: Output) -> None:
        node = graph.addNode("dot", graph.createValidChildName(output.getName()), output.getType())
        node.addInput("in", output.getType()).copyContentFrom(output)
        output.setConnectedNode(node)
        output.setOutputString("")

    def prepared(graph: NodeGraph) -> bool:
        selected = graph.getActiveOutputs()
        nodes = reachable_nodes(selected)
        contained = {node.getNamePath() for node in nodes if compound(node)}
        if not (graph.getDocument() is source or contained or any(_texture_definition(node, target) is not None for node in nodes)):
            return False
        graph.flattenSubgraphs(target, lambda node: node.getNamePath() in contained)
        seq.iter(partial(bridge, graph))(output for output in selected if output.getConnectedNode() is not None or output.getConnectedOutput() is not None)
        return True

    implementations: dict[str, bool] = {}

    def compound(node: Node) -> bool:
        implementation = node.getImplementation(target)
        if not isinstance(implementation, NodeGraph) or (definition := node.getNodeDef(target)) is None:
            return False
        name = implementation.getNamePath()
        if name not in implementations:
            implementations[name] = prepared(implementation)
        if not implementations[name]:
            return False
        for port in definition.getActiveInputs():
            if port.hasValueString() and not port.hasDefaultGeomPropString() and node.getActiveInput(port.getName()) is None:
                node.addInput(port.getName(), port.getType()).copyContentFrom(port)
        return True

    graphs = (source, *(graph for graph in source.getNodeGraphs() if graph.getDocument() is source))
    for graph in graphs:
        seq.iter(partial(bridge, graph))(output for output in graph.getOutputs() if output.hasNodeGraphString())
    reachable = {node.getNamePath() for node in reachable_nodes(outputs)}
    seq.iter(lambda graph: graph.flattenSubgraphs(target, lambda node: node.getNamePath() in reachable and compound(node)))(graphs)


def bind_texture_node(node: Node, context: GenContext, register: Callable[[Path, str, int, str | None], Outcome[str]], /) -> Outcome[None]:
    """Validates a texture node's sampler settings and binds resolved image resources through `register`."""
    target = context.getShaderGenerator().getTarget()
    definition = _texture_definition(node, target)
    if definition is None:
        return Ok(None)

    graph = node.getParent()
    declaration = graph.getDeclaration(target) if isinstance(graph, NodeGraph) else None

    def authored(port: Input) -> Input:
        port = node.getActiveInput(port.getName()) or port
        if not port.hasInterfaceName():
            return port
        return option.of_optional(port.getInterfaceInput()).default_with(lambda: (declaration.getActiveInput(port.getInterfaceName()) if declaration is not None else None) or port)

    ports = {port.getName(): authored(port) for port in definition.getActiveInputs()}

    def value(name: str) -> str:
        return ports[name].getValueString() if name in ports else ""

    files = {name: port for name, port in ports.items() if port.getType() == FILENAME_TYPE_STRING}
    default = ports.get("default")
    if not files or default is None:
        return Ok(None)
    if any(map(_connected, files.values())):
        return Error(Fault.of(Reason.OUTSIDE, node.getNamePath(), member="static texture filenames"))
    if not any(file.getValueString() for file in files.values()):
        node.addInput("in", node.getType()).copyContentFrom(node.getActiveInput("default") or default)
        seq.iter(node.removeInput)(port.getName() for port in node.getInputs() if port.getName() != "in")
        node.removeAttribute(node.NODE_DEF_ATTRIBUTE)
        node.setCategory("dot")
        return Ok(None)
    samplers = tuple((name, ports[name]) for name in ("uaddressmode", "vaddressmode", "filtertype", "layer") if name in ports)
    if any(_connected(port) for _, port in samplers):
        return Error(Fault.of(Reason.OUTSIDE, node.getNamePath(), member="static texture address and filter modes"))
    if value("filtertype") == "cubic":
        return Error(Fault.of(Reason.OUTSIDE, node.getNamePath(), "cubic", member="Metal texture filters"))
    width = context.getTypeDesc(node.getType()).getSize()
    if "constant" in {value("uaddressmode"), value("vaddressmode")}:
        colors = tuple(numpy.asarray(default.getValue(), dtype=numpy.float32).ravel())
        if _connected(default) or not any(colors == (level,) * min(width, 3) + (1.0,) * max(width - 3, 0) for level in (0.0, 1.0)):
            return Error(Fault.of(Reason.OUTSIDE, node.getNamePath(), default.getValueString(), member="opaque black or white Metal border"))
        samplers = (*samplers, ("default", default))
    for name, port in samplers:
        if (authored_port := node.getInput(name)) is not None and authored_port.hasInterfaceName():
            authored_port.copyContentFrom(port)

    def bound(name: str, file: Input) -> Outcome[None]:
        filename = file.getValueString()
        if not filename or UDIM_TOKEN in filename or UV_TILE_TOKEN in filename:
            return Error(Fault.of(Reason.ABSENT, node.getNamePath(), filename, member=f"resolved {name}"))
        encoding = file.getActiveColorSpace() if node.isColorType() else None
        space = None if encoding in {"data", "none", "raw"} else encoding

        def install(resource: str) -> None:
            port = node.getInput(name) or node.addInput(name, file.getType())
            port.setConnectedInterfaceName("")
            port.setFilePrefix("")
            port.setValueString(resource)
            port.setColorSpace("data")

        return register(Path(filename), value("layer"), width, space).map(install)

    return completed(starmap(bound, files.items())).map(lambda _: None)


def linearize_literals(nodes: Iterable[Node], config: PyOpenColorIO.Config, working_name: str, /) -> Outcome[None]:
    """Converts authored color literal inputs on `nodes` from their active color space into `working_name`."""

    @cache
    def literal_processor(encoding: str) -> Outcome[PyOpenColorIO.CPUProcessor]:
        return space_processor(config, encoding, working_name)

    def linearized(port: Input) -> Outcome[None]:
        match port.getValue():
            case Color3() | Color4() as color:
                channels = [color[index] for index in range(len(color))]
            case _:
                return Error(Fault.of(Reason.INVALID, port.getNamePath(), port.getValueString()))

        def apply(processor: PyOpenColorIO.CPUProcessor) -> None:
            if not processor.isNoOp():
                port.setValueString(", ".join(map(str, (*processor.applyRGB(channels[:3]), *channels[3:]))))
            port.setColorSpace("data")

        return literal_processor(port.getActiveColorSpace()).map(apply)

    inputs = (option.of_optional(port.getInterfaceInput()).default_value(port) for node in nodes for port in node.getInputs())
    literals = {port.getNamePath(): port for port in inputs if port.isColorType() and port.hasValueString() and port.getActiveColorSpace() not in {"", "none", "data", "raw"}}
    return completed(map(linearized, literals.values())).map(lambda _: None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["bake_outputs"]
