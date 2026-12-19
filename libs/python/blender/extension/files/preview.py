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
from expression import Ok, Some
from msgspec import Struct
from msgspec.structs import replace
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO

from rasm.imaging.color.processors import REC709_SCENE, space_processor
from rasm.imaging.files.formats import Deflate, Storage
from rasm.imaging.files.images import ImageFile, read_file
from rasm.records.faults import Outcome
from rasm.records.trees import reached

from ..data.ids.images import ImageTag
from ..data.rna.properties import length_scale
from ..errors import attempt
from ..nodes.trees import SocketOccurrence, upstream
from ..render.color.spaces import working_space
from .shading import authored_layer, color_space, COLORS, component, CONTEXT, geom, gf, GraphError, IMAGE_INPUTS, input_value, operation, sdf, sdr, shade, source, SURFACE, TYPES, usd, WIDTHS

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
    fields: Mapping[str, bpy.types.Node]
    assets: Mapping[bpy.types.Image, str]
    spaces: Mapping[PurePosixPath, str]
    displacement: SocketOccurrence | None
    displacement_method: str
    unsupported: tuple[str, ...]


def _sockets(state: SocketOccurrence, /) -> dict[str, SocketOccurrence]:
    return {inlet.socket.identifier: inlet for inlet in state.inputs()}


def _material_source(context: _MaterialExportContext, material: bpy.types.Material, engine: str, /) -> _Source | None:
    tree = material.node_tree
    if not isinstance(tree, bpy.types.ShaderNodeTree):
        return None
    targets: dict[str, Literal["CYCLES", "EEVEE"]] = {"CYCLES": "CYCLES", "BLENDER_EEVEE": "EEVEE"}
    follow = upstream()

    def edges(state: SocketOccurrence, /) -> tuple[SocketOccurrence, ...]:
        linked = follow(state)
        return state.inputs() if linked is None else linked

    def origins(state: SocketOccurrence, /) -> tuple[SocketOccurrence, ...]:
        return tuple(held for held in reached((state,), lambda inlet: follow(inlet) or ()) if follow(held) is None)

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
        name.lower().replace(" ", "_"): producer.node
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
        *(node.bl_idname for node in nodes if isinstance(node, bpy.types.ShaderNodeTexNoise | bpy.types.ShaderNodeTexVoronoi)),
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
    encoding: str
    source_space: str
    wrap: tuple[str, str]
    fallback: tuple[float, ...]
    guard: tuple[tuple[float, float], ...] = ()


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


def _linear(node: object, definition: object, function: str, /) -> tuple[object, tuple[float, ...], tuple[float, ...]]:
    left, right = (input_value(node, definition, name) for name in ("in1", "in2"))
    forward = left[0] is None
    varying, fixed = (left, right) if forward else (right, left)
    if varying[0] is not None or fixed[0] is None or (not forward and function == "divide"):
        raise GraphError(shade.Shader.GetPath(node), "unsupported affine operands", function)
    values = _values(fixed[0])
    ones, zeros = (1.0,) * len(values), (0.0,) * len(values)
    scale, bias = {
        "add": lambda: (ones, values),
        "subtract": lambda: (ones, tuple(-x for x in values)) if forward else ((-1.0,) * len(values), values),
        "multiply": lambda: (values, zeros),
        "divide": lambda: (tuple(1.0 / x for x in values), zeros),
    }[function]()
    return varying[1], scale, bias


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
            return uv.transformed(scale=(scale[0], scale[:2][-1]), offset=(offset[0], offset[:2][-1]))
        case _:
            raise GraphError(usd.Attribute.GetPath(attr), "unresolved Preview chart")


