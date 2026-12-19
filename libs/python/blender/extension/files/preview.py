"""Projects OpenPBR fields onto a universal USD Preview Surface."""

from collections.abc import Callable, Mapping
from functools import cache, partial
from importlib import import_module
from itertools import accumulate, count, pairwise
from math import atan2, copysign, cos, degrees, radians, sin
from operator import add, mul, sub, truediv
from pathlib import Path, PurePosixPath
from typing import Literal, Protocol, Self

import bpy
from expression import NOTHING, Ok, Some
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
    GraphError,
    IMAGE_INPUTS,
    input_value,
    operation,
    sdf,
    sdr,
    shade,
    source,
    SURFACE,
    TYPES,
    usd,
    WIDTHS,
)
from rasm.blender.nodes.trees import SocketOccurrence, upstream
from rasm.blender.render.color.spaces import working_space
from rasm.imaging.color.processors import REC709_SCENE, space_processor
from rasm.imaging.files.buffers import rgba
from rasm.imaging.files.formats import Deflate, Storage
from rasm.imaging.files.images import ImageFile, read_file
from rasm.records.faults import Outcome
from rasm.records.trees import reached

tf = import_module("pxr.Tf")
mtlx = import_module("pxr.UsdMtlx")
_ADDRESS = {"periodic": "repeat", "clamp": "clamp", "mirror": "mirror", "constant": "black"}
_BINDINGS = {
    "base_color": "diffuseColor",
    "base_metalness": "metallic",
    "specular_roughness": "roughness",
    "specular_ior": "ior",
    "geometry_opacity": "opacity",
    "coat_weight": "clearcoat",
    "coat_roughness": "clearcoatRoughness",
    "emission_color": "emissiveColor",
    "geometry_normal": "normal",
}
_AFFINE = {"add": add, "subtract": sub, "multiply": mul, "divide": truediv}


class _MaterialExportContext(Protocol):
    def export_texture(self, image: bpy.types.Image, /) -> str: ...


class _Source(Struct, frozen=True):
    surface: bpy.types.Node | None
    openpbr: bool
    fields: Mapping[str, SocketOccurrence]
    assets: Mapping[bpy.types.Image, str]
    spaces: Mapping[PurePosixPath, str]
    displacement: SocketOccurrence | None
    displacement_method: str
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
    closure = surface.node if surface else None
    nodes = dict.fromkeys(state.node for state in reached(active.values(), edges))
    openpbr = any(isinstance(node, bpy.types.ShaderNodeBsdfOpenPBR) for node in nodes)
    displacement = active.get("Displacement")
    fields = {
        name.lower().replace(" ", "_"): producer
        for name, inlet in (_sockets(surface).items() if surface and isinstance(closure, bpy.types.ShaderNodeBsdfOpenPBR) else ())
        for producer in origins(inlet)
    }
    images = dict.fromkeys(node.image for node in nodes if isinstance(node, bpy.types.ShaderNodeTexImage) and node.image is not None)
    assets = {image: asset for image in images if (asset := context.export_texture(image))} if openpbr or displacement else {}
    spaces = {
        PurePosixPath(asset): PyOpenColorIO.ROLE_DATA if tag.ok.is_data else tag.ok.interop_id or tag.ok.colorspace for image, asset in assets.items() if isinstance(tag := ImageTag.of(image), Ok)
    }
    unsupported = dict.fromkeys((
        *(name for name, state in active.items() if name == "Volume" or common.get(name) != state),
        *(
            node.bl_idname
            for node in nodes
            if isinstance(node, bpy.types.ShaderNodeTexNoise | bpy.types.ShaderNodeTexVoronoi) or (isinstance(node, bpy.types.ShaderNodeTexImage) and node.projection != "FLAT")
        ),
    ))
    return _Source(closure, openpbr, fields, assets, spaces, displacement, material.displacement_method, tuple(unsupported))


class _SceneExportContext(Protocol):
    def get_stage(self, /) -> object: ...
    def get_depsgraph(self, /) -> bpy.types.Depsgraph: ...
    def get_prim_map(self, /) -> Mapping[object, list[bpy.types.ID]]: ...


class _Coordinates(Struct, frozen=True):
    chart: str
    matrix: tuple[float, ...] = (1.0, 0.0, 0.0, 1.0)
    offset: tuple[float, ...] = (0.0, 0.0)

    def transformed(self, /, *, scale: tuple[float, float] = (1.0, 1.0), angle: float = 0.0, offset: tuple[float, float] = (0.0, 0.0)) -> Self:
        c, s = cos(radians(angle)), sin(radians(angle))
        rotation = numpy.array(((c, -s), (s, c))) * scale
        return replace(self, matrix=_values(rotation @ numpy.reshape(self.matrix, (2, 2))), offset=_values(rotation @ self.offset + offset))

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


class _Sample(Struct, frozen=True):
    texture: _Texture
    components: tuple[int, ...]
    scale: tuple[float, ...] = (1.0, 1.0, 1.0, 1.0)
    bias: tuple[float, ...] = (0.0, 0.0, 0.0, 0.0)

    def affine(self, scale: float | tuple[float, ...], bias: float | tuple[float, ...] = 0.0, /) -> "_Sample":
        gains = dict(zip(self.components, scale if isinstance(scale, tuple) else (scale,) * len(self.components), strict=True))
        offsets = dict(zip(self.components, bias if isinstance(bias, tuple) else (bias,) * len(self.components), strict=True))
        return replace(
            self,
            scale=tuple(value * gains.get(index, 1.0) for index, value in enumerate(self.scale)),
            bias=tuple(value * gains.get(index, 1.0) + offsets.get(index, 0.0) for index, value in enumerate(self.bias)),
        )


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


def _linear(node: object, definition: object, function: str, /) -> tuple[object, float | tuple[float, ...], float | tuple[float, ...]]:
    left, right = (input_value(node, definition, name) for name in ("in1", "in2"))
    reverse = right[0] is None
    varying, fixed = (right, left) if reverse else (left, right)
    if varying[0] is not None or fixed[0] is None:
        raise GraphError(shade.Shader.GetPath(node), "unsupported affine operands", function)
    value = fixed[0] if isinstance(fixed[0], float) else _values(fixed[0])
    return varying[1], *_coefficients(_AFFINE[function], value, reverse=reverse)


