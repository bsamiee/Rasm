"""Projects OpenPBR fields onto a universal USD Preview Surface."""

from collections.abc import Callable, Mapping
from functools import cache
from importlib import import_module
from itertools import accumulate, combinations, count, pairwise
from math import degrees, isclose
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
from rasm.imaging.files.images import read_file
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


def _material_source(context: _MaterialExportContext, material: bpy.types.Material, engine: str, /) -> _Source | None:
    tree = material.node_tree
    if not isinstance(tree, bpy.types.ShaderNodeTree):
        return None
    outputs: dict[str, Literal["CYCLES", "EEVEE"]] = {"CYCLES": "CYCLES", "BLENDER_EEVEE": "EEVEE"}
    followed = upstream()

    def expanded(occurrence: SocketOccurrence, /) -> tuple[SocketOccurrence, ...]:
        edges = followed(occurrence)
        return occurrence.inputs() if edges is None else edges

    def producers(roots: tuple[SocketOccurrence, ...], /, *, descend: bool = False) -> tuple[SocketOccurrence, ...]:
        return tuple(state for state in reached(roots, expanded if descend else lambda state: followed(state) or ()) if followed(state) is None)

    def terminals(output: bpy.types.Node | None, /) -> dict[str, SocketOccurrence]:
        return {socket.identifier: source for socket in output.inputs for source in producers((SocketOccurrence(socket),))} if output is not None else {}

    terminals_at = terminals(tree.get_output_node(outputs.get(engine, "ALL")))
    authored = producers(tuple(terminals_at.values()), descend=True)
    surface = terminals_at.get("Surface")
    closure = surface.node if surface is not None else None
    openpbr = any(isinstance(state.node, bpy.types.ShaderNodeBsdfOpenPBR) for state in authored)
    fields = {
        inlet.socket.identifier.lower().replace(" ", "_"): producer.node
        for inlet in (surface.inputs() if isinstance(closure, bpy.types.ShaderNodeBsdfOpenPBR) and surface is not None else ())
        for producer in producers((inlet,))
    }
    images = dict.fromkeys(node.image for state in authored if isinstance(node := state.node, bpy.types.ShaderNodeTexImage) and node.image is not None)
    assets = {image: asset for image in images if (asset := context.export_texture(image))} if openpbr or "Displacement" in terminals_at else {}
    spaces = {
        PurePosixPath(asset): PyOpenColorIO.ROLE_DATA if tag.ok.is_data else tag.ok.interop_id or tag.ok.colorspace for image, asset in assets.items() if isinstance(tag := ImageTag.of(image), Ok)
    }
    common = terminals(tree.get_output_node("ALL"))
    unsupported = (
        *(name for name, state in terminals_at.items() if name == "Volume" or common.get(name) != state),
        *(state.node.bl_idname for state in authored if isinstance(state.node, bpy.types.ShaderNodeTexNoise | bpy.types.ShaderNodeTexVoronoi)),
    )
    return _Source(closure, openpbr, fields, assets, spaces, terminals_at.get("Displacement"), material.displacement_method, tuple(dict.fromkeys(unsupported)))


class _SceneExportContext(Protocol):
    def get_stage(self, /) -> object: ...
    def get_depsgraph(self, /) -> bpy.types.Depsgraph: ...
    def get_prim_map(self, /) -> Mapping[object, list[bpy.types.ID]]: ...


class _Coordinates(Struct, frozen=True):
    chart: str
    scale: tuple[float, float] = (1.0, 1.0)
    offset: tuple[float, float] = (0.0, 0.0)
    rotation: float = 0.0
    previous: "_Coordinates | None" = None

    def affine(self, sx: float, sy: float, tx: float = 0.0, ty: float = 0.0, /) -> Self:
        if self.rotation and (sx, sy) != (1.0, 1.0):
            return type(self)(self.chart, (sx, sy), (tx, ty), previous=self)
        return replace(self, scale=(self.scale[0] * sx, self.scale[1] * sy), offset=(self.offset[0] * sx + tx, self.offset[1] * sy + ty))

    def rotated(self, angle: float, /) -> Self:
        if not angle:
            return self
        if self.offset != (0.0, 0.0):
            return type(self)(self.chart, rotation=angle, previous=self)
        return replace(self, rotation=self.rotation + angle)


class _Texture(Struct, frozen=True):
    asset: str
    coordinates: _Coordinates
    encoding: str
    source_space: str
    wrap: tuple[str, str]
    fallback: tuple[float, ...]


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


def _shader(container: object, stem: str, identifier: str, /) -> object:
    stage, parent = usd.Prim.GetStage(container), usd.Prim.GetPath(container)
    path = next(path for i in count() for path in (parent.AppendChild(f"{stem}_{i}" if i else stem),) if not stage.GetPrimAtPath(path))
    shader: object = shade.Shader.Define(stage, path)
    shade.Shader.CreateIdAttr(shader, identifier)
    return shader


def _constant(shader: object, definition: object, name: str, /) -> object:
    value, attr = input_value(shader, definition, name)
    if attr is not None and shade.Output(attr):
        raise GraphError(usd.Attribute.GetPath(attr))
    return value


def _values(value: object, /) -> tuple[float, ...]:
    return tuple(map(float, numpy.asarray(value, dtype=numpy.float64).flat))