def _sampling(registry: object, charts: Mapping[str, str], primary: str, spaces: Mapping[PurePosixPath, str], /) -> Callable[[object], _Sample]:
    def texture(node: object, definition: object, kind: object, /) -> _Texture:
        read = partial(_constant, node, definition)
        unsupported = tuple(
            name
            for name in sdr.ShaderNode.GetShaderInputNames(definition)
            if name not in {*IMAGE_INPUTS, "default", "sourceColorSpace"} and read(name) != sdr.ShaderNode.GetShaderInput(definition, name).GetDefaultValue()
        )
        asset, attr = input_value(node, definition, "file")
        uv = _coordinates(registry, source(shade.Shader.GetInput(node, "texcoord")), charts, primary)
        if unsupported or read("filtertype") != "linear" or attr is None or not isinstance(asset, sdf.AssetPath) or not asset.path or not uv.chart:
            raise GraphError(shade.Shader.GetPath(node), "unsupported image sampling", asset, uv.chart, unsupported)
        tag = read("sourceColorSpace") if sdr.ShaderNode.GetShaderInput(definition, "sourceColorSpace") else ""
        space = (spaces.get(PurePosixPath(asset.path)) or color_space(attr, explicit=str(tag))) if kind in COLORS else PyOpenColorIO.ROLE_DATA
        origin = authored_layer(attr)
        stage = usd.Attribute.GetPrim(attr).GetStage()
        path = sdf.ComputeAssetPathRelativeToLayer(origin, asset.path) if origin != stage.GetEditTarget().GetLayer() else asset.path
        wrap = tuple(_ADDRESS[str(read(name))] for name in IMAGE_INPUTS[2:4])
        values = _values(read("default"))
        if "black" in wrap and any(values):
            raise GraphError(shade.Shader.GetPath(node), "nonblack image border")
        rgba = (values[0], 0.0, 0.0, values[1]) if len(values) == 2 else (*values, *((0.0,) * (3 - len(values))), 1.0)[:4]
        u, v = wrap
        return _Texture(path, uv, "raw", space, (u, v), rgba)

    def operands(attr: object, function: str, /) -> Callable[[str], tuple[object, object | None]]:
        if attr is None or not shade.Output(attr):
            raise GraphError(function)
        node, schema, _ = operation(registry, attr)
        if sdr.ShaderNode.GetFunction(schema) != function:
            raise GraphError(function)
        return partial(input_value, node, schema)

    def guarded(attr: object, /) -> _Sample | None:
        try:
            addends = operands(attr, "add")
            neutral, _ = addends("in2")
            if not isinstance(neutral, gf.Vec3f):
                return None
            product = operands(addends("in1")[1], "multiply")
            relative = operands(product("in1")[1], "subtract")
            gain = operands(product("in2")[1], "multiply")
            weights, _ = gain("in1")
            absolute = sampled(relative("in1")[1])
            if relative("in2")[0] != neutral or not isinstance(weights, gf.Vec3f) or absolute.components != (0, 1, 2):
                return None
            comparison = operands(operands(gain("in2")[1], "convert")("in")[1], "ifgreater")
            if tuple(comparison(port)[0] for port in ("value2", "in1", "in2")) != (0.0, 1.0, 0.0):
                return None
            dot = operands(comparison("value1")[1], "dotproduct")
            if (
                absolute.texture.guard
                or any(sampled(dot(port)[1]) != absolute for port in ("in1", "in2"))
                or absolute.texture.source_space != PyOpenColorIO.ROLE_DATA
                or "black" in absolute.texture.wrap
            ):
                return None
            guard = tuple((-bias / gain, (value - bias) / gain) for value, gain, bias in zip(neutral, absolute.scale[:3], absolute.bias[:3], strict=True))
            bias = tuple(float(value * (1.0 - gain)) for value, gain in zip(neutral, weights, strict=True))
            return replace(absolute, texture=replace(absolute.texture, guard=guard)).affine(tuple(map(float, weights)), bias)
        except (ValueError, ZeroDivisionError):
            return None

    @cache
    def sampled(attr: object, /) -> _Sample:
        if attr is None or not shade.Output(attr):
            raise GraphError("linked texture sample required")
        node, definition, output = operation(registry, attr)
        function = sdr.ShaderNode.GetFunction(definition)
        kind = usd.Attribute.GetTypeName(attr)
        width = 1 if kind == TYPES.Float else WIDTHS.get(kind, 0)
        if function == "image" and width:
            return _Sample(texture(node, definition, kind), (0, 3) if width == 2 else tuple(range(width)))
        if function in _AFFINE:
            if function == "add" and (normal := guarded(attr)) is not None:
                return normal
            upstream, scale, bias = _linear(node, definition, function)
            return sampled(upstream).affine(scale[0], bias[0]) if len(scale) == 1 else sampled(upstream).affine(scale, bias)
        if function in {"combine2", "combine3", "combine4"}:
            rows = tuple(sampled(input_value(node, definition, f"in{index}")[1]) for index in range(1, width + 1))
            if rows and all(len(part.components) == 1 and part.texture == rows[0].texture for part in rows):
                components = tuple(part.components[0] for part in rows)
                if len(set(components)) == len(components):
                    scale, bias = (dict(zip(components, (getattr(row, field)[channel] for row, channel in zip(rows, components, strict=True)), strict=True)) for field in ("scale", "bias"))
                    return _Sample(rows[0].texture, components, tuple(scale.get(i, 1.0) for i in range(4)), tuple(bias.get(i, 0.0) for i in range(4)))
            raise GraphError(usd.Attribute.GetPath(attr), "sample combines distinct texture bindings")
        _, origin = input_value(node, definition, "in")
        if origin is not None and shade.Output(origin):
            image = sampled(origin)
            index = _constant(node, definition, "index") if function == "extract" else None
            channel = component(function, output, len(image.components), index=index)
            if function == "convert" and 2 <= width <= len(image.components):
                return replace(image, components=image.components[:width])
            if channel is not None:
                return replace(image, components=(image.components[channel],))
        raise GraphError(usd.Attribute.GetPath(attr), "unsupported Preview sample", function)

    return sampled