def _coordinates(registry: object, attr: object | None, charts: Mapping[str, str], primary: str, /) -> _Coordinates:
    if attr is None:
        return _Coordinates(primary)
    shader, definition, _ = operation(registry, attr)

    def coordinates(name: str, /) -> _Coordinates:
        _, upstream = input_value(shader, definition, name)
        return _coordinates(registry, upstream, charts, primary)

    def parameter(name: str) -> tuple[float, ...]:
        return _values(_constant(shader, definition, name))

    def placed() -> _Coordinates:
        sx, sy = parameter("scale")
        px, py = parameter("pivot")
        tx, ty = parameter("offset")
        (angle,) = parameter("rotate")
        local = coordinates("texcoord").transformed(offset=(-px, -py))
        if _constant(shader, definition, "operationorder") == 1:
            return local.transformed(offset=(-tx, -ty)).transformed(angle=-angle).transformed(scale=(1.0 / sx, 1.0 / sy), offset=(px, py))
        return local.transformed(scale=(1.0 / sx, 1.0 / sy), angle=-angle, offset=(px - tx, py - ty))

    function = sdr.ShaderNode.GetFunction(definition)
    match function:
        case "geompropvalue" if (name := _constant(shader, definition, "geomprop")) in charts and isinstance(name, str):
            return _Coordinates(charts[name])
        case "texcoord" if _constant(shader, definition, "index") == 0:
            return _Coordinates(primary)
        case "convert":
            return coordinates("in")
        case "rotate2d" | "rotate3d":
            (angle,) = parameter("amount")
            x, y, z = parameter("axis") if function == "rotate3d" else (0.0, 0.0, 1.0)
            if angle and (x or y or not z):
                raise GraphError(usd.Attribute.GetPath(attr), "nonplanar texture rotation")
            return coordinates("in").transformed(angle=angle if z < 0.0 else -angle)
        case "place2d":
            return placed()
        case _ if function in _AFFINE:
            upstream, scale, offset = _linear(shader, definition, function)
            uv = _coordinates(registry, upstream, charts, primary)
            return uv.transformed(
                scale=(scale[0], scale[min(1, len(scale) - 1)]) if isinstance(scale, tuple) else (scale, scale),
                offset=(offset[0], offset[min(1, len(offset) - 1)]) if isinstance(offset, tuple) else (offset, offset),
            )
        case _:
            raise GraphError(usd.Attribute.GetPath(attr), "unresolved Preview chart")


class _Expression(Struct, frozen=True):
    calculate: Callable[[tuple[NDArray[numpy.float32], ...]], object]
    operands: tuple["_Field", ...]


type _Field = float | tuple[float, ...] | _Sample | _Expression


def _textures(field: _Field, /) -> tuple[_Texture, ...]:
    return tuple(dict.fromkeys(row.texture for row in reached((field,), lambda row: row.operands if isinstance(row, _Expression) else ()) if isinstance(row, _Sample)))


def _derivative(values: NDArray[numpy.float32], axis: int, wrap: str, /) -> NDArray[numpy.float32]:
    start, end = numpy.roll(values, 1, axis), numpy.roll(values, -1, axis)
    if wrap != "repeat":
        first, last = numpy.moveaxis(start, axis, 0), numpy.moveaxis(end, axis, 0)
        edge = numpy.moveaxis(values, axis, 0)
        first[0], last[-1] = (0.0, 0.0) if wrap == "black" else (edge[0], edge[-1])
    return numpy.asarray((end - start) * (0.5 * values.shape[axis]), dtype=numpy.float32)


def _height_normal(height: _Field, strength: _Field, reference: _Coordinates, /) -> _Field:
    textures = _textures(height)
    if not textures:
        return (0.5, 0.5, 1.0)
    first = textures[0]
    chart = first.coordinates
    if any(image.coordinates != chart for image in textures) or chart.chart != reference.chart:
        raise GraphError(chart.chart, reference.chart, "height and normal use different charts")
    jacobian = numpy.reshape(chart.matrix, (2, 2)) @ numpy.linalg.inv(numpy.reshape(reference.matrix, (2, 2)))

    def encoded(operands: tuple[NDArray[numpy.float32], ...], /) -> NDArray[numpy.float32]:
        values, gain = operands
        if values.ndim < 3:
            return numpy.array((0.5, 0.5, 1.0), dtype=numpy.float32)
        u, v = (_derivative(values, axis, wrap) for axis, wrap in zip((1, 0), first.wrap, strict=True))
        gradient = numpy.concatenate((u, -v), axis=-1) @ jacobian
        normal = numpy.concatenate((-gradient * gain / 16.0, numpy.ones_like(values)), axis=-1)
        return numpy.asarray(normal / (2.0 * numpy.linalg.norm(normal, axis=-1, keepdims=True)) + 0.5, dtype=numpy.float32)

    return _expression(encoded, height, strength)


def _channels(field: _Field, channels: tuple[int, ...], /) -> _Field:
    match field:
        case _Sample(components=components):
            return replace(field, components=tuple(components[channel] for channel in channels))
        case tuple():
            return _values(numpy.take(numpy.asarray(field), channels))
        case _:

            def selected(operands: tuple[NDArray[numpy.float32], ...], /) -> object:
                return numpy.take(operands[0], channels, axis=-1)

            return _Expression(selected, (field,))


def _expression(calculate: Callable[[tuple[NDArray[numpy.float32], ...]], object], /, *operands: _Field) -> _Field:
    if all(isinstance(operand, float | tuple) for operand in operands):
        result = _values(calculate(tuple(numpy.asarray(operand, dtype=numpy.float32).reshape(-1) for operand in operands)))
        return result[0] if len(result) == 1 else result
    return _Expression(calculate, operands)


def _combine(*fields: _Field) -> _Field:
    first = fields[0]
    if isinstance(first, _Sample) and all(isinstance(field, _Sample) and field.texture == first.texture for field in fields):
        rows = tuple((channel, field.scale[channel], field.bias[channel]) for field in fields if isinstance(field, _Sample) for channel in field.components)
        components = tuple(row[0] for row in rows)
        if len(set(components)) == len(components):
            adjustments = {channel: (scale, bias) for channel, scale, bias in rows}
            scale, bias = zip(*(adjustments.get(index, (1.0, 0.0)) for index in range(4)), strict=True)
            return _Sample(first.texture, components, scale, bias)
    return _expression(lambda pixels: numpy.concatenate(numpy.broadcast_arrays(*pixels), axis=-1), *fields)