def _linear(node: object, definition: object, function: str, /) -> tuple[object, tuple[float, ...], tuple[float, ...]]:
    left, right = (input_value(node, definition, name) for name in ("in1", "in2"))
    first, second = (attr is not None and bool(shade.Output(attr)) for _, attr in (left, right))
    if first == second or (second and function == "divide"):
        raise GraphError(shade.Shader.GetPath(node), "unrepresentable texture arithmetic", function)
    variable, constant = (left, right) if first else (right, left)
    operands = _values(constant[0])
    transform = _AFFINE[function]

    def evaluate(x: float) -> tuple[float, ...]:
        return tuple(transform(x, value) if first else transform(value, x) for value in operands)

    bias = evaluate(0.0)
    return variable[1], tuple(map(sub, evaluate(1.0), bias)), bias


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
        local = coordinates("texcoord").affine(1.0, 1.0, -px, -py)
        if _constant(shader, definition, "operationorder") == 1:
            return local.affine(1.0, 1.0, -tx, -ty).rotated(-angle).affine(1.0 / sx, 1.0 / sy, px, py)
        return local.affine(1.0 / sx, 1.0 / sy).rotated(-angle).affine(1.0, 1.0, px - tx, py - ty)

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
            return coordinates("in").rotated(angle if z < 0.0 else -angle)
        case "place2d":
            return placed()
        case _ if function in _AFFINE:
            upstream, scale, offset = _linear(shader, definition, function)
            uv = _coordinates(registry, upstream, charts, primary)
            return uv.affine(scale[0], scale[:2][-1], offset[0], offset[:2][-1])
        case _:
            raise GraphError(usd.Attribute.GetPath(attr), "unresolved Preview chart")


def _image(registry: object, node: object, definition: object, kind: object, charts: Mapping[str, str], primary: str, spaces: Mapping[PurePosixPath, str], /) -> _Texture:
    def read(name: str, /) -> object:
        return _constant(node, definition, name)

    ignored = {*IMAGE_INPUTS, "default"}
    if read("filtertype") != "linear" or any(
        read(name) != sdr.ShaderNode.GetShaderInput(definition, name).GetDefaultValue() for name in sdr.ShaderNode.GetShaderInputNames(definition) if name not in ignored
    ):
        raise GraphError(shade.Shader.GetPath(node))
    asset, attr = input_value(node, definition, "file")
    coordinates = _coordinates(registry, source(shade.Shader.GetInput(node, "texcoord")), charts, primary)
    if attr is None or shade.Output(attr) or not isinstance(asset, sdf.AssetPath) or not asset.path or not coordinates.chart:
        raise GraphError(shade.Shader.GetPath(node), "unresolved image asset or chart", coordinates.chart, asset)
    declared = read("sourceColorSpace") if sdr.ShaderNode.GetShaderInput(definition, "sourceColorSpace") else ""
    space = (spaces.get(PurePosixPath(asset.path)) or color_space(attr, explicit=declared if isinstance(declared, str) else "")) if kind in COLORS else PyOpenColorIO.ROLE_DATA
    stage = usd.Attribute.GetPrim(attr).GetStage()
    origin = authored_layer(attr)
    path = sdf.ComputeAssetPathRelativeToLayer(origin, asset.path) if origin != stage.GetEditTarget().GetLayer() else asset.path
    u, v = map(read, IMAGE_INPUTS[2:4])
    fallback = read("default")
    if not isinstance(u, str) or not isinstance(v, str):
        raise GraphError(u, v)
    match fallback:
        case float():
            components = (fallback,)
        case gf.Vec2f() | gf.Vec3f() | gf.Vec4f():
            components = tuple(map(float, fallback))
        case _:
            raise GraphError(fallback)
    if "constant" in {u, v} and any(components):
        raise GraphError(shade.Shader.GetPath(node), "nonblack image border")
    fallback = (components[0], 0.0, 0.0, components[1]) if len(components) == 2 else (*components, *((0.0,) * (3 - len(components))), 1.0)[:4]
    return _Texture(path, coordinates, "raw", space, (_ADDRESS[u], _ADDRESS[v]), fallback)


def _sampling(registry: object, charts: Mapping[str, str], primary: str, spaces: Mapping[PurePosixPath, str], /) -> Callable[[object], _Sample]:
    @cache
    def sampled(attr: object, /) -> _Sample:
        node, definition, output = operation(registry, attr)
        function = sdr.ShaderNode.GetFunction(definition)
        kind = usd.Attribute.GetTypeName(attr)
        width = 1 if kind == TYPES.Float else WIDTHS.get(kind, 0)
        match function:
            case "image" if width:
                return _Sample(_image(registry, node, definition, kind, charts, primary, spaces), (0, 3) if width == 2 else tuple(range(width)))
            case _ if function in _AFFINE:
                upstream, scale, bias = _linear(node, definition, function)
                image = sampled(upstream)
                return image.affine(scale[0], bias[0]) if len(scale) == 1 else image.affine(scale, bias)
            case _:
                _, upstream = input_value(node, definition, "in")
                if upstream is None or not shade.Output(upstream):
                    raise GraphError(usd.Attribute.GetPath(attr), "unsupported Preview sample", function)
                image = sampled(upstream)
                index = _constant(node, definition, "index") if function == "extract" else None
                channel = component(function, output, len(image.components), index=index)
                match function, channel:
                    case "convert", _ if 2 <= width <= len(image.components):
                        return replace(image, components=image.components[:width])
                    case _, int():
                        return replace(image, components=(image.components[channel],))
                    case _:
                        raise GraphError(usd.Attribute.GetPath(attr), "unsupported Preview sample", function)

    return sampled


