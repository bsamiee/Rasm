"""Publishes native material closures and their universal USD projections."""

from collections.abc import Callable, Mapping
from functools import cache, partial
from importlib import import_module
from itertools import accumulate, count, pairwise
from math import atan2, cos, degrees, radians, sin
from operator import add, mul, sub, truediv
from pathlib import Path, PurePosixPath
from typing import Literal, Protocol, Self

import bpy
from expression import NOTHING, Ok, Some
from MaterialX.PyMaterialXCore import Input, NodeDef, NodeGraph, Output, PortElement
from msgspec import Struct
from msgspec.structs import replace
import numpy
from numpy.typing import ArrayLike, NDArray
import OpenImageIO
import PyOpenColorIO

from rasm.blender.data.ids.images import ImageTag
from rasm.blender.data.rna.properties import length_scale
from rasm.blender.errors import attempt
from rasm.blender.files.shading import (
    authored_layer,
    color_space,
    COLORS,
    component,
    CONTEXT,
    geom,
    gf,
    graph_values,
    GraphError,
    IMAGE_INPUTS,
    input_value,
    operation,
    sdf,
    sdr,
    selected_output,
    shade,
    source,
    TYPES,
    usd,
)
from rasm.blender.nodes.trees import SocketOccurrence, upstream
from rasm.blender.render.color.spaces import working_space
from rasm.imaging.color.processors import REC709_SCENE, space_processor
from rasm.imaging.files.buffers import applied
from rasm.imaging.files.formats import Deflate, Storage
from rasm.imaging.files.images import ImageFile, opened, read_file
from rasm.imaging.files.materialx_source import materialx_document, materialx_filename, materialx_library, materialx_search
from rasm.records.faults import Outcome
from rasm.records.trees import reached

tf = import_module("pxr.Tf")
mtlx = import_module("pxr.UsdMtlx")
_ADDRESS = {"periodic": "repeat", "clamp": "clamp", "mirror": "mirror", "constant": "black"}
_AFFINE = {"add": add, "subtract": sub, "multiply": mul, "divide": truediv}


class _MaterialExportContext(Protocol):
    def export_texture(self, image: bpy.types.Image, /) -> str: ...


class _Source(Struct, frozen=True):
    surface: SocketOccurrence | None
    projected: bool
    assets: Mapping[bpy.types.Image, str]
    spaces: Mapping[PurePosixPath, str]
    displacement: SocketOccurrence | None
    displacement_method: str
    volume: bool
    unsupported: tuple[str, ...]


def _sockets(state: SocketOccurrence, /) -> dict[str, SocketOccurrence]:
    return {inlet.socket.identifier: inlet for inlet in state.inputs()}


def _material_source(
    follow: Callable[[SocketOccurrence], tuple[SocketOccurrence, ...] | None],
    origins: Callable[[SocketOccurrence], tuple[SocketOccurrence, ...]],
    context: _MaterialExportContext,
    material: bpy.types.Material,
    engine: str,
    /,
) -> _Source | None:
    tree = material.node_tree
    if not isinstance(tree, bpy.types.ShaderNodeTree):
        return None
    targets: dict[str, Literal["CYCLES", "EEVEE"]] = {"CYCLES": "CYCLES", "BLENDER_EEVEE": "EEVEE"}

    def edges(state: SocketOccurrence, /) -> tuple[SocketOccurrence, ...]:
        linked = follow(state)
        return state.inputs() if linked is None else linked

    def terminals(node: bpy.types.Node | None, /) -> dict[str, SocketOccurrence]:
        return {inlet.identifier: held for inlet in node.inputs for held in origins(SocketOccurrence(inlet))} if node else {}

    active = terminals(tree.get_output_node(targets.get(engine, "ALL")))
    common = terminals(tree.get_output_node("ALL"))
    surface = active.get("Surface")
    nodes = dict.fromkeys(state.node for state in reached(active.values(), edges))
    projected = any(isinstance(node, bpy.types.ShaderNodeBsdfOpenPBR) or (isinstance(node, bpy.types.ShaderNodeBsdfMetallic) and node.fresnel_type == "PHYSICAL_CONDUCTOR") for node in nodes)
    displacement = active.get("Displacement")
    images = dict.fromkeys(node.image for node in nodes if isinstance(node, bpy.types.ShaderNodeTexImage) and node.image is not None)
    assets = {image: asset for image in images if (asset := context.export_texture(image))} if projected or displacement else {}
    spaces = {
        PurePosixPath(asset): PyOpenColorIO.ROLE_DATA if tag.ok.is_data else tag.ok.interop_id or tag.ok.colorspace for image, asset in assets.items() if isinstance(tag := ImageTag.of(image), Ok)
    }
    unsupported = dict.fromkeys((
        *(name for name, state in active.items() if common.get(name) != state),
        *(
            node.bl_idname
            for node in nodes
            if isinstance(node, bpy.types.ShaderNodeTexNoise | bpy.types.ShaderNodeTexVoronoi) or (isinstance(node, bpy.types.ShaderNodeTexImage) and node.projection != "FLAT")
        ),
    ))
    return _Source(surface, projected, assets, spaces, displacement, material.displacement_method, "Volume" in active, tuple(unsupported))


class _SceneExportContext(Protocol):
    def get_stage(self, /) -> object: ...
    def get_depsgraph(self, /) -> bpy.types.Depsgraph: ...
    def get_prim_map(self, /) -> Mapping[object, list[bpy.types.ID]]: ...


class _Coordinates(Struct, frozen=True):
    chart: str
    matrix: tuple[float, ...] = (1.0, 0.0, 0.0, 1.0)
    offset: tuple[float, ...] = (0.0, 0.0)

    def affine(self, scale: float | tuple[float, ...], bias: float | tuple[float, ...], /) -> Self:
        return replace(self, matrix=_values(numpy.reshape(self.matrix, (-1, 2)) * numpy.asarray(scale)[..., None]), offset=_values(numpy.add(numpy.multiply(self.offset, scale), bias)))

    def transformed(self, matrix: NDArray[numpy.float64], offset: ArrayLike, /) -> Self:
        return replace(self, matrix=_values(matrix @ numpy.reshape(self.matrix, (-1, 2))), offset=_values(matrix @ self.offset + offset))

    def linear(self, /) -> tuple[float, float, float] | None:
        a, b, c, d = self.matrix
        angle = atan2(c, a) if a or c else atan2(-b, d)
        ca, sa = cos(angle), sin(angle)
        sx, sy = a * ca + c * sa, d * ca - b * sa
        if max(abs(b * ca + d * sa), abs(c * ca - a * sa)) > 1e-8 * max(abs(sx), abs(sy)):
            return None
        return (sx, sy, degrees(angle))


class _Texture(Struct, frozen=True):
    asset: str
    coordinates: _Coordinates
    source_space: str
    wrap: tuple[str, str]
    fallback: tuple[float, ...]
    filter: str = "linear"
    color: bool = False


class _Sample(Struct, frozen=True):
    texture: _Texture
    components: tuple[int, ...]
    scale: tuple[float, ...] = ()
    bias: tuple[float, ...] = ()

    def coefficients(self, /) -> tuple[NDArray[numpy.float64], NDArray[numpy.float64]]:
        width = len(self.components)
        return numpy.broadcast_to(self.scale or 1.0, (width,)), numpy.broadcast_to(self.bias or 0.0, (width,))

    def affine(self, scale: float | tuple[float, ...], bias: float | tuple[float, ...] = 0.0, /) -> Self:
        gain, offset = self.coefficients()
        channels = numpy.broadcast_to(self.components, numpy.broadcast_shapes(gain.shape, numpy.shape(scale)))
        return replace(self, components=tuple(map(int, channels)), scale=_values(gain * scale), bias=_values(offset * scale + bias))


def _definition(registry: object, identifier: str, /) -> object:
    schema: object = sdr.Registry.GetShaderNodeByIdentifierAndType(registry, identifier, CONTEXT) if identifier.startswith("ND_") else sdr.Registry.GetShaderNodeByIdentifier(registry, identifier)
    return schema


def _type(prop: object, /) -> object:
    kind: object = sdr.ShaderProperty.GetTypeAsSdfType(prop).GetSdfType()
    return kind


def _connected(port: object, producer: object, /) -> None:
    connect = shade.Input.ConnectToSource if isinstance(port, shade.Input) else shade.Output.ConnectToSource
    if not connect(port, producer):
        raise GraphError(producer)


def _shader(registry: object, owner: object, identifier: str, /, **inputs: object) -> object:
    stage, parent = usd.Prim.GetStage(owner), usd.Prim.GetPath(owner)
    stem = identifier.removeprefix("Usd").removeprefix("ND_")
    path = next(path for i in count() if not stage.GetPrimAtPath(path := parent.AppendChild(f"{stem}_{i}" if i else stem)))
    shader: object = shade.Shader.Define(stage, path)
    shade.Shader.CreateIdAttr(shader, identifier)
    schema = _definition(registry, identifier)
    for name, value in inputs.items():
        port = shade.Shader.CreateInput(shader, name, _type(sdr.ShaderNode.GetShaderInput(schema, name)))
        if isinstance(value, shade.Output):
            _connected(port, value)
        elif not port.Set(value):
            raise GraphError(port.GetAttr().GetPath(), value)
    return shader


def _output(registry: object, shader: object, name: str = "", /) -> object:
    schema = _definition(registry, str(shade.Shader.GetIdAttr(shader).Get()))
    (port,) = (name,) if name else sdr.ShaderNode.GetShaderOutputNames(schema)
    result: object = shade.Shader.CreateOutput(shader, port, _type(sdr.ShaderNode.GetShaderOutput(schema, port)))
    return result


def _constant(shader: object, definition: object, name: str, /) -> object:
    value, attr = input_value(shader, definition, name)
    if attr is not None and shade.Output(attr):
        raise GraphError(usd.Attribute.GetPath(attr))
    return value


def _values(value: object, /) -> tuple[float, ...]:
    return tuple(map(float, numpy.asarray(value, dtype=numpy.float64).flat))


def _coefficients(calculate: Callable[[ArrayLike, ArrayLike], object], fixed: float | tuple[float, ...], /, *, reverse: bool) -> tuple[float | tuple[float, ...], float | tuple[float, ...]]:
    """Evaluates a real affine map at the imaginary unit to recover bias and scale without subtraction."""
    if calculate is truediv and reverse:
        raise GraphError("non-affine division")
    value = numpy.asarray(fixed, dtype=numpy.float64)
    operands = (value, 1j) if reverse else (1j, value)
    with numpy.errstate(divide="raise", invalid="raise"):
        image = numpy.asarray(calculate(*operands), dtype=numpy.complex128)

    def component(part: NDArray[numpy.float64]) -> float | tuple[float, ...]:
        return _values(part) if part.ndim else float(part)

    return component(image.imag), component(image.real)


