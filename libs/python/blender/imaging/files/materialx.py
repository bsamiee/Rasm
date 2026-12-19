"""Render MaterialX node graph outputs in texture space with Metal."""

from collections.abc import Callable, Iterable, Mapping
from ctypes import c_float
from functools import cache, partial
from importlib import import_module
from itertools import starmap
from math import prod
from pathlib import Path
import sys
from typing import override

from expression import Error, Ok, option, Some
from expression.collections import seq
from MaterialX import PyMaterialXCore
from MaterialX.PyMaterialXCore import (
    Color3,
    Color4,
    createValidName,
    Document,
    ExceptionFoundCycle,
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
from rasm.imaging.files.materialx_source import materialx_document, materialx_filename, materialx_library, materialx_search
from rasm.imaging.files.multilayer import Multilayer, Pass, PassRole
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
        parts = dict(headers(reader))
        layers = Multilayer(path=path, parts=parts).layers
        names = tuple((item.name, parts[item.part].get_string_attribute("oiio:subimagename") or parts[item.part].get_string_attribute("name")) for item in layers)
        wanted = (layer,) if layer else ("default", "rgba")
        matches = next((found for name in wanted if (found := tuple(item for group, item in zip(names, layers, strict=True) if name in group))), layers if not layer else ())
        match matches:
            case (selected,):
                spec = parts[selected.part]
            case _:
                return Error(Fault.of(Reason.OUTSIDE, path, names, member=layer or "one default or rgba layer"))
        if (layer or len(layers) > 1) and len(selected.channels) != width:
            return Error(Fault.of(Reason.OUTSIDE, path, selected.channels, member=f"{width} components in {layer or selected.name}"))
        if spec.deep or spec.depth != 1:
            return Error(Fault.of(Reason.OUTSIDE, path, spec.depth, member="flat two-dimensional texture"))

        encoded = encoding
        if encoding is not None and not encoding:
            header = spec.get_string_attribute("colorInteropID") or spec.get_string_attribute("oiio:ColorSpace")
            encoded = header or (target if config.filepathOnlyMatchesDefaultRule(str(path)) else config.getColorSpaceFromFilepath(str(path))[0])
        numeric = encoded is None or named_space(config, encoded).filter(PyOpenColorIO.ColorSpace.isData).is_some()
        indices = tuple(spec.channelindex(selected.qualified(channel)) for channel in selected.channels)
        count, alpha = min(width, len(indices)), spec.alpha_channel
        channels = (*indices[:count], *((alpha,) if not numeric and alpha in indices[count:] else ()))
        plane = read_pixels(path, reader, spec, subimage=selected.part, channels=Some(channels))
        if encoded is None or numeric:
            return plane.bind(partial(display_pixels, spec))

        def converted(cpu: PyOpenColorIO.CPUProcessor, data: NDArray[numpy.float32]) -> NDArray[numpy.float32]:
            straight = unassociated(data, alpha_channel=channels.index(alpha)) if alpha in channels and not spec.get_int_attribute("oiio:UnassociatedAlpha") else data
            colors = numpy.pad(straight[..., :count], ((0, 0), (0, 0), (0, max(0, 3 - count))))
            return applied(cpu, colors, straight=True, alpha_channel=-1)

        return space_processor(config, encoded, target).bind(lambda cpu: plane.map(partial(converted, cpu))).bind(partial(display_pixels, spec))

    return opened(path, decoded, options=Some(options))


def _nodes(outputs: Iterable[Output], /) -> tuple[Node, ...]:
    return tuple({node.getNamePath(): node for output in outputs for edge in output.traverseGraph() if isinstance(node := edge.getUpstreamElement(), Node)}.values())


def _texture_definition(node: Node, target: str, /) -> NodeDef | None:
    definition = node.getDeclaration(target)
    return definition if isinstance(definition, NodeDef) and definition.getNodeGroup() in {"texture2d", "texture3d"} else None


def _expanded(source: Document, library: Document, context: GenContext, paths: FileSearchPath, tile: int | None, outputs: tuple[Output, ...], /) -> None:
    target = context.getShaderGenerator().getTarget()

    def anchored(port: Input) -> None:
        if port.getType() == FILENAME_TYPE_STRING and port.getValueString():
            port.setSourceUri(port.getActiveSourceUri())
            port.setColorSpace(port.getActiveColorSpace())
            port.setValueString(materialx_filename(port, paths, tile=tile))
            port.setFilePrefix("")
        if port.isColorType() and port.hasValueString():
            port.setColorSpace(port.getActiveColorSpace())

    seq.iter(anchored)(port for document in (source, library) for port in document.traverseTree() if isinstance(port, Input))

    def bridge(graph: GraphElement, output: Output) -> None:
        node = graph.addNode("dot", graph.createValidChildName(output.getName()), output.getType())
        node.addInput("in", output.getType()).copyContentFrom(output)
        output.setConnectedNode(node)
        output.setOutputString("")

    def prepared(graph: NodeGraph) -> bool:
        selected = graph.getActiveOutputs()
        nodes = _nodes(selected)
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

    graphs = (source, *source.getNodeGraphs())
    for graph in graphs:
        seq.iter(partial(bridge, graph))(output for output in graph.getOutputs() if output.hasNodeGraphString())
    reachable = {node.getNamePath() for node in _nodes(outputs)}
    seq.iter(lambda graph: graph.flattenSubgraphs(target, lambda node: node.getNamePath() in reachable and compound(node)))(graphs)


def _bind(node: Node, context: GenContext, register: Callable[[Path, str, int, str | None], Outcome[str]], /) -> Outcome[None]:
    definition = _texture_definition(node, context.getShaderGenerator().getTarget())
    if definition is None:
        return Ok(None)

    def authored(name: str) -> Input | None:
        port = node.getActiveInput(name) or definition.getActiveInput(name)
        if port is None or not port.hasInterfaceName():
            return port
        graph = node.getParent()
        declaration = graph.getDeclaration(context.getShaderGenerator().getTarget()) if isinstance(graph, NodeGraph) else None
        return (
            option
            .of_optional(port.getInterfaceInput())
            .or_else_with(lambda: option.of_optional(declaration.getActiveInput(port.getInterfaceName()) if declaration is not None else None))
            .default_value(port)
        )

    def value(name: str) -> str:
        return option.of_optional(authored(name)).map(Input.getValueString).default_value("")

    files = tuple((element.getName(), authored(element.getName()) or element) for element in definition.getActiveInputs() if element.getType() == FILENAME_TYPE_STRING)
    default = authored("default")
    if not files or default is None:
        return Ok(None)
    if any(file.getConnectedOutput() or file.getConnectedNode() for _, file in files):
        return Error(Fault.of(Reason.OUTSIDE, node.getNamePath(), member="static texture filenames"))
    if not any(file.getValueString() for _, file in files):
        node.addInput("in", node.getType()).copyContentFrom(node.getActiveInput("default") or default)
        seq.iter(node.removeInput)(port.getName() for port in node.getInputs() if port.getName() != "in")
        node.removeAttribute(node.NODE_DEF_ATTRIBUTE)
        node.setCategory("dot")
        return Ok(None)
    samplers = tuple((name, port) for name in ("uaddressmode", "vaddressmode", "filtertype") if (port := authored(name)) is not None)
    if any(port.getConnectedNode() is not None for _, port in samplers):
        return Error(Fault.of(Reason.OUTSIDE, node.getNamePath(), member="static texture address and filter modes"))
    if value("filtertype") == "cubic":
        return Error(Fault.of(Reason.OUTSIDE, node.getNamePath(), "cubic", member="Metal texture filters"))
    width = context.getTypeDesc(node.getType()).getSize()
    if "constant" in {value("uaddressmode"), value("vaddressmode")}:
        colors = tuple(numpy.asarray(default.getValue(), dtype=numpy.float32).ravel())
        if default.getConnectedNode() or not any(colors == (level,) * min(width, 3) + (1.0,) * max(width - 3, 0) for level in (0.0, 1.0)):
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

    return completed(starmap(bound, files)).map(lambda _: None)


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
    renderer = MslRenderer.create(*size, BaseType.FLOAT)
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
        except (ExceptionRenderError, MemoryError, PyMaterialXCore.Exception, RuntimeError, TypeError, ValueError) as error:
            return Error(Fault.of(Reason.FAILED, path, error.with_traceback(None)))

    try:
        return Multilayer.written(destination, tuple((item,) for item in selected), storage, size, {}, sampled, part_fields={(item,): fields for item in color})
    finally:
        textures.clearImageCache()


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
    """Samples named MaterialX outputs on a planar UV chart and writes their OpenEXR parts.

    A tile selects filenames through UDIM or UVTILE substitution. The chart sets the
    coordinates used by the shader. Color texels enter scene-linear space before
    filtering, and color parts convert to the requested encoding after evaluation.
    Numeric components, signed values, and alpha retain their authored interpretation.

    Returns:
        Published EXR path or a fault from graph, texture, or output processing.
    """
    if sys.platform != "darwin":
        return Error(Fault.of(Reason.OUTSIDE, sys.platform, member="Metal"))
    try:
        with import_module("objc").autorelease_pool():
            paths, library = materialx_search((document.parent, *search)), materialx_library().copy()
            source = materialx_document(document, search=search, library=library)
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
            seq.iter(lambda definition: registry.addUnitConverter(definition, LinearUnitConverter.create(definition)))(library.getUnitTypeDefs())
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
                    _expanded(source, library, context, paths, tile, registered)
            loader = _Textures()
            nodes = _nodes(registered)
            selected = dict(zip(outputs, registered, strict=True))

            @cache
            def texture(path: Path, layer: str, width: int, encoding: str | None) -> Outcome[str]:
                return _texture(path, layer, width, encoding, working_name, color_config).map(loader.register)

            @cache
            def literal_processor(encoding: str) -> Outcome[PyOpenColorIO.CPUProcessor]:
                return space_processor(color_config, encoding, working_name)

            def linearized(port: Input) -> Outcome[None]:
                value = port.getValue()
                if not isinstance(value, Color3 | Color4):
                    return Error(Fault.of(Reason.INVALID, port.getNamePath(), port.getValueString()))

                def apply(processor: PyOpenColorIO.CPUProcessor) -> None:
                    if not processor.isNoOp():
                        values = [value[index] for index in range(len(value))]
                        values[:3] = processor.applyRGB(values[:3])
                        port.setValueString(", ".join(map(str, values)))
                    port.setColorSpace("data")

                return literal_processor(port.getActiveColorSpace()).map(apply)

            inputs = (option.of_optional(port.getInterfaceInput()).default_value(port) for node in nodes for port in node.getInputs())
            literals = {port.getNamePath(): port for port in inputs if port.isColorType() and port.hasValueString() and port.getActiveColorSpace() not in {"", "none", "data", "raw"}}
            return (
                completed(map(linearized, literals.values()))
                .bind(lambda _: completed(_bind(node, context, texture) for node in nodes))
                .bind(
                    lambda _: _capture(
                        destination, selected, context, loader, color_config, working_name, color_space or authored or working_name, storage or Storage(), size=size, origin=origin, extent=extent
                    )
                )
            )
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