def _portable(stage: object, config: PyOpenColorIO.Config, /) -> Callable[[_Texture], _Texture]:
    layer = usd.Stage.GetRootLayer(stage)
    storage = Storage(compression=Some(Deflate()))
    reader = OpenImageIO.ImageSpec()
    reader.attribute("oiio:UnassociatedAlpha", 1)
    names = count()

    @cache
    def transfer(asset: str, source_space: str, guard: tuple[tuple[float, float], ...], /) -> tuple[str, str, str]:
        encoding, space = {
            "": ("auto", ""),
            **dict.fromkeys(("srgb_texture", "srgb_rec709_scene", "srgb_rec709_display", "sRGB"), ("sRGB", "sRGB")),
            PyOpenColorIO.ROLE_DATA: ("raw", PyOpenColorIO.ROLE_DATA),
            **dict.fromkeys(("lin_rec709", REC709_SCENE), ("raw", "lin_rec709")),
        }.get(source_space, ("", ""))
        if encoding and not guard:
            return asset, encoding, space
        processor = space_processor(config, source_space, REC709_SCENE) if not guard else None
        if processor is not None and not isinstance(processor, Ok):
            raise GraphError(asset, source_space, processor)
        if isinstance(processor, Ok) and processor.ok.isNoOp():
            return asset, "raw", "lin_rec709"

        def converted(image: ImageFile, /) -> ImageFile:
            if isinstance(processor, Ok):
                return image.transformed(processor.ok, REC709_SCENE, straight=True)
            trigger, substitute = (numpy.asarray(channel, dtype=numpy.float32) for channel in zip(*guard, strict=True))
            pixels = image.pixels.copy()
            rgb = pixels[..., :3]
            rgb[:] = numpy.where(numpy.all(rgb == trigger, axis=-1, keepdims=True), substitute, rgb)
            return replace(image, pixels=pixels)

        tiles = shade.UdimUtils.ResolveUdimTilePaths(asset, layer) if shade.UdimUtils.IsUdimIdentifier(asset) else ((sdf.ComputeAssetPathRelativeToLayer(layer, asset), None),)
        if not tiles:
            raise GraphError(asset)
        relative = PurePosixPath("textures", f"preview_{next(names)}_{Path(asset).stem}.exr")
        for source_path, tile in tiles:
            path = Path(layer.realPath).parent / str(relative).replace("<UDIM>", tile or "")
            path.parent.mkdir(parents=True, exist_ok=True)
            written = read_file(Path(source_path), config, colorspace=Some(source_space), options=Some(reader), subimage=None).bind(
                lambda image: converted(image).written(path, storage, {}, config, straight=True)
            )
            if not isinstance(written, Ok):
                raise GraphError(asset, source_space, written)
        return f"./{relative}", "raw", PyOpenColorIO.ROLE_DATA if guard else "lin_rec709"

    def portable(image: _Texture, /) -> _Texture:
        asset, encoding, space = transfer(image.asset, image.source_space, image.guard)
        return replace(image, asset=asset, encoding=encoding, source_space=space)

    return portable