def _rotation(angle: float, /) -> NDArray[numpy.float64]:
    c, s = cos(radians(angle)), sin(radians(angle))
    return numpy.array(((c, -s), (s, c)))


class _Expression(Struct, frozen=True):
    calculate: Callable[[tuple[NDArray[numpy.float32], ...]], object]
    operands: tuple["_Field", ...]
    textures: tuple[_Texture, ...]


type _Field = float | tuple[float, ...] | _Coordinates | _Sample | _Expression


def _chart(field: _Field, primary: str, /) -> _Coordinates:
    match field:
        case _Coordinates() if len(field.offset) == 2:
            return field
        case (float(u), float(v)):
            return _Coordinates(primary, (0.0,) * 4, (u, v))
        case _:
            raise GraphError(primary, "unresolved affine texture coordinates")


def _textures(field: _Field, /) -> tuple[_Texture, ...]:
    match field:
        case _Sample(texture=texture):
            return (texture,)
        case _Expression(textures=textures):
            return textures
        case _:
            return ()


def _normalized(vector: NDArray[numpy.float32], /) -> NDArray[numpy.float32]:
    length = numpy.linalg.norm(vector, axis=-1, keepdims=True)
    return numpy.asarray(numpy.divide(vector, length, out=numpy.broadcast_to((0.0, 0.0, 1.0), vector.shape).copy(), where=length > 0.0), dtype=numpy.float32)


def _height_normal(height: _Field, strength: _Field, reference: _Coordinates, /) -> _Field:
    textures = _textures(height)
    if not textures:
        return (0.5, 0.5, 1.0)
    if any(image.coordinates.chart != reference.chart for image in textures):
        raise GraphError(reference.chart, "height and normal use different charts")

    def encoded(operands: tuple[NDArray[numpy.float32], ...], /) -> NDArray[numpy.float32]:
        values, gain, basis = operands
        if values.ndim < 3:
            return numpy.array((0.5, 0.5, 1.0), dtype=numpy.float32)
        v, u = numpy.gradient(values, -1.0 / values.shape[0], 1.0 / values.shape[1], axis=(0, 1))
        gradient = numpy.concatenate((u, v), axis=-1) @ numpy.linalg.pinv(basis.reshape((2, 2)))
        return _normalized(numpy.concatenate((-gradient * gain / 16.0, numpy.ones_like(values)), axis=-1)) * 0.5 + 0.5

    return _expression(encoded, height, strength, reference)


def _channels(field: _Field, channels: tuple[int, ...], /) -> _Field:
    if isinstance(field, _Sample):
        gain, bias = field.coefficients()
        return replace(field, components=tuple(field.components[channel] for channel in channels), scale=_values(numpy.take(gain, channels)), bias=_values(numpy.take(bias, channels)))
    if isinstance(field, _Coordinates):
        return replace(field, matrix=_values(numpy.take(numpy.reshape(field.matrix, (-1, 2)), channels, axis=0)), offset=_values(numpy.take(field.offset, channels)))
    if isinstance(field, _Expression) and field.calculate is _joined:
        selected = tuple(field.operands[channel] for channel in channels)
        return selected[0] if len(selected) == 1 else _combine(*selected)
    return _expression(lambda values: numpy.take(values[0], channels, axis=-1), field)


def _expression(calculate: Callable[[tuple[NDArray[numpy.float32], ...]], object], /, *operands: _Field) -> _Field:
    if all(isinstance(operand, float | tuple) for operand in operands):
        result = _values(calculate(tuple(numpy.atleast_1d(numpy.asarray(operand, dtype=numpy.float32)) for operand in operands)))
        return result[0] if len(result) == 1 else result
    return _Expression(calculate, operands, tuple(dict.fromkeys(texture for operand in operands for texture in _textures(operand))))


def _combine(*fields: _Field) -> _Field:
    if coordinates := tuple(field for field in fields if isinstance(field, _Coordinates)):
        chart = coordinates[0].chart
        if any(not isinstance(field, _Coordinates | float) or (isinstance(field, _Coordinates) and field.chart != chart) for field in fields):
            raise GraphError(chart, "incompatible affine coordinate inputs")
        return _Coordinates(
            chart,
            tuple(value for field in fields for value in (field.matrix if isinstance(field, _Coordinates) else (0.0, 0.0))),
            tuple(value for field in fields for value in (field.offset if isinstance(field, _Coordinates) else (float(field),))),
        )
    samples = tuple(field for field in fields if isinstance(field, _Sample))
    if samples and all(isinstance(field, _Sample | float) and (not isinstance(field, _Sample) or field.texture == samples[0].texture) for field in fields):
        rows = tuple(field if isinstance(field, _Sample) else _Sample(samples[0].texture, (0,), (0.0,), (float(field),)) for field in fields)
        gain, bias = map(numpy.concatenate, zip(*(row.coefficients() for row in rows), strict=True))
        return _Sample(samples[0].texture, tuple(channel for row in rows for channel in row.components), _values(gain), _values(bias))
    return _expression(_joined, *fields)


def _joined(values: tuple[NDArray[numpy.float32], ...], /) -> NDArray[numpy.float32]:
    shape = numpy.broadcast_shapes(*(value.shape[:-1] for value in values))
    return numpy.concatenate(tuple(numpy.broadcast_to(value, (*shape, value.shape[-1])) for value in values), axis=-1)


def _componentwise(calculate: Callable[[ArrayLike, ArrayLike], object], a: _Field, b: _Field, /) -> _Field:
    varying, fixed = (a, b) if isinstance(a, _Sample | _Coordinates) else (b, a)
    match varying, fixed:
        case _Sample() | _Coordinates(), float() | tuple() if calculate is not truediv or varying is a:
            return varying.affine(*_coefficients(calculate, fixed, reverse=varying is b))
        case _:
            return _expression(lambda values: calculate(*values), a, b)


def _select(compare: numpy.ufunc, operands: tuple[NDArray[numpy.float32], ...], /) -> object:
    a, b, yes, no = operands
    return numpy.where(compare(a, b), yes, no)


def _dot(operands: tuple[NDArray[numpy.float32], ...], /) -> NDArray[numpy.float32]:
    left, right = operands
    return numpy.asarray(numpy.sum(left * right, axis=-1, keepdims=True), dtype=numpy.float32)


def _mix(operands: tuple[NDArray[numpy.float32], ...], /) -> object:
    foreground, background, weight = operands
    return background + weight * (foreground - background)


def _numpy(operation: numpy.ufunc, operands: tuple[NDArray[numpy.float32], ...], /) -> object:
    return operation(*operands)


def _clip(operands: tuple[NDArray[numpy.float32], ...], /) -> object:
    values, low, high = operands
    return numpy.clip(values, low, high)


def _binary(operation: Callable[[ArrayLike, ArrayLike], object], fields: tuple[_Field, ...], /) -> _Field:
    return _componentwise(operation, fields[0], fields[1])


def _compiled(calculate: Callable[[tuple[NDArray[numpy.float32], ...]], object], fields: tuple[_Field, ...], /) -> _Field:
    return _expression(calculate, *fields)


_KERNELS: Mapping[str, Callable[[tuple[_Field, ...]], _Field]] = {
    **{name: partial(_binary, op) for name, op in _AFFINE.items()},
    **{name: partial(_compiled, partial(_select, op)) for name, op in (("ifgreater", numpy.greater), ("ifgreatereq", numpy.greater_equal), ("ifequal", numpy.equal))},
    **{
        name: partial(_compiled, partial(_numpy, op))
        for name, op in (("min", numpy.minimum), ("max", numpy.maximum), ("power", numpy.power), ("sqrt", numpy.sqrt), ("absval", numpy.abs), ("sign", numpy.sign))
    },
    "clamp": partial(_compiled, _clip),
    "dotproduct": partial(_compiled, _dot),
    "mix": partial(_compiled, _mix),
    **dict.fromkeys((f"combine{width}" for width in (2, 3, 4)), lambda fields: _combine(*fields)),
}


def _value(value: object, /) -> float | tuple[float, ...]:
    values = _values(value)
    return values[0] if len(values) == 1 else values


class _Asset(Struct, frozen=True):
    path: str
    space: str = ""


type _Operand = _Field | _Asset | str


