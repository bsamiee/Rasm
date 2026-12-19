"""Projects OpenPBR fields onto a universal USD Preview Surface."""

from collections.abc import Callable, Mapping
from functools import cache
from importlib import import_module
from itertools import count
import os
from pathlib import Path, PurePosixPath
from typing import Protocol

import bpy
from expression import Ok, Some
from msgspec import Struct
from msgspec.structs import replace
import OpenImageIO
import PyOpenColorIO

from rasm.imaging.color.processors import REC709_SCENE, space_processor
from rasm.imaging.files.formats import Deflate, Storage
from rasm.imaging.files.images import read_file
from rasm.records.faults import Outcome
from rasm.records.trees import reached

from ..data.ids.images import ImageTag
from ..errors import attempt
from ..nodes.sockets import socket_at
from ..nodes.trees import active_output, feeds
from ..render.color.spaces import working_space
from .shading import authored_layer, color_space, COLORS, component, CONTEXT, geom, gf, GraphError, IMAGE_INPUTS, input_value, operation, sdf, sdr, shade, source, SURFACE, TYPES, usd, WIDTHS

tf = import_module("pxr.Tf")
mtlx = import_module("pxr.UsdMtlx")
_ADDRESS = {"periodic": "repeat", "clamp": "clamp", "mirror": "mirror", "constant": "black"}
_BINDINGS = {
    "Base Color": ("base_color", "diffuseColor"),
    "Base Metalness": ("base_metalness", "metallic"),
    "Specular Roughness": ("specular_roughness", "roughness"),
    "Specular IOR": ("specular_ior", "ior"),
    "Geometry Opacity": ("geometry_opacity", "opacity"),
    "Coat Weight": ("coat_weight", "clearcoat"),
    "Coat Roughness": ("coat_roughness", "clearcoatRoughness"),
    "Emission Color": ("emission_color", "emissiveColor"),
    "Geometry Normal": ("geometry_normal", "normal"),
}

type _Socket = tuple[bpy.types.NodeSocket, tuple[bpy.types.ShaderNodeGroup, ...]]


class _MaterialExportContext(Protocol):
    def export_texture(self, image: bpy.types.Image, /) -> str: ...


class _Source(Struct, frozen=True):
    linked: frozenset[str]
    spaces: Mapping[PurePosixPath, str]
    normal_chart: str
    shared_terminal: bool


def _material_source(context: _MaterialExportContext, material: bpy.types.Material, engine: str, /) -> _Source | None:
    tree = material.node_tree
    if not isinstance(tree, bpy.types.ShaderNodeTree):
        return None
    terminal = tree.get_output_node("CYCLES" if engine == "CYCLES" else "EEVEE" if engine == "BLENDER_EEVEE" else "ALL")
    if terminal is None:
        return None

    @cache
    def incoming(owner: bpy.types.ID | None, /) -> Mapping[bpy.types.NodeSocket, tuple[tuple[bpy.types.Node, bpy.types.NodeSocket], ...]]:
        return feeds((owner,)) if isinstance(owner, bpy.types.NodeTree) else {}

    @cache
    def followed(state: _Socket, /, *, fields: bool = False) -> tuple[_Socket, ...]:
        socket, path = state
        node = socket.node
        match socket.is_output, node:
            case False, bpy.types.Node():
                return tuple((output, path) for _, output in incoming(node.id_data).get(socket, ()))
            case True, bpy.types.NodeReroute():
                return tuple((inlet, path) for inlet in node.inputs)
            case True, bpy.types.Node(mute=True):
                return tuple((inlet, path) for link in node.internal_links if link.to_socket == socket if (inlet := link.from_socket) is not None)
            case True, bpy.types.ShaderNodeGroup(node_tree=child) if isinstance(child, bpy.types.ShaderNodeTree):
                return tuple((inlet, (*path, node)) for inlet in active_output(child).bind(lambda output: socket_at(output.inputs, socket.identifier)).to_option().to_list())
            case True, bpy.types.NodeGroupInput() if path:
                return tuple((inlet, path[:-1]) for inlet in socket_at(path[-1].inputs, socket.identifier).to_option().to_list())
            case True, bpy.types.Node() if fields:
                return tuple((inlet, path) for inlet in node.inputs if inlet.enabled and not inlet.is_unavailable)
            case _:
                return ()

    def producer(state: _Socket, /) -> _Socket | None:
        return next((candidate for candidate in reached((state,), followed) if candidate[0].is_output and not followed(candidate)), None)

    def surface(output: bpy.types.Node, /) -> _Socket | None:
        socket = socket_at(output.inputs, "Surface")
        return producer((socket.ok, ())) if isinstance(socket, Ok) else None

    effective = surface(terminal)
    if effective is None or not isinstance(shader := effective[0].node, bpy.types.ShaderNodeBsdfOpenPBR):
        return None
    path = effective[1]
    inputs = shader.inputs
    ports = {socket.identifier: upstream for socket in (inputs if inputs is not None else ()) if socket.enabled and not socket.is_unavailable if (upstream := producer((socket, path))) is not None}
    images = dict.fromkeys(
        node.image for socket, _ in reached(ports.values(), lambda state: followed(state, fields=True)) if isinstance(node := socket.node, bpy.types.ShaderNodeTexImage) and node.image is not None
    )
    spaces = {
        PurePosixPath(asset): PyOpenColorIO.ROLE_DATA if info.is_data else info.interop_id or info.colorspace
        for image in images
        if isinstance(tag := ImageTag.of(image), Ok)
        for info in (tag.ok,)
        if (asset := context.export_texture(image))
    }
    normal = ports.get("Geometry Normal")
    normal_node = normal[0].node if normal is not None else None
    linked = frozenset(name for name, (socket, _) in ports.items() if not isinstance(socket.node, bpy.types.ShaderNodeRGB | bpy.types.ShaderNodeValue))
    alternate = tree.get_output_node("ALL")
    return _Source(linked, spaces, normal_node.uv_map if isinstance(normal_node, bpy.types.ShaderNodeNormalMap) else "", alternate is not None and surface(alternate) == effective)