def _componentwise(calculate: Callable[[ArrayLike, ArrayLike], object], a: _Field, b: _Field, /) -> _Field:
    if calculate is mul and a == 1.0:
        return b
    if (calculate is mul and b == 1.0) or (calculate in {add, sub} and b == 0.0):
        return a
    varying, fixed = (a, b) if isinstance(a, _Sample) else (b, a)
    match varying, fixed:
        case _Sample(), float() | tuple() if calculate is not truediv or varying is a:
            literal = fixed if isinstance(fixed, float) else _values(fixed)
            return varying.affine(*_coefficients(calculate, literal, reverse=varying is b))
        case _:
            return _expression(lambda values: calculate(values[0], values[1]), a, b)


def _ufunc(operation: numpy.ufunc, operands: tuple[NDArray[numpy.float32], ...], /) -> object:
    return operation(*operands)


def _select(compare: numpy.ufunc, operands: tuple[NDArray[numpy.float32], ...], /) -> object:
    a, b, yes, no = operands
    return numpy.where(compare(a, b), yes, no)


def _dot(operands: tuple[NDArray[numpy.float32], ...], /) -> NDArray[numpy.float32]:
    left, right = operands
    return numpy.asarray(numpy.sum(left * right, axis=-1, keepdims=True), dtype=numpy.float32)


def _mix(operands: tuple[NDArray[numpy.float32], ...], /) -> object:
    foreground, background, weight = operands
    return background + weight * (foreground - background)


def _clamp(operands: tuple[NDArray[numpy.float32], ...], /) -> object:
    values, low, high = operands
    return numpy.clip(values, low, high)


_KERNELS: dict[str, tuple[Callable[[tuple[NDArray[numpy.float32], ...]], object], tuple[str, ...]]] = {
    **{name: (partial(_select, op), ("value1", "value2", "in1", "in2")) for name, op in (("ifgreater", numpy.greater), ("ifgreatereq", numpy.greater_equal), ("ifequal", numpy.equal))},
    **{name: (partial(_ufunc, op), ("in1", "in2")) for name, op in (("min", numpy.minimum), ("max", numpy.maximum), ("power", numpy.power))},
    **{name: (partial(_ufunc, op), ("in",)) for name, op in (("sqrt", numpy.sqrt), ("absval", numpy.abs), ("sign", numpy.sign))},
    "clamp": (_clamp, ("in", "low", "high")),
    "dotproduct": (_dot, ("in1", "in2")),
    "mix": (_mix, ("fg", "bg", "mix")),
}


def _calculate(name: str, operands: tuple[_Field, ...], /) -> _Field:
    if name in _AFFINE:
        a, b = operands
        return _componentwise(_AFFINE[name], a, b)
    if name.startswith("combine"):
        return _combine(*operands)
    return _expression(_KERNELS[name][0], *operands)


_INPUTS = {
    **dict.fromkeys(_AFFINE, ("in1", "in2")),
    **{name: ports for name, (_, ports) in _KERNELS.items()},
    **{f"combine{width}": tuple(f"in{index}" for index in range(1, width + 1)) for width in (2, 3, 4)},
}


def _sampling(registry: object, charts: Mapping[str, str], primary: str, spaces: Mapping[PurePosixPath, str], /) -> Callable[[object], _Field]:
    coordinates = cache(lambda attr: _coordinates(registry, attr, charts, primary))

    def texture(node: object, definition: object, kind: object, width: int, /) -> _Texture:
        read = partial(_constant, node, definition)
        unsupported = tuple(
            name
            for name in sdr.ShaderNode.GetShaderInputNames(definition)
            if name not in {*IMAGE_INPUTS, "default", "sourceColorSpace"} and read(name) != sdr.ShaderNode.GetShaderInput(definition, name).GetDefaultValue()
        )
        asset, attr = input_value(node, definition, "file")
        uv = coordinates(source(shade.Shader.GetInput(node, "texcoord")))
        if unsupported or attr is None or not isinstance(asset, sdf.AssetPath) or not asset.path or not uv.chart:
            raise GraphError(shade.Shader.GetPath(node), "unsupported image sampling", asset, uv.chart, unsupported)
        tag = read("sourceColorSpace") if sdr.ShaderNode.GetShaderInput(definition, "sourceColorSpace") else ""
        space = (spaces.get(PurePosixPath(asset.path)) or color_space(attr, explicit=str(tag))) if kind in COLORS else PyOpenColorIO.ROLE_DATA
        origin = authored_layer(attr)
        stage = usd.Attribute.GetPrim(attr).GetStage()
        path = sdf.ComputeAssetPathRelativeToLayer(origin, asset.path) if origin != stage.GetEditTarget().GetLayer() else asset.path
        values = _values(read("default"))
        u, v = (_ADDRESS[str(read(name))] for name in IMAGE_INPUTS[2:4])
        if "black" in {u, v} and any(values):
            raise GraphError(shade.Shader.GetPath(node), "nonblack image border")
        fallback = (*values, *((0.0,) * (3 - width)), 1.0)[:4]
        return _Texture(path, uv, space, (u, v), fallback, str(read("filtertype")))

    @cache
    def sampled(attr: object, /) -> _Field:
        node, definition, output = operation(registry, attr)
        function: str = sdr.ShaderNode.GetFunction(definition)
        kind = usd.Attribute.GetTypeName(attr)
        width = 1 if kind == TYPES.Float else WIDTHS.get(kind, 0)

        def read(name: str) -> _Field:
            value, linked = input_value(node, definition, name)
            if linked is not None and shade.Output(linked):
                return sampled(linked)
            values = _values(value)
            return values[0] if len(values) == 1 else values

        match function:
            case "image" if width:
                return _Sample(texture(node, definition, kind, width), tuple(range(width)))
            case "constant":
                return read("value")
            case "heighttonormal":
                chart = coordinates(source(shade.Shader.GetInput(node, "texcoord")))
                return _height_normal(read("in"), read("scale"), chart)
            case "extract" | "separate2" | "separate3" | "separate4":
                inlet = sdr.ShaderNode.GetShaderInput(definition, "in").GetTypeAsSdfType().GetSdfType()
                index = _constant(node, definition, "index") if function == "extract" else None
                channel = component(function, output, WIDTHS.get(inlet, 0), index=index)
                if channel is not None:
                    return _channels(read("in"), (channel,))
            case "convert":
                inlet = sdr.ShaderNode.GetShaderInput(definition, "in").GetTypeAsSdfType().GetSdfType()
                data = read("in")
                incoming = WIDTHS.get(inlet, 1)
                if width <= incoming and width > 1:
                    return data if width == incoming else _channels(data, tuple(range(width)))
                if width > 1 and incoming == 1:
                    return _combine(*(data,) * width)
                if width == 1 and inlet in COLORS:
                    rgb = _channels(data, (0, 1, 2))
                    luma = _values(PyOpenColorIO.GetCurrentConfig().getDefaultLumaCoefs())
                    return _expression(_dot, rgb, luma)
            case _ if function in _INPUTS:
                return _calculate(function, tuple(map(read, _INPUTS[function])))
            case _:
                pass
        raise GraphError(usd.Attribute.GetPath(attr), "unsupported Preview sample", function)

    return sampled