def _sampling(registry: object, charts: Mapping[str, str], primary: str, spaces: Mapping[PurePosixPath, str], /) -> Callable[[object], _Field]:
    preview_space = working_space()

    def evaluate(name: str, output: str, kind: str, names: tuple[str, ...], read: Callable[[str], _Operand], declaration: NodeDef, /, *, primary_uv: bool = True) -> _Field:
        def field(key: str, /) -> _Field:
            value = read(key)
            if isinstance(value, str | _Asset):
                raise GraphError(name, key, "expected a numeric field")
            return value

        match name:
            case "constant":
                return field("value")
            case "extract" | "separate2" | "separate3" | "separate4":
                index = field("index") if name == "extract" else None
                source_type = declaration.getActiveInput("in").getType()
                width = int(source_type[-1])
                channel = component(name, output, width, index=int(index) if isinstance(index, float) else index)
                if channel is not None:
                    return _channels(field("in"), (channel,))
            case "image":
                asset, fallback = read("file"), field("default")
                if not isinstance(asset, _Asset) or not asset.path:
                    return fallback
                uv = _chart(field("texcoord"), primary)
                if not uv.chart:
                    raise GraphError(asset.path, "unresolved image coordinates")
                color = kind.startswith("color")
                border = (*_values(fallback), 0.0, 0.0, 1.0)
                width = 1 if kind == "float" else int(kind[-1])
                fill = (*border[:width], *((0.0,) * (3 - width)), 1.0)[:4]
                wrap = tuple(_ADDRESS[str(read(key))] for key in ("uaddressmode", "vaddressmode"))
                texture = _Texture(asset.path, uv, asset.space if color else PyOpenColorIO.ROLE_DATA, (wrap[0], wrap[1]), fill, str(read("filtertype")), color)
                return _Sample(texture, tuple(range(width)))
            case "heighttonormal":
                return _height_normal(field("in"), field("scale"), _chart(field("texcoord"), primary))
            case "normal":
                return (0.0, 0.0, 1.0)
            case "normalmap":
                if not primary_uv:
                    raise GraphError(name, primary, "unsupported Preview normal reference")
                image, strength = field("in"), field("scale")
                if any(texture.source_space != PyOpenColorIO.ROLE_DATA for texture in _textures(image)):
                    raise GraphError(name, "normal texture needs numeric components")
                x, y = (_channels(strength, (index,)) for index in range(2)) if declaration.getActiveInput("scale").getType() == "vector2" else (strength, strength)
                decoded = _componentwise(mul, _componentwise(sub, _componentwise(mul, image, 2.0), 1.0), _combine(x, y, 1.0))
                base = field("normal")
                return decoded if base == (0.0, 0.0, 1.0) else _expression(_tangent_normal, base, decoded)
            case "geompropvalue" if kind == "vector2":
                key = str(read("geomprop"))
                return _Coordinates(charts.get(key, ""))
            case "texcoord" if field("index") == 0.0:
                return _Coordinates(primary)
            case "place2d":
                coordinate = _chart(field("texcoord"), primary)
                scale, pivot, offset = (numpy.asarray(field(key), dtype=numpy.float64) for key in ("scale", "pivot", "offset"))
                rotation, scaled = _rotation(float(field("rotate")) * -1.0), numpy.diag(1.0 / scale)
                if field("operationorder") == 1.0:
                    linear = scaled @ rotation
                    return coordinate.transformed(linear, pivot - linear @ (pivot + offset))
                linear = rotation @ scaled
                return coordinate.transformed(linear, pivot - offset - linear @ pivot)
            case "rotate2d" | "rotate3d" if isinstance(coordinate := field("in"), _Coordinates):
                angle = float(field("amount"))
                x, y, z = _values(field("axis")) if name == "rotate3d" else (0.0, 0.0, 1.0)
                if angle and (x or y or not z):
                    raise GraphError(name, "nonplanar texture rotation")
                matrix = numpy.eye(len(coordinate.offset))
                matrix[:2, :2] = _rotation(angle if z < 0 else -angle)
                return coordinate.transformed(matrix, 0.0)
            case _ if (kernel := _KERNELS.get(name)) is not None:
                return kernel(tuple(map(field, names)))
            case _:
                graph = declaration.getImplementation()
                if isinstance(graph, NodeGraph):
                    value = implemented(graph, output, read)
                    if not isinstance(value, str | _Asset):
                        return value
        raise GraphError(name, kind, output, "unsupported Preview field")

    def implemented(graph: NodeGraph, output: str, external: Callable[[str], _Operand], /) -> _Operand:
        def translated(declaration: NodeDef, terminal: Output, operand: Callable[[Input], _Operand], /) -> _Operand:
            inputs = {port.getName(): port for port in declaration.getActiveInputs()}
            return evaluate(declaration.getNodeString(), terminal.getName(), terminal.getType(), tuple(inputs), lambda key: operand(inputs[key]), declaration)

        def literal(port: PortElement, /) -> _Operand:
            match port.getType(), port.getAttribute("defaultgeomprop"):
                case "filename", _:
                    return _Asset(materialx_filename(port, materialx_search()), port.getActiveColorSpace())
                case "string", _:
                    return port.getValueString()
                case _, "UV0":
                    return _Coordinates(primary)
                case _, "Nworld":
                    return (0.0, 0.0, 1.0)
                case _:
                    return _value(port.getValue())

        return graph_values(graph, translated, literal, interface=external)(selected_output(graph, output))

    @cache
    def sampled(attr: object, /) -> _Field:
        node, definition, output = operation(registry, attr)
        identifier = str(definition.GetIdentifier())
        declaration = materialx_library().getNodeDef(identifier)
        if declaration is None and (asset := node.GetSourceAsset(CONTEXT)) and asset.resolvedPath:
            declaration = materialx_document(asset.resolvedPath).getNodeDef(node.GetSourceAssetSubIdentifier(CONTEXT))
        if declaration is None:
            raise GraphError(identifier, "MaterialX declaration unavailable")
        properties = {port.getName(): port for port in declaration.getActiveInputs()}

        @cache
        def read(name: str, /) -> _Operand:
            value, linked = input_value(node, definition, name)
            if linked is not None and shade.Output(linked):
                return sampled(linked)
            port = properties[name]
            match port.getType():
                case "filename" if linked is not None and isinstance(value, sdf.AssetPath):
                    layer = authored_layer(linked)
                    relative = linked.GetPrim().GetStage().GetEditTarget().GetLayer() == layer
                    resolved = value.path if relative else sdf.ComputeAssetPathRelativeToLayer(layer, value.path)
                    tag = _constant(node, definition, "sourceColorSpace") if definition.GetShaderInput("sourceColorSpace") else ""
                    return _Asset(resolved, spaces.get(PurePosixPath(value.path)) or color_space(linked, explicit=str(tag)))
                case "filename":
                    return _Asset("")
                case "string":
                    return str(value)
                case _ if linked is None and port.getDefaultGeomPropString() == "UV0":
                    return _Coordinates(primary)
                case _ if linked is None and port.getDefaultGeomPropString() == "Nworld":
                    return (0.0, 0.0, 1.0)
                case kind if kind.startswith("color"):
                    return _value(_linear_color(value, color_space(linked) if linked is not None else "", preview_space))
                case _:
                    return _value(value)

        name = declaration.getNodeString()
        if name == "image":
            unsupported = tuple(
                key for key in properties if key not in {*IMAGE_INPUTS, "default", "sourceColorSpace"} and _constant(node, definition, key) != definition.GetShaderInput(key).GetDefaultValue()
            )
            if unsupported:
                raise GraphError(node.GetPath(), "unsupported image inputs", unsupported)
        frame = node.GetPrim().GetCustomDataByKey("blender:normalChart") or primary
        normal_frame = name != "normalmap" or (bool(frame) and frame == primary and all(source(node.GetInput(key)) is None for key in ("tangent", "bitangent")))
        return evaluate(name, output, selected_output(declaration, output).getType(), tuple(properties), read, declaration, primary_uv=normal_frame)

    return sampled


def _encoding(space: str, /) -> str:
    return {
        "": "auto",
        **dict.fromkeys(("srgb_texture", "srgb_rec709_scene", "srgb_rec709_display", "sRGB"), "sRGB"),
        **dict.fromkeys(("lin_rec709", REC709_SCENE, PyOpenColorIO.ROLE_DATA), "raw"),
    }.get(space, "")


def _linear_color(value: object, space: str, working: str, /) -> object:
    if space == PyOpenColorIO.ROLE_DATA:
        return value
    processor = space_processor(PyOpenColorIO.GetCurrentConfig(), space or working, REC709_SCENE)
    if not isinstance(processor, Ok):
        raise GraphError(space, processor)
    rgb = _values(value)
    return (*processor.ok.applyRGB(list(rgb[:3])), *rgb[3:])


def _filtered(values: NDArray[numpy.float32], uv: NDArray[numpy.float64], image: _Texture, /) -> NDArray[numpy.float32]:
    height, width = values.shape[:2]
    xy = uv * (width, -height) + (-0.5, height - 0.5)

    def lookup(indices: NDArray[numpy.intp], /) -> NDArray[numpy.float32]:
        def address(axis: NDArray[numpy.intp], size: int, mode: str, /) -> NDArray[numpy.intp]:
            match mode:
                case "repeat":
                    return axis % size
                case "mirror":
                    return numpy.minimum(axis % (2 * size), (-axis - 1) % (2 * size))
                case _:
                    return numpy.clip(axis, 0, size - 1)

        x, y = indices[..., 0], indices[..., 1]
        u, v = image.wrap
        sample = values[address(y, height, v), address(x, width, u)]
        border = ((u == "black") & ((x < 0) | (x >= width))) | ((v == "black") & ((y < 0) | (y >= height)))
        return numpy.where(border[..., None], numpy.asarray(image.fallback, dtype=numpy.float32), sample)

    if image.filter == "closest":
        return lookup(numpy.floor(xy + 0.5).astype(numpy.intp))
    origin = numpy.floor(xy).astype(numpy.intp)
    fraction = numpy.asarray(xy - origin, dtype=numpy.float32)
    return numpy.asarray(
        sum(lookup(numpy.add(origin, (x, y))) * numpy.prod(numpy.where((x, y), fraction, 1.0 - fraction), axis=-1, keepdims=True) for x in (0, 1) for y in (0, 1)), dtype=numpy.float32
    )


def _physical_channels(size: int, alpha: int, /, *, color: bool) -> tuple[int, int, int, int]:
    indices = tuple(index for index in range(size) if not color or index != alpha)
    colors = (*indices, -2, -2, -2)[:3]
    return colors[0], colors[1], colors[2], alpha if color and alpha >= 0 else 3 if size >= 4 else -1