def _portable(stage: object, config: PyOpenColorIO.Config, /) -> Callable[[_Texture], _Texture]:
    layer = usd.Stage.GetRootLayer(stage)
    storage = Storage(compression=Some(Deflate()))
    reader = OpenImageIO.ImageSpec()
    reader.attribute("oiio:UnassociatedAlpha", 1)
    names = count()

    @cache
    def transfer(asset: str, source_space: str, /) -> tuple[str, str, str]:
        encoding, space = {
            "": ("auto", ""),
            **dict.fromkeys(("srgb_texture", "srgb_rec709_scene", "srgb_rec709_display", "sRGB"), ("sRGB", "sRGB")),
            PyOpenColorIO.ROLE_DATA: ("raw", PyOpenColorIO.ROLE_DATA),
            **dict.fromkeys(("lin_rec709", REC709_SCENE), ("raw", "lin_rec709")),
        }.get(source_space, ("", ""))
        if encoding:
            return asset, encoding, space
        processor = space_processor(config, source_space, REC709_SCENE)
        if not isinstance(processor, Ok):
            raise GraphError(asset, source_space, processor)
        if processor.ok.isNoOp():
            return asset, "raw", "lin_rec709"
        tiles = shade.UdimUtils.ResolveUdimTilePaths(asset, layer) if shade.UdimUtils.IsUdimIdentifier(asset) else ((sdf.ComputeAssetPathRelativeToLayer(layer, asset), None),)
        if not tiles:
            raise GraphError(asset)
        relative = PurePosixPath("textures", f"preview_{next(names)}_{Path(asset).stem}.exr")
        for source_path, tile in tiles:
            path = Path(layer.realPath).parent / str(relative).replace("<UDIM>", tile or "")
            path.parent.mkdir(parents=True, exist_ok=True)
            written = read_file(Path(source_path), config, colorspace=Some(source_space), options=Some(reader), subimage=None).bind(
                lambda image: image.transformed(processor.ok, REC709_SCENE, straight=True).written(path, storage, {}, config, straight=True)
            )
            if not isinstance(written, Ok):
                raise GraphError(asset, source_space, written)
        return f"./{relative}", "raw", "lin_rec709"

    def portable(image: _Texture, /) -> _Texture:
        asset, encoding, space = transfer(image.asset, image.source_space)
        return replace(image, asset=asset, encoding=encoding, source_space=space)

    return portable


