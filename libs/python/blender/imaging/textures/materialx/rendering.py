"""Outputs of a MaterialX node graph rendered in texture space with Metal, from a copy of the document prepared for it."""

from collections import Counter
from collections.abc import Callable, Collection, Iterable, Iterator, Mapping
from ctypes import c_float
from functools import cache, partial
from importlib import import_module
from itertools import starmap
from math import prod
from pathlib import Path
import sys
from typing import Final, override, Protocol, runtime_checkable

from expression import Error, Ok, option
from expression.collections import seq
from MaterialX.PyMaterialXCore import (
    Color3,
    Color4,
    createValidName,
    Document,
    FILENAME_TYPE_STRING,
    GraphElement,
    Input,
    InterfaceElement,
    LinearUnitConverter,
    Matrix44,
    MULTI_OUTPUT_TYPE_STRING,
    Node,
    NodeDef,
    NodeGraph,
    Output,
    PortElement,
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
from rasm.rasters.files.images import headers, opened, read_channels
from rasm.rasters.files.multilayer import Multilayer, Pass, PassRole
from rasm.records.faults import accumulated, completed, Fault, Outcome, Reason
from rasm.records.iterables import grouped
from rasm.textures.errors import TextureReason
from rasm.textures.materials.maps import CHART
from rasm.textures.materialx.documents import data_library, read_document, resolved_filename, search_path
from rasm.textures.materialx.networks import component_count, enclosing, is_connected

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

    A tile selects filenames through UDIM or UVTILE substitution, their images repeating so that any range of the
    chart finds them. Every UV map an output reads is the chart it lies on, and the header of its part names the map where it is one.
    Color texels enter scene-linear space before filtering, and color parts convert to the requested encoding after evaluation.
    Numeric components, signed values, and alpha retain their authored interpretation.
    A node whose implementation the document brings along runs as written, so its loops have to end.

    Returns:
        Published EXR path or a fault from graph, texture, or output processing.
    """
    match sys.platform:
        case "darwin":
            pass
        case platform:
            return Error(Fault.of(Reason.UNMET, platform, "MaterialX graphs render on a Mac", member="Metal"))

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
                    charts = {item: {CHART: name} for item, output in zip(outputs, registered, strict=True) for name in _map_read(item.layer, output).to_option().to_list() if name}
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
                        destination,
                        selected,
                        context,
                        loader,
                        color_config,
                        working_name,
                        color_space or authored or working_name,
                        storage or Storage(),
                        size=size,
                        origin=origin,
                        extent=extent,
                        fields=charts,
                    )
                )
            )
    except (ExceptionFileMissing, ExceptionParseError, ImportError, LookupError, MemoryError, OSError, PyOpenColorIO.Exception, RuntimeError, TypeError, ValueError) as error:
        return Error(Fault.of(Reason.FAILED, document, error.with_traceback(None)))


def chart_outputs(document: Document, names: Collection[str] = (), /) -> Outcome[tuple[dict[str, dict[Pass, str]], tuple[Fault, ...]]]:
    """Finds what a document can show over a flat chart of each UV map, adding each linked input of its shaders to it as an output of its own.

    An input goes by its name, as `base_color`, and an output by its own, or by its path. Where two share a name, what holds
    each stands before it. A normal map shows the picture it decodes, and an output that feeds a shader shows as the input it feeds.

    Args:
        document: Document of any program, which takes the outputs.
        names: What to show, everything where none is named.

    Returns:
        Passes with the outputs `bake_outputs` takes, by the UV map they lie on, blank for the default one, and each value
        left out as it follows a mesh or lies on several maps at once.
    """
    scopes = (document, *(graph for graph in document.getNodeGraphs() if graph.getDocument() is document and graph.getNodeDef() is None))

    def is_shown(port: PortElement, /) -> bool:
        return is_connected(port) and component_count(port.getType()) > 0 and port.getType() not in {"boolean", "integer"}

    def decoded(port: Input, /) -> Input:
        node = port.getConnectedNode()
        source = node.getInput("in") if node is not None and node.getCategory() == "normalmap" else None
        return port if source is None or not is_shown(source) else source

    shaders = (node for scope in scopes for node in scope.getNodes() if component_count(node.getType()) == 0 and node.getType() != MULTI_OUTPUT_TYPE_STRING)
    fed = tuple((node, port) for node in shaders for port in node.getInputs() if is_shown(port))
    feeding = {output.getNamePath() for _, port in fed if (output := port.getConnectedOutput()) is not None}
    rows = (
        *((port.getName(), node, decoded(port)) for node, port in fed),
        *((output.getName(), scope, output) for scope in scopes for output in scope.getOutputs() if is_shown(output) and output.getNamePath() not in feeding),
    )
    counts, subject = Counter(name for name, _, _ in rows), document.getSourceUri() or "The graph"
    labels = {(f"{owner.getName()}.{name}" if counts[name] > 1 and owner.getName() else name): ({name, port.getNamePath()}, port) for name, owner, port in rows}
    if not labels:
        return Error(Fault.of(Reason.ABSENT, subject, member="output or linked shader input"))
    if unknown := [name for name in names if not any(name == label or name in held for label, (held, _) in labels.items())]:
        return Error(Fault.of(Reason.OUTSIDE, subject, ", ".join(unknown), member=", ".join(labels)))

    def placed(label: str, port: PortElement, /) -> Output:
        if isinstance(port, Output):
            return port
        scope = enclosing(port)
        output = scope.addOutput(scope.createValidChildName(label), port.getType())
        output.copyContentFrom(port)
        return output

    outputs = {label: placed(label, port) for label, (held, port) in labels.items() if not names or not held.union((label,)).isdisjoint(names)}
    laid = {label: _map_read(label, output) for label, output in outputs.items()}
    left = tuple(fault for answer in laid.values() for fault in answer.swap().default_value(()))
    charts = grouped((name, (_pass(label, outputs[label]), outputs[label].getNamePath())) for label, answer in laid.items() for name in answer.to_option().to_list())
    match left:
        case (first, *rest) if not charts:
            return Error((first, *rest))
        case _:
            return Ok(({chart: dict(rows) for chart, rows in charts.items()}, left))


def _pass(label: str, output: Output, /) -> Pass:
    channels = ("RGBA" if output.isColorType() else "XYZW")[: component_count(output.getType())]
    return Pass(layer=label, channels=tuple(channels), role=PassRole.COLOR if output.isColorType() else PassRole.DATA)


def _chart(node: Node, /) -> str | None:
    """Names the UV map a node reads, blank for the default one, which USD calls `st`, and nothing for a node that reads none."""
    stated = {"texcoord": "index", "geompropvalue": "geomprop", "UsdPrimvarReader": "varname"}.get(node.getCategory())
    if stated is None or (node.getCategory() != "texcoord" and node.getType() != "vector2"):
        return None
    port = node.getInput(stated)
    name = "" if port is None else option.of_optional(port.getInterfaceInput()).default_value(port).getValueString()
    return "" if name in {"0", "st"} else name


def _map_read(label: str, output: Output, /) -> Outcome[str]:
    """Names the one UV map a value lies on, blank for the default one and where it reads none, or says why it lies on no such map."""
    read = dict.fromkeys(_read_of_mesh(output))
    match [name for name in read if name is not None]:
        case names if len(names) < len(read):
            return Error(Fault.of(TextureReason.OMITTED, "A flat chart", "It follows the shape or a property of a mesh", member=label))
        case []:
            return Ok("")
        case [name]:
            return Ok(name)
        case names:
            maps = ", ".join(name or "the default one" for name in names)
            return Error(Fault.of(TextureReason.OMITTED, "A flat chart", f"It lies on {len(names)} UV maps at once, {maps}", member=label))


def _read_of_mesh(output: Output, /) -> Iterator[str | None]:
    """Names a UV map at each node that reads one, and gives `None` for anything else of a mesh, stated or by the default of an input left open."""
    for node in reachable_nodes((output,)):
        if (chart := _chart(node)) is not None:
            yield chart
        elif (definition := node.getNodeDef()) is not None:
            opened = (port.getDefaultGeomPropString() for port in definition.getActiveInputs() if node.getActiveInput(port.getName()) is None)
            yield from ("" if name == "UV0" else None for name in opened if name)
            if definition.getNodeGroup() == "geometric":
                yield None
            if isinstance(body := definition.getImplementation(), NodeGraph):
                for inner in body.getActiveOutputs():
                    yield from _read_of_mesh(inner)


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
    fields: Mapping[Pass, Mapping[str, str]],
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
    encoded = identifier.map(lambda name: {"colorInteropID": name}).default_value({"oiio:ColorSpace": delivery})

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
        parts: dict[tuple[Pass, ...], dict[str, str]] = {(item,): {**fields.get(item, {}), **(encoded if item in color else {})} for item in selected}
        return Multilayer.written(destination, tuple(parts), storage, size, {}, sampled, part_fields=parts)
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

    def decoded(reader: OpenImageIO.ImageInput) -> Outcome[NDArray[numpy.float32]]:
        parts = dict(headers(reader))
        layers = Multilayer(path=path, parts=parts).layers
        names = tuple((item, {item.name, item.title}) for item in layers)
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

        ruled = target if config.filepathOnlyMatchesDefaultRule(str(path)) else config.getColorSpaceFromFilepath(str(path))[0]
        tagged = spec.get_string_attribute("colorInteropID") or spec.get_string_attribute("oiio:ColorSpace") or ruled
        encoded = tagged if encoding is not None and not encoding else encoding
        numeric = encoded is None or named_space(config, encoded).filter(PyOpenColorIO.ColorSpace.isData).is_some()
        indices = tuple(spec.channelindex(selected.qualified(channel)) for channel in selected.channels)
        count, alpha = min(width, len(indices)), spec.alpha_channel
        channels = (*indices[:count], *((alpha,) if not numeric and alpha in indices[count:] else ()))
        plane = read_channels(path, reader, spec, subimage=selected.part, channels=channels, window=(spec.full_x, spec.full_y, spec.full_width, spec.full_height))
        if encoded is None or numeric:
            return plane

        declared_alpha = channels.index(alpha) if alpha in channels else -1
        associated = declared_alpha >= 0 and not spec.get_int_attribute("oiio:UnassociatedAlpha")
        alpha_channel = 3 if declared_alpha < 0 and width == len(channels) == 4 else declared_alpha

        def converted(cpu: PyOpenColorIO.CPUProcessor, data: NDArray[numpy.float32]) -> NDArray[numpy.float32]:
            straight = unassociated(data, alpha_channel=alpha_channel) if associated else data
            return applied(cpu, rgba(straight, alpha_channel=alpha_channel), straight=True)[..., :width]

        return space_processor(config, encoded, target).bind(lambda cpu: plane.map(partial(converted, cpu)))

    return opened(path, decoded, straight=True)


def limited_octaves(nodes: Iterable[Node], context: GenContext, /) -> Outcome[None]:
    """Adds up the octaves of fractal noise one pixel evaluates, twice in noise of 2 or 4 lanes, against what one GPU command finishes in time.

    Returns:
        Fault naming the file and node where another node drives the count, or the largest node where the sum is too high.
    """

    def counted(node: Node, port: Input, /) -> Outcome[tuple[int, str]]:
        place, held = f"{node.getActiveSourceUri()}:{node.getNamePath()}", option.of_optional(port.getInterfaceInput()).default_value(port)
        if isinstance(count := held.getValue(), int) and not is_connected(held):
            return Ok((max(count, 0) * (2 - context.getTypeDesc(node.getType()).getSize() % 2), place))
        return Error(Fault.of(Reason.OUTSIDE, place, held.getNodeName() or held.getNodeGraphString() or held.getValueString(), member="a constant count of octaves"))

    def stated(node: Node, /) -> Input | None:
        return next((port for owner in (node, node.getNodeDef()) if owner is not None and (port := owner.getInput("octaves")) is not None), None)

    counts = completed(counted(node, port) for node in nodes if (port := stated(node)) is not None)
    return counts.filter_with(
        lambda held: sum(count for count, _ in held) <= _MOST_OCTAVES,
        lambda held: Fault.of(Reason.OUTSIDE, max(held)[1], sum(count for count, _ in held), member=f"at most {_MOST_OCTAVES} octaves of noise for one pixel"),
    ).map(lambda _: None)


def _texture_definition(node: Node, target: str, /) -> NodeDef | None:
    definition = node.getDeclaration(target)
    return definition if isinstance(definition, NodeDef) and definition.getNodeGroup() in {"texture2d", "texture3d"} else None


def expand_graph(source: Document, library: Document, context: GenContext, paths: FileSearchPath, tile: int | None, outputs: tuple[Output, ...], /) -> None:
    """Reads every UV map from the one chart, anchors filename and color ports, bridges subgraph outputs, and flattens texture-bearing subgraphs."""
    target = context.getShaderGenerator().getTarget()

    def charted(node: Node) -> None:
        seq.iter(node.removeInput)(tuple(port.getName() for port in node.getInputs()))
        node.removeAttribute(node.NODE_DEF_ATTRIBUTE)
        node.setCategory("texcoord")

    seq.iter(charted)(tuple(node for node in source.traverseTree() if isinstance(node, Node) and _chart(node) is not None))

    def anchored(port: Input) -> None:
        if port.getType() == FILENAME_TYPE_STRING and port.getValueString():
            if tile is not None and isinstance(holder := port.getParent(), InterfaceElement) and any(token in port.getValueString() for token in (UDIM_TOKEN, UV_TILE_TOKEN)):
                stated = (holder.getInput(name) for name in ("uaddressmode", "vaddressmode"))
                seq.iter(lambda mode: mode.setValueString("periodic"))(mode for mode in stated if mode is not None)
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
        implementation, definition = node.getImplementation(target), node.getNodeDef(target)
        if not isinstance(implementation, NodeGraph) or definition is None:
            return False
        name = implementation.getNamePath()
        if not (implementations[name] if name in implementations else implementations.setdefault(name, prepared(implementation))):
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

    graph, place = node.getParent(), node.getNamePath()
    declaration = graph.getDeclaration(target) if isinstance(graph, NodeGraph) else None

    def authored(port: Input) -> Input:
        port = node.getActiveInput(port.getName()) or port
        if not port.hasInterfaceName():
            return port
        return option.of_optional(port.getInterfaceInput()).default_with(lambda: (declaration.getActiveInput(port.getInterfaceName()) if declaration is not None else None) or port)

    ports = {port.getName(): authored(port) for port in definition.getActiveInputs()}
    files = {name: port for name, port in ports.items() if port.getType() == FILENAME_TYPE_STRING}
    default = ports.get("default")
    if not files or default is None:
        return Ok(None)
    if any(map(is_connected, files.values())):
        return Error(Fault.of(Reason.OUTSIDE, place, member="static texture filenames"))
    if not any(file.getValueString() for file in files.values()):
        node.addInput("in", node.getType()).copyContentFrom(node.getActiveInput("default") or default)
        seq.iter(node.removeInput)(port.getName() for port in node.getInputs() if port.getName() != "in")
        node.removeAttribute(node.NODE_DEF_ATTRIBUTE)
        node.setCategory("dot")
        return Ok(None)
    samplers = {name: ports[name] for name in ("uaddressmode", "vaddressmode", "filtertype", "layer") if name in ports}
    settings, width = {name: port.getValueString() for name, port in samplers.items()}, context.getTypeDesc(node.getType()).getSize()
    if any(map(is_connected, samplers.values())):
        return Error(Fault.of(Reason.OUTSIDE, place, member="static texture address and filter modes"))
    if settings.get("filtertype") == "cubic":
        return Error(Fault.of(Reason.OUTSIDE, place, "cubic", member="Metal texture filters"))
    if "constant" in {settings.get("uaddressmode"), settings.get("vaddressmode")}:
        colors = tuple(numpy.asarray(default.getValue(), dtype=numpy.float32).ravel())
        if is_connected(default) or not any(colors == (level,) * min(width, 3) + (1.0,) * max(width - 3, 0) for level in (0.0, 1.0)):
            return Error(Fault.of(Reason.OUTSIDE, place, default.getValueString(), member="opaque black or white Metal border"))
        samplers["default"] = default
    for name, port in samplers.items():
        if (stated := node.getInput(name)) is not None and stated.hasInterfaceName():
            stated.copyContentFrom(port)

    def bound(name: str, file: Input) -> Outcome[None]:
        filename = file.getValueString()
        if not filename or UDIM_TOKEN in filename or UV_TILE_TOKEN in filename:
            return Error(Fault.of(Reason.ABSENT, place, filename, member=f"resolved {name}"))
        encoding = file.getActiveColorSpace() if node.isColorType() else None
        space = None if encoding in {"data", "none", "raw"} else encoding

        def install(resource: str) -> None:
            port = node.getInput(name) or node.addInput(name, file.getType())
            port.setConnectedInterfaceName("")
            port.setFilePrefix("")
            port.setValueString(resource)
            port.setColorSpace("data")

        return register(Path(filename), settings.get("layer", ""), width, space).map(install)

    return completed(starmap(bound, files.items())).map(lambda _: None)


def linearize_literals(nodes: Iterable[Node], config: PyOpenColorIO.Config, working_name: str, /) -> Outcome[None]:
    """Converts authored color literal inputs on `nodes` from their active color space into `working_name`."""
    converting = cache(lambda encoding: space_processor(config, encoding, working_name))

    def linearized(port: Input) -> Outcome[None]:
        if not isinstance(color := port.getValue(), Color3 | Color4):
            return Error(Fault.of(Reason.INVALID, port.getNamePath(), port.getValueString()))
        channels = [color[index] for index in range(len(color))]

        def apply(processor: PyOpenColorIO.CPUProcessor) -> None:
            if not processor.isNoOp():
                port.setValueString(", ".join(map(str, (*processor.applyRGB(channels[:3]), *channels[3:]))))
            port.setColorSpace("data")

        return converting(port.getActiveColorSpace()).map(apply)

    inputs = (option.of_optional(port.getInterfaceInput()).default_value(port) for node in nodes for port in node.getInputs())
    literals = {port.getNamePath(): port for port in inputs if port.isColorType() and port.hasValueString() and port.getActiveColorSpace() not in {"", "none", "data", "raw"}}
    return completed(map(linearized, literals.values())).map(lambda _: None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["bake_outputs", "chart_outputs"]