def _encoding(space: str, /) -> str:
    return {
        "": "auto",
        **dict.fromkeys(("srgb_texture", "srgb_rec709_scene", "srgb_rec709_display", "sRGB"), "sRGB"),
        **dict.fromkeys(("lin_rec709", REC709_SCENE, PyOpenColorIO.ROLE_DATA), "raw"),
    }.get(space, "")


def _rasterizer(stage: object, config: PyOpenColorIO.Config, /) -> Callable[[_Field, int], _Field]:
    layer = usd.Stage.GetRootLayer(stage)
    storage = Storage(compression=Some(Deflate()))
    reader = OpenImageIO.ImageSpec()
    reader.attribute("oiio:UnassociatedAlpha", 1)
    directory = Path(layer.realPath).parent
    names = count()

    @cache
    def tiles(asset: str, /) -> Mapping[str, str]:
        return {tile: path for path, tile in shade.UdimUtils.ResolveUdimTilePaths(asset, layer)} if shade.UdimUtils.IsUdimIdentifier(asset) else {"": sdf.ComputeAssetPathRelativeToLayer(layer, asset)}

    @cache
    def pixels(path: str, space: str, /) -> NDArray[numpy.float32]:
        decoded = read_file(Path(path), config, colorspace=Some(space) if space else NOTHING, options=Some(reader), subimage=None)
        if not isinstance(decoded, Ok):
            raise GraphError(path, space, decoded)
        image = decoded.ok
        if space != PyOpenColorIO.ROLE_DATA:
            processor = space_processor(config, image.colorspace, REC709_SCENE)
            if not isinstance(processor, Ok):
                raise GraphError(path, space, processor)
            image = image.transformed(processor.ok, REC709_SCENE, straight=True)
        display = image.display_pixels()
        if not isinstance(display, Ok):
            raise GraphError(path, display)
        return rgba(display.ok, alpha_channel=image.alpha_channel)

    def bounded(field: _Field, /) -> _Field:
        match field:
            case _Expression(calculate=calculate, operands=(_Sample(texture=image, components=(channel,), scale=scale, bias=bias) as original, float(low), float(high))) if (
                calculate is _clamp and _encoding(image.source_space) == "raw"
            ):
                samples = (pixels(path, image.source_space)[..., channel] for path in tiles(image.asset).values())
                gain, offset = scale[channel], bias[channel]
                limits = (
                    *((float(values.min()) * gain + offset, float(values.max()) * gain + offset) for values in samples),
                    (image.fallback[channel] * gain + offset, offset if "black" in image.wrap else image.fallback[channel] * gain + offset),
                )
                return original if all(low <= endpoint <= high for pair in limits for endpoint in pair) else field
            case _:
                return field

    def rasterize(field: _Field, width: int, /) -> _Field:
        field = bounded(field)
        if isinstance(field, float | tuple):
            return field
        textures = _textures(field)
        if any(image.filter != "linear" for image in textures):
            raise GraphError("Preview requires linear image sampling")
        if isinstance(field, _Sample):
            image = field.texture
            native = (width == 1 and len(field.components) == 1) or (width == 3 and field.components == (0, 1, 2))
            if native and _encoding(image.source_space):
                return field
        first = textures[0]
        if any((image.coordinates, image.wrap) != (first.coordinates, first.wrap) for image in textures):
            raise GraphError("Preview expression combines different texture coordinates or address modes")
        inventory = tuple(tiles(image.asset) for image in textures)
        tile_names = tuple(inventory[0])
        if not tile_names or any(paths.keys() != inventory[0].keys() for paths in inventory):
            raise GraphError("Preview expression combines different tile inventories")
        filename = f"preview_{next(names)}" + (".<UDIM>.exr" if tile_names[0] else ".exr")
        relative = PurePosixPath("textures", filename)
        parts = tuple(range(width))
        role = first.source_space if width == 3 and first.source_space == PyOpenColorIO.ROLE_DATA else REC709_SCENE if width == 3 else PyOpenColorIO.ROLE_DATA

        def evaluated(values: Mapping[_Texture, NDArray[numpy.float32]], /) -> NDArray[numpy.float32]:
            @cache
            def visit(row: _Field, /) -> NDArray[numpy.float32]:
                match row:
                    case _Sample(texture=image, components=components, scale=scale, bias=bias):
                        return numpy.asarray(numpy.take(values[image], components, axis=-1) * numpy.take(scale, components) + numpy.take(bias, components), dtype=numpy.float32)
                    case _Expression(calculate=calculate, operands=operands):
                        return numpy.asarray(calculate(tuple(map(visit, operands))), dtype=numpy.float32)
                    case _:
                        return numpy.asarray(row, dtype=numpy.float32).reshape(-1)

            return visit(field)

        for tile in tile_names:
            values = {image: pixels(paths[tile], image.source_space) for image, paths in zip(textures, inventory, strict=True)}
            if len({value.shape[:2] for value in values.values()}) != 1:
                raise GraphError("Preview expression combines different texture resolutions")
            with numpy.errstate(divide="ignore", invalid="ignore", over="ignore"):
                data = numpy.ascontiguousarray(evaluated(values), dtype=numpy.float32)
            if not numpy.all(numpy.isfinite(data)):
                raise GraphError("nonfinite Preview texture")
            path = directory / str(relative).replace("<UDIM>", tile)
            written = ImageFile(pixels=data, colorspace=role).written(path, storage, {}, config, straight=True)
            if not isinstance(written, Ok):
                raise GraphError(path, written)
        fallback = _values(evaluated({image: numpy.asarray(image.fallback, dtype=numpy.float32) for image in textures}))
        return _Sample(replace(first, asset=f"./{relative}", source_space=role, fallback=(*fallback, *((0.0,) * (3 - width)), 1.0)), parts)

    return rasterize