def _rasterizer(stage: object, config: PyOpenColorIO.Config, /) -> Callable[[_Field, object, Callable[[str], _Coordinates]], _Field]:
    layer = usd.Stage.GetRootLayer(stage)
    storage = Storage(compression=Some(Deflate()))
    settings = OpenImageIO.ImageSpec()
    settings.attribute("oiio:UnassociatedAlpha", 1)
    directory = Path(layer.realPath).parent
    names = count()

    @cache
    def tiles(asset: str, /) -> Mapping[str, str]:
        return {tile: path for path, tile in shade.UdimUtils.ResolveUdimTilePaths(asset, layer)} if shade.UdimUtils.IsUdimIdentifier(asset) else {"": sdf.ComputeAssetPathRelativeToLayer(layer, asset)}

    @cache
    def layout(path: str, /) -> tuple[int, int]:
        header = opened(Path(path), lambda source: Ok(source.spec()), options=Some(settings))
        if not isinstance(header, Ok):
            raise GraphError(path, header)
        return header.ok.nchannels, header.ok.alpha_channel

    @cache
    def pixels(path: str, image: _Texture, /) -> NDArray[numpy.float32]:
        decoded = read_file(Path(path), config, colorspace=Some(image.source_space) if image.source_space else NOTHING, options=Some(settings), subimage=None)
        if not isinstance(decoded, Ok) or not isinstance(display := decoded.ok.display_pixels(), Ok):
            raise GraphError(path, decoded if not isinstance(decoded, Ok) else display)
        channels, alpha = layout(path)
        original = display.ok
        padded = numpy.concatenate((original, numpy.zeros_like(original[..., :1]), numpy.ones_like(original[..., :1])), axis=-1)
        values = padded[..., _physical_channels(channels, alpha, color=image.color)]
        if image.source_space == PyOpenColorIO.ROLE_DATA:
            return values
        processor = space_processor(config, decoded.ok.colorspace, REC709_SCENE)
        if not isinstance(processor, Ok):
            raise GraphError(path, processor)
        return applied(processor.ok, values, straight=True, alpha_channel=3)

    def direct(field: _Sample, width: int, /) -> _Sample | None:
        image = field.texture
        if image.filter != "linear" or not _encoding(image.source_space) or ("black" in image.wrap and any(image.fallback[channel] for channel in field.components)):
            return None
        delivery = {layout(path) for path in tiles(image.asset).values() if Path(path).is_file()}
        if len(delivery) != 1 or len(field.components) != width:
            return None
        ((size, alpha),) = delivery
        output_components = (0, 0, 0, 1 if size == 2 else -1) if size < 3 else (0, 1, 2, 3 if size >= 4 else -1)
        color_components = _physical_channels(size, alpha, color=image.color)
        order = tuple(color_components[channel] for channel in field.components)
        gain, _ = field.coefficients()
        try:
            components = (0, 1, 2) if width == 3 else (output_components.index(order[0]),)
        except ValueError:
            return None
        if any(value and output_components[slot] != source for value, slot, source in zip(gain, components, order, strict=True)):
            return None
        physical_default = dict(zip(reversed(color_components), reversed(image.fallback), strict=True))
        fallback = [physical_default.get(source, float(slot == 3)) for slot, source in enumerate(output_components)]
        for channel, slot in zip(field.components, components, strict=True):
            fallback[slot] = image.fallback[channel]
        return replace(field, texture=replace(image, fallback=tuple(fallback)), components=components)

    def render(field: _Field, values: Mapping[_Texture, NDArray[numpy.float32]], coordinates: _Coordinates, /) -> NDArray[numpy.float32]:
        @cache
        def visit(row: _Field, /) -> NDArray[numpy.float32]:
            match row:
                case _Sample(texture=image, components=components):
                    gain, bias = row.coefficients()
                    return numpy.asarray(values[image][..., components] * gain + bias, dtype=numpy.float32)
                case _Expression(calculate=calculate, operands=operands):
                    return numpy.asarray(calculate(tuple(map(visit, operands))), dtype=numpy.float32)
                case _Coordinates(matrix=matrix) if row.chart == coordinates.chart:
                    return numpy.asarray(numpy.reshape(matrix, (2, 2)) @ numpy.linalg.pinv(numpy.reshape(coordinates.matrix, (2, 2))), dtype=numpy.float32)
                case _:
                    return numpy.atleast_1d(numpy.asarray(row, dtype=numpy.float32))

        with numpy.errstate(divide="ignore", invalid="ignore", over="ignore"):
            return visit(field)

    def rasterize(field: _Field, kind: object, domain: Callable[[str], _Coordinates], /) -> _Field:
        color = kind in COLORS
        width = 3 if color or kind in {TYPES.Float3, TYPES.Normal3f} else 1
        if isinstance(field, float | tuple):
            return field
        if isinstance(field, _Coordinates):
            raise GraphError(field.chart, "Preview material input requires a sampled field")
        if isinstance(field, _Expression) and field.calculate is _clip:
            original, low, high = field.operands
            if isinstance(original, _Sample) and isinstance(low, float) and isinstance(high, float):
                image = original.texture
                samples = (pixels(path, image) for path in tiles(image.asset).values() if Path(path).is_file())
                gain, bias = original.coefficients()
                limits = (numpy.asarray(image.fallback), *(bound(plane, axis=(0, 1)) for plane in samples for bound in (numpy.min, numpy.max)))
                if all(numpy.all((result >= low) & (result <= high)) for limit in limits for result in (limit[list(original.components)] * gain + bias,)):
                    field = original
        if isinstance(field, _Sample) and (exact := direct(field, width)) is not None:
            return exact
        textures = _textures(field)
        if not textures:
            raise GraphError("Preview expression has no texture sampling domain")
        first = textures[0]
        chart = first.coordinates.chart
        shared = all((image.coordinates, image.wrap) == (first.coordinates, first.wrap) for image in textures)
        if any(image.coordinates.chart != chart or image.filter not in {"linear", "closest"} for image in textures):
            raise GraphError(chart, "Preview raster requires a single chart and a supported filter")
        inventory = {image: tiles(image.asset) for image in textures}
        tile_names = tuple(sorted({tile for paths in inventory.values() for tile in paths}))
        coordinates = first.coordinates if shared else domain(chart)
        fallback = _values(render(field, {image: numpy.asarray(image.fallback, dtype=numpy.float32) for image in textures}, coordinates))
        if not tile_names or (set(tile_names) == {""} and not any(Path(path).is_file() for paths in inventory.values() for path in paths.values())):
            return _value(fallback)
        if tile_names[-1] and (not shared or "" in tile_names):
            raise GraphError(chart, "tiled Preview inputs require compatible coordinate placement")

        wrap = first.wrap if shared else ("clamp", "clamp")
        bias = fallback if "black" in wrap else (0.0,) * width
        inverse = numpy.eye(2) if shared else numpy.linalg.inv(numpy.reshape(coordinates.matrix, (2, 2)))
        placement = {
            image: (
                (matrix := numpy.eye(2) if shared else numpy.reshape(image.coordinates.matrix, (2, 2)) @ inverse),
                numpy.zeros(2) if shared else numpy.subtract(image.coordinates.offset, matrix @ coordinates.offset),
            )
            for image in textures
        }
        filename = f"preview_{next(names)}" + (".<UDIM>.exr" if tile_names[0] else ".exr")
        relative = PurePosixPath("textures", filename)
        role = REC709_SCENE if color else PyOpenColorIO.ROLE_DATA

        for tile in tile_names:
            planes = {image: pixels(path, image) for image, paths in inventory.items() if (path := paths.get(tile)) and Path(path).is_file()}
            rate = numpy.max(tuple(numpy.abs(placement[image][0] * numpy.array(plane.shape[:2][::-1])[:, None]).sum(axis=0) for image, plane in planes.items()), axis=0)
            columns, height = map(int, 1 + numpy.ceil(2 * rate))
            u, v = numpy.meshgrid((numpy.arange(columns) + 0.5) / columns, 1.0 - (numpy.arange(height) + 0.5) / height)
            uv = numpy.stack((u, v), axis=-1)
            operands = {
                image: _filtered(planes[image], uv @ matrix.T + offset, image) if image in planes else numpy.asarray(image.fallback, dtype=numpy.float32)
                for image, (matrix, offset) in placement.items()
            }
            data = numpy.ascontiguousarray(render(field, operands, coordinates) - bias, dtype=numpy.float32)
            if data.shape != (height, columns, width) or not numpy.all(numpy.isfinite(data)):
                raise GraphError("invalid Preview texture", data.shape, width)
            path = directory / str(relative).replace("<UDIM>", tile)
            written = ImageFile(pixels=data, colorspace=role).written(path, storage, {}, config, straight=True)
            if not isinstance(written, Ok):
                raise GraphError(path, written)
        missing = (*_values(numpy.subtract(fallback, bias)), *((0.0,) * (3 - width)), 1.0)
        image = replace(first, asset=f"./{relative}", coordinates=coordinates, source_space=role, wrap=wrap, fallback=missing, filter="linear")
        return _Sample(image, tuple(range(width)), bias=bias)

    return rasterize


def _tangent_normal(operands: tuple[NDArray[numpy.float32], ...], /) -> NDArray[numpy.float32]:
    surface, detail = operands
    tangent = numpy.add(surface, (0.0, 0.0, 1.0))
    flipped = detail * (-1.0, -1.0, 1.0)
    return _normalized(tangent * _dot((tangent, flipped)) - flipped * tangent[..., 2:3])


def _fresnel(operands: tuple[NDArray[numpy.float32], ...], /) -> NDArray[numpy.float32]:
    (ior,) = operands
    return numpy.asarray(numpy.square((ior - 1.0) / (ior + 1.0)), dtype=numpy.float32)


def _coat_gain(operands: tuple[NDArray[numpy.float32], ...], /) -> object:
    weight, substrate, coat = operands
    reflected = weight * _fresnel((coat,))
    response = _fresnel((substrate,))
    return numpy.clip(numpy.divide(reflected, response, out=(reflected > 0.0).astype(numpy.float32), where=response > 0.0), 0.0, 1.0)


def _plan(material: object, definition: object, sample: Callable[[object], _Field], /) -> tuple[dict[str, _Field], tuple[str, ...], tuple[str, ...], tuple[str, ...]]:
    properties = {name: definition.GetShaderInput(name) for name in definition.GetShaderInputNames()}
    inputs = {name: input_value(material, definition, name) for name in properties}
    failures: list[str] = []
    approximated: list[str] = []

    @cache
    def read(name: str, /) -> _Field:
        value, attr = inputs[name]
        if attr is not None and shade.Output(attr):
            return sample(attr)
        if _type(properties[name]) in COLORS:
            value = _linear_color(value, color_space(attr) if attr is not None else "", working_space())
        return _value(value)

    def active(name: str, /) -> bool:
        value, attr = inputs[name]
        return bool(value or (attr and shade.Output(attr)))

    def changed(name: str, /) -> bool:
        value, attr = inputs[name]
        return bool(attr and shade.Output(attr)) or value != (0.0 if name == "coat_darkening" else properties[name].GetDefaultValue())

    coat = active("coat_weight")
    tint = tuple(name for name in ("specular_color", "specular_weight") if changed(name))
    optical_fit = bool(tint) or (coat and (changed("coat_ior") or changed("specular_ior")))
    index = "coat_ior" if coat and optical_fit else "specular_ior"
    coat_normal = coat and changed("geometry_coat_normal")
    normal = "geometry_normal" if changed("geometry_normal") else "geometry_coat_normal" if coat_normal else None
    assigned = {
        "diffuseColor": ("base_color", "base_weight"),
        "metallic": ("base_metalness",),
        "roughness": ("specular_roughness",),
        "opacity": ("geometry_opacity",),
        "ior": (index,),
        **({"normal": (normal,)} if normal is not None else {}),
        **({"emissiveColor": ("emission_color", "emission_luminance")} if active("emission_luminance") else {}),
        **({"clearcoatRoughness": ("coat_roughness",)} if coat else {}),
    }

    def projected(name: str, /) -> _Field:
        parameters = assigned[name]
        return read(parameters[0]) if len(parameters) == 1 else _componentwise(mul, *map(read, parameters))

    planned: dict[str, Callable[[], _Field]] = {name: partial(projected, name) for name in assigned}
    if coat:
        planned["clearcoat"] = lambda: _expression(_coat_gain, *map(read, ("coat_weight", index, "coat_ior"))) if index != "coat_ior" else read("coat_weight")
    values: dict[str, _Field] = {}
    for name, project in planned.items():
        try:
            values[name] = project()
        except (ValueError, ArithmeticError, KeyError, TypeError) as cause:
            failures.append(f"{name}: {cause}")
    if optical_fit and {"diffuseColor", "metallic"} <= values.keys():
        try:
            tint_strength = _componentwise(mul, read("specular_color"), read("specular_weight"))
            dielectric = _componentwise(mul, tint_strength, _expression(_fresnel, read("specular_ior")))
            values = _specular_lobes(values, dielectric)
            approximated.extend((*tint, *(("sharedCoatIor",) if coat else ())))
        except (ValueError, ArithmeticError, KeyError, TypeError) as cause:
            failures.append(f"specularColor: {cause}")
    if normal == "geometry_coat_normal":
        approximated.append(normal)
    consumed = {member for parameters in assigned.values() for member in parameters} | {"coat_weight", "coat_ior", "specular_ior"} | (set(tint) if "specularColor" in values else set())
    inactive = tuple(f"{name.removesuffix('_weight')}_" for name in inputs if name.endswith("_weight") and not active(name))
    unsupported = tuple(
        name
        for name in inputs
        if name not in consumed
        and changed(name)
        and not name.removeprefix("geometry_").startswith(inactive)
        and (name != "geometry_coat_normal" or (coat_normal and inputs[name] != inputs["geometry_normal"]))
    )
    return values, unsupported, tuple(approximated), tuple(failures)


