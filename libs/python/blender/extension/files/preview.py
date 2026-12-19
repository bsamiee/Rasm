"""Projects OpenPBR fields onto a universal USD Preview Surface."""

from collections.abc import Callable, Mapping
from functools import cache
from itertools import count
from typing import Protocol

import bpy
from expression import Ok
from msgspec import Struct
from msgspec.structs import replace
import PyOpenColorIO

from rasm.imaging.color.processors import space_processor
from rasm.records.faults import Outcome

from ..errors import attempt
from ..nodes.trees import links_of
from ..render.color.spaces import working_space
from .shading import authored_layer, color_space, COLORS, component, CONTEXT, geom, gf, GraphError, IMAGE_INPUTS, sdf, sdr, shade, source, SURFACE, TYPES, usd, WIDTHS

_ADDRESS = {"periodic": "repeat", "clamp": "clamp", "mirror": "mirror", "constant": "black"}


class _SceneExportContext(Protocol):
    def get_stage(self, /) -> object: ...
    def get_prim_map(self, /) -> Mapping[object, list[bpy.types.ID]]: ...


class _Texture(Struct, frozen=True):
    asset: object
    chart: str
    encoding: str
    source_space: str
    wrap: tuple[str, str]
    fallback: tuple[float, ...]


class _Sample(Struct, frozen=True):
    texture: _Texture
    channel: str
    scale: tuple[float, float, float, float]
    bias: tuple[float, float, float, float] = (0.0, 0.0, 0.0, 0.0)


def _shader(material: object, stem: str, identifier: str, /) -> object:
    stage = shade.Material.GetPrim(material).GetStage()
    parent = shade.Material.GetPath(material)
    path = next(path for i in count() for path in (parent.AppendChild(f"{stem}_{i}" if i else stem),) if not stage.GetPrimAtPath(path))
    shader = shade.Shader.Define(stage, path)
    shader.CreateIdAttr(identifier)
    result: object = shader
    return result


def _value(shader: object, definition: object, name: str, /) -> tuple[object, object | None]:
    port = shade.Shader.GetInput(shader, name)
    attr = source(port)
    prop = sdr.ShaderNode.GetShaderInput(definition, name)
    default = prop.GetDefaultValue() if prop else None
    if attr is None:
        return default, None
    if not shade.Output(attr):
        return usd.Attribute.Get(attr), attr
    value = port.Get()
    return (default if value is None else value), attr


def _constant(shader: object, definition: object, name: str, /) -> object:
    value, attr = _value(shader, definition, name)
    if attr is not None and shade.Output(attr):
        raise GraphError(usd.Attribute.GetPath(attr))
    return value


def _operation(registry: object, attr: object, /) -> tuple[object, object, str]:
    node = shade.Shader(usd.Attribute.GetPrim(attr))
    definition = sdr.Registry.GetShaderNodeByIdentifierAndType(registry, node.GetIdAttr().Get(), CONTEXT)
    port = definition.GetShaderOutput(shade.Output(attr).GetBaseName()) if definition else None
    if not port or port.GetTypeAsSdfType().GetSdfType() != usd.Attribute.GetTypeName(attr):
        raise GraphError(attr)
    return node, definition, definition.GetFunction()


def _coordinates(registry: object, node: object, primary: str, /) -> str:
    port = shade.Shader.GetInput(node, "texcoord")
    attr = source(port)
    if attr is None:
        return primary
    shader, definition, operation = _operation(registry, attr)
    match operation:
        case "geompropvalue":
            name = _constant(shader, definition, "geomprop")
            if isinstance(name, str):
                return name
        case "texcoord" if _constant(shader, definition, "index") == 0:
            return primary
    raise GraphError(attr)