def _plan(
    registry: object, material: object, definition: object, charts: Mapping[str, str], primary: str, native: _Source, portable: Callable[[_Texture], _Texture], /
) -> tuple[dict[str, object | _Sample], tuple[str, ...], tuple[str, ...], tuple[str, ...]]:
    sample = _sampling(registry, charts, primary, native.spaces)
    config, working = PyOpenColorIO.GetCurrentConfig(), working_space()
    inputs = {name: input_value(material, definition, name) for name in sdr.ShaderNode.GetShaderInputNames(definition)}

    @cache
    def rec709(space: str, /) -> PyOpenColorIO.CPUProcessor:
        processor = space_processor(config, space or working, REC709_SCENE)
        if not isinstance(processor, Ok):
            raise GraphError(space, processor)
        return processor.ok

    def active(name: str, /) -> bool:
        value, attr = inputs[name]
        return bool(attr and shade.Output(attr)) or bool(value)

    def gain(name: str, /, *, fallback: float) -> float:
        value, _ = inputs[name]
        return value if isinstance(value, float) else fallback

    def fresnel(ior: float, /) -> float:
        return ((ior - 1.0) / (ior + 1.0)) ** 2

    substrate, coat = (inputs[name][0] for name in ("specular_ior", "coat_ior"))
    ratio = fresnel(coat) / fresnel(substrate) if isinstance(coat, float) and isinstance(substrate, float) and coat >= 0.0 and substrate > 1.0 else 1.0
    base_weight = gain("base_weight", fallback=1.0)
    emission = gain("emission_luminance", fallback=0.0)
    gains = {"base_color": base_weight, "emission_color": emission, "coat_weight": ratio}

    def projected(original: str, /) -> object | _Sample | None:
        value, attr = inputs[original]
        color = sdr.ShaderNode.GetShaderInput(definition, original).GetTypeAsSdfType().GetSdfType() in COLORS
        amount = gains.get(original, 1.0)
        normal = original == "geometry_normal"
        if original in {"coat_weight", "coat_roughness"} and not active("coat_weight"):
            return None
        if original == "emission_color" and emission == 0.0:
            return None
        if attr is None or not shade.Output(attr):
            if color and isinstance(value, gf.Vec3f):
                space = color_space(attr) if attr is not None else ""
                corrected = list(value) if space == PyOpenColorIO.ROLE_DATA else rec709(space).applyRGB(list(value))
                transformed: object = gf.Vec3f(*corrected) * amount
                return transformed
            if original == "coat_weight" and isinstance(value, float):
                return min(1.0, value * amount)
            return None if normal else value
        if normal:
            node, schema, _ = operation(registry, attr)
            if sdr.ShaderNode.GetFunction(schema) != "normalmap" or any(source(shade.Shader.GetInput(node, name)) is not None for name in ("normal", "tangent", "bitangent")):
                raise GraphError(usd.Attribute.GetPath(attr), "unsupported Preview normal")
            _, attr = input_value(node, schema, "in")
            magnitude = _constant(node, schema, "scale")
            match magnitude:
                case float():
                    x = y = magnitude
                case gf.Vec2f():
                    x, y = map(float, magnitude)
                case _:
                    raise GraphError(shade.Shader.GetPath(node), "unsupported normal scale", magnitude)
            if attr is None or not shade.Output(attr):
                encoded = gf.Vec3f(*_values(_constant(node, schema, "in")))
                decoded: object = gf.CompMult(2.0 * encoded - gf.Vec3f(1.0), gf.Vec3f(x, y, 1.0)).GetNormalized()
                return decoded
            image = sample(attr)
            native_normal = native.fields.get(original)
            frame = charts.get(native_normal.uv_map) if isinstance(native_normal, bpy.types.ShaderNodeNormalMap) and native_normal.uv_map else primary
            if image.texture.source_space != PyOpenColorIO.ROLE_DATA or "black" in image.texture.wrap or frame != image.texture.coordinates.chart:
                raise GraphError(usd.Attribute.GetPath(attr), "normal frame or sampling", frame, image.texture.coordinates.chart)
            fallback = tuple((value - offset) / scale if scale else 0.0 for value, scale, offset in zip((0.5, 0.5, 1.0, 1.0), image.scale, image.bias, strict=True))
            image = replace(image, texture=replace(image.texture, fallback=fallback)).affine((2.0 * x, 2.0 * y, 2.0), (-x, -y, -1.0))
        else:
            image = sample(attr).affine(amount)
        if ((color or normal) and image.components != (0, 1, 2)) or (not (color or normal) and len(image.components) != 1):
            raise GraphError(usd.Attribute.GetPath(attr), "unsupported Preview channels", image.components)
        return replace(image, texture=portable(image.texture))

    def projected_field(name: str, /) -> tuple[object | _Sample | None, str]:
        try:
            return projected(name), ""
        except (ValueError, ZeroDivisionError) as cause:
            return None, f"{name}: {cause}"

    rows = {target: projected_field(original) for original, target in _BINDINGS.items()}
    consumed = set(_BINDINGS) | {"base_weight", "emission_luminance", "coat_ior"}
    neutral = {"coat_darkening": 0.0}
    lobe_weights = {
        lobe: active(weight)
        for lobe, weight in (("coat", "coat_weight"), ("transmission", "transmission_weight"), ("subsurface", "subsurface_weight"), ("fuzz", "fuzz_weight"), ("thin_film", "thin_film_weight"))
    }

    def relevant(name: str, /) -> bool:
        lobe = next((lobe for lobe in lobe_weights if name.startswith((f"{lobe}_", f"geometry_{lobe}_"))), "")
        return lobe_weights.get(lobe, True)

    unsupported = tuple(
        name
        for name, (value, attr) in inputs.items()
        if relevant(name)
        and name not in consumed
        and (bool(attr and shade.Output(attr)) or (attr is not None and value != neutral.get(name, sdr.ShaderNode.GetShaderInput(definition, name).GetDefaultValue())))
    ) + tuple(name for name in ("base_weight", "emission_luminance") if inputs[name][0] is None and active(name))
    approximated = ("coat_ior",) if active("coat_weight") and (coat != substrate or coat is None) else ()
    return ({target: value for target, (value, _) in rows.items() if value is not None}, unsupported, approximated, tuple(fault for _, fault in rows.values() if fault))


def _publish(material: object, definition: object, terminal: object, values: Mapping[str, object | _Sample], /) -> None:
    container = shade.Material.GetPrim(material)

    @cache
    def reader(chart: str, /) -> object:
        node = _shader(container, "PreviewUV", "UsdPrimvarReader_float2")
        shade.Shader.CreateInput(node, "varname", TYPES.String).Set(chart)
        return shade.Shader.CreateOutput(node, "result", TYPES.Float2)

    @cache
    def placed(coordinates: _Coordinates, /) -> object:
        uv = reader(coordinates.chart) if coordinates.previous is None else placed(coordinates.previous)
        if coordinates.scale == (1.0, 1.0) and coordinates.offset == (0.0, 0.0) and not coordinates.rotation:
            return uv
        node = _shader(container, "PreviewTransform", "UsdTransform2d")
        shade.Shader.CreateInput(node, "in", TYPES.Float2).ConnectToSource(uv)
        shade.Shader.CreateInput(node, "scale", TYPES.Float2).Set(gf.Vec2f(*coordinates.scale))
        shade.Shader.CreateInput(node, "translation", TYPES.Float2).Set(gf.Vec2f(*coordinates.offset))
        shade.Shader.CreateInput(node, "rotation", TYPES.Float).Set(coordinates.rotation)
        return shade.Shader.CreateOutput(node, "result", TYPES.Float2)

    @cache
    def texture(image: _Texture, scale: tuple[float, ...], bias: tuple[float, ...], /) -> object:
        node = _shader(container, "PreviewTexture", "UsdUVTexture")
        for name, value in zip(("sourceColorSpace", "wrapS", "wrapT"), (image.encoding, *image.wrap), strict=True):
            shade.Shader.CreateInput(node, name, TYPES.Token).Set(value)
        file = shade.Shader.CreateInput(node, "file", TYPES.Asset)
        file.Set(sdf.AssetPath(image.asset))
        if image.source_space:
            file.GetAttr().SetColorSpace(image.source_space)
        for name, vector in (("fallback", image.fallback), ("scale", scale), ("bias", bias)):
            shade.Shader.CreateInput(node, name, TYPES.Float4).Set(gf.Vec4f(*vector))
        shade.Shader.CreateInput(node, "st", TYPES.Float2).ConnectToSource(placed(image.coordinates))
        return node

    for name, value in values.items():
        prop = sdr.ShaderNode.GetShaderInput(definition, name)
        kind = prop.GetTypeAsSdfType().GetSdfType()
        if isinstance(value, _Sample):
            image = texture(value.texture, value.scale, value.bias)
            channel, width = ("rgb", TYPES.Float3) if len(value.components) == 3 else ("rgba"[value.components[0]], TYPES.Float)
            output = shade.Shader.CreateOutput(image, channel, width)
            if not shade.Shader.CreateInput(terminal, name, kind).ConnectToSource(output):
                raise GraphError(shade.Shader.GetPath(terminal), name)
        elif value != prop.GetDefaultValue():
            port = shade.Shader.CreateInput(terminal, name, kind)
            port.Set(value)
            if kind in COLORS:
                port.GetAttr().SetColorSpace(REC709_SCENE)
    if shade.Shader.GetInput(terminal, "opacity") and sdr.ShaderNode.GetShaderInput(definition, "opacityMode"):
        shade.Shader.CreateInput(terminal, "opacityMode", TYPES.Token).Set("presence")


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
    definition = sdr.Registry.GetShaderNodeByIdentifierAndType(registry, identifier, CONTEXT)
    shader = _shader(owner, identifier.removeprefix("ND_"), identifier)
    for name, value in inputs.items():
        prop = definition.GetShaderInput(name)
        port = shade.Shader.CreateInput(shader, name, prop.GetTypeAsSdfType().GetSdfType())
        if isinstance(value, shade.Output):
            if not port.ConnectToSource(value):
                raise GraphError(port.GetAttr().GetPath(), value.GetAttr().GetPath())
        else:
            port.Set(value)
    (output,) = definition.GetShaderOutputNames()
    return shade.Shader.CreateOutput(shader, output, definition.GetShaderOutput(output).GetTypeAsSdfType().GetSdfType())