def _publish(material: object, registry: object, values: Mapping[str, object], meshes: set[object], /, *, terminal: object | None = None, frame: str = "") -> None:
    owner = shade.Material.GetPrim(material)
    node = partial(_shader, registry, owner)
    output = partial(_output, registry)

    @cache
    def reader(chart: str, /) -> object:
        return output(node("UsdPrimvarReader_float2", varname=chart), "result")

    @cache
    def placed(coordinates: _Coordinates, /) -> object:
        if coordinates == _Coordinates(coordinates.chart):
            return reader(coordinates.chart)
        if (srt := coordinates.linear()) is not None:
            x, y, angle = srt
            return output(node("UsdTransform2d", **{"in": reader(coordinates.chart), "scale": gf.Vec2f(x, y), "rotation": angle, "translation": gf.Vec2f(*coordinates.offset)}), "result")
        stage = usd.Prim.GetStage(owner)
        targets = tuple(geom.PrimvarsAPI(_editable_mesh(stage, path)) for path in meshes)
        name = next(name for i in count() if not any(target.HasPrimvar(name := f"preview_{coordinates.chart}_{i}") for target in targets)) if targets else ""
        if not name:
            raise GraphError(coordinates.chart, "unbound affine texture chart")
        matrix = numpy.reshape(coordinates.matrix, (2, 2))
        values = import_module("pxr.Vt").Vec2fArray
        for target in targets:
            original = target.FindPrimvarWithInheritance(coordinates.chart)
            projected = target.CreatePrimvar(name, original.GetTypeName(), original.GetInterpolation())
            for time in (usd.TimeCode.Default(), *map(usd.TimeCode, original.GetTimeSamples())):
                if (uv := original.ComputeFlattened(time)) is not None:
                    projected.Set(values.FromNumpy((numpy.asarray(uv) @ matrix.T + coordinates.offset).astype(numpy.float32)), time)
        return reader(name)

    def texture(image: _Texture, adjustments: Mapping[int, tuple[float, float]], /) -> object:
        gain, bias = zip(*(adjustments.get(channel, (1.0, 0.0)) for channel in range(4)), strict=True)
        built = node(
            "UsdUVTexture",
            file=sdf.AssetPath(image.asset),
            sourceColorSpace=_encoding(image.source_space),
            wrapS=image.wrap[0],
            wrapT=image.wrap[1],
            st=placed(image.coordinates),
            fallback=gf.Vec4f(*image.fallback),
            scale=gf.Vec4f(*map(float, gain)),
            bias=gf.Vec4f(*map(float, bias)),
        )
        if image.source_space:
            shade.Shader.GetInput(built, "file").GetAttr().SetColorSpace(image.source_space)
        return built

    def channels(row: _Sample, /) -> dict[int, tuple[float, float]]:
        return dict(zip(row.components, zip(*row.coefficients(), strict=True), strict=True))

    direct = {name: value for name, value in values.items() if not isinstance(value, _Sample)}
    groups: dict[_Texture, list[tuple[dict[int, tuple[float, float]], dict[str, str]]]] = {}
    for name, row in values.items():
        if not isinstance(row, _Sample):
            continue
        variants = groups.setdefault(row.texture, [])
        used = channels(row)
        settings, links = next(((settings, links) for settings, links in variants if all(settings.get(key, pair) == pair for key, pair in used.items())), ({}, {}))
        if not links:
            variants.append((settings, links))
        settings.update(used)
        links[name] = "rgb" if len(row.components) == 3 else "rgba"[row.components[0]]
    outputs = {name: output(built, channel) for image, variants in groups.items() for settings, links in variants for built in (texture(image, settings),) for name, channel in links.items()}

    identifier = "UsdPreviewSurface"
    definition = _definition(registry, identifier)
    inputs = {name: value for name, value in direct.items() if terminal is not None or value != sdr.ShaderNode.GetShaderInput(definition, name).GetDefaultValue()}
    inputs |= {"opacityMode": "presence"} if ("opacity" in inputs or "opacity" in outputs) and sdr.ShaderNode.GetShaderInput(definition, "opacityMode") else {}
    if terminal is None:
        terminal = node(identifier, **inputs, **outputs)
    else:
        for name, value in (inputs | outputs).items():
            port = terminal.CreateInput(name, _type(definition.GetShaderInput(name)))
            if isinstance(value, shade.Output):
                _connected(port, value)
            else:
                port.DisconnectSource()
                port.Set(value)
    for name in inputs:
        if _type(sdr.ShaderNode.GetShaderInput(definition, name)) in COLORS:
            shade.Shader.GetInput(terminal, name).GetAttr().SetColorSpace(REC709_SCENE)
    if "normal" in values and frame:
        material.CreateInput("frame:stPrimvarName", TYPES.String).Set(frame)
    _connected(shade.Material.CreateSurfaceOutput(material), output(terminal, "surface"))
    if "displacement" in values:
        _connected(shade.Material.CreateDisplacementOutput(material), output(terminal, "displacement"))


def _charts(stage: object, prim_map: Mapping[object, list[bpy.types.ID]], /, *, renamed: bool) -> dict[object, tuple[set[tuple[str, str]], set[str], set[object]]]:
    result: dict[object, tuple[set[tuple[str, str]], set[str], set[object]]] = {}
    for prim in usd.PrimRange.Stage(stage, usd.TraverseInstanceProxies()):
        if not prim.IsA(geom.Mesh):
            continue
        names = {var.GetPrimvarName() for var in geom.PrimvarsAPI(prim).FindPrimvarsWithInheritance() if var.GetTypeName() in {TYPES.TexCoord2fArray, TYPES.Float2Array}}
        meshes = tuple(mesh for item in prim_map.get(prim.GetPath(), ()) if isinstance(mesh := item.data if isinstance(item, bpy.types.Object) else item, bpy.types.Mesh))
        active = {uv.name for mesh in meshes if (uv := mesh.uv_layers.active_render) is not None}
        renamed_active = renamed and "st" in names
        aliases = {
            (uv.name, name)
            for mesh in meshes
            for uv in mesh.uv_layers
            for name in ("st" if renamed_active and uv.name in active else uv.name if uv.name in names else tf.MakeValidIdentifier(uv.name),)
            if name in names
        }
        primary = {"st"} if renamed_active else {name for original, name in aliases if original in active} or (names if len(names) == 1 else {""})
        aliases.update((name, name) for name in names if all(name != original for original, _ in aliases))
        for bound in (prim, *(subset.GetPrim() for subset in shade.MaterialBindingAPI(prim).GetMaterialBindSubsets())):
            material, _ = shade.MaterialBindingAPI(bound).ComputeBoundMaterial()
            if material:
                shared, defaults, surfaces = result.setdefault(material.GetPath(), (aliases.copy(), set(), set()))
                shared.intersection_update(aliases)
                defaults.update(primary)
                surfaces.add(prim.GetPath())
    return result


def _mesh_chart(stage: object, meshes: set[object], chart: str, /) -> _Coordinates:
    minimum, maximum = numpy.zeros(2), numpy.ones(2)
    for mesh in meshes:
        primvar = geom.PrimvarsAPI(stage.GetPrimAtPath(mesh)).FindPrimvarWithInheritance(chart)
        for time in (usd.TimeCode.Default(), *map(usd.TimeCode, primvar.GetTimeSamples())):
            if (uv := primvar.ComputeFlattened(time)) is not None and len(uv):
                samples = numpy.asarray(uv, dtype=numpy.float64)
                minimum = numpy.minimum(minimum, samples.min(axis=0))
                maximum = numpy.maximum(maximum, samples.max(axis=0))
    extent = maximum - minimum
    return _Coordinates(chart, _values(numpy.diag(1.0 / extent)), _values(-minimum / extent))


def _prune_material(stage: object, material: object, /, *, retain_materialx: bool) -> None:
    prim = shade.Material.GetPrim(material)
    path = prim.GetPath()
    if not retain_materialx:
        api = mtlx.MaterialXConfigAPI
        terminals = tuple(port.GetFullName() for operation in (material.GetSurfaceOutput, material.GetVolumeOutput, material.GetDisplacementOutput) if (port := operation(CONTEXT)))
        for name in (*terminals, *api.GetSchemaAttributeNames()):
            prim.RemoveProperty(name)
        prim.RemoveAPI(api)

    def connected(attribute: object, /) -> tuple[object, ...]:
        owner = usd.Attribute.GetPrim(attribute)
        inputs = (port.GetAttr() for port in shade.Shader(owner).GetInputs()) if owner.IsA(shade.Shader) else (attribute,)
        return tuple(stage.GetAttributeAtPath(source) for port in inputs for source in port.GetConnections() if source.HasPrefix(path))

    seeds = tuple(port.GetAttr() for port in material.GetOutputs())
    live = {parent for attribute in reached(seeds, connected) for parent in attribute.GetPath().GetPrimPath().GetPrefixes()}
    for child in reversed(tuple(usd.PrimRange(prim))):
        if child.GetPath() not in live and (child.IsA(shade.Shader) or child.IsA(shade.NodeGraph)) and not child.GetChildren():
            stage.RemovePrim(child.GetPath())


class _MaterialXBuilder(Protocol):
    def __call__(self, identifier: str, /, *operands: object, **inputs: object) -> object: ...


def _materialx(registry: object, owner: object, identifier: str, /, *operands: object, **inputs: object) -> object:
    declaration = materialx_library().getNodeDef(identifier)
    bindings = dict(zip((port.getName() for port in declaration.getActiveInputs()), operands, strict=False))
    return _output(registry, _shader(registry, owner, identifier, **(bindings | inputs)))


def _editable_mesh(stage: object, path: object, /) -> object:
    prim = usd.Stage.GetPrimAtPath(stage, path)
    if usd.Prim.IsInstanceProxy(prim):
        prim = next((held for spec in prim.GetPrimStack() if spec.layer == usd.Stage.GetRootLayer(stage) and (held := usd.Stage.GetPrimAtPath(stage, spec.path)) and not held.IsInstanceProxy()), None)
    if not prim:
        raise GraphError(path, "USD instance has no editable mesh source")
    return prim