def _normal(registry: object, attr: object, sample: Callable[[object], _Field], frame: str, /) -> _Field:
    node, definition, _ = operation(registry, attr)
    if sdr.ShaderNode.GetFunction(definition) == "normal":
        return (0.0, 0.0, 1.0)
    if sdr.ShaderNode.GetFunction(definition) != "normalmap" or not frame or any(source(shade.Shader.GetInput(node, name)) is not None for name in ("tangent", "bitangent")):
        raise GraphError(usd.Attribute.GetPath(attr), "unsupported Preview normal frame", frame)
    (x, *rest) = _values(_constant(node, definition, "scale"))
    y = next(iter(rest), x)
    value, linked = input_value(node, definition, "in")
    image = sample(linked) if linked is not None and shade.Output(linked) else _values(value)
    textures = _textures(image)
    for texture in textures:
        if texture.source_space != PyOpenColorIO.ROLE_DATA or "black" in texture.wrap or frame != texture.coordinates.chart:
            raise GraphError(usd.Attribute.GetPath(attr), "normal frame or sampling", frame, texture.coordinates.chart)
        a, b, c, d = texture.coordinates.matrix
        if not a or not d or max(abs(b), abs(c)) > 1e-8 * max(abs(a), abs(d)):
            raise GraphError(usd.Attribute.GetPath(attr), "Preview derivatives change the tangent frame")
    if textures:
        a, _, _, d = textures[0].coordinates.matrix
        x, y = x * copysign(1.0, a), y * copysign(1.0, d)
    neutral = (0.5, 0.5, 1.0)
    if isinstance(image, _Sample) and image.components == (0, 1, 2):
        fallback = tuple((value - offset) / gain if gain else 0.0 for value, gain, offset in zip((*neutral, 1.0), image.scale, image.bias, strict=True))
        image = replace(image, texture=replace(image.texture, fallback=fallback))
    decoded = _componentwise(add, _componentwise(mul, image, (2.0 * x, 2.0 * y, 2.0)), (-x, -y, -1.0))
    _, underlying = input_value(node, definition, "normal")
    if underlying is None or not shade.Output(underlying):
        return decoded
    base = _normal(registry, underlying, sample, frame)

    def reorient(operands: tuple[NDArray[numpy.float32], ...], /) -> NDArray[numpy.float32]:
        surface, detail = operands
        tangent = numpy.add(surface, (0.0, 0.0, 1.0))
        detail = detail * (-1.0, -1.0, 1.0)
        vector = tangent * numpy.sum(tangent * detail, axis=-1, keepdims=True) - detail * tangent[..., 2:3]
        length = numpy.linalg.norm(vector, axis=-1, keepdims=True)
        return numpy.asarray(numpy.divide(vector, length, out=numpy.zeros_like(vector), where=length > 0.0), dtype=numpy.float32)

    return _expression(reorient, base, decoded)


def _fresnel(ior: NDArray[numpy.float32], /) -> NDArray[numpy.float32]:
    return numpy.asarray(numpy.square((ior - 1.0) / (ior + 1.0)), dtype=numpy.float32)


def _coat_gain(operands: tuple[NDArray[numpy.float32], ...], /) -> object:
    weight, substrate, coat = operands
    reflected = weight * _fresnel(coat)
    response = _fresnel(substrate)
    return numpy.clip(numpy.divide(reflected, response, out=(reflected > 0.0).astype(numpy.float32), where=response > 0.0), 0.0, 1.0)


def _plan(
    registry: object, material: object, definition: object, charts: Mapping[str, str], primary: str, native: _Source, sample: Callable[[object], _Field], rasterize: Callable[[_Field, int], _Field], /
) -> tuple[dict[str, object], tuple[str, ...], tuple[str, ...], tuple[str, ...]]:
    config, working = PyOpenColorIO.GetCurrentConfig(), working_space()
    properties = {name: sdr.ShaderNode.GetShaderInput(definition, name) for name in sdr.ShaderNode.GetShaderInputNames(definition)}
    inputs = {name: input_value(material, definition, name) for name in properties}
    failures: list[str] = []
    approximated: list[str] = []

    @cache
    def read(name: str, /) -> _Field:
        value, attr = inputs[name]
        if attr is not None and shade.Output(attr):
            if name in {"geometry_normal", "geometry_coat_normal"}:
                occurrence = native.fields.get(name)
                node = occurrence.node if occurrence else None
                frame = charts.get(node.uv_map, "") if isinstance(node, bpy.types.ShaderNodeNormalMap) and node.uv_map else primary
                return _normal(registry, attr, sample, frame)
            return sample(attr)
        if isinstance(value, gf.Vec3f) and _type(properties[name]) in COLORS:
            space = color_space(attr) if attr is not None else ""
            if space != PyOpenColorIO.ROLE_DATA:
                processor = space_processor(config, space or working, REC709_SCENE)
                if not isinstance(processor, Ok):
                    raise GraphError(space, processor)
                value = processor.ok.applyRGB(list(value))
            return _values(value)
        return value if isinstance(value, float) else _values(value)

    def active(name: str, /) -> bool:
        value, attr = inputs[name]
        return bool(value or (attr and shade.Output(attr)))

    def changed(name: str, /) -> bool:
        value, attr = inputs[name]
        return bool(attr and shade.Output(attr)) or value != (0.0 if name == "coat_darkening" else properties[name].GetDefaultValue())

    def lower(name: str, resolve: Callable[[], _Field], width: int, /) -> object:
        try:
            field = resolve()
            baked = rasterize(field, width)
            if isinstance(field, _Expression) and isinstance(baked, _Sample) and not any(baked.texture.asset == image.asset for image in _textures(field)):
                approximated.append(name)
            if isinstance(baked, tuple):
                return gf.Vec3f(*baked) if width == 3 else baked[0]
        except (ValueError, ArithmeticError, KeyError, TypeError) as cause:
            failures.append(f"{name}: {cause}")
            return None
        return baked

    def weighted(name: str, gain: str, /) -> _Field:
        return _componentwise(mul, read(name), read(gain))

    coat = active("coat_weight")
    tint = tuple(name for name in ("specular_color", "specular_weight") if changed(name))
    need_fit = coat and (changed("coat_ior") or changed("specular_ior"))
    specular = (
        lower("specularColor", lambda: _componentwise(mul, weighted("specular_color", "specular_weight"), _expression(lambda values: _fresnel(values[0]), read("specular_ior"))), 3)
        if not active("base_metalness") and (tint or need_fit)
        else None
    )
    shared = "coat_ior" if specular is not None and coat else "specular_ior"
    ior = lower("ior", lambda: read(shared), 1)
    if ior is None and shared == "coat_ior":
        shared = "specular_ior"
        ior = lower("ior", lambda: read(shared), 1)
    if specular is not None:
        approximated.extend(tint)

    def clearcoat() -> _Field:
        weight, base, top = map(read, ("coat_weight", shared, "coat_ior"))
        if base == top:
            return weight
        approximated.append("coat_ior")
        return _expression(_coat_gain, weight, base, top)

    coat_normal = coat and changed("geometry_coat_normal")
    normal_name = "geometry_normal" if changed("geometry_normal") else "geometry_coat_normal" if coat_normal else ""
    if normal_name == "geometry_coat_normal":
        approximated.append(normal_name)

    projections = {
        "diffuseColor": (partial(weighted, "base_color", "base_weight"), 3),
        **{target: (partial(read, name), 1) for name, target in _BINDINGS.items() if target in {"metallic", "roughness", "opacity"}},
        **({"normal": (partial(read, normal_name), 3)} if normal_name else {}),
        **({"emissiveColor": (partial(weighted, "emission_color", "emission_luminance"), 3)} if active("emission_luminance") else {}),
        **({"clearcoat": (clearcoat, 1), "clearcoatRoughness": (partial(read, "coat_roughness"), 1)} if coat else {}),
    }
    values = {name: value for name, (resolve, width) in projections.items() if (value := lower(name, resolve, width)) is not None}
    values |= {"ior": ior} if ior is not None else {}
    values |= {"specularColor": specular, "useSpecularWorkflow": 1} if specular is not None else {}
    consumed = set(_BINDINGS) | {"base_weight", "emission_luminance", "coat_ior"} | (set(tint) if specular is not None else set())
    inactive = tuple(f"{name.removesuffix('_weight')}_" for name in inputs if name.endswith("_weight") and not active(name))
    unsupported = tuple(
        name
        for name in inputs
        if name not in consumed
        and changed(name)
        and not name.removeprefix("geometry_").startswith(inactive)
        and (name != "geometry_coat_normal" or (coat_normal and name != normal_name and inputs[name] != inputs["geometry_normal"]))
    )
    return values, unsupported, tuple(dict.fromkeys(approximated)), tuple(failures)