def _tangents(stage: object, path: object, chart: str, /) -> tuple[str, str]:
    prim = usd.Stage.GetPrimAtPath(stage, path)
    if usd.Prim.IsInstanceProxy(prim):
        prim = next((held for spec in prim.GetPrimStack() if spec.layer == usd.Stage.GetRootLayer(stage) and (held := usd.Stage.GetPrimAtPath(stage, spec.path)) and not held.IsInstanceProxy()), None)
    if not prim:
        raise GraphError(path, "USD instance has no editable mesh source", chart)
    usd_mesh = geom.Mesh(prim)
    vectors = geom.PrimvarsAPI(prim)
    texcoord = vectors.FindPrimvarWithInheritance(chart)
    corners_attr, counts_attr, points_attr, normals_attr = (usd_mesh.GetFaceVertexIndicesAttr(), usd_mesh.GetFaceVertexCountsAttr(), usd_mesh.GetPointsAttr(), usd_mesh.GetNormalsAttr())
    names = (f"materialx_{chart}_tangent", f"materialx_{chart}_bitangent")
    if not texcoord or usd_mesh.GetOrientationAttr().Get() != geom.Tokens.rightHanded:
        raise GraphError(path, chart, "unavailable UV tangent basis")
    if all(vectors.GetPrimvar(name) and vectors.GetPrimvar(name).GetAttr().GetCustomDataByKey("materialx:normalChart") == chart for name in names):
        return names
    if any(vectors.HasPrimvar(name) for name in names):
        raise GraphError(path, names, "tangent primvar already authored")
    ports = tuple(vectors.CreatePrimvar(name, TYPES.Vector3fArray, geom.Tokens.faceVarying) for name in names)
    for port in ports:
        port.GetAttr().SetCustomDataByKey("materialx:normalChart", chart)
    vt = import_module("pxr.Vt")

    def frame(time: object, /) -> None:
        corners, counts, points, normals = (attr.Get(time) for attr in (corners_attr, counts_attr, points_attr, normals_attr))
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

        uvs = gathered(texcoord.ComputeFlattened(time), texcoord.GetInterpolation())
        mesh = bpy.data.meshes.new(chart)
        try:
            mesh.from_pydata(tuple(map(tuple, points)), (), faces, shade_flat=False)
            uv = mesh.uv_layers.new(name=chart)
            if uv is None:
                raise GraphError(path, chart, "could not generate tangent basis")
            uv.uv.foreach_set("vector", uvs.ravel())
            if normals is not None and len(normals):
                mesh.normals_split_custom_set(gathered(normals, usd_mesh.GetNormalsInterpolation()).tolist())
            mesh.calc_tangents(uvmap=uv.name)
            for port, field in zip(ports, ("tangent", "bitangent"), strict=True):
                data = numpy.empty((len(corners), 3), dtype=numpy.float32)
                mesh.loops.foreach_get(field, data.ravel())
                port.Set(vt.Vec3fArray.FromNumpy(data), time)
        finally:
            bpy.data.meshes.remove(mesh)

    times = sorted({time for attr in (corners_attr, counts_attr, points_attr, normals_attr, texcoord) for time in attr.GetTimeSamples()})
    for time in map(usd.TimeCode, times) if times else (usd.TimeCode.Default(),):
        frame(time)

    return names