def _tangents(prim: object, chart: str, /) -> tuple[str, str]:
    mesh = geom.Mesh(prim)
    vectors = geom.PrimvarsAPI(prim)
    uv = vectors.FindPrimvarWithInheritance(chart)
    path = usd.Prim.GetPath(prim)
    if not uv or mesh.GetOrientationAttr().Get() != geom.Tokens.rightHanded:
        raise GraphError(path, chart, "unavailable UV tangent basis")
    attributes = (mesh.GetFaceVertexIndicesAttr(), mesh.GetFaceVertexCountsAttr(), mesh.GetPointsAttr(), mesh.GetNormalsAttr())
    fields = ("tangent", "bitangent")
    names = next(pair for i in count() for pair in (tuple(f"{chart}_{field}_{i}" for field in fields),) if not any(vectors.HasPrimvar(name) for name in pair))
    ports = tuple(vectors.CreatePrimvar(name, TYPES.Vector3fArray, geom.Tokens.faceVarying) for name in names)
    arrays = import_module("pxr.Vt").Vec3fArray

    def frame(time: object, /) -> None:
        corners, counts, points, normal = (attr.Get(time) for attr in attributes)
        faces = tuple(tuple(corners[start:end]) for start, end in pairwise(accumulate(counts, initial=0)))

        def gathered(values: object, interpolation: str, /) -> NDArray[numpy.float32]:
            array = numpy.asarray(values, dtype=numpy.float32)
            match interpolation:
                case "faceVarying":
                    return array
                case "vertex" | "varying":
                    indexed: NDArray[numpy.float32] = array[numpy.asarray(corners)]
                    return indexed
                case "uniform":
                    return numpy.repeat(array, counts, axis=0)
                case "constant":
                    return numpy.repeat(array, len(corners), axis=0)
                case _:
                    raise GraphError(path, chart, "unsupported corner interpolation", interpolation)

        native = bpy.data.meshes.new(chart)
        try:
            native.from_pydata(tuple(map(tuple, points)), (), faces, shade_flat=False)
            layer = native.uv_layers.new(name=chart)
            if layer is None:
                raise GraphError(path, chart, "could not generate tangent basis")
            layer.uv.foreach_set("vector", gathered(uv.ComputeFlattened(time), uv.GetInterpolation()).ravel())
            if normal is not None and len(normal):
                native.normals_split_custom_set(gathered(normal, mesh.GetNormalsInterpolation()).tolist())
            native.calc_tangents(uvmap=layer.name)
            for port, field in zip(ports, fields, strict=True):
                data = numpy.empty((len(corners), 3), dtype=numpy.float32)
                native.loops.foreach_get(field, data.ravel())
                port.Set(arrays.FromNumpy(data), time)
        finally:
            bpy.data.meshes.remove(native)

    times = sorted({time for attr in (*attributes, uv) for time in attr.GetTimeSamples()})
    for time in map(usd.TimeCode, times) if times else (usd.TimeCode.Default(),):
        frame(time)
    tangent, bitangent = names
    return tangent, bitangent


def _normal_frame(registry: object, node: object, names: tuple[str, str], /) -> None:
    build = partial(_materialx, registry, shade.Shader.GetPrim(node).GetParent())
    mapped = tuple(build("ND_transformvector_vector3", **{"in": build("ND_geompropvalue_vector3", geomprop=name), "fromspace": "object", "tospace": "world"}) for name in names)
    tangent = build("ND_normalize_vector3", **{"in": mapped[0]})
    cross = build("ND_crossproduct_vector3", in1=build("ND_normal_vector3", space="world"), in2=tangent)
    sign = build("ND_sign_float", **{"in": build("ND_dotproduct_vector3", in1=cross, in2=mapped[1])})
    _connected(shade.Shader.CreateInput(node, "tangent", TYPES.Float3), tangent)
    _connected(shade.Shader.CreateInput(node, "bitangent", TYPES.Float3), build("ND_multiply_vector3FA", in1=cross, in2=sign))


def _extent(stage: object, meshes: set[object], material: object, /) -> float:
    transforms = geom.XformCache()

    def extent(mesh: object, /) -> float:
        if any(xform.TransformMightBeTimeVarying() for path in sdf.Path.GetPrefixes(mesh) if (xform := geom.Xformable(usd.Stage.GetPrimAtPath(stage, path)))):
            raise GraphError(mesh, "animated displacement frame")
        transform = transforms.GetLocalToWorldTransform(usd.Stage.GetPrimAtPath(stage, mesh))
        axes = numpy.asarray(transform, dtype=numpy.float64)[:3, :3]
        metric = axes @ axes.T
        length = numpy.trace(metric) / 3.0
        if length <= 0.0 or not numpy.allclose(metric / length, numpy.eye(3), rtol=0.0, atol=1e-6):
            raise GraphError(mesh, "nonuniform displacement frame")
        return float(numpy.sqrt(length))

    scales = tuple(map(extent, meshes))
    if scales and numpy.allclose(scales, scales[0], rtol=1e-6, atol=0.0):
        return scales[0]
    raise GraphError(material, "bindings require different displacement scales")


def _scalar(build: _MaterialXBuilder, operation: str, /, *operands: object) -> object:
    literals = tuple(value for value in operands if isinstance(value, float))
    if len(literals) == len(operands) and (kernel := _KERNELS.get(operation)) is not None:
        return kernel(literals)
    return build(f"ND_{operation}_float", *operands)


def _authored_fields(
    build: _MaterialXBuilder, providers: Callable[[SocketOccurrence], tuple[SocketOccurrence, ...]], native: _Source, charts: Mapping[str, str], primary: str, /
) -> Callable[[SocketOccurrence, str], object]:
    @cache
    def coordinates(state: SocketOccurrence, /) -> object:
        (held,) = providers(state)
        match held.node:
            case bpy.types.ShaderNodeMapping(vector_type="POINT" | "VECTOR" | "TEXTURE" as mode):
                ports = _sockets(held)
                rotation = authored(ports["Rotation"], "vector3")
                scale = authored(ports["Scale"], "vector3")
                location = authored(ports["Location"], "vector3") if "Location" in ports else gf.Vec3f(0.0)
                if not all(isinstance(value, gf.Vec3f) for value in (rotation, scale, location)) or rotation[0] or rotation[1]:
                    raise GraphError(held.node.name, "nonconstant or nonplanar texture transform")
                s = numpy.asarray(scale)[:2]
                t = numpy.asarray(location)[:2]
                inverse = mode == "TEXTURE"
                return build(
                    "ND_place2d_vector2",
                    texcoord=coordinates(ports["Vector"]),
                    operationorder=int(inverse),
                    rotate=degrees(rotation[2]) * (1.0 if inverse else -1.0),
                    scale=gf.Vec2f(*_values(s if inverse else 1.0 / s)),
                    offset=gf.Vec2f(*_values(t if inverse else -t)),
                )
            case bpy.types.ShaderNodeUVMap(uv_map=chart) if chart:
                name = charts.get(chart, "")
            case bpy.types.ShaderNodeUVMap() | bpy.types.ShaderNodeTexCoord() if held.socket.identifier == "UV":
                name = primary
            case _ if not held.socket.is_output:
                name = primary
            case _:
                raise GraphError(held.node.name, held.socket.identifier, "unsupported texture chart")
        if not name:
            raise GraphError(held.node.name, "unresolved texture chart")
        return build("ND_geompropvalue_vector2", geomprop=name)

    @cache
    def image(node: bpy.types.ShaderNodeTexImage, coordinate: SocketOccurrence, /) -> object:
        asset = native.assets.get(node.image)
        if node.projection != "FLAT" or asset is None:
            raise GraphError(node.name, "unsupported image mapping")
        wrap = {"REPEAT": "periodic", "EXTEND": "clamp", "CLIP": "constant", "MIRROR": "mirror"}[node.extension]
        filtering = {"Linear": "linear", "Closest": "closest", "Cubic": "cubic", "Smart": "cubic"}[node.interpolation]
        output = build("ND_image_color4", file=sdf.AssetPath(asset), texcoord=coordinates(coordinate), uaddressmode=wrap, vaddressmode=wrap, filtertype=filtering)
        if space := native.spaces.get(PurePosixPath(asset), ""):
            shade.Shader(output.GetPrim()).GetInput("file").GetAttr().SetColorSpace(space)
        return output

    @cache
    def authored(state: SocketOccurrence, kind: str, /) -> object:
        (held,) = providers(state)
        socket, node = held.socket, held.node
        ports = _sockets(held)

        def read(name: str, value_type: str, /) -> object:
            return authored(ports[name], value_type)

        match node:
            case _ if not socket.is_output or isinstance(node, bpy.types.ShaderNodeRGB | bpy.types.ShaderNodeValue):
                value = socket.default_value
                if kind == "float":
                    return float(value) if isinstance(value, int | float) else float(numpy.dot(_values(value)[:3], PyOpenColorIO.GetCurrentConfig().getDefaultLumaCoefs()))
                if kind == "boolean":
                    return bool(value)
                width = int(kind[-1])
                return (gf.Vec2f, gf.Vec3f, gf.Vec4f)[width - 2](*(_values(value)[:width] if not isinstance(value, int | float) else (float(value),) * width))
            case bpy.types.ShaderNodeTexImage():
                output = image(node, ports["Vector"])
                if socket.identifier == "Alpha":
                    return build("ND_extract_color4", output, 3)
                if kind == "float":
                    rgb = build("ND_convert_color4_vector3", output)
                    return build("ND_dotproduct_vector3", rgb, gf.Vec3f(*PyOpenColorIO.GetCurrentConfig().getDefaultLumaCoefs()))
                return output if kind == "color4" else build(f"ND_convert_color4_{kind}", output)
            case bpy.types.ShaderNodeSeparateColor(mode="RGB"):
                return build("ND_extract_color3", read("Color", "color3"), ("Red", "Green", "Blue").index(socket.identifier))
            case bpy.types.ShaderNodeSeparateXYZ():
                return build("ND_extract_vector3", read("Vector", "vector3"), "XYZ".index(socket.identifier))
            case bpy.types.ShaderNodeCombineColor(mode="RGB") | bpy.types.ShaderNodeCombineXYZ():
                return build(f"ND_combine3_{kind}", *(authored(port, "float") for port in held.inputs()[:3]))
            case bpy.types.ShaderNodeMath() if kind == "float":
                name = {"MINIMUM": "min", "MAXIMUM": "max", "ABSOLUTE": "absval", "ARCTAN2": "atan2"}.get(node.operation, node.operation.lower())
                declaration = materialx_library().getNodeDef(f"ND_{name}_float")
                if declaration is not None:
                    values = tuple(authored(port, "float") for port in held.inputs()[: len(declaration.getActiveInputs())])
                    result = _scalar(build, name, *values)
                    return _scalar(build, "clamp", result, 0.0, 1.0) if node.use_clamp else result
            case bpy.types.ShaderNodeNormalMap(space="TANGENT") if kind == "vector3":
                color = read("Color", "vector3")
                encoded = build("ND_multiply_vector3", color, gf.Vec3f(1.0, -1.0, 1.0)) if node.convention == "DIRECTX" else color
                return build("ND_normalmap_float", **{"in": encoded, "scale": read("Strength", "float")})
            case bpy.types.ShaderNodeBump() if kind == "vector3":
                height = build("ND_heighttonormal_vector3", **{"in": read("Height", "float"), "scale": read("Strength", "float")})
                distance = read("Distance", "float")
                scale = _scalar(build, "multiply", distance, -1.0) if node.invert else distance
                normal = {"normal": read("Normal", "vector3")} if any(item.socket.is_output for item in providers(ports["Normal"])) else {}
                return build("ND_normalmap_float", **{"in": height, "scale": scale, **normal})
            case bpy.types.ShaderNodeTangent(direction_type="UV_MAP") if kind == "vector3" and (not node.uv_map or charts.get(node.uv_map) == primary):
                return build("ND_tangent_vector3", space="world")
            case bpy.types.ShaderNodeNewGeometry() if socket.identifier in {"Normal", "Position"}:
                return build(f"ND_{socket.identifier.lower()}_vector3", space="world")
            case _:
                pass
        raise GraphError(node.name, socket.identifier, kind, "unsupported Blender material operand")

    return authored