def _normal(registry: object, attr: object, sample: Callable[[object], _Sample], frame: str, /) -> object:
    node, definition, _ = operation(registry, attr)
    if sdr.ShaderNode.GetFunction(definition) != "normalmap" or not frame or any(source(shade.Shader.GetInput(node, name)) is not None for name in ("normal", "tangent", "bitangent")):
        raise GraphError(usd.Attribute.GetPath(attr), "unsupported Preview normal frame", frame)
    (x, *rest) = _values(_constant(node, definition, "scale"))
    y = next(iter(rest), x)
    value, upstream = input_value(node, definition, "in")
    if upstream is None or not shade.Output(upstream):
        encoded = gf.Vec3f(*_values(value))
        if encoded == gf.Vec3f(0.0) or gf.CompMult(2.0 * encoded - gf.Vec3f(1.0), gf.Vec3f(x, y, 1.0)).GetNormalized() == gf.Vec3f(0.0, 0.0, 1.0):
            return None
        raise GraphError(usd.Attribute.GetPath(attr), "Preview requires a texture chart for a nonflat normal")
    image = sample(upstream)
    if image.texture.source_space != PyOpenColorIO.ROLE_DATA or "black" in image.texture.wrap or frame != image.texture.coordinates.chart:
        raise GraphError(usd.Attribute.GetPath(attr), "normal frame or sampling", frame, image.texture.coordinates.chart)
    a, b, c, d = image.texture.coordinates.matrix
    if not a or not d or max(abs(b), abs(c)) > 1e-8 * max(abs(a), abs(d)):
        raise GraphError(usd.Attribute.GetPath(attr), "Preview derivatives change the tangent frame")
    x, y = x * copysign(1.0, a), y * copysign(1.0, d)
    fallback = tuple((value - offset) / gain if gain else 0.0 for value, gain, offset in zip((0.5, 0.5, 1.0, 1.0), image.scale, image.bias, strict=True))
    return replace(image, texture=replace(image.texture, fallback=fallback)).affine((2.0 * x, 2.0 * y, 2.0), (-x, -y, -1.0))