def _normal_frame(registry: object, node: object, chart: str, names: tuple[str, str], /) -> None:
    owner = shade.Shader.GetPrim(node).GetParent()

    def build(identifier: str, /, **inputs: object) -> object:
        return _materialx(registry, owner, identifier, **inputs)

    def vector(name: str, /) -> object:
        local = build("ND_geompropvalue_vector3", geomprop=name)
        return build("ND_transformvector_vector3", **{"in": local, "fromspace": "object", "tospace": "world"})

    tangent = build("ND_normalize_vector3", **{"in": vector(names[0])})
    normal = build("ND_normal_vector3", space="world")
    cross = build("ND_crossproduct_vector3", in1=normal, in2=tangent)
    sign = build("ND_sign_float", **{"in": build("ND_dotproduct_vector3", in1=cross, in2=vector(names[1]))})
    bitangent = build("ND_multiply_vector3FA", in1=cross, in2=sign)
    for name, output in (("tangent", tangent), ("bitangent", bitangent)):
        if not shade.Shader.CreateInput(node, name, TYPES.Float3).ConnectToSource(output):
            raise GraphError(shade.Shader.GetPath(node), chart, name)


def _relief(registry: object, material: object, native: _Source, charts: Mapping[str, str], primary: str, meshes: set[object], scene_scale: float, /) -> tuple[object, object] | None:
    root = native.displacement
    if root is None:
        return None
    owner = shade.Material.GetPrim(material)
    followed = upstream()

    def build(identifier: str, /, **inputs: object) -> object:
        return _materialx(registry, owner, identifier, **inputs)

    def origins(state: SocketOccurrence, /) -> tuple[SocketOccurrence, ...]:
        return tuple(held for held in reached((state,), lambda item: followed(item) or ()) if followed(held) in {None, ()})

    def inputs(state: SocketOccurrence, /) -> dict[str, SocketOccurrence]:
        return {held.socket.identifier: held for held in state.inputs()}

    @cache
    def coordinates(state: SocketOccurrence, /) -> object:
        (origin,) = origins(state)
        match origin.node:
            case bpy.types.ShaderNodeUVMap(uv_map=uv) if origin.socket.is_output:
                chart = charts.get(uv, "") if uv else primary
            case bpy.types.ShaderNodeTexCoord() if origin.socket.identifier == "UV":
                chart = primary
            case bpy.types.ShaderNodeMapping(vector_type="POINT" | "VECTOR" | "TEXTURE") as node if origin.socket.is_output:
                parameters = inputs(origin)

                def parameter(name: str) -> tuple[float, ...]:
                    (value,) = origins(parameters[name])
                    socket = value.socket
                    if socket.is_output or not isinstance(socket, bpy.types.NodeSocketVector):
                        raise GraphError(shade.Material.GetPath(material), "nonconstant displacement transform", name)
                    return tuple(socket.default_value)

                rx, ry, rz = parameter("Rotation")
                if rx or ry:
                    raise GraphError(shade.Material.GetPath(material), "nonplanar displacement coordinates")
                x, y = parameter("Scale")[:2]
                tx, ty = parameter("Location")[:2] if node.vector_type != "VECTOR" else (0.0, 0.0)
                uv = coordinates(parameters["Vector"])

                def rotated(value: object, angle: float) -> object:
                    return build("ND_rotate2d_vector2", **{"in": value, "amount": degrees(angle)}) if angle else value

                def shifted(value: object, dx: float, dy: float) -> object:
                    return build("ND_add_vector2", in1=value, in2=gf.Vec2f(dx, dy)) if dx or dy else value

                def scaled(value: object, sx: float, sy: float) -> object:
                    return build("ND_multiply_vector2", in1=value, in2=gf.Vec2f(sx, sy)) if (sx, sy) != (1.0, 1.0) else value

                if node.vector_type == "TEXTURE":
                    return scaled(rotated(shifted(uv, -tx, -ty), rz), 1.0 / x, 1.0 / y)
                return shifted(rotated(scaled(uv, x, y), -rz), tx, ty)
            case _ if not origin.socket.is_output:
                chart = primary
            case _:
                raise GraphError(shade.Material.GetPath(material), "unsupported displacement texture coordinates", origin.socket.identifier)
        if not chart:
            raise GraphError(shade.Material.GetPath(material), "unresolved displacement texture chart")
        return build("ND_geompropvalue_vector2", geomprop=chart)

    @cache
    def texture(state: SocketOccurrence, /) -> object:
        node = state.node
        if not isinstance(node, bpy.types.ShaderNodeTexImage) or node.image is None or node.image not in native.assets or node.projection != "FLAT":
            raise GraphError(shade.Material.GetPath(material), "unsupported displacement texture", node.bl_idname)
        asset = native.assets[node.image]
        wrap = dict(zip(("REPEAT", "EXTEND", "CLIP", "MIRROR"), ("periodic", "clamp", "constant", "mirror"), strict=True))[node.extension]
        filtertype = {"Linear": "linear", "Closest": "closest", "Cubic": "cubic", "Smart": "cubic"}[node.interpolation]
        space = native.spaces.get(PurePosixPath(asset), "")
        raw = space == PyOpenColorIO.ROLE_DATA
        image = build(
            "ND_image_vector4" if raw else "ND_image_color4", file=sdf.AssetPath(asset), texcoord=coordinates(inputs(state)["Vector"]), uaddressmode=wrap, vaddressmode=wrap, filtertype=filtertype
        )
        if space:
            shade.Shader(usd.Attribute.GetPrim(shade.Output.GetAttr(image))).GetInput("file").GetAttr().SetColorSpace(space)
        return image

    def channel(state: SocketOccurrence, index: int, /) -> object:
        image = texture(state)
        kind = "color4" if shade.Output.GetTypeName(image) == TYPES.Color4f else "vector4"
        return build(f"ND_extract_{kind}", **{"in": image, "index": index})

    @cache
    def scalar(state: SocketOccurrence, /) -> object:
        (origin,) = origins(state)
        socket, node = origin.socket, origin.node
        match node, socket:
            case _, bpy.types.NodeSocketFloat() if not socket.is_output or isinstance(node, bpy.types.ShaderNodeValue):
                return socket.default_value
            case bpy.types.ShaderNodeTexImage(), _ if socket.identifier == "Alpha":
                return channel(origin, 3)
            case bpy.types.ShaderNodeTexImage(), _ if socket.identifier == "Color":
                image = texture(origin)
                kind = "color4" if shade.Output.GetTypeName(image) == TYPES.Color4f else "vector4"
                rgb = build(f"ND_convert_{kind}_vector3", **{"in": image})
                weights = PyOpenColorIO.GetCurrentConfig().getDefaultLumaCoefs()
                return build("ND_dotproduct_vector3", in1=rgb, in2=gf.Vec3f(*weights))
            case bpy.types.ShaderNodeSeparateColor(mode="RGB"), _:
                (source,) = origins(inputs(origin)["Color"])
                return channel(source, ("Red", "Green", "Blue").index(socket.identifier))
            case bpy.types.ShaderNodeMath(), _ if node.operation.lower() in _AFFINE:
                left, right, *_ = origin.inputs()
                operation = node.operation.lower()
                result = arithmetic(operation, scalar(left), scalar(right))
                return build("ND_clamp_float", **{"in": result, "low": 0.0, "high": 1.0}) if node.use_clamp else result
            case _:
                raise GraphError(shade.Material.GetPath(material), "unsupported displacement operand", node.bl_idname, socket.identifier)

    def arithmetic(operation: str, left: object, right: object, /) -> object:
        return _AFFINE[operation](left, right) if isinstance(left, float) and isinstance(right, float) else build(f"ND_{operation}_float", in1=left, in2=right)

    def uniform_scale(path: object, /) -> float:
        stage = usd.Prim.GetStage(owner)
        prim = usd.Stage.GetPrimAtPath(stage, path)
        if any(xform.TransformMightBeTimeVarying() for prefix in sdf.Path.GetPrefixes(path) if (xform := geom.Xformable(usd.Stage.GetPrimAtPath(stage, prefix)))):
            raise GraphError(path, "animated world-space displacement transform")
        transform = geom.XformCache().GetLocalToWorldTransform(prim)
        axes = tuple(transform.TransformDir(gf.Vec3d(*axis)) for axis in ((1, 0, 0), (0, 1, 0), (0, 0, 1)))
        extent: float = axes[0].GetLength()
        if not extent or any(not isclose(axis.GetLength(), extent, rel_tol=1e-6) for axis in axes) or any(abs(gf.Dot(a, b)) > extent**2 * 1e-6 for a, b in combinations(axes, 2)):
            raise GraphError(path, "nonuniform world-space displacement transform")
        stage_scale: float = geom.GetStageMetersPerUnit(stage)
        return scene_scale / (extent * stage_scale)

    node = root.node
    if not isinstance(node, bpy.types.ShaderNodeDisplacement) or native.displacement_method == "BUMP":
        raise GraphError(shade.Material.GetPath(material), "unsupported displacement mode", node.bl_idname, native.displacement_method)
    ports = inputs(root)
    (normal,) = origins(ports["Normal"])
    if normal.socket.is_output:
        raise GraphError(shade.Material.GetPath(material), "displacement uses an explicit direction")
    height = arithmetic("subtract", scalar(ports["Height"]), scalar(ports["Midlevel"]))
    scale = scalar(ports["Scale"])
    if node.space == "WORLD":
        scales = tuple(map(uniform_scale, meshes))
        if not scales or any(not isclose(value, scales[0], rel_tol=1e-6) for value in scales):
            raise GraphError(shade.Material.GetPath(material), "bindings require different world-space displacement scales")
        scale = arithmetic("multiply", scale, scales[0])
    terminal = build("ND_displacement_float", displacement=height, scale=scale)
    if not shade.Material.CreateDisplacementOutput(material, CONTEXT).ConnectToSource(terminal):
        raise GraphError(shade.Material.GetPath(material), "displacement output")
    return height, scale