def _image(registry: object, node: object, definition: object, kind: object, charts: set[str], primary: str, /) -> _Texture:
    def read(name: str, /) -> object:
        return _constant(node, definition, name)

    ignored = {*IMAGE_INPUTS, "default"}
    if read("filtertype") != "linear" or any(
        read(name) != sdr.ShaderNode.GetShaderInput(definition, name).GetDefaultValue() for name in sdr.ShaderNode.GetShaderInputNames(definition) if name not in ignored
    ):
        raise GraphError(shade.Shader.GetPath(node))
    asset, attr = _value(node, definition, "file")
    chart = _coordinates(registry, node, primary)
    if attr is None or shade.Output(attr) or not isinstance(asset, sdf.AssetPath) or not asset.path or chart not in charts:
        raise GraphError(chart, asset)
    stage = usd.Attribute.GetPrim(attr).GetStage()
    origin = authored_layer(attr)
    if origin != stage.GetEditTarget().GetLayer():
        asset = sdf.AssetPath(sdf.ComputeAssetPathRelativeToLayer(origin, asset.path))
    declared = read("sourceColorSpace")
    space = color_space(attr, explicit=declared if isinstance(declared, str) else "") if kind in COLORS else PyOpenColorIO.ROLE_DATA
    encoding = {"": "auto", "srgb_texture": "sRGB", "sRGB": "sRGB", PyOpenColorIO.ROLE_DATA: "raw", "lin_rec709": "raw", "lin_rec709_scene": "raw"}.get(space)
    if encoding is None:
        raise GraphError(space)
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
    return _Texture(asset, chart, encoding, space, (_ADDRESS[u], _ADDRESS[v]), (*components, *((0.0,) * (3 - len(components))), 1.0)[:4])


def _sample(registry: object, charts: set[str], primary: str, /) -> Callable[[object], tuple[_Texture, tuple[int, ...]]]:
    @cache
    def sampled(attr: object, /) -> tuple[_Texture, tuple[int, ...]]:
        node, definition, operation = _operation(registry, attr)
        kind = usd.Attribute.GetTypeName(attr)
        width = 1 if kind == TYPES.Float else WIDTHS.get(kind, 0)
        if operation == "image" and width:
            return _image(registry, node, definition, kind, charts, primary), tuple(range(width))
        _, upstream = _value(node, definition, "in")
        if upstream is None or not shade.Output(upstream):
            raise GraphError(attr)
        image, components = sampled(upstream)
        if operation == "convert" and 2 <= width <= len(components):
            return image, components[:width]
        index = _constant(node, definition, "index") if operation == "extract" else None
        channel = component(operation, shade.Output(attr).GetBaseName(), len(components), index=index)
        if channel is None:
            raise GraphError(attr)
        return image, (components[channel],)

    return sampled