def _plan(
    registry: object, material: object, definition: object, charts: Mapping[str, str], primary: str, native: _Source, portable: Callable[[_Texture], _Texture], /
) -> tuple[dict[str, object], tuple[str, ...], tuple[str, ...], tuple[str, ...]]:
    sample = _sampling(registry, charts, primary, native.spaces)
    config, working = PyOpenColorIO.GetCurrentConfig(), working_space()
    properties = {name: sdr.ShaderNode.GetShaderInput(definition, name) for name in sdr.ShaderNode.GetShaderInputNames(definition)}
    inputs = {name: input_value(material, definition, name) for name in properties}

    def active(name: str, /) -> bool:
        value, attr = inputs[name]
        return bool(value or (attr and shade.Output(attr)))

    def changed(name: str, /) -> bool:
        value, attr = inputs[name]
        neutral = 0.0 if name == "coat_darkening" else properties[name].GetDefaultValue()
        return bool(attr and shade.Output(attr)) or value != neutral

    def scalar(name: str, /) -> float:
        value, _ = inputs[name]
        if not isinstance(value, float):
            raise GraphError(name, "Preview response needs a constant")
        return value

    def fresnel(ior: float, /) -> float:
        return ((ior - 1.0) / (ior + 1.0)) ** 2

    @cache
    def rec709(space: str, /) -> PyOpenColorIO.CPUProcessor:
        processor = space_processor(config, space or working, REC709_SCENE)
        if not isinstance(processor, Ok):
            raise GraphError(space, processor)
        return processor.ok

    def projected(name: str, amount: float, /) -> object:
        value, attr = inputs[name]
        color = _type(properties[name]) in COLORS
        if attr is None or not shade.Output(attr):
            if color and isinstance(value, gf.Vec3f):
                space = color_space(attr) if attr is not None else ""
                rgb = list(value) if space == PyOpenColorIO.ROLE_DATA else rec709(space).applyRGB(list(value))
                return gf.Vec3f(*rgb) * amount
            return value * amount if isinstance(value, float) else None if name == "geometry_normal" else value
        if name == "geometry_normal":
            node = native.fields.get(name)
            frame = charts.get(node.uv_map, "") if isinstance(node, bpy.types.ShaderNodeNormalMap) and node.uv_map else primary
            result = _normal(registry, attr, sample, frame)
        else:
            result = sample(attr).affine(amount)
        if not isinstance(result, _Sample):
            return result
        if ((color or name == "geometry_normal") and result.components != (0, 1, 2)) or (not (color or name == "geometry_normal") and len(result.components) != 1):
            raise GraphError(usd.Attribute.GetPath(attr), "unsupported Preview channels", result.components)
        return replace(result, texture=portable(result.texture))

    def lower(read: Callable[[], object], /) -> tuple[object, str]:
        try:
            return read(), ""
        except (ValueError, ZeroDivisionError) as cause:
            return None, str(cause)

    coat = active("coat_weight")
    base_ior, coat_ior = (inputs[name][0] for name in ("specular_ior", "coat_ior"))
    tint = tuple(name for name in ("specular_color", "specular_weight") if changed(name))
    specular, failure = (
        lower(lambda: projected("specular_color", scalar("specular_weight") * fresnel(scalar("specular_ior"))))
        if (not active("base_metalness") and (tint or (coat and coat_ior != base_ior)))
        else (None, "")
    )
    fitted_ior = specular is not None and coat and isinstance(coat_ior, float)

    def gain(name: str, /) -> float:
        if name == "coat_weight" and not fitted_ior:
            base, coating = map(scalar, ("specular_ior", "coat_ior"))
            return 1.0 if base == coating else fresnel(coating) / fresnel(base)
        merged = {"base_color": "base_weight", "emission_color": "emission_luminance"}.get(name)
        return scalar(merged) if merged else 1.0

    rows = {
        target: lower(lambda: projected(name, gain(name)))
        for name, target in _BINDINGS.items()
        if (not name.startswith("coat_") or coat) and (name != "emission_color" or active("emission_luminance"))
    }
    values = {name: value for name, (value, _) in rows.items() if value is not None}
    values |= {"specularColor": specular, "useSpecularWorkflow": 1} if specular is not None else {}
    values |= {"ior": coat_ior} if fitted_ior else {}
    clearcoat = values.get("clearcoat")
    if isinstance(clearcoat, float):
        values["clearcoat"] = min(1.0, clearcoat)

    consumed = set(_BINDINGS) | {"base_weight", "emission_luminance", "coat_ior"} | (set(tint) if specular is not None else set())
    inactive = tuple(f"{kind}_" for name in inputs if name.endswith("_weight") and not active(name) for kind in (name.removesuffix("_weight"),))
    unsupported = tuple(
        name
        for name in inputs
        if name not in consumed and changed(name) and not name.removeprefix("geometry_").startswith(inactive) and (name != "geometry_coat_normal" or inputs[name] != inputs["geometry_normal"])
    )
    normal = values.get("normal")
    approximated = (
        *(tint if specular is not None else ()),
        *(("coat_ior",) if coat and not fitted_ior and (coat_ior != base_ior or coat_ior is None) else ()),
        *(("coat_weight",) if isinstance(clearcoat, float) and clearcoat > 1.0 else ()),
        *(("geometry_normal",) if isinstance(normal, _Sample) and normal.texture.guard else ()),
    )
    failures = tuple(f"{name}: {error}" for name, (_, error) in rows.items() if error) + ((f"specularColor: {failure}",) if failure and tint else ())
    return values, unsupported, approximated, failures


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
            sourceColorSpace=image.encoding,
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