def _publish(material: object, registry: object, values: Mapping[str, object], meshes: set[object], /) -> None:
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
            scale=gf.Vec4f(*gain),
            bias=gf.Vec4f(*bias),
        )
        if image.source_space:
            shade.Shader.GetInput(built, "file").GetAttr().SetColorSpace(image.source_space)
        return built

    def channels(row: _Sample, /) -> dict[int, tuple[float, float]]:
        return {channel: (row.scale[channel], row.bias[channel]) for channel in row.components}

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
    inputs = {name: value for name, value in direct.items() if value != sdr.ShaderNode.GetShaderInput(definition, name).GetDefaultValue()}
    inputs |= {"opacityMode": "presence"} if ("opacity" in inputs or "opacity" in outputs) and sdr.ShaderNode.GetShaderInput(definition, "opacityMode") else {}
    terminal = node(identifier, **inputs, **outputs)
    for name in inputs:
        if _type(sdr.ShaderNode.GetShaderInput(definition, name)) in COLORS:
            shade.Shader.GetInput(terminal, name).GetAttr().SetColorSpace(REC709_SCENE)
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


def _strip_materialx(stage: object, material: object, /) -> None:
    path = shade.Material.GetPath(material)
    prim = shade.Material.GetPrim(material)
    ports = tuple(port for read in (shade.Material.GetSurfaceOutput, shade.Material.GetVolumeOutput, shade.Material.GetDisplacementOutput) if (port := read(material, CONTEXT)))
    if not ports:
        return

    def network(seeds: tuple[object, ...], /) -> set[object]:
        def upstream(attribute: object, /) -> tuple[object, ...]:
            owner = usd.Attribute.GetPrim(attribute)
            inputs = owner.GetAttributes() if owner.IsA(shade.Shader) else (attribute,)
            return tuple(
                upstream_port for port in inputs for connected in usd.Attribute.GetConnections(port) if connected.HasPrefix(path) and (upstream_port := usd.Stage.GetAttributeAtPath(stage, connected))
            )

        return {owner for attribute in reached(seeds, upstream) if (owner := usd.Attribute.GetPath(attribute).GetPrimPath()) != path}

    retired = network(tuple(port.GetAttr() for port in ports))
    kept = network(tuple(port.GetAttr() for port in shade.Material.GetOutputs(material) if port not in ports))
    schema = mtlx.MaterialXConfigAPI
    for prop in (*schema.GetSchemaAttributeNames(), *(port.GetFullName() for port in ports)):
        prim.RemoveProperty(prop)
    prim.RemoveAPI(schema)
    for child in sorted(retired - kept, key=lambda entry: len(str(entry)), reverse=True):
        if not usd.Stage.GetPrimAtPath(stage, child).GetChildren():
            usd.Stage.RemovePrim(stage, child)


def _materialx(registry: object, owner: object, identifier: str, /, **inputs: object) -> object:
    return _output(registry, _shader(registry, owner, identifier, **inputs))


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