def _transform(shader: object, definition: object, name: str, function: str, operand: float | tuple[float, float, float], /) -> None:
    value, attr = input_value(shader, definition, name)
    port = shade.Shader.GetInput(shader, name)
    if attr is None or not shade.Output(attr):
        if attr is not None:
            result = _AFFINE[function](numpy.asarray(value, dtype=numpy.float64), operand)
            port.Set(gf.Vec3f(*result) if isinstance(operand, tuple) else float(result))
        return
    value_type, constant = ("vector3", gf.Vec3f(*operand)) if isinstance(operand, tuple) else ("float", operand)
    identifier = f"ND_{function}_{value_type}"
    node = _shader(shade.Shader.GetPrim(shader).GetParent(), name, identifier)
    attribute = port.GetAttr()
    kind = attribute.GetTypeName()
    shade.Shader.CreateInput(node, "in1", kind).GetAttr().SetConnections(attribute.GetConnections())
    shade.Shader.CreateInput(node, "in2", kind).Set(constant)
    if not port.ConnectToSource(shade.Shader.CreateOutput(node, "out", kind)):
        raise GraphError(attribute.GetPath(), identifier)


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

    repaired: set[object] = set()
    for name, producer in native.fields.items():
        _, attr = input_value(shader, definition, name)
        if isinstance(producer, bpy.types.ShaderNodeRGB | bpy.types.ShaderNodeValue):
            continue
        if attr is None or not shade.Output(attr):
            raise GraphError(shade.Shader.GetPath(shader), name, "native MaterialX omitted a linked value", producer.bl_idname)
        if isinstance(producer, bpy.types.ShaderNodeNormalMap):
            node, schema, _ = operation(registry, attr)
            path = shade.Shader.GetPath(node)
            if path in repaired:
                continue
            if sdr.ShaderNode.GetFunction(schema) != "normalmap" or producer.space != "TANGENT":
                raise GraphError(path, name, "unsupported normal basis", producer.space)
            chart = charts.get(producer.uv_map) if producer.uv_map else primary
            if chart is None:
                raise GraphError(path, name, "unresolved normal basis", producer.uv_map)
            if chart != primary:
                if not meshes:
                    raise GraphError(path, name, "unbound normal basis", producer.uv_map)
                (basis,) = {normals(mesh, chart) for mesh in meshes}
                _normal_frame(registry, node, chart, basis)
            shade.Shader.GetPrim(node).SetCustomDataByKey("blender:normalChart", chart)
            if producer.convention == "DIRECTX":
                _transform(node, schema, "in", "add", (0.0, 1.0, 0.0))
            repaired.add(path)

    for name in ("transmission_depth", "subsurface_radius"):
        port = shade.Shader.GetInput(shader, name)
        if port:
            _transform(shader, definition, name, "multiply", meters_per_unit * 100.0)
            port.GetAttr().SetCustomDataByKey("unit", "centimeter")