def _relief(registry: object, material: object, native: _Source, charts: Mapping[str, str], primary: str, meshes: set[object], scene_scale: float, /) -> tuple[object, object] | None:
    root = native.displacement
    if root is None:
        return None
    node = root.node
    owner = shade.Material.GetPrim(material)
    path = shade.Material.GetPath(material)
    if not isinstance(node, bpy.types.ShaderNodeDisplacement) or native.displacement_method == "BUMP":
        raise GraphError(path, "unsupported displacement mode", node.bl_idname, native.displacement_method)
    follow = upstream()
    build = partial(_materialx, registry, owner)

    def origin(state: SocketOccurrence, /) -> SocketOccurrence:
        (held,) = tuple(held for held in reached((state,), lambda inlet: follow(inlet) or ()) if not follow(held))
        return held

    def arithmetical(function: str, a: object, b: object, /) -> object:
        if isinstance(a, float) and isinstance(b, float):
            return _AFFINE[function](a, b)
        return build(f"ND_{function}_float", in1=a, in2=b)

    @cache
    def coordinates(state: SocketOccurrence, /) -> object:
        held = origin(state)
        match held.node:
            case bpy.types.ShaderNodeMapping(vector_type="POINT" | "VECTOR" | "TEXTURE" as mode):
                ports = _sockets(held)

                def vector(name: str) -> tuple[float, ...]:
                    socket = origin(ports[name]).socket
                    if not isinstance(socket, bpy.types.NodeSocketVector) or socket.is_output:
                        raise GraphError(path, "nonconstant displacement transform", name)
                    return tuple(socket.default_value)

                rx, ry, rz = vector("Rotation")
                if rx or ry:
                    raise GraphError(path, "nonplanar displacement coordinates")
                location = vector("Location")[:2] if "Location" in ports else (0.0, 0.0)
                scale = vector("Scale")[:2]
                inverse = mode == "TEXTURE"
                return build(
                    "ND_place2d_vector2",
                    texcoord=coordinates(ports["Vector"]),
                    operationorder=int(inverse),
                    rotate=degrees(rz) if inverse else -degrees(rz),
                    scale=gf.Vec2f(*(scale if inverse else tuple(1.0 / value for value in scale))),
                    offset=gf.Vec2f(*(location if inverse else tuple(-value for value in location))),
                )
            case bpy.types.ShaderNodeUVMap(uv_map=chart) if chart:
                resolved = charts.get(chart, "")
            case bpy.types.ShaderNodeUVMap() | bpy.types.ShaderNodeTexCoord() if held.socket.identifier == "UV":
                resolved = primary
            case _ if not held.socket.is_output:
                resolved = primary
            case _:
                raise GraphError(path, "unsupported displacement coordinates", held.node.bl_idname, held.socket.identifier)
        if not resolved:
            raise GraphError(path, "unresolved displacement texture chart")
        return build("ND_geompropvalue_vector2", geomprop=resolved)

    @cache
    def image(held: SocketOccurrence, /) -> tuple[object, str]:
        texture = held.node
        if not isinstance(texture, bpy.types.ShaderNodeTexImage) or texture.projection != "FLAT" or texture.image not in native.assets:
            raise GraphError(path, "unsupported displacement texture", texture.bl_idname)
        asset = native.assets[texture.image]
        wrap = {"REPEAT": "periodic", "EXTEND": "clamp", "CLIP": "constant", "MIRROR": "mirror"}[texture.extension]
        filtering = {"Linear": "linear", "Closest": "closest", "Cubic": "cubic", "Smart": "cubic"}[texture.interpolation]
        space = native.spaces.get(PurePosixPath(asset), "")
        kind = "vector4" if space == PyOpenColorIO.ROLE_DATA else "color4"
        result = build(f"ND_image_{kind}", file=sdf.AssetPath(asset), texcoord=coordinates(_sockets(held)["Vector"]), uaddressmode=wrap, vaddressmode=wrap, filtertype=filtering)
        if space:
            shade.Shader(usd.Attribute.GetPrim(shade.Output.GetAttr(result))).GetInput("file").GetAttr().SetColorSpace(space)
        return result, kind

    def channel(held: SocketOccurrence, index: int, /) -> object:
        result, kind = image(held)
        return build(f"ND_extract_{kind}", **{"in": result, "index": index})

    @cache
    def scalar(state: SocketOccurrence, /) -> object:
        held = origin(state)
        socket, producer = held.socket, held.node
        match producer, socket:
            case _, bpy.types.NodeSocketFloat() if not socket.is_output or isinstance(producer, bpy.types.ShaderNodeValue):
                return socket.default_value
            case bpy.types.ShaderNodeTexImage(), _ if socket.identifier == "Alpha":
                return channel(held, 3)
            case bpy.types.ShaderNodeTexImage(), _ if socket.identifier == "Color":
                result, kind = image(held)
                rgb = build(f"ND_convert_{kind}_vector3", **{"in": result})
                return build("ND_dotproduct_vector3", in1=rgb, in2=gf.Vec3f(*PyOpenColorIO.GetCurrentConfig().getDefaultLumaCoefs()))
            case bpy.types.ShaderNodeSeparateColor(mode="RGB"), _:
                return channel(origin(_sockets(held)["Color"]), ("Red", "Green", "Blue").index(socket.identifier))
            case bpy.types.ShaderNodeMath(), _ if (function := producer.operation.lower()) in _AFFINE:
                left, right, *_ = held.inputs()
                result = arithmetical(function, scalar(left), scalar(right))
                return build("ND_clamp_float", **{"in": result, "low": 0.0, "high": 1.0}) if producer.use_clamp else result
            case _:
                raise GraphError(path, "unsupported displacement operand", producer.bl_idname, socket.identifier)

    ports = _sockets(root)
    if origin(ports["Normal"]).socket.is_output:
        raise GraphError(path, "displacement uses an explicit direction")
    height = arithmetical("subtract", scalar(ports["Height"]), scalar(ports["Midlevel"]))
    gain = scalar(ports["Scale"])
    if node.space == "WORLD":
        stage = usd.Prim.GetStage(owner)
        local = scene_scale / (_extent(stage, meshes, path) * geom.GetStageMetersPerUnit(stage))
        gain = arithmetical("multiply", gain, local)

    _connected(shade.Material.CreateDisplacementOutput(material, CONTEXT), build("ND_displacement_float", displacement=height, scale=gain))
    return height, gain