def _relief(
    build: _MaterialXBuilder,
    authored: Callable[[SocketOccurrence, str], object],
    origins: Callable[[SocketOccurrence], tuple[SocketOccurrence, ...]],
    material: object,
    native: _Source,
    placement: Callable[[], float],
    units: float,
    /,
    *,
    universal: bool,
) -> object | None:
    if (root := native.displacement) is None:
        return None
    owner, node = shade.Material.GetPrim(material), root.node
    if not isinstance(node, bpy.types.ShaderNodeDisplacement) or native.displacement_method == "BUMP":
        raise GraphError(owner.GetPath(), "unsupported displacement mode", node.bl_idname, native.displacement_method)
    ports = _sockets(root)
    if origins(ports["Normal"]):
        raise GraphError(owner.GetPath(), "displacement uses an explicit direction")
    height, midlevel, gain = (authored(ports[name], "float") for name in ("Height", "Midlevel", "Scale"))
    scalar = partial(_scalar, build)
    height = scalar("subtract", height, midlevel)
    world = node.space == "WORLD"
    stage_scale = units / geom.GetStageMetersPerUnit(owner.GetStage()) if world else 1.0
    scale = scalar("multiply", gain, stage_scale / placement()) if world else gain
    _connected(shade.Material.CreateDisplacementOutput(material, CONTEXT), build("ND_displacement_float", displacement=height, scale=scale))
    owner.SetCustomDataByKey("blender:displacementMethod", native.displacement_method)
    if universal:
        return scalar("multiply", height, scalar("multiply", gain, stage_scale if world else placement()))
    return None


def _transform(registry: object, shader: object, definition: object, name: str, function: str, operand: float | tuple[float, ...], /) -> None:
    value, attr = input_value(shader, definition, name)
    port = shade.Shader.GetInput(shader, name)
    kind, right = ("vector3", gf.Vec3f(*operand)) if isinstance(operand, tuple) else ("float", operand)
    if attr is not None and shade.Output(attr):
        node = _materialx(registry, shade.Shader.GetPrim(shader).GetParent(), f"ND_{function}_{kind}", in1=shade.Output(attr), in2=right)
        _connected(port, node)
    else:
        port.Set(_AFFINE[function](value, right))


def _appearance_assets(root: object, spaces: Mapping[PurePosixPath, str], charts: Mapping[str, str], /) -> None:
    for node in (shade.Shader(prim) for prim in usd.PrimRange(root) if prim.IsA(shade.Shader)):
        port = node.GetInput("file")
        attr = source(port) if port else None
        asset = usd.Attribute.Get(attr) if attr is not None else None
        if isinstance(asset, sdf.AssetPath) and (space := spaces.get(PurePosixPath(asset.path))) is not None:
            kind = next((output.GetTypeName() for output in node.GetOutputs()), None)
            usd.Attribute.SetColorSpace(attr, space if kind in COLORS else PyOpenColorIO.ROLE_DATA)
        if node.GetIdAttr().Get() == "ND_geompropvalue_vector2":
            chart = node.GetInput("geomprop")
            current = chart.Get()
            if (resolved := charts.get(current)) is not None and resolved != current:
                chart.Set(resolved)


def _appearance(
    registry: object,
    shader: object,
    definition: object,
    fields: Mapping[str, SocketOccurrence],
    origins: Callable[[SocketOccurrence], tuple[SocketOccurrence, ...]],
    charts: Mapping[str, str],
    primary: str,
    meters_per_unit: float,
    normals: Callable[[object, str], tuple[str, str]],
    meshes: set[object],
    /,
) -> None:
    @cache
    def normal(attr: object, occurrence: SocketOccurrence, /) -> None:
        node, schema, _ = operation(registry, attr)
        producer = occurrence.node
        prim = node.GetPrim()
        match producer:
            case bpy.types.ShaderNodeBump() if schema.GetFunction() == "normalmap":
                ports = _sockets(occurrence)
                width = ports["Filter Width"]
                (width,) = origins(width) or (width,)
                if isinstance(width.socket, bpy.types.NodeSocketFloatPixel | bpy.types.NodeSocketFloat) and (not width.socket.is_output or isinstance(width.node, bpy.types.ShaderNodeValue)):
                    prim.SetCustomDataByKey("blender:bumpFilterWidth", width.socket.default_value)
                prim.SetCustomDataByKey("blender:bumpInvert", producer.invert)
                _, operand = input_value(node, schema, "normal")
                for parent in origins(ports["Normal"]) if operand is not None and shade.Output(operand) else ():
                    normal(operand, parent)
            case bpy.types.ShaderNodeNormalMap():
                chart = charts.get(producer.uv_map) if producer.uv_map else primary
                if schema.GetFunction() != "normalmap" or producer.space != "TANGENT" or chart in {"", None}:
                    raise GraphError(shade.Shader.GetPath(node), "unsupported normal basis", producer.space, producer.uv_map)
                prim.SetCustomDataByKey("blender:normalChart", chart)
                prim.SetCustomDataByKey("blender:normalBase", producer.base)
                if chart != primary:
                    (frame,) = {normals(mesh, chart) for mesh in meshes}
                    _normal_frame(registry, node, frame)
                if producer.convention == "DIRECTX":
                    _transform(registry, node, schema, "in", "add", (0.0, 1.0, 0.0))
            case _:
                return

    for name, occurrence in fields.items():
        _, attr = input_value(shader, definition, name)
        if attr is not None and shade.Output(attr):
            if isinstance(occurrence.node, bpy.types.ShaderNodeBump | bpy.types.ShaderNodeNormalMap):
                normal(attr, occurrence)
        elif not isinstance(occurrence.node, bpy.types.ShaderNodeRGB | bpy.types.ShaderNodeValue):
            raise GraphError(shade.Shader.GetPath(shader), name, "native MaterialX omitted a linked value", occurrence.node.bl_idname)

    for name in ("transmission_depth", "subsurface_radius"):
        port = shade.Shader.GetInput(shader, name)
        if port:
            _transform(registry, shader, definition, name, "multiply", meters_per_unit * 100.0)
            port.GetAttr().SetCustomDataByKey("unit", "centimeter")


def _conductor_reflectance(operands: tuple[NDArray[numpy.float32], ...], /) -> object:
    ior, extinction = operands
    k = numpy.square(extinction)
    return (numpy.square(ior - 1.0) + k) / (numpy.square(ior + 1.0) + k)


def _specular_lobes(values: Mapping[str, _Field], dielectric: _Field, /) -> dict[str, _Field]:
    color = values.get("diffuseColor", (0.18, 0.18, 0.18))
    metalness = values.get("metallic", 0.0)
    return {name: value for name, value in values.items() if name != "metallic"} | {
        "diffuseColor": _componentwise(mul, color, _componentwise(sub, 1.0, metalness)),
        "specularColor": _expression(_mix, color, dielectric, metalness),
        "useSpecularWorkflow": 1.0,
    }


def _area_mix(foreground: Mapping[str, _Field], background: Mapping[str, _Field], weight: _Field, registry: object, /) -> dict[str, _Field]:
    def lobes(values: Mapping[str, _Field], /) -> Mapping[str, _Field]:
        return values if "specularColor" in values else _specular_lobes(values, _expression(_fresnel, values.get("ior", 1.5)))

    fg, bg = map(lobes, (foreground, background))
    definition = _definition(registry, "UsdPreviewSurface")
    front, back = fg.get("opacity", 1.0), bg.get("opacity", 1.0)
    present = _expression(_mix, front, back, weight)

    def covered(operands: tuple[NDArray[numpy.float32], ...], /) -> object:
        opacity, weight, total = operands
        return numpy.divide(opacity * weight, total, out=numpy.zeros_like(total), where=total > 0.0)

    ratio = weight if front == back else _expression(covered, front, weight, present)

    def blend(name: str, /) -> _Field:
        default = _value(definition.GetShaderInput(name).GetDefaultValue())
        left, right = fg.get(name, default), bg.get(name, default)
        if left == right:
            return left
        result = _expression(_mix, left, right, ratio)
        return _expression(lambda operands: _normalized(operands[0]), result) if name == "normal" else result

    values = {name: blend(name) for name in fg.keys() | bg.keys() if name not in {"metallic", "useSpecularWorkflow", "opacity"}}
    return values | {"opacity": present, "useSpecularWorkflow": 1.0}