def _plan(registry: object, material: object, definition: object, charts: set[str], primary: str, /) -> dict[str, tuple[object, str, _Sample | None]]:
    sample = _sample(registry, charts, primary)
    bindings = {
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
    config = PyOpenColorIO.GetCurrentConfig()
    working = working_space()

    def projected(original: str, target: str, /) -> tuple[object, str, _Sample | None]:
        value, attr = _value(material, definition, original)
        connected = attr is not None and bool(shade.Output(attr))
        port = shade.Shader.GetInput(material, original)
        color = sdr.ShaderNode.GetShaderInput(definition, original).GetTypeAsSdfType().GetSdfType() in COLORS
        space = color_space(port.GetAttr() if connected else attr) if color and attr is not None else ""
        normal = target == "normal"
        value = None if normal else value
        gain = _constant(material, definition, "emission_luminance") if target == "emissiveColor" else 1.0
        if not isinstance(gain, float) or gain == 0.0:
            return None, "", None
        if isinstance(value, gf.Vec3f) and color and gain != 1.0:
            if space and space != PyOpenColorIO.ROLE_DATA:
                processor = space_processor(config, space, working)
                if not isinstance(processor, Ok):
                    raise GraphError(space)
                value = gf.Vec3f(*processor.ok.applyRGB(list(value)))
            value = value * gain
            space = working.interop_id or working.name
        if not connected:
            return value, space, None
        try:
            scale = (gain, gain, gain, gain)
            bias = (0.0, 0.0, 0.0, 0.0)
            if normal:
                node, schema, operation = _operation(registry, attr)
                if operation != "normalmap" or any(_value(node, schema, name)[1] is not None for name in ("normal", "tangent", "bitangent")):
                    return value, space, None
                _, attr = _value(node, schema, "in")
                magnitude = _constant(node, schema, "scale")
                match magnitude:
                    case float():
                        x = y = magnitude
                    case gf.Vec2f():
                        x, y = map(float, magnitude)
                    case _:
                        return value, space, None
                scale, bias = (2.0 * x, 2.0 * y, 2.0, 1.0), (-x, -y, -1.0, 0.0)
            image, components = sample(attr)
            if normal:
                if image.encoding != "raw" or "black" in image.wrap:
                    return value, space, None
                if image.fallback[:3] == (0.0, 0.0, 0.0):
                    image = replace(image, fallback=(0.5, 0.5, 1.0, image.fallback[3]))
            match components:
                case (0, 1, 2) if color or normal:
                    channel = "rgb"
                case (index,) if not color and not normal:
                    channel = "rgba"[index]
                case _:
                    return value, space, None
            return value, space, _Sample(image, channel, scale, bias)
        except (GraphError, KeyError, RecursionError, TypeError):
            return value, space, None

    return {target: row for original, target in bindings.items() if (row := projected(original, target)) and (row[0] is not None or row[2] is not None)}


def _publish(material: object, definition: object, terminal: object, values: dict[str, tuple[object, str, _Sample | None]], /) -> None:
    @cache
    def reader(chart: str, /) -> object:
        node = _shader(material, "PreviewUV", "UsdPrimvarReader_float2")
        shade.Shader.CreateInput(node, "varname", TYPES.String).Set(chart)
        return shade.Shader.CreateOutput(node, "result", TYPES.Float2)

    @cache
    def texture(image: _Texture, scale: tuple[float, ...], bias: tuple[float, ...], /) -> object:
        node = _shader(material, "PreviewTexture", "UsdUVTexture")
        for name, value in zip(("sourceColorSpace", "wrapS", "wrapT"), (image.encoding, *image.wrap), strict=True):
            shade.Shader.CreateInput(node, name, TYPES.Token).Set(value)
        file = shade.Shader.CreateInput(node, "file", TYPES.Asset)
        file.Set(image.asset)
        if image.source_space:
            file.GetAttr().SetColorSpace(image.source_space)
        for name, vector in (("fallback", image.fallback), ("scale", scale), ("bias", bias)):
            shade.Shader.CreateInput(node, name, TYPES.Float4).Set(gf.Vec4f(*vector))
        if not shade.Shader.CreateInput(node, "st", TYPES.Float2).ConnectToSource(reader(image.chart)):
            raise GraphError(shade.Shader.GetPath(node))
        return node

    for name, (value, space, sample) in values.items():
        if shade.Shader.GetInput(terminal, name):
            continue
        prop = sdr.ShaderNode.GetShaderInput(definition, name)
        kind = prop.GetTypeAsSdfType().GetSdfType()
        if sample is None and not space and value == prop.GetDefaultValue():
            continue
        port = shade.Shader.CreateInput(terminal, name, kind)
        if value is not None:
            port.Set(value)
            if space:
                port.GetAttr().SetColorSpace(space)
        if sample is not None:
            image = texture(sample.texture, sample.scale, sample.bias)
            channel = shade.Shader.CreateOutput(image, sample.channel, TYPES.Float3 if sample.channel == "rgb" else TYPES.Float)
            if not port.ConnectToSource(channel):
                raise GraphError(shade.Shader.GetPath(terminal), name)
        if name == "opacity" and sdr.ShaderNode.GetShaderInput(definition, "opacityMode") and not shade.Shader.GetInput(terminal, "opacityMode"):
            shade.Shader.CreateInput(terminal, "opacityMode", TYPES.Token).Set("presence")


def _charts(stage: object, prim_map: Mapping[object, list[bpy.types.ID]], /, *, renamed: bool) -> dict[object, tuple[set[str], set[str]]]:
    result: dict[object, tuple[set[str], set[str]]] = {}
    for prim in usd.PrimRange.Stage(stage, usd.TraverseInstanceProxies()):
        if not prim.IsA(geom.Mesh):
            continue
        names = {var.GetPrimvarName() for var in geom.PrimvarsAPI(prim).FindPrimvarsWithInheritance() if var.GetTypeName() in {TYPES.TexCoord2fArray, TYPES.Float2Array}}
        mapped = prim_map.get(prim.GetPath(), ())
        active = {uv.name for item in mapped if isinstance(mesh := item.data if isinstance(item, bpy.types.Object) else item, bpy.types.Mesh) if (uv := mesh.uv_layers.active_render) is not None}
        primary = {"st"} if renamed and "st" in names else active & names or (names if len(names) == 1 else {""})
        for bound in (prim, *(subset.GetPrim() for subset in shade.MaterialBindingAPI(prim).GetMaterialBindSubsets())):
            material, _ = shade.MaterialBindingAPI(bound).ComputeBoundMaterial()
            if material:
                shared, defaults = result.setdefault(material.GetPath(), (names.copy(), set()))
                shared.intersection_update(names)
                defaults.update(primary)
    return result


def export_hook(*, renamed_uv: bool, retain_materialx: bool, report: Callable[[Outcome[None]], None]) -> type[bpy.types.USDHook]:
    """Finishes the universal preview before Blender publishes the exported stage."""
    registry = sdr.Registry()
    preview = registry.GetShaderNodeByIdentifier("UsdPreviewSurface")
    viewport: dict[object, dict[str, float | tuple[float, ...]]] = {}
    placeholders: dict[object, object] = {}

    def remember(_context: object, material: bpy.types.Material, target: object, /) -> bool:
        path = shade.Material.GetPath(target)
        viewport[path] = {"diffuseColor": tuple(material.diffuse_color[:3]), "metallic": material.metallic, "roughness": material.roughness}
        tree = material.node_tree
        terminal = tree.get_output_node("ALL") if tree is not None else None
        if (
            isinstance(terminal, bpy.types.ShaderNodeOutputMaterial)
            and terminal.inputs is not None
            and any(isinstance(link.from_node, bpy.types.ShaderNodeBsdfOpenPBR) for socket in terminal.inputs if socket.identifier == shade.Tokens.surface.capitalize() for link in links_of(socket))
        ):
            previous, _, _ = shade.Material.ComputeSurfaceSource(target)
            if previous and previous.GetIdAttr().Get() == "UsdPreviewSurface":
                placeholders[path] = previous.GetPath()
        return True

    def project(context: _SceneExportContext, /) -> None:
        stage = context.get_stage()
        bindings = _charts(stage, context.get_prim_map(), renamed=renamed_uv)
        for prim in usd.Stage.Traverse(stage):
            if not prim.IsA(shade.Material) or prim.IsInstanceProxy():
                continue
            material = shade.Material(prim)
            original, _, _ = material.ComputeSurfaceSource(CONTEXT)
            terminal, _, _ = material.ComputeSurfaceSource()
            source = registry.GetShaderNodeByIdentifierAndType(original.GetIdAttr().Get(), CONTEXT) if original and original != terminal else None
            values = {}
            if source and source.GetFunction() == SURFACE:
                common, active = bindings.get(prim.GetPath(), (set(), set()))
                primary = next(iter(active)) if len(active) == 1 else ""
                values = _plan(registry, original, source, common, primary)
            placeholder = bool(terminal and values and placeholders.get(prim.GetPath()) == terminal.GetPath())
            if placeholder or not terminal:
                values = {**{name: (gf.Vec3f(*value) if isinstance(value, tuple) else value, "", None) for name, value in viewport.get(prim.GetPath(), {}).items()}, **values}
                if values:
                    terminal = _shader(material, "PreviewSurface", "UsdPreviewSurface")
                    _publish(material, preview, terminal, values)
                    output = shade.Shader.CreateOutput(terminal, shade.Tokens.surface, TYPES.Token)
                    if not material.CreateSurfaceOutput().ConnectToSource(output):
                        raise GraphError(prim.GetPath())
            elif shade.Shader.GetIdAttr(terminal).Get() == "UsdPreviewSurface":
                _publish(material, preview, terminal, values)
            if terminal and not retain_materialx:
                for port in (material.GetSurfaceOutput(CONTEXT), material.GetVolumeOutput(CONTEXT), material.GetDisplacementOutput(CONTEXT)):
                    if port:
                        prim.RemoveProperty(port.GetFullName())

    def on_export(context: _SceneExportContext, /) -> bool:
        outcome = attempt(usd.Stage.GetRootLayer(context.get_stage()).identifier, project, context)
        report(outcome)
        return outcome.is_ok()

    name = "OpenPBRPreviewFallback"
    return type(name, (bpy.types.USDHook,), {"bl_idname": name, "bl_label": "OpenPBR Preview", "on_export": staticmethod(on_export), "on_material_export": staticmethod(remember)})


__all__ = ["export_hook"]