def _preview_relief(displacement: tuple[object, object], extent: float, sample: Callable[[object], _Sample], portable: Callable[[_Texture], _Texture], /) -> object:
    height, gain = displacement
    if isinstance(height, float) and isinstance(gain, float):
        return height * gain * extent
    output, scale = (height, gain) if isinstance(gain, float) else (gain, height)
    if not isinstance(scale, float):
        raise GraphError("two linked displacement operands")
    field = sample(shade.Output.GetAttr(output)).affine(scale * extent)
    if len(field.components) != 1:
        raise GraphError("displacement requires one scalar channel")
    return replace(field, texture=portable(field.texture))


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

    normals_seen = {}
    for name, producer in native.fields.items():
        _, attr = input_value(shader, definition, name)
        if attr is None or not shade.Output(attr):
            if not isinstance(producer, bpy.types.ShaderNodeRGB | bpy.types.ShaderNodeValue):
                raise GraphError(shade.Shader.GetPath(shader), name, "native MaterialX omitted a linked value", producer.bl_idname)
        elif isinstance(producer, bpy.types.ShaderNodeNormalMap):
            normal, schema, _ = operation(registry, attr)
            normals_seen[shade.Shader.GetPath(normal)] = (normal, schema, producer)

    for path, (normal, schema, producer) in normals_seen.items():
        chart = charts.get(producer.uv_map) if producer.uv_map else primary
        if sdr.ShaderNode.GetFunction(schema) != "normalmap" or producer.space != "TANGENT" or not chart:
            raise GraphError(path, "unsupported normal basis", producer.space, producer.uv_map)
        shade.Shader.GetPrim(normal).SetCustomDataByKey("blender:normalChart", chart)
        if chart != primary:
            (frame,) = {normals(mesh, chart) for mesh in meshes}
            _normal_frame(registry, normal, frame)
        if producer.convention == "DIRECTX":
            _transform(registry, normal, schema, "in", "add", (0.0, 1.0, 0.0))

    for name in ("transmission_depth", "subsurface_radius"):
        port = shade.Shader.GetInput(shader, name)
        if port:
            _transform(registry, shader, definition, name, "multiply", meters_per_unit * 100.0)
            port.GetAttr().SetCustomDataByKey("unit", "centimeter")