def export_hook(*, renamed_uv: bool, retain_materialx: bool, universal: bool, report: Callable[[Outcome[None]], None], engine: str = "CYCLES") -> type[bpy.types.USDHook]:
    """Complete the material's native and universal render contexts before publication."""
    registry = sdr.Registry()
    follow = upstream()
    authored: dict[object, _Source] = {}

    @cache
    def providers(state: SocketOccurrence, /) -> tuple[SocketOccurrence, ...]:
        return tuple(source for source in reached((state,), lambda inlet: follow(inlet) or ()) if not follow(source))

    def origins(state: SocketOccurrence, /) -> tuple[SocketOccurrence, ...]:
        return tuple(source for source in providers(state) if follow(source) is None)

    def remember(context: _MaterialExportContext, material: bpy.types.Material, target: object, /) -> bool:
        path = shade.Material.GetPath(target)
        match attempt(path, _material_source, follow, origins, context, material, engine):
            case Ok(ok=native) if native is not None:
                authored[path] = native
                return True
            case Ok():
                return False
            case failure:
                report(failure.map(lambda _: None))
                return False

    def project(context: _SceneExportContext, /) -> None:
        stage = context.get_stage()
        bindings = _charts(stage, context.get_prim_map(), renamed=renamed_uv)
        rasterize = _rasterizer(stage, PyOpenColorIO.GetCurrentConfig())
        scene = context.get_depsgraph().scene
        if scene is None:
            raise GraphError(stage, "missing export scene")
        meters_per_unit = length_scale(scene.unit_settings)
        tangents = cache(_tangents)

        def normals(mesh: object, chart: str, /) -> tuple[str, str]:
            return tangents(_editable_mesh(stage, mesh), chart)

        def resolved(material: object, native: _Source, /) -> None:
            path, owner = shade.Material.GetPath(material), shade.Material.GetPrim(material)
            rich, _, _ = shade.Material.ComputeSurfaceSource(material, CONTEXT)
            basic, _, _ = shade.Material.ComputeSurfaceSource(material)
            common, active, meshes = bindings.get(path, (set(), set(), set()))
            primary = next(iter(active)) if len(active) == 1 else ""
            charts = dict(common)
            placement = cache(partial(_extent, stage, meshes, path))
            domain = cache(partial(_mesh_chart, stage, meshes))
            build = partial(_materialx, registry, owner)
            scalar = partial(_scalar, build)
            authored_value = _authored_fields(build, providers, native, charts, primary)
            sample = _sampling(registry, charts, primary, native.spaces)
            unsupported: list[str] = []
            approximated: list[str] = []
            failed: list[str] = []
            values: dict[str, _Field] = {}

            def read(value: object, /) -> _Field:
                return sample(value.GetAttr()) if isinstance(value, shade.Output) else _value(value)

            @cache
            def closure(occurrence: SocketOccurrence, /) -> tuple[object, dict[str, _Field]]:
                node = occurrence.node
                ports = _sockets(occurrence)
                linked = {name: source for name, port in ports.items() for source in origins(port)}

                def authored(name: str, kind: str, /) -> object:
                    return authored_value(ports[name], kind)

                match node:
                    case bpy.types.ShaderNodeBsdfOpenPBR():
                        identifier = "ND_open_pbr_surface_surfaceshader"
                        schema = _definition(registry, identifier)
                        fields = {name.lower().replace(" ", "_"): source for name, source in linked.items() if name != "Weight"}
                        if occurrence == native.surface and rich and rich.GetIdAttr().Get() == identifier:
                            shader = rich
                            output = _output(registry, shader)
                        else:
                            declaration = materialx_library().getNodeDef(identifier)
                            sockets = {name.lower().replace(" ", "_"): name for name in ports}
                            inputs = {
                                key: authored(sockets[key], port.getType())
                                for port in declaration.getActiveInputs()
                                if (key := port.getName()) in sockets and (not port.getDefaultGeomPropString() or sockets[key] in linked)
                            }
                            output = build(identifier, **inputs)
                            shader = shade.Shader(output.GetPrim())
                        _appearance(registry, shader, schema, fields, origins, charts, primary, meters_per_unit, normals, meshes)
                        if not universal:
                            return output, {}
                        fields_preview, missing, fitted, errors = _plan(shader, schema, sample)
                        unsupported.extend(missing)
                        approximated.extend(fitted)
                        failed.extend(errors)
                        return output, fields_preview
                    case bpy.types.ShaderNodeBsdfMetallic(fresnel_type="PHYSICAL_CONDUCTOR"):
                        identifier = "ND_conductor_bsdf"
                        lobe = {
                            "ior": authored("IOR", "color3"),
                            "extinction": authored("Extinction", "color3"),
                            "thinfilm_thickness": authored("Thin Film Thickness", "float"),
                            "thinfilm_ior": authored("Thin Film IOR", "float"),
                        }
                        normal_ports = {key.casefold(): value for key, value in linked.items() if key in {"Normal", "Tangent"}}
                        lobe.update({name: authored(name.title(), "vector3") for name in normal_ports})
                        roughness = authored("Roughness", "float")
                        alpha = scalar("power", scalar("clamp", roughness, 0.0, 1.0), 2.0)
                        tangent = lobe.get("tangent")
                        anisotropy = authored("Anisotropy", "float") if tangent is not None else 0.0
                        if anisotropy != 0.0:
                            ratio = scalar("multiply", scalar("clamp", anisotropy, 0.0, 1.0), 0.9)
                            aspect = scalar("sqrt", scalar("subtract", 1.0, ratio))
                            widths = scalar("divide", alpha, aspect), scalar("multiply", alpha, aspect)
                            rotation = authored("Rotation", "float")
                            if rotation != 0.0:
                                axis = lobe.get("normal") or build("ND_normal_vector3", space="world")
                                lobe["tangent"] = build("ND_rotate3d_vector3", **{"in": tangent, "amount": scalar("multiply", rotation, -360.0), "axis": axis})
                        else:
                            widths = (alpha, alpha)
                        widths_input = gf.Vec2f(*widths) if all(isinstance(value, float) for value in widths) else build("ND_combine2_vector2", in1=widths[0], in2=widths[1])
                        conductor = build(identifier, **lobe, roughness=widths_input)
                        shader = shade.Shader(conductor.GetPrim())
                        for name in ("ior", "extinction"):
                            shader.GetInput(name).GetAttr().SetColorSpace(PyOpenColorIO.ROLE_DATA)
                        shader.GetPrim().SetCustomDataByKey("blender:conductorDistribution", node.distribution)
                        _appearance(registry, shader, _definition(registry, identifier), normal_ports, origins, charts, primary, meters_per_unit, normals, meshes)
                        output = build("ND_surface", bsdf=conductor)
                        if not universal:
                            return output, {}
                        approximated.extend(("conductorFresnel", *(("anisotropicWidths",) if tangent is not None else ()), *(("thinFilm",) if lobe["thinfilm_thickness"] != 0.0 else ())))
                        color = _expression(_conductor_reflectance, *(read(lobe[name]) for name in ("ior", "extinction")))
                        normal = lobe.get("normal")
                        fields_preview = {"diffuseColor": color, "roughness": _expression(_clip, read(roughness), 0.0, 1.0), "metallic": 1.0}
                        if normal is not None:
                            fields_preview["normal"] = sample(normal.GetAttr())
                        return output, fields_preview
                    case bpy.types.ShaderNodeMixShader():
                        _, background, foreground = occurrence.inputs()
                        back, bg = closure(linked[background.socket.identifier])
                        front, fg = closure(linked[foreground.socket.identifier])
                        factor = scalar("clamp", authored("Fac", "float"), 0.0, 1.0)
                        output = build("ND_mix_surfaceshader", fg=front, bg=back, mix=factor)
                        if not universal:
                            return output, {}
                        approximated.append("closureAreaMix")
                        return output, _area_mix(fg, bg, read(factor), registry)
                    case bpy.types.ShaderNodeBsdfTransparent():
                        return build("ND_surface", opacity=0.0), {"opacity": 0.0, "diffuseColor": (0.0, 0.0, 0.0)}
                    case _:
                        raise GraphError(path, node.bl_idname, "unsupported material closure")

            _appearance_assets(owner, native.spaces, charts)
            if native.volume and not material.GetVolumeOutput(CONTEXT):
                owner.SetCustomDataByKey("materialxUnsupportedTerminals", "volume")
            if native.surface is not None:
                if native.unsupported or (not native.projected and retain_materialx and (not rich or rich == basic)):
                    raise GraphError(path, engine, "native USD changed or omitted the active graph", native.unsupported or native.surface.node.bl_idname)
                if native.projected:
                    output, values = closure(native.surface)
                    _connected(shade.Material.CreateSurfaceOutput(material, CONTEXT), output)

            displacement = _relief(build, authored_value, origins, material, native, placement, meters_per_unit, universal=universal)
            if not universal or not (native.projected or displacement is not None):
                return
            if displacement is not None:
                if any(prim.GetCustomDataByKey("blender:normalBase") == "ORIGINAL" for prim in usd.PrimRange(owner)):
                    approximated.append("undisplacedNormalReference")
                if native.displacement_method == "BOTH":
                    approximated.append("displacementBump")
                try:
                    values["displacement"] = read(displacement)
                except ValueError as cause:
                    failed.append(f"displacement: {cause}")

            definition = _definition(registry, "UsdPreviewSurface")
            published = {}
            for name, field in values.items():
                kind = _type(sdr.ShaderNode.GetShaderInput(definition, name))
                try:
                    baked = rasterize(field, kind, domain)
                    if isinstance(baked, _Sample) and all(baked.texture.asset != image.asset for image in _textures(field)):
                        approximated.append(f"{name} (sampled texture)")
                    published[name] = gf.Vec3f(*baked) if isinstance(baked, tuple) else int(baked) if kind == TYPES.Int else baked
                except (ValueError, ArithmeticError, KeyError, TypeError) as cause:
                    failed.append(f"{name}: {cause}")
            if failed and not retain_materialx:
                raise GraphError(path, "USD Preview cannot preserve the active fields", tuple(failed))
            if native.projected:
                _publish(material, registry, published, meshes, frame=primary)
                if basic and basic.GetIdAttr().Get() == "UsdPreviewSurface" and basic.GetPath().GetParentPath() == path:
                    usd.Stage.RemovePrim(stage, basic.GetPath())
            elif basic and "displacement" in published:
                _publish(material, registry, {"displacement": published["displacement"]}, meshes, terminal=basic)
            if "displacement" in values and not basic and not native.projected:
                raise GraphError(path, "native Preview omitted its surface")
            for name, issues in (("previewUnsupportedInputs", (*unsupported, *failed)), ("previewApproximateInputs", approximated)):
                if issues:
                    owner.SetCustomDataByKey(name, ", ".join(dict.fromkeys(issues)))

        for path, native in authored.items():
            material = shade.Material.Get(stage, path)
            resolved(material, native)
            retained = retain_materialx or not material.ComputeSurfaceSource()[0]
            _prune_material(stage, material, retain_materialx=retained)

    def on_export(context: _SceneExportContext, /) -> bool:
        outcome = attempt(usd.Stage.GetRootLayer(context.get_stage()).identifier, project, context)
        report(outcome)
        return outcome.is_ok()

    name = "OpenPBRPreviewFallback"
    return type(name, (bpy.types.USDHook,), {"bl_idname": name, "bl_label": "OpenPBR Preview", "on_export": staticmethod(on_export), "on_material_export": staticmethod(remember)})


__all__ = ["export_hook"]
