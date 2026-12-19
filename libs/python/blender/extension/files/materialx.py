"""Editable Blender surfaces from the OpenPBR render context of USD materials."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from functools import cache, partial
from importlib import import_module
from itertools import chain, count
from math import pi
from pathlib import Path
from types import ModuleType
from typing import Final, Protocol, TYPE_CHECKING

import bpy
from expression import Error, Ok, option, Some
from expression.collections import seq
from msgspec import Struct
from msgspec.structs import replace
import PyOpenColorIO

from rasm.imaging.color.processors import space_processor
from rasm.records.faults import Fault, Outcome, Reason

from ..data.ids.images import Tag
from ..data.ids.ownership import kept_block, retained
from ..data.lifecycle.identity import Identity
from ..data.rna.paths import rna_definition
from ..errors import attempt
from ..nodes.content import Content
from ..nodes.images import Loaded
from ..nodes.layout import arrange_tree
from ..nodes.terms import Expr, math, rgba, Scalar, Term, typed_mix, vector, xyz
from ..nodes.trees import tree_of
from ..scene.materials import bsdf, image_texture, surface, tangent_normal, uv_frame

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class _MaterialImportContext(Protocol):
    def import_texture(self, asset_path: str, /) -> tuple[str, bool]: ...


class _SceneExportContext(Protocol):
    def get_stage(self, /) -> object: ...
    def get_prim_map(self, /) -> Mapping[object, list[bpy.types.ID]]: ...


class _GraphError(ValueError):
    """An unsupported MaterialX operation, operand, or USD connection."""


class _PreviewFieldError(ValueError):
    """A MaterialX field outside the universal preview projection."""


# --- [CONSTANTS] ------------------------------------------------------------------------

_SURFACE: Final = "open_pbr_surface"
_CONTEXT: Final = "mtlx"
_ADDRESS: Final = {"periodic": "REPEAT", "clamp": "EXTEND", "constant": "CLIP", "mirror": "MIRROR"}
_FILTER: Final = {"closest": "Closest", "linear": "Linear", "cubic": "Cubic"}
_IMAGE_INPUTS: Final = ("file", "texcoord", "uaddressmode", "vaddressmode", "filtertype")
_MATH: Final[dict[str, "rna_enums.NodeMathItems"]] = {
    **{mode.lower(): mode for mode in ("ADD", "SUBTRACT", "MULTIPLY", "DIVIDE", "POWER", "FLOOR", "CEIL", "SQRT", "SIGN")},
    "absval": "ABSOLUTE",
    "min": "MINIMUM",
    "max": "MAXIMUM",
    "sin": "SINE",
    "cos": "COSINE",
    "tan": "TANGENT",
    "atan2": "ARCTAN2",
}
_VECTOR: Final[dict[str, "rna_enums.NodeVecMathItems"]] = {
    **{mode.lower(): mode for mode in ("ADD", "SUBTRACT", "MULTIPLY", "DIVIDE", "NORMALIZE", "DISTANCE")},
    "absval": "ABSOLUTE",
    "dotproduct": "DOT_PRODUCT",
    "crossproduct": "CROSS_PRODUCT",
    "magnitude": "LENGTH",
    "min": "MINIMUM",
    "max": "MAXIMUM",
}

# --- [OPERATIONS] -----------------------------------------------------------------------


def _source(shade: ModuleType, usd: ModuleType, attr: object, /, *, seen: frozenset[object] = frozenset()) -> object | None:
    if not attr:
        return None
    path: object = usd.Attribute.GetPath(attr)
    sources, invalid = shade.ConnectableAPI.GetConnectedSources(attr)
    match sources:
        case [] if not invalid and not usd.Attribute.GetNumTimeSamples(attr):
            if usd.Attribute.HasAuthoredValueOpinion(attr):
                if usd.Attribute.Get(attr) is None:
                    raise _GraphError(path)
                return attr
            return None
        case [source] if not invalid and path not in seen:
            output = source.sourceType == shade.AttributeType.Output
            peer = (source.source.GetOutput if output else source.source.GetInput)(source.sourceName)
            if peer and peer.GetTypeName() == usd.Attribute.GetTypeName(attr):
                if source.source.IsContainer():
                    return _source(shade, usd, peer.GetAttr(), seen=seen | {path})
                if output:
                    produced: object = peer.GetAttr()
                    return produced
        case _:
            pass
    raise _GraphError(path)


def _component(operation: str, name: str, width: int, /, *, index: Term = None) -> int | None:
    match operation, name:
        case "extract", _ if isinstance(index, int) and 0 <= index < width:
            return index
        case "separate2" | "separate3" | "separate4", "outr" | "outg" | "outb" | "outa" | "outx" | "outy" | "outz" | "outw":
            position = "rgbaxyzw".index(name[-1]) % 4
            return position if position < width else None
        case _:
            return None


def _channel(term: Term, index: int, /) -> Scalar:
    match term:
        case tuple() if isinstance(component := term[index], float):
            return component
        case Expr(kind=bpy.types.ShaderNodeTexImage) if index == 3:
            return term.at("Alpha")
        case Expr(socket_type=bpy.types.NodeSocketColor) if index < 3:
            return term[("Red", "Green", "Blue")[index]]
        case Expr(socket_type=bpy.types.NodeSocketVector) if index < 3:
            return term[("X", "Y", "Z")[index]]
        case _:
            raise _GraphError(term, index)


def _convert(term: Term, source: int, target: int, /) -> Term:
    match source, target, term:
        case 1, 1, bool() | int() | float():
            return float(term)
        case 2, 3, _:
            return term
        case 4, 3, Expr():
            return term
        case 4, 3, (x, y, z, _) if isinstance(x, float) and isinstance(y, float) and isinstance(z, float):
            return (x, y, z)
        case 3 | 4, 2, _:
            return xyz(_channel(term, 0), _channel(term, 1))
        case _, _, _ if source == target:
            return term
        case _:
            raise _GraphError(source, target)


def _normal_map(encoded: Term, scale: Term, scale_width: int, /) -> Expr:
    @cache
    def frames(node: Expr, /) -> frozenset[str]:
        match node:
            case Expr(kind=bpy.types.ShaderNodeUVMap, members={"uv_map": name}) if isinstance(name, str):
                return frozenset((name,))
            case _:
                return frozenset().union(*(frames(value) for _, value in node.inputs if isinstance(value, Expr)))

    names = frames(encoded) if isinstance(encoded, Expr) else frozenset()
    if len(names) > 1:
        raise _GraphError("normal map UV layers", tuple(sorted(names)))
    uv_map = next(iter(names), "")
    flat = (0.5, 0.5, 1.0)
    gains = (_channel(scale, 0), _channel(scale, 1)) if scale_width == 2 else (scale, scale)
    match encoded, gains:
        case (0.0, 0.0, 0.0), _:
            color = (*flat, 1.0)
        case (_, _, _), (1.0, 1.0):
            color = _field("RGBA", encoded)
        case _, ((Expr() | float()) as x, (Expr() | float()) as y):
            gain = xyz(x, y, 1.0)
            factor = vector("SCALE", gain, math("GREATER_THAN", vector("DOT_PRODUCT", encoded, encoded), 0.0)) if isinstance(encoded, Expr) else gain
            color = Expr.of(
                bpy.types.ShaderNodeMix, factor, flat, encoded, socket_type=bpy.types.NodeSocketVector, members={"data_type": "VECTOR", "factor_mode": "NON_UNIFORM", "clamp_factor": False}
            )
        case _:
            raise _GraphError(scale)
    return tangent_normal(color, uv_map=uv_map)


def _field(socket_type: str, value: Term, /) -> Term:
    match socket_type, value:
        case "RGBA", (float(x), float(y), float(z)):
            return (x, y, z, 1.0)
        case "VECTOR", (float(x), float(y), float(z)):
            return xyz(x, y, z)
        case _:
            return value


def _operation(operation: str, output: str, width: int, widths: tuple[int, ...], values: tuple[Term, ...], /, *, color: bool) -> Term:
    match operation, width, values:
        case "constant", _, (value,):
            return value
        case "convert", _, (value,):
            return _convert(value, widths[0], width)
        case "extract" | "separate2" | "separate3" | "separate4", 1, (term, *index) if (component := _component(operation, output, widths[0], index=next(iter(index), None))) is not None:
            return _channel(term, component)
        case "combine2", 2, ((Expr() | float()) as x, (Expr() | float()) as y):
            return xyz(x, y)
        case "combine3", 3, ((Expr() | float()) as x, (Expr() | float()) as y, (Expr() | float()) as z):
            return rgba(x, y, z) if color else xyz(x, y, z)
        case "texcoord", 2, (0,):
            return uv_frame("")[0]
        case "geompropvalue", 2, (name, (0.0, 0.0, 0.0)) if isinstance(name, str):
            return uv_frame(name)[0]
        case "normal", 3, ("world",):
            return Expr.of(bpy.types.ShaderNodeNewGeometry, socket="Normal", socket_type=bpy.types.NodeSocketVector)
        case "tangent", 3, ("world", 0):
            return uv_frame("")[1]
        case "normalmap", 3, (encoded, scale, None, None, None) if widths[1] in {1, 2}:
            return _normal_map(encoded, scale, widths[1])
        case "rotate3d", 3, (direction, angle, axis):
            radians = math("MULTIPLY", angle, -pi / 180.0)
            return Expr(
                kind=bpy.types.ShaderNodeVectorRotate,
                inputs=(("Vector", direction), ("Axis", axis), ("Angle", radians)),
                members={"rotation_type": "AXIS_ANGLE"},
                socket=0,
                socket_type=bpy.types.NodeSocketVector,
            )
        case "transformnormal" | "transformvector" | "transformpoint", 3, (term, source, target) if isinstance(source, str) and isinstance(target, str) and {source, target} <= {"world", "object"}:
            return Expr.of(
                bpy.types.ShaderNodeVectorTransform,
                term,
                socket_type=bpy.types.NodeSocketVector,
                members={"vector_type": operation.removeprefix("transform").upper(), "convert_from": source.upper(), "convert_to": target.upper()},
            )
        case "clamp", 1, (value, low, high):
            return Expr.of(bpy.types.ShaderNodeClamp, value, low, high)
        case "ifgreater" | "ifgreatereq", 1 | 2 | 3, (left, right, yes, no):
            weight = math("GREATER_THAN", left, right) if operation == "ifgreater" else math("SUBTRACT", 1.0, math("LESS_THAN", left, right))
            shape = bpy.types.NodeSocketColor if color else bpy.types.NodeSocketFloat if width == 1 else bpy.types.NodeSocketVector
            return weight if (yes, no) == (1.0, 0.0) else typed_mix(shape, weight, no, yes, blend="MIX")
        case _, 1, _ if operation in _MATH and all(size == 1 for size in widths):
            return math(_MATH[operation], *values)
        case _, 2, (left, right) if operation in _VECTOR and widths == (2, 1) and isinstance(right, (Expr, float)):
            return vector(_VECTOR[operation], left, (right, right, 0.0) if isinstance(right, float) else xyz(right, right))
        case _, 1 | 2 | 3, _ if operation in _VECTOR and any(size in {2, 3} for size in widths):
            return vector(_VECTOR[operation], *values)
        case _:
            raise _GraphError(operation, width, widths)


def _textures(node: Expr, load: Callable[[str], tuple[str, bool]], /) -> Expr:
    imported = cache(load)

    def local(content: Content, /) -> Content:
        match content:
            case Loaded(path=path):
                filename, temporary = imported(str(path))
                return replace(content, path=filename, packed=temporary)
            case _:
                return content

    @cache
    def resolved(expr: Expr, /) -> Expr:
        return replace(expr, content=expr.content.map(local), inputs=tuple((address, resolved(value) if isinstance(value, Expr) else value) for address, value in expr.inputs))

    return resolved(node)


def _space(usd: ModuleType, file: object, /, *, explicit: str = "") -> str:
    layer = usd.Attribute.GetPrim(file).GetStage().GetRootLayer()
    authored = next((spec.layer for spec in usd.Attribute.GetPropertyStack(file) if spec.HasDefaultValue()), layer)
    space = explicit or usd.ColorSpaceAPI.ComputeColorSpaceName(file, None) or authored.customLayerData.get("colorSpace", "")
    match space:
        case "raw" | "RAW" | "data":
            return PyOpenColorIO.ROLE_DATA
        case "auto" | "NONE":
            return ""
        case str():
            return space
        case _:
            return ""


def _graph(material: object, path: object, sockets: Mapping[str, tuple[str, str]], config: PyOpenColorIO.Config, /, *, copy_textures: bool) -> Term:
    ar = import_module("pxr.Ar")
    usd = import_module("pxr.Usd")
    shade = import_module("pxr.UsdShade")
    sdf = import_module("pxr.Sdf")
    gf = import_module("pxr.Gf")
    registry = import_module("pxr.Sdr").Registry()
    stage = shade.Material(material).GetPrim().GetStage()
    layer = stage.GetRootLayer()
    types = sdf.ValueTypeNames
    colors = {types.Color3f, types.Color4f}
    widths = {types.Float2: 2, types.Float3: 3, types.Float4: 4, types.Color3f: 3, types.Color4f: 4}
    numeric = widths.keys() | {types.Float, types.Int, types.Bool}

    @cache
    def processor(space: str, /) -> PyOpenColorIO.CPUProcessor:
        match space_processor(config, space, PyOpenColorIO.ROLE_SCENE_LINEAR):
            case Ok(cpu):
                return cpu
            case Error(faults):
                raise _GraphError(faults)

    def literal(value: object, space: str = "", /) -> Term:
        match value:
            case None | bool() | int() | float() | str():
                return value
            case gf.Vec2f():
                return (float(value[0]), float(value[1]), 0.0)
            case gf.Vec3f() | gf.Vec4f() if space and space != PyOpenColorIO.ROLE_DATA:
                components = list(map(float, value))
                return (*processor(space).applyRGB(components[:3]), *components[3:])
            case gf.Vec3f() | gf.Vec4f():
                return tuple(map(float, value))
            case _:
                raise _GraphError(value)

    @cache
    def term(property_path: object, /) -> Term:
        attr = stage.GetAttributeAtPath(property_path)
        output = shade.Output(attr)
        if not output:
            return literal(attr.Get(), _space(usd, attr) if attr.GetTypeName() in colors else "")

        shader = shade.Shader(attr.GetPrim())
        schema = registry.GetShaderNodeByIdentifierAndType(shader.GetIdAttr().Get(), _CONTEXT)
        output_name = output.GetBaseName()
        if schema and property_path == path and output_name == shade.Tokens.surface:
            (output_name,) = schema.GetShaderOutputNames()
        definition = schema.GetShaderOutput(output_name) if schema else None
        if definition is None or definition.GetTypeAsSdfType().GetSdfType() != attr.GetTypeName():
            raise _GraphError(property_path)

        operation = schema.GetFunction()
        inputs = {name: schema.GetShaderInput(name) for name in schema.GetShaderInputNames()}
        authored = {port.GetBaseName(): port for port in shader.GetInputs()}
        kind = attr.GetTypeName()
        size = widths.get(kind, 1)
        extra = authored.keys() - inputs.keys() - ({"sourceColorSpace"} if operation == "image" else set())
        if extra:
            raise _GraphError(property_path, extra)

        def value_of(name: str, /) -> object | None:
            port = authored.get(name)
            if port and port.GetTypeName() != inputs[name].GetTypeAsSdfType().GetSdfType():
                raise _GraphError(property_path, name)
            return _source(shade, usd, port.GetAttr()) if port else None

        def read(name: str, /) -> Term:
            value = value_of(name)
            return term(usd.Attribute.GetPath(value)) if value is not None else literal(inputs[name].GetDefaultValue())

        match operation:
            case "image":
                if kind not in widths.keys() | {types.Float} or any(read(name) != literal(inputs[name].GetDefaultValue()) for name in authored.keys() & (inputs.keys() - set(_IMAGE_INPUTS))):
                    raise _GraphError(property_path)
                file = value_of("file")
                asset: object = usd.Attribute.Get(file) if file is not None and not shade.Output(file) else None
                u, v, sample = map(read, _IMAGE_INPUTS[2:])
                if file is None or not isinstance(asset, sdf.AssetPath) or not asset.path or not isinstance(u, str) or u != v or not isinstance(sample, str):
                    raise _GraphError(property_path, asset)
                origin = next((spec.layer for spec in usd.Attribute.GetPropertyStack(file) if spec.HasDefaultValue()), layer)
                resolved = asset.resolvedPath or (shade.UdimUtils.ResolveUdimPath(asset.path, origin) if shade.UdimUtils.IsUdimIdentifier(asset.path) else "")
                if not resolved or (not copy_textures and ar.IsPackageRelativePath(resolved)):
                    raise _GraphError(property_path, asset)
                declared_space = authored.get("sourceColorSpace")
                source = _source(shade, usd, declared_space.GetAttr()) if declared_space else None
                encoding = usd.Attribute.Get(source) if source is not None else ""
                if not isinstance(encoding, str):
                    raise _GraphError(source)
                space = _space(usd, file, explicit=encoding) if kind in colors else PyOpenColorIO.ROLE_DATA
                coords = read("texcoord")
                tag = Tag(space=option.of_optional(space or None), alpha=option.of_optional(None if kind in colors else "CHANNEL_PACKED"))
                image = image_texture(Loaded(path=resolved, tag=tag), uv_frame("")[0] if coords is None else coords, members={"extension": _ADDRESS[u], "interpolation": _FILTER[sample]})
                return _channel(image, 0) if size == 1 else _convert(image, 4, size)
            case _ if operation == _SURFACE:
                return bsdf(
                    {address: _field(socket_type, value) for name in inputs for address, socket_type in (sockets[name],) if (value := read(name)) is not None}, kind=bpy.types.ShaderNodeBsdfOpenPBR
                )
            case _:
                operand_types = tuple(prop.GetTypeAsSdfType().GetSdfType() for prop in inputs.values())
                if operation == "convert" and ((kind not in widths and kind != types.Float) or any(declared not in numeric for declared in operand_types)):
                    raise _GraphError(property_path)
                return _operation(operation, output_name, size, tuple(widths.get(declared, 1) for declared in operand_types), tuple(map(read, inputs)), color=kind in colors)

    return term(path)


def _planner(*, copy_textures: bool) -> Callable[[object], Outcome[Expr]]:
    bpy.utils.expose_bundled_modules()
    shade = import_module("pxr.UsdShade")
    registry = import_module("pxr.Sdr").Registry()
    config = PyOpenColorIO.GetCurrentConfig()
    shader_kind = bpy.types.ShaderNodeBsdfOpenPBR
    with bpy.data.temp_data() as data:
        node = data.node_groups.new(shader_kind.__name__, rna_definition(bpy.types.ShaderNodeTree).identifier).nodes.new(rna_definition(shader_kind).identifier)
        sockets = {socket.identifier.lower().replace(" ", "_"): (socket.identifier, socket.type) for socket in node.inputs}

    @cache
    def planned(prim: object, /) -> Outcome[Expr]:
        material = shade.Material(prim)
        output = material.GetSurfaceOutput(_CONTEXT)
        sources = output.GetValueProducingAttributes(shaderOutputsOnly=True) if output else ()
        match tuple(sources):
            case (attr,) if (schema := registry.GetShaderNodeByIdentifierAndType(shade.Shader(attr.GetPrim()).GetIdAttr().Get(), _CONTEXT)) and schema.GetFunction() == _SURFACE:
                try:
                    result = _graph(material, attr.GetPath(), sockets, config, copy_textures=copy_textures)
                    if isinstance(result, Expr):
                        return Ok(result)
                except (_GraphError, RecursionError, KeyError) as cause:
                    return Error(Fault.of(Reason.OUTSIDE, attr.GetPath(), cause, member="editable OpenPBR graph"))
        return Error(Fault.of(Reason.ABSENT, material.GetPath(), member="MaterialX OpenPBR terminal"))

    return planned


def _installed(material: bpy.types.Material, node: Expr, identity: Identity, /, *, localize: Callable[[str], tuple[str, bool]] | None = None) -> Outcome[bpy.types.Material]:
    def install(tree: bpy.types.ShaderNodeTree, /) -> Outcome[bpy.types.Material]:
        before = frozenset(tree.nodes)
        if any(isinstance(held, bpy.types.ShaderNodeOutputMaterial) and held.inputs is not None and any(socket.is_linked for socket in held.inputs) for held in before):
            return Error(Fault.of(Reason.OUTSIDE, material, "a connected material output", member="an unbound material output"))
        with ExitStack() as changes:
            changes.callback(lambda: seq.iter(tree.nodes.remove)(tuple(held for held in tree.nodes if held not in before)))
            planned = Ok(node) if localize is None else attempt(material, _textures, node, localize)
            return retained(
                planned.bind(lambda localized: surface(material, localized, identity, scope=Some(changes))).bind(
                    lambda built: arrange_tree(tree, identity).map(lambda _: built) if not before else Ok(built)
                ),
                changes,
            )

    return tree_of(material).bind(install)


def imported(path: Path, identity: Identity, /, *, material_path: str | None = None) -> Outcome[bpy.types.Material]:
    """Installs a selected standalone MaterialX material, using its original file and registered search paths."""

    def selected() -> tuple[tuple[str, str, Outcome[Expr]], ...]:
        planner = _planner(copy_textures=False)
        usd, shade = map(import_module, ("pxr.Usd", "pxr.UsdShade"))
        stage = usd.Stage.Open(str(path))
        return tuple(
            (address, str(prim.GetName()), planner(prim)) for prim in stage.Traverse() if shade.Material(prim) and ((address := str(prim.GetPath())) == material_path or material_path is None)
        )

    def install(rows: tuple[tuple[str, str, Outcome[Expr]], ...], /) -> Outcome[bpy.types.Material]:
        def created(name: str, node: Expr, /) -> Outcome[bpy.types.Material]:
            return kept_block(attempt(path, bpy.data.materials.new, name), lambda held: tree_of(held).map(lambda tree: tree.nodes.clear()).bind(lambda _: _installed(held, node, identity)))

        match rows:
            case ((_, name, graph),):
                return graph.bind(lambda node: created(name, node))
            case _:
                return Error(Fault.of(Reason.OUTSIDE, path, tuple(address for address, _, _ in rows), member=material_path or "one MaterialX material"))

    return attempt(path, selected).bind(install)


def import_hook(identity: Identity, /, *, copy_textures: bool) -> type[bpy.types.USDHook]:
    """Builds a USD hook for editable OpenPBR materials."""
    planned = _planner(copy_textures=copy_textures)

    def poll(_context: _MaterialImportContext, source: object, /) -> bool:
        return planned(source).is_ok()

    def install(context: _MaterialImportContext, material: bpy.types.Material, source: object, /) -> bool:
        result = planned(source).bind(lambda node: _installed(material, node, identity, localize=context.import_texture if copy_textures else None))
        return identity.telemetry.settled(result).is_some()

    name = identity.name(bpy.types.USDHook, "open_pbr")
    return type(name, (bpy.types.USDHook,), {"bl_idname": name, "bl_label": "OpenPBR Surface", "material_import_poll": staticmethod(poll), "on_material_import": staticmethod(install)})


class _Texture(Struct, frozen=True):
    asset: object
    chart: str
    space: str
    wrap: tuple[str, str]


def export_hook(*, renamed_uv: bool | None = None, report: Callable[[Outcome[bool]], None] | None = None) -> type[bpy.types.USDHook]:
    """Adds a universal preview to materials that have an OpenPBR surface and no universal connection."""
    bpy.utils.expose_bundled_modules()
    sdf, gf, usd, geom, shade, sdr = map(import_module, ("pxr.Sdf", "pxr.Gf", "pxr.Usd", "pxr.UsdGeom", "pxr.UsdShade", "pxr.Sdr"))
    registry = sdr.Registry()
    preview_definition = registry.GetShaderNodeByIdentifier("UsdPreviewSurface")
    types = sdf.ValueTypeNames
    colors = {types.Color3f, types.Color4f}
    widths = {types.Float: 1, types.Float2: 2, types.Float3: 3, types.Float4: 4, types.Color3f: 3, types.Color4f: 4}
    bindings = {
        "base_color": "diffuseColor",
        "base_metalness": "metallic",
        "specular_roughness": "roughness",
        "specular_ior": "ior",
        "geometry_opacity": "opacity",
        "coat_weight": "clearcoat",
        "coat_roughness": "clearcoatRoughness",
    }
    wrap = {"periodic": "repeat", "clamp": "clamp", "mirror": "mirror", "constant": "black"}
    spaces = {"": "auto", "srgb_texture": "sRGB", "sRGB": "sRGB", PyOpenColorIO.ROLE_DATA: "raw", "lin_rec709": "raw", "lin_rec709_scene": "raw"}

    def preview(context: _SceneExportContext, /) -> bool:
        stage = context.get_stage()
        prim_map = context.get_prim_map()
        materials = []
        charts: dict[object, list[set[str]]] = {}
        defaults: dict[object, set[str]] = {}
        for prim in usd.PrimRange.Stage(stage, usd.TraverseInstanceProxies()):
            if prim.IsA(shade.Material) and not prim.IsInstanceProxy():
                materials.append(prim)
            if not prim.IsA(geom.Mesh):
                continue
            names = {str(var.GetPrimvarName()) for var in geom.PrimvarsAPI(prim).FindPrimvarsWithInheritance() if var.GetTypeName() == types.TexCoord2fArray}
            mapped = prim_map.get(prim.GetPath(), ())
            names_of_active = {
                uv.name for item in mapped if isinstance(mesh := item.data if isinstance(item, bpy.types.Object) else item, bpy.types.Mesh) if (uv := mesh.uv_layers.active_render) is not None
            }
            primary = {"st"} if "st" in names and (renamed_uv is True or (renamed_uv is None and names_of_active.isdisjoint(names))) else names_of_active or (names if len(names) == 1 else {""})
            subsets = shade.MaterialBindingAPI(prim).GetMaterialBindSubsets()
            for bound in (prim, *(subset.GetPrim() for subset in subsets)):
                material = shade.MaterialBindingAPI(bound).ComputeBoundMaterial()[0]
                if material:
                    address = material.GetPath()
                    charts.setdefault(address, []).append(names)
                    defaults.setdefault(address, set()).update(primary)

        def author(prim: object, /) -> bool:
            material = shade.Material(prim)
            stage = material.GetPrim().GetStage()
            universal = material.GetSurfaceOutput()
            if universal and universal.GetAttr().GetConnections():
                return False
            source, _, _ = material.ComputeSurfaceSource([_CONTEXT])
            definition = registry.GetShaderNodeByIdentifierAndType(source.GetIdAttr().Get(), _CONTEXT) if source else None
            if not definition or definition.GetFunction() != _SURFACE:
                return False
            address = material.GetPath()
            common = set.intersection(*charts[address]) if address in charts else set()
            active = defaults.get(address, set())
            primary = next(iter(active)) if len(active) == 1 else ""

            def input_from(shader: object, name: str, /) -> object | None:
                port = shade.Shader.GetInput(shader, name)
                return _source(shade, usd, port.GetAttr()) if port else None

            def field(shader: object, schema: object, name: str, /) -> tuple[object, object | None]:
                attr = input_from(shader, name)
                if attr is not None and shade.Output(attr):
                    return None, attr
                return (usd.Attribute.Get(attr) if attr is not None else sdr.ShaderNode.GetShaderInput(schema, name).GetDefaultValue()), attr

            @cache
            def operation(attr: object, /) -> tuple[object, object, str]:
                shader = shade.Shader(usd.Attribute.GetPrim(attr))
                schema = registry.GetShaderNodeByIdentifierAndType(shader.GetIdAttr().Get(), _CONTEXT)
                if not schema:
                    raise _PreviewFieldError(attr)
                output = shade.Output(attr).GetBaseName()
                definition = schema.GetShaderOutput(output)
                if not definition or definition.GetTypeAsSdfType().GetSdfType() != usd.Attribute.GetTypeName(attr):
                    raise _GraphError(attr)
                return shader, schema, schema.GetFunction()

            def constant(shader: object, schema: object, name: str, /) -> object:
                value, attr = field(shader, schema, name)
                if attr is not None and value is None:
                    raise _PreviewFieldError(attr)
                return value

            @cache
            def sample(attr: object, /) -> tuple[_Texture, tuple[int, ...]]:
                node, schema, function = operation(attr)
                kind = usd.Attribute.GetTypeName(attr)
                if function == "image" and kind in widths:
                    if (
                        any(
                            constant(node, schema, name) != sdr.ShaderNode.GetShaderInput(schema, name).GetDefaultValue()
                            for name in sdr.ShaderNode.GetShaderInputNames(schema)
                            if name not in _IMAGE_INPUTS
                        )
                        or constant(node, schema, "filtertype") != "linear"
                    ):
                        raise _PreviewFieldError(attr)
                    chart = primary
                    if coordinates := input_from(node, "texcoord"):
                        uv, uv_schema, uv_kind = operation(coordinates)
                        match uv_kind:
                            case "geompropvalue":
                                chart = constant(uv, uv_schema, "geomprop")
                            case "texcoord" if constant(uv, uv_schema, "index") == 0:
                                pass
                            case _:
                                raise _PreviewFieldError(coordinates)
                    file = input_from(node, "file")
                    asset = usd.Attribute.Get(file) if file is not None else None
                    encoding = input_from(node, "sourceColorSpace")
                    if not isinstance(asset, sdf.AssetPath) or not asset.path or not isinstance(chart, str) or chart not in common:
                        raise _PreviewFieldError(attr)
                    layer = stage.GetRootLayer()
                    origin = next((spec.layer for spec in usd.Attribute.GetPropertyStack(file) if spec.HasDefaultValue()), layer)
                    if origin != stage.GetEditTarget().GetLayer():
                        asset = sdf.AssetPath(sdf.ComputeAssetPathRelativeToLayer(origin, asset.path))
                    space = _space(usd, file, explicit=usd.Attribute.Get(encoding) if encoding is not None else "") if kind in colors else PyOpenColorIO.ROLE_DATA
                    u, v = (constant(node, schema, name) for name in _IMAGE_INPUTS[2:4])
                    if (color_space := spaces.get(space)) is None or not isinstance(u, str) or not isinstance(v, str) or u not in wrap or v not in wrap:
                        raise _PreviewFieldError(attr)
                    return _Texture(asset, chart, color_space, (wrap[u], wrap[v])), tuple(range(widths[kind]))
                upstream = input_from(node, "in")
                if upstream is None or not shade.Output(upstream):
                    raise _PreviewFieldError(attr)
                texture, components = sample(upstream)
                if function == "convert" and 2 <= widths.get(kind, 0) <= len(components):
                    return texture, components[: widths[kind]]
                index = constant(node, schema, "index") if function == "extract" else None
                component = _component(function, shade.Output(attr).GetBaseName(), len(components), index=index if isinstance(index, int) else None)
                if component is None:
                    raise _PreviewFieldError(attr)
                return texture, (components[component],)

            def define(stem: str, identifier: str, /) -> object:
                path: object = next(child for index in count() for child in (address.AppendChild(f"{stem}_{index}" if index else stem),) if not stage.GetPrimAtPath(child))
                shader = shade.Shader.Define(stage, path)
                shader.CreateIdAttr(identifier)
                return path

            @cache
            def uv_reader(chart: str, /) -> object:
                uv = shade.Shader.Get(stage, define("PreviewUV", "UsdPrimvarReader_float2"))
                uv.CreateInput("varname", types.String).Set(chart)
                output: object = uv.CreateOutput("result", types.Float2)
                return output

            @cache
            def texture_reader(texture: _Texture, gain: tuple[float, float, float], /, *, normal: bool) -> object:
                path = define("PreviewTexture", "UsdUVTexture")
                node = shade.Shader.Get(stage, path)
                for name, value in zip(("sourceColorSpace", "wrapS", "wrapT"), (texture.space, *texture.wrap), strict=True):
                    node.CreateInput(name, types.Token).Set(value)
                node.CreateInput("file", types.Asset).Set(texture.asset)
                if not node.CreateInput("st", types.Float2).ConnectToSource(uv_reader(texture.chart)):
                    raise _GraphError(node.GetPath())
                if normal or gain != (1.0, 1.0, 1.0):
                    node.CreateInput("scale", types.Float4).Set(gf.Vec4f(*(2.0 * value if normal else value for value in gain), 1.0))
                if normal:
                    node.CreateInput("bias", types.Float4).Set(gf.Vec4f(*(-value for value in gain), 0.0))
                    node.CreateInput("fallback", types.Float4).Set(gf.Vec4f(0.5, 0.5, 1.0, 1.0))
                return path

            def connected(name: str, kind: object, attr: object, /, *, gain: tuple[float, float, float] = (1.0, 1.0, 1.0), normal: bool = False) -> None:
                texture, components = sample(attr)
                match kind, components:
                    case _, (0, 1, 2) if kind != types.Float:
                        channel, output_type = "rgb", types.Float3
                    case _, (index,) if kind == types.Float:
                        channel, output_type = "rgba"[index], types.Float
                    case _:
                        raise _PreviewFieldError(attr)
                if normal and (texture.space != "raw" or "black" in texture.wrap):
                    raise _PreviewFieldError(attr)
                reader = shade.Shader.Get(stage, texture_reader(texture, gain, normal=normal))
                if not terminal.CreateInput(name, kind).ConnectToSource(reader.CreateOutput(channel, output_type)):
                    raise _GraphError(terminal.GetPath(), name)

            def projected(original: str, name: str, /, *, gain: float = 1.0) -> None:
                kind = types.Color3f if original in {"base_color", "emission_color"} else types.Float
                value, attr = field(source, definition, original)
                preview_input = preview_definition.GetShaderInput(name)
                if value is None:
                    if attr is None:
                        return
                    connected(name, kind, attr, gain=(gain, gain, gain))
                else:
                    color = kind == types.Color3f
                    space = _space(usd, attr) if color and attr is not None else ""
                    if color and gain != 1.0:
                        if not isinstance(value, gf.Vec3f):
                            raise _GraphError(value)
                        if spaces.get(space) == "sRGB":
                            match space_processor(PyOpenColorIO.GetCurrentConfig(), space, PyOpenColorIO.ROLE_SCENE_LINEAR):
                                case Ok(cpu):
                                    components: list[float] = list(value)
                                    value = gf.Vec3f(*cpu.applyRGB(components))
                                    space = "lin_rec709_scene"
                                case Error(faults):
                                    raise _GraphError(faults)
                        elif spaces.get(space) not in {"auto", "raw"}:
                            raise _PreviewFieldError(space)
                        value *= gain
                    if preview_input and not space and value == preview_input.GetDefaultValue():
                        return
                    target = terminal.CreateInput(name, kind)
                    target.Set(value)
                    if space:
                        target.GetAttr().SetColorSpace(space)
                if name == "opacity" and value != 1.0 and preview_definition.GetShaderInput("opacityMode"):
                    terminal.CreateInput("opacityMode", types.Token).Set("presence")

            def emission() -> None:
                luminance = constant(source, definition, "emission_luminance")
                if isinstance(luminance, float) and luminance > 0.0:
                    projected("emission_color", "emissiveColor", gain=luminance)

            def normal() -> None:
                attr = input_from(source, "geometry_normal")
                if attr is None or not shade.Output(attr):
                    return
                node, schema, function = operation(attr)
                if function != "normalmap" or any(input_from(node, name) is not None for name in ("normal", "tangent", "bitangent")):
                    return
                encoded = input_from(node, "in")
                scale = constant(node, schema, "scale")
                match scale:
                    case float():
                        x = y = scale
                    case gf.Vec2f():
                        x, y = scale
                    case _:
                        return
                if encoded is not None and shade.Output(encoded):
                    connected("normal", types.Normal3f, encoded, gain=(x, y, 1.0), normal=True)

            def available(project: Callable[[], None], /) -> bool:
                try:
                    project()
                except _PreviewFieldError:
                    return False
                return True

            terminal = shade.Shader.Get(stage, define("PreviewSurface", "UsdPreviewSurface"))
            projects = chain((partial(projected, original, name) for original, name in bindings.items()), (emission, normal))
            if any(tuple(map(available, projects))):
                if not material.CreateSurfaceOutput().ConnectToSource(terminal.CreateOutput(shade.Tokens.surface, types.Token)):
                    raise _GraphError(address)
                return True
            return False

        return any(tuple(map(author, materials)))

    def on_export(context: _SceneExportContext, /) -> bool:
        if report is None:
            return preview(context)
        result = attempt(usd.Stage.GetRootLayer(context.get_stage()).identifier, preview, context)
        report(result)
        return isinstance(result, Ok) and result.ok

    name = "OpenPBRPreviewFallback"
    return type(name, (bpy.types.USDHook,), {"bl_idname": name, "bl_label": "OpenPBR Preview", "on_export": staticmethod(on_export)})


__all__ = ["export_hook", "import_hook", "imported"]