class _SceneExportContext(Protocol):
    def get_stage(self, /) -> object: ...
    def get_prim_map(self, /) -> Mapping[object, list[bpy.types.ID]]: ...


class _Texture(Struct, frozen=True):
    asset: str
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


def _constant(shader: object, definition: object, name: str, /) -> object:
    value, attr = input_value(shader, definition, name)
    if attr is not None and shade.Output(attr):
        raise GraphError(usd.Attribute.GetPath(attr))
    return value


def _coordinates(registry: object, node: object, charts: Mapping[str, str], primary: str, /) -> str:
    port = shade.Shader.GetInput(node, "texcoord")
    attr = source(port)
    if attr is None:
        return primary
    shader, definition, _ = operation(registry, attr)
    match sdr.ShaderNode.GetFunction(definition):
        case "geompropvalue":
            name = _constant(shader, definition, "geomprop")
            if isinstance(name, str) and name in charts:
                chart = charts[name]
                if chart != name:
                    shade.Shader.GetInput(shader, "geomprop").Set(chart)
                return chart
        case "texcoord" if _constant(shader, definition, "index") == 0:
            return primary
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
    chart = _coordinates(registry, node, charts, primary)
    if attr is None or shade.Output(attr) or not isinstance(asset, sdf.AssetPath) or not asset.path or not chart:
        raise GraphError(shade.Shader.GetPath(node), "unresolved image asset or chart", chart, asset)
    declared = read("sourceColorSpace") if sdr.ShaderNode.GetShaderInput(definition, "sourceColorSpace") else ""
    space = spaces.get(PurePosixPath(asset.path)) or (color_space(attr, explicit=declared if isinstance(declared, str) else "") if kind in COLORS else PyOpenColorIO.ROLE_DATA)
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
    return _Texture(path, chart, "raw", space, (_ADDRESS[u], _ADDRESS[v]), fallback)