def export_hook(*, renamed_uv: bool, retain_materialx: bool, universal: bool, report: Callable[[Outcome[None]], None], engine: str = "CYCLES") -> type[bpy.types.USDHook]:
    """Complete the material's native and universal render contexts before publication."""
    registry = sdr.Registry()
    authored: dict[object, _Source] = {}

    def remember(context: _MaterialExportContext, material: bpy.types.Material, target: object, /) -> bool:
        path = shade.Material.GetPath(target)
        match attempt(path, _material_source, context, material, engine):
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
        portable = _portable(stage, PyOpenColorIO.GetCurrentConfig())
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
            if not native.openpbr:
                displacement = _relief(registry, material, native, charts, primary, meshes, meters_per_unit)
                if displacement is not None and universal and not (basic and shade.Shader.GetInput(basic, "displacement")):
                    raise GraphError(path, "native Preview omitted displacement")
                return
            schema = sdr.Registry.GetShaderNodeByIdentifierAndType(registry, shade.Shader.GetIdAttr(rich).Get(), CONTEXT)
            if not isinstance(native.surface, bpy.types.ShaderNodeBsdfOpenPBR) or not schema or schema.GetFunction() != SURFACE:
                raise GraphError(path, engine, "native USD cannot compose the active OpenPBR surface", type(native.surface).__name__)
            _appearance(registry, rich, schema, native, charts, primary, meters_per_unit, normals, meshes)
            displacement = _relief(registry, material, native, charts, primary, meshes, meters_per_unit)
            if not universal:
                return
            values, unsupported, approximated, failed = _plan(registry, rich, schema, charts, primary, native, portable)
            if displacement is not None:
                try:
                    extent = _extent(stage, meshes, path)
                    values["displacement"] = _preview_relief(displacement, extent, _sampling(registry, charts, primary, native.spaces), portable)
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

        for prim in tuple(prim for prim in usd.Stage.Traverse(stage) if prim.IsA(shade.Material) and not prim.IsInstanceProxy()):
            material = shade.Material(prim)
            if (native := authored.get(prim.GetPath())) is not None:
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