def export_hook(*, renamed_uv: bool, retain_materialx: bool, universal: bool, report: Callable[[Outcome[None]], None], engine: str = "CYCLES") -> type[bpy.types.USDHook]:
    """Complete the material's native and universal render contexts before publication."""
    registry = sdr.Registry()
    preview = registry.GetShaderNodeByIdentifier("UsdPreviewSurface")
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
        normals = cache(lambda mesh, chart: _tangents(stage, mesh, chart))

        def resolved(material: object, native: _Source, /) -> None:
            path = shade.Material.GetPath(material)
            original, _, _ = shade.Material.ComputeSurfaceSource(material, CONTEXT)
            terminal, _, _ = shade.Material.ComputeSurfaceSource(material)
            rich = original and original != terminal
            if native.unsupported or (native.surface is not None and not rich and (retain_materialx or not terminal or native.openpbr)):
                raise GraphError(path, engine, "native USD omitted or changed the active graph", native.unsupported or type(native.surface).__name__)
            common, active, meshes = bindings.get(path, (set(), set(), set()))
            primary = next(iter(active)) if len(active) == 1 else ""
            charts = dict(common)
            displacement = _relief(registry, material, native, charts, primary, meshes, meters_per_unit)
            if not native.openpbr:
                if displacement is not None and universal:
                    raise GraphError(path, "Preview displacement requires an editable OpenPBR surface")
                return
            schema = registry.GetShaderNodeByIdentifierAndType(original.GetIdAttr().Get(), CONTEXT) if rich else None
            if not isinstance(native.surface, bpy.types.ShaderNodeBsdfOpenPBR) or not schema or schema.GetFunction() != SURFACE:
                raise GraphError(path, engine, "native USD cannot compose the active OpenPBR surface", type(native.surface).__name__)
            _appearance(registry, original, schema, native, charts, primary, meters_per_unit, normals, meshes)
            if not universal:
                return
            values, unsupported, approximated, failed = _plan(registry, original, schema, charts, primary, native, portable)
            if displacement is not None:
                try:
                    height, scale = displacement
                    if isinstance(height, float) and isinstance(scale, float):
                        values["displacement"] = height * scale
                    else:
                        output, gain = (height, scale) if isinstance(scale, float) else (scale, height)
                        if not isinstance(gain, float):
                            raise GraphError(path, "USD Preview cannot multiply two linked displacement operands")
                        image = _sampling(registry, charts, primary, native.spaces)(shade.Output.GetAttr(output))
                        values["displacement"] = replace(image.affine(gain), texture=portable(image.texture))
                except (ValueError, ZeroDivisionError) as cause:
                    failed = (*failed, f"displacement: {cause}")
            if failed and not retain_materialx:
                raise GraphError(path, "USD Preview cannot preserve the active fields", failed)
            prim = shade.Material.GetPrim(material)
            fallback = _shader(prim, "PreviewSurface", "UsdPreviewSurface")
            _publish(material, preview, fallback, values)
            output = shade.Shader.CreateOutput(fallback, shade.Tokens.surface, TYPES.Token)
            if not shade.Material.CreateSurfaceOutput(material).ConnectToSource(output):
                raise GraphError(path)
            if "displacement" in values and not shade.Material.CreateDisplacementOutput(material).ConnectToSource(shade.Shader.CreateOutput(fallback, "displacement", TYPES.Token)):
                raise GraphError(path, "Preview displacement output")
            if terminal and terminal.GetPath().GetParentPath() == path and terminal.GetIdAttr().Get() == "UsdPreviewSurface":
                usd.Stage.RemovePrim(stage, terminal.GetPath())
            for name, issues in (("previewUnsupportedInputs", (*unsupported, *failed)), ("previewApproximateInputs", approximated)):
                if issues:
                    prim.SetCustomDataByKey(name, ", ".join(issues))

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