def _sample(registry: object, charts: Mapping[str, str], primary: str, spaces: Mapping[PurePosixPath, str], /) -> Callable[[object], tuple[_Texture, tuple[int, ...]]]:
    @cache
    def sampled(attr: object, /) -> tuple[_Texture, tuple[int, ...]]:
        node, definition, output = operation(registry, attr)
        function = sdr.ShaderNode.GetFunction(definition)
        kind = usd.Attribute.GetTypeName(attr)
        width = 1 if kind == TYPES.Float else WIDTHS.get(kind, 0)
        if function == "image" and width:
            return _image(registry, node, definition, kind, charts, primary, spaces), (0, 3) if width == 2 else tuple(range(width))
        _, upstream = input_value(node, definition, "in")
        if upstream is None or not shade.Output(upstream):
            raise GraphError(usd.Attribute.GetPath(attr), "unsupported Preview sample", function)
        image, components = sampled(upstream)
        if function == "convert" and 2 <= width <= len(components):
            return image, components[:width]
        index = _constant(node, definition, "index") if function == "extract" else None
        channel = component(function, output, len(components), index=index)
        if channel is None:
            raise GraphError(usd.Attribute.GetPath(attr), "unsupported Preview sample", function)
        return image, (components[channel],)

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
) -> dict[str, tuple[object, str, _Sample | None]]:
    sample = _sample(registry, charts, primary, native.spaces)
    config, working = PyOpenColorIO.GetCurrentConfig(), working_space()

    def projected(native_name: str, original: str, target: str, /) -> tuple[object, str, _Sample | None]:
        value, attr = input_value(material, definition, original)
        connected = attr is not None and bool(shade.Output(attr))
        port = shade.Shader.GetInput(material, original)
        color = sdr.ShaderNode.GetShaderInput(definition, original).GetTypeAsSdfType().GetSdfType() in COLORS
        space = color_space(port.GetAttr() if connected else attr) if color and attr is not None else ""
        normal = target == "normal"
        value = None if normal else value
        gain = _constant(material, definition, "emission_luminance") if target == "emissiveColor" else 1.0
        if (target == "emissiveColor" and "Emission Luminance" in native.linked) or not isinstance(gain, float):
            raise GraphError(shade.Shader.GetPath(material), "emission_luminance")
        if gain == 0.0:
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
            if native_name in native.linked:
                raise GraphError(shade.Shader.GetPath(material), original, "native USD omitted linked input")
            return value, space, None
        scale = (gain, gain, gain, gain)
        bias = (0.0, 0.0, 0.0, 0.0)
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
            scale, bias = (2.0 * x, 2.0 * y, 2.0, 1.0), (-x, -y, -1.0, 0.0)
        image, components = sample(attr)
        if normal:
            frame = charts.get(native.normal_chart) if native.normal_chart else primary
            if image.source_space != PyOpenColorIO.ROLE_DATA or "black" in image.wrap or frame != image.chart:
                raise GraphError(usd.Attribute.GetPath(attr), "normal frame or sampling", frame, image.chart)
            image = replace(image, fallback=(0.5, 0.5, 1.0, image.fallback[3]))
        match components:
            case (0, 1, 2) if color or normal:
                channel = "rgb"
            case (index,) if not color and not normal:
                channel = "rgba"[index]
            case _:
                raise GraphError(usd.Attribute.GetPath(attr), "unsupported Preview channels", components)
        return None, "", _Sample(portable(image), channel, scale, bias)

    return {target: row for native_name, (original, target) in _BINDINGS.items() for row in (projected(native_name, original, target),) if row[0] is not None or row[2] is not None}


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
        file.Set(sdf.AssetPath(image.asset))
        if image.source_space:
            file.GetAttr().SetColorSpace(image.source_space)
        for name, vector in (("fallback", image.fallback), ("scale", scale), ("bias", bias)):
            shade.Shader.CreateInput(node, name, TYPES.Float4).Set(gf.Vec4f(*vector))
        if not shade.Shader.CreateInput(node, "st", TYPES.Float2).ConnectToSource(reader(image.chart)):
            raise GraphError(shade.Shader.GetPath(node))
        return node

    for name, (value, space, sample) in values.items():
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


def _charts(stage: object, prim_map: Mapping[object, list[bpy.types.ID]], /, *, renamed: bool) -> dict[object, tuple[set[tuple[str, str]], set[str]]]:
    result: dict[object, tuple[set[tuple[str, str]], set[str]]] = {}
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
                shared, defaults = result.setdefault(material.GetPath(), (aliases.copy(), set()))
                shared.intersection_update(aliases)
                defaults.update(primary)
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
    material_spec = usd.Stage.GetEditTarget(stage).GetLayer().GetPrimAtPath(path)
    applied = material_spec.GetInfo("apiSchemas")
    applied.prependedItems = [name for name in applied.prependedItems if name != schema.__name__]
    material_spec.SetInfo("apiSchemas", applied)
    for child in sorted(retired - kept, key=lambda entry: len(str(entry)), reverse=True):
        if not usd.Stage.GetPrimAtPath(stage, child).GetChildren():
            usd.Stage.RemovePrim(stage, child)