def _relief(
    registry: object,
    origins: Callable[[SocketOccurrence], tuple[SocketOccurrence, ...]],
    material: object,
    native: _Source,
    charts: Mapping[str, str],
    primary: str,
    placement: Callable[[], float],
    units: float,
    /,
    *,
    universal: bool,
) -> _Field | None:
    if (root := native.displacement) is None:
        return None
    owner, node = shade.Material.GetPrim(material), root.node
    if not isinstance(node, bpy.types.ShaderNodeDisplacement) or native.displacement_method == "BUMP":
        raise GraphError(owner.GetPath(), "unsupported displacement mode", node.bl_idname, native.displacement_method)
    build = partial(_materialx, registry, owner)

    def scalar_operation(name: str, /, *operands: tuple[object, _Field]) -> tuple[object, _Field]:
        rich, operands_fields = zip(*operands, strict=True)
        field = _calculate(name, operands_fields)
        return (field if isinstance(field, float) else build(f"ND_{name}_float", **dict(zip(_INPUTS[name], rich, strict=True)))), field

    @cache
    def coordinates(state: SocketOccurrence, /) -> tuple[object, _Coordinates]:
        (held,) = origins(state) or (state,)
        match held.node:
            case bpy.types.ShaderNodeMapping(vector_type="POINT" | "VECTOR" | "TEXTURE" as mode):
                ports = _sockets(held)
                values = {}
                for name in ("Rotation", "Scale", "Location"):
                    if name in ports:
                        (value,) = origins(ports[name]) or (ports[name],)
                        if not isinstance(value.socket, bpy.types.NodeSocketVector) or value.socket.is_output:
                            raise GraphError(owner.GetPath(), "nonconstant displacement transform", name)
                        values[name] = tuple(value.socket.default_value)
                rx, ry, rz = values["Rotation"]
                if rx or ry:
                    raise GraphError(owner.GetPath(), "nonplanar displacement coordinates")
                tx, ty = values.get("Location", (0.0, 0.0))[:2]
                sx, sy = values["Scale"][:2]
                angle = degrees(rz)
                source, uv = coordinates(ports["Vector"])
                inverse = mode == "TEXTURE"
                rich = build(
                    "ND_place2d_vector2",
                    texcoord=source,
                    operationorder=int(inverse),
                    rotate=angle if inverse else -angle,
                    scale=gf.Vec2f(sx, sy) if inverse else gf.Vec2f(1.0 / sx, 1.0 / sy),
                    offset=gf.Vec2f(tx, ty) if inverse else gf.Vec2f(-tx, -ty),
                )
                resolved = (
                    uv.transformed(offset=(-tx, -ty)).transformed(angle=-angle).transformed(scale=(1.0 / sx, 1.0 / sy)) if inverse else uv.transformed(scale=(sx, sy), angle=angle, offset=(tx, ty))
                )
                return rich, resolved
            case bpy.types.ShaderNodeUVMap(uv_map=chart) if chart:
                resolved_chart = charts.get(chart, "")
            case bpy.types.ShaderNodeUVMap() | bpy.types.ShaderNodeTexCoord() if held.socket.identifier == "UV":
                resolved_chart = primary
            case _ if not held.socket.is_output:
                resolved_chart = primary
            case _:
                raise GraphError(owner.GetPath(), "unsupported displacement coordinates", held.node.bl_idname, held.socket.identifier)
        if not resolved_chart:
            raise GraphError(owner.GetPath(), "unresolved displacement texture chart")
        return build("ND_geompropvalue_vector2", geomprop=resolved_chart), _Coordinates(resolved_chart)

    @cache
    def image(held: SocketOccurrence, /) -> tuple[object, _Texture, str]:
        texture = held.node
        if not isinstance(texture, bpy.types.ShaderNodeTexImage) or texture.projection != "FLAT" or texture.image not in native.assets:
            raise GraphError(owner.GetPath(), "unsupported displacement texture", texture.bl_idname)
        asset = native.assets[texture.image]
        wrap = {"REPEAT": "periodic", "EXTEND": "clamp", "CLIP": "constant", "MIRROR": "mirror"}[texture.extension]
        filtering = {"Linear": "linear", "Closest": "closest", "Cubic": "cubic", "Smart": "cubic"}[texture.interpolation]
        space = native.spaces.get(PurePosixPath(asset), "")
        kind = "vector4" if space == PyOpenColorIO.ROLE_DATA else "color4"
        chart, uv = coordinates(_sockets(held)["Vector"])
        output = build(f"ND_image_{kind}", file=sdf.AssetPath(asset), texcoord=chart, uaddressmode=wrap, vaddressmode=wrap, filtertype=filtering)
        if space:
            shade.Shader(shade.Output.GetAttr(output).GetPrim()).GetInput("file").GetAttr().SetColorSpace(space)
        sampler = _ADDRESS[wrap]
        return output, _Texture(asset, uv, space, (sampler, sampler), (0.0, 0.0, 0.0, 0.0), filtering), kind

    def channel(held: SocketOccurrence, index: int | None, /) -> tuple[object, _Field]:
        output, texture, kind = image(held)
        if index is not None:
            rich, field = build(f"ND_extract_{kind}", **{"in": output, "index": index}), _Sample(texture, (index,))
        else:
            coefs = _values(PyOpenColorIO.GetCurrentConfig().getDefaultLumaCoefs())
            rgb = build(f"ND_convert_{kind}_vector3", **{"in": output})
            rich = build("ND_dotproduct_vector3", in1=rgb, in2=gf.Vec3f(*coefs))
            field = _expression(_dot, _Sample(texture, (0, 1, 2)), coefs)
        return rich, field

    @cache
    def scalar(state: SocketOccurrence, /) -> tuple[object, _Field]:
        (held,) = origins(state) or (state,)
        socket, producer = held.socket, held.node
        match producer, socket:
            case _, bpy.types.NodeSocketFloat() if not socket.is_output or isinstance(producer, bpy.types.ShaderNodeValue):
                return socket.default_value, socket.default_value
            case bpy.types.ShaderNodeTexImage(), _ if socket.identifier in {"Alpha", "Color"}:
                return channel(held, 3 if socket.identifier == "Alpha" else None)
            case bpy.types.ShaderNodeSeparateColor(mode="RGB"), _:
                (source_node,) = origins(_sockets(held)["Color"])
                return channel(source_node, ("Red", "Green", "Blue").index(socket.identifier))
            case bpy.types.ShaderNodeMath(), _:
                operation = {"MINIMUM": "min", "MAXIMUM": "max", "ABSOLUTE": "absval"}.get(producer.operation, producer.operation.lower())
                if operation in _INPUTS:
                    ports = _INPUTS[operation]
                    result = scalar_operation(operation, *map(scalar, held.inputs()[: len(ports)]))
                    return scalar_operation("clamp", result, (0.0, 0.0), (1.0, 1.0)) if producer.use_clamp else result
                raise GraphError(owner.GetPath(), "unsupported displacement operation", producer.operation)
            case _:
                raise GraphError(owner.GetPath(), "unsupported displacement operand", producer.bl_idname, socket.identifier)

    ports = _sockets(root)
    if origins(ports["Normal"]):
        raise GraphError(owner.GetPath(), "displacement uses an explicit direction")
    height, field = scalar_operation("subtract", scalar(ports["Height"]), scalar(ports["Midlevel"]))
    gain, factor = scalar(ports["Scale"])
    world = node.space == "WORLD"
    stage_scale = units / geom.GetStageMetersPerUnit(usd.Prim.GetStage(owner)) if world else 1.0
    if world:
        ratio = stage_scale / placement()
        gain = scalar_operation("multiply", (gain, factor), (ratio, ratio))[0]
    _connected(shade.Material.CreateDisplacementOutput(material, CONTEXT), build("ND_displacement_float", displacement=height, scale=gain))
    if not universal:
        return None
    return _componentwise(mul, field, _componentwise(mul, factor, stage_scale if world else placement()))