def _appearance(shader: object, native: _Source, /) -> tuple[str, ...]:
    """Tag textures in the full material, including inputs with no Preview counterpart."""
    root = shade.Shader.GetPrim(shader).GetParent()
    for node in usd.PrimRange(root):
        port = shade.Shader(node).GetInput("file") if node.IsA(shade.Shader) else None
        attr = source(port) if port else None
        asset = usd.Attribute.Get(attr) if attr is not None else None
        if isinstance(asset, sdf.AssetPath) and (space := native.spaces.get(PurePosixPath(asset.path))) is not None:
            usd.Attribute.SetColorSpace(attr, space)
    represented = {name for name, _ in _BINDINGS.values()} | {"emission_luminance"}
    return tuple(
        sorted(port.GetBaseName() for port in shade.Shader.GetInputs(shader) if port.GetBaseName() not in represented and (port.HasConnectedSource() or port.GetAttr().HasAuthoredValueOpinion()))
    )


def _relocated(stage: object, destination: Path) -> None:
    """Anchor external references to the published layer, leaving exported siblings relative."""
    layer = usd.Stage.GetRootLayer(stage)
    directory = Path(layer.realPath).parent

    def relocated(asset: str) -> str:
        path = Path(asset)
        if path.is_absolute() and path.is_relative_to(directory):
            return (destination.parent / path.relative_to(directory)).as_posix()
        if asset.startswith("../"):
            return Path(os.path.relpath(directory / path, destination.parent)).as_posix()
        return asset

    import_module("pxr.UsdUtils").ModifyAssetPaths(layer, relocated)


def export_hook(*, renamed_uv: bool, retain_materialx: bool, universal: bool, destination: Path, report: Callable[[Outcome[None]], None], engine: str = "CYCLES") -> type[bpy.types.USDHook]:
    """Complete the material's native and universal render contexts before publication."""
    registry = sdr.Registry()
    preview = registry.GetShaderNodeByIdentifier("UsdPreviewSurface")
    authored: dict[object, _Source] = {}

    def remember(context: _MaterialExportContext, material: bpy.types.Material, target: object, /) -> bool:
        native = _material_source(context, material, engine)
        if native is not None:
            authored[shade.Material.GetPath(target)] = native
        return native is not None

    def project(context: _SceneExportContext, /) -> None:
        stage = context.get_stage()
        bindings = _charts(stage, context.get_prim_map(), renamed=renamed_uv) if universal else {}
        portable = _portable(stage, PyOpenColorIO.GetCurrentConfig())

        def resolved(material: object, native: _Source) -> None:
            path = shade.Material.GetPath(material)
            original, _, _ = shade.Material.ComputeSurfaceSource(material, CONTEXT)
            terminal, _, _ = shade.Material.ComputeSurfaceSource(material)
            schema = registry.GetShaderNodeByIdentifierAndType(original.GetIdAttr().Get(), CONTEXT) if original and original != terminal else None
            if not native.shared_terminal or not schema or schema.GetFunction() != SURFACE:
                raise GraphError(path, engine, "active OpenPBR surface omitted by native USD")
            omitted = _appearance(original, native)
            if not universal:
                return
            common, active = bindings.get(path, (set(), set()))
            primary = next(iter(active)) if len(active) == 1 else ""
            values = _plan(registry, original, schema, dict(common), primary, native, portable)
            fallback = _shader(material, "PreviewSurface", "UsdPreviewSurface")
            _publish(material, preview, fallback, values)
            output = shade.Shader.CreateOutput(fallback, shade.Tokens.surface, TYPES.Token)
            if not shade.Material.CreateSurfaceOutput(material).ConnectToSource(output):
                raise GraphError(path)
            if terminal and terminal.GetPath().GetParentPath() == path and terminal.GetIdAttr().Get() == "UsdPreviewSurface":
                usd.Stage.RemovePrim(stage, terminal.GetPath())
            if omitted:
                shade.Material.GetPrim(material).SetCustomDataByKey("previewUnsupportedInputs", ", ".join(omitted))

        for prim in tuple(prim for prim in usd.Stage.Traverse(stage) if prim.IsA(shade.Material) and not prim.IsInstanceProxy()):
            material = shade.Material(prim)
            if (native := authored.get(prim.GetPath())) is not None:
                resolved(material, native)
            if not retain_materialx and material.ComputeSurfaceSource()[0]:
                _strip_materialx(stage, material)
        if destination.suffix.lower() != ".usdz":
            _relocated(stage, destination)

    def on_export(context: _SceneExportContext, /) -> bool:
        outcome = attempt(usd.Stage.GetRootLayer(context.get_stage()).identifier, project, context)
        report(outcome)
        return outcome.is_ok()

    name = "OpenPBRPreviewFallback"
    return type(name, (bpy.types.USDHook,), {"bl_idname": name, "bl_label": "OpenPBR Preview", "on_export": staticmethod(on_export), "on_material_export": staticmethod(remember)})


__all__ = ["export_hook"]