def _transform(registry: object, shader: object, definition: object, name: str, function: str, operand: float | tuple[float, ...], /) -> None:
    value, attr = input_value(shader, definition, name)
    port = shade.Shader.GetInput(shader, name)
    kind, right = ("vector3", gf.Vec3f(*operand)) if isinstance(operand, tuple) else ("float", operand)
    if attr is not None and shade.Output(attr):
        node = _materialx(registry, shade.Shader.GetPrim(shader).GetParent(), f"ND_{function}_{kind}", in1=shade.Output(attr), in2=right)
        _connected(port, node)
    else:
        port.Set(_AFFINE[function](value, right))


def _appearance(
    registry: object,
    shader: object,
    definition: object,
    native: _Source,
    origins: Callable[[SocketOccurrence], tuple[SocketOccurrence, ...]],
    charts: Mapping[str, str],
    primary: str,
    meters_per_unit: float,
    normals: Callable[[object, str], tuple[str, str]],
    meshes: set[object],
    /,
) -> None:
    root = shade.Shader.GetPrim(shader).GetParent()
    for node in (shade.Shader(prim) for prim in usd.PrimRange(root) if prim.IsA(shade.Shader)):
        port = node.GetInput("file")
        attr = source(port) if port else None
        asset = usd.Attribute.Get(attr) if attr is not None else None
        if isinstance(asset, sdf.AssetPath) and (space := native.spaces.get(PurePosixPath(asset.path))) is not None:
            kind = next((output.GetTypeName() for output in node.GetOutputs()), None)
            usd.Attribute.SetColorSpace(attr, space if kind in COLORS else PyOpenColorIO.ROLE_DATA)
        if node.GetIdAttr().Get() == "ND_geompropvalue_vector2":
            chart = node.GetInput("geomprop")
            current = chart.Get()
            if (resolved := charts.get(current)) is not None and resolved != current:
                chart.Set(resolved)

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
                if chart != primary:
                    (frame,) = {normals(mesh, chart) for mesh in meshes}
                    _normal_frame(registry, node, frame)
                if producer.convention == "DIRECTX":
                    _transform(registry, node, schema, "in", "add", (0.0, 1.0, 0.0))
            case _:
                return

    for name, occurrence in native.fields.items():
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


def export_hook(*, renamed_uv: bool, retain_materialx: bool, universal: bool, report: Callable[[Outcome[None]], None], engine: str = "CYCLES") -> type[bpy.types.USDHook]:
    """Complete the material's native and universal render contexts before publication."""
    registry = sdr.Registry()
    follow = upstream()
    authored: dict[object, _Source] = {}

    @cache
    def origins(state: SocketOccurrence, /) -> tuple[SocketOccurrence, ...]:
        return tuple(source for source in reached((state,), lambda inlet: follow(inlet) or ()) if follow(source) is None)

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
            path = shade.Material.GetPath(material)
            rich, _, _ = shade.Material.ComputeSurfaceSource(material, CONTEXT)
            basic, _, _ = shade.Material.ComputeSurfaceSource(material)
            if native.surface is not None and (native.unsupported or not rich or rich == basic):
                if not retain_materialx and basic and not native.openpbr:
                    return
                raise GraphError(path, engine, "native USD changed or omitted the active graph", native.unsupported or type(native.surface).__name__)
            common, active, meshes = bindings.get(path, (set(), set(), set()))
            primary = next(iter(active)) if len(active) == 1 else ""
            charts = dict(common)
            placement = cache(partial(_extent, stage, meshes, path))
            schema = None
            if native.openpbr:
                schema = sdr.Registry.GetShaderNodeByIdentifierAndType(registry, shade.Shader.GetIdAttr(rich).Get(), CONTEXT)
                if not isinstance(native.surface, bpy.types.ShaderNodeBsdfOpenPBR) or not schema or schema.GetFunction() != SURFACE:
                    raise GraphError(path, engine, "native USD cannot compose the active OpenPBR surface", type(native.surface).__name__)
                _appearance(registry, rich, schema, native, origins, charts, primary, meters_per_unit, normals, meshes)
            displacement = _relief(registry, origins, material, native, charts, primary, placement, meters_per_unit, universal=universal)
            if schema is None and displacement is not None and not (basic and shade.Shader.GetInput(basic, "displacement")):
                raise GraphError(path, "native Preview omitted displacement")
            if schema is None or not universal:
                return
            sample = _sampling(registry, charts, primary, native.spaces)
            values, unsupported, approximated, failed = _plan(registry, rich, schema, charts, primary, native, sample, rasterize)
            if displacement is not None:
                try:
                    values["displacement"] = rasterize(displacement, 1)
                except (ValueError, ZeroDivisionError) as cause:
                    failed = (*failed, f"displacement: {cause}")
            if failed and not retain_materialx:
                raise GraphError(path, "USD Preview cannot preserve the active fields", failed)
            _publish(material, registry, values, meshes)
            if basic and basic.GetIdAttr().Get() == "UsdPreviewSurface" and basic.GetPath().GetParentPath() == path:
                usd.Stage.RemovePrim(stage, basic.GetPath())
            for name, issues in (("previewUnsupportedInputs", (*unsupported, *failed)), ("previewApproximateInputs", approximated)):
                if issues:
                    shade.Material.GetPrim(material).SetCustomDataByKey(name, ", ".join(issues))

        for path, native in authored.items():
            material = shade.Material.Get(stage, path)
            resolved(material, native)
            if not retain_materialx and material.ComputeSurfaceSource()[0]:
                _strip_materialx(stage, material)

    def on_export(context: _SceneExportContext, /) -> bool:
        outcome = attempt(usd.Stage.GetRootLayer(context.get_stage()).identifier, project, context)
        report(outcome)
        return outcome.is_ok()

    name = "OpenPBRPreviewFallback"
    return type(name, (bpy.types.USDHook,), {"bl_idname": name, "bl_label": "OpenPBR Preview", "on_export": staticmethod(on_export), "on_material_export": staticmethod(remember)})


__all__ = ["export_hook"]
