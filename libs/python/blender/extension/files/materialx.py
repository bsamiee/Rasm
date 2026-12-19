"""Editable Blender surfaces from the OpenPBR render context of USD materials."""

from collections import defaultdict
from collections.abc import Callable, Mapping
from contextlib import ExitStack
from functools import cache
from importlib import import_module
from itertools import count
from math import pi
from pathlib import Path
from typing import Final, Protocol, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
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


class _GraphError(ValueError):
    """An unsupported MaterialX operation, operand, or USD connection."""


# --- [CONSTANTS] ------------------------------------------------------------------------

_SURFACE: Final = "open_pbr_surface"
_CONTEXT: Final = "mtlx"
_ADDRESS: Final = {"periodic": "REPEAT", "clamp": "EXTEND", "constant": "CLIP", "mirror": "MIRROR"}
_FILTER: Final = {"closest": "Closest", "linear": "Linear", "cubic": "Cubic"}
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
        case "RGBA" | "VECTOR", (x, y, z) if isinstance(x, float) and isinstance(y, float) and isinstance(z, float):
            return (x, y, z, 1.0) if socket_type == "RGBA" else xyz(x, y, z)
        case _:
            return value


def _operation(operation: str, width: int, widths: tuple[int, ...], values: tuple[Term, ...], /, *, color: bool) -> Term:
    match operation, width, values:
        case "constant", _, (value,):
            return value
        case "convert", _, (value,):
            return _convert(value, widths[0], width)
        case "extract", 1, (term, index) if isinstance(index, int) and 0 <= index < widths[0]:
            return _channel(term, index)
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


def _graph(material: object, path: object, sockets: Mapping[str, tuple[str, str]], config: PyOpenColorIO.Config, /, *, copy_textures: bool) -> Term:
    ar = import_module("pxr.Ar")
    usd = import_module("pxr.Usd")
    shade = import_module("pxr.UsdShade")
    sdf = import_module("pxr.Sdf")
    gf = import_module("pxr.Gf")
    registry = import_module("pxr.Sdr").Registry()
    stage = shade.Material(material).GetPrim().GetStage()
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

    def space_of(property_path: object, /, *, source: str = "") -> str:
        attr = stage.GetAttributeAtPath(property_path)
        explicit = source or usd.ColorSpaceAPI.ComputeColorSpaceName(attr, None)
        layer = next((spec.layer for spec in attr.GetPropertyStack() if spec.HasDefaultValue()), stage.GetRootLayer())
        declared = explicit or layer.customLayerData.get("colorSpace", "")
        match declared:
            case "raw" | "RAW" | "data":
                return PyOpenColorIO.ROLE_DATA
            case "auto" | "NONE":
                return ""
            case str():
                return str(declared)
            case _:
                return ""

    def unvalued(property_path: object, /, *, seen: frozenset[object] = frozenset()) -> bool:
        attr = stage.GetAttributeAtPath(property_path)
        port = shade.Input(attr)
        sources, invalid = port.GetConnectedSources()
        match sources:
            case []:
                return not (invalid or attr.HasAuthoredValueOpinion())
            case [source] if not invalid and attr.GetPath() not in seen and source.sourceType == shade.AttributeType.Input and source.source.IsContainer():
                inherited = source.source.GetInput(source.sourceName)
                return bool(inherited and inherited.GetTypeName() == port.GetTypeName() and unvalued(inherited.GetAttr().GetPath(), seen=seen | {property_path}))
            case _:
                return False

    @cache
    def term(property_path: object, /) -> Term:
        attr = stage.GetAttributeAtPath(property_path)
        output = shade.Output(attr)
        if not output:
            return literal(attr.Get(), space_of(property_path) if attr.GetTypeName() in colors else "")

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

        def produced[T](name: str, resolve: Callable[[object], T], /) -> Option[T]:
            port = authored.get(name)
            match tuple(port.GetValueProducingAttributes()) if port else ():
                case (value,) if value.GetTypeName() == inputs[name].GetTypeAsSdfType().GetSdfType() and not value.GetNumTimeSamples():
                    return Some(resolve(value.GetPath()))
                case () if not port or unvalued(port.GetAttr().GetPath()):
                    return NOTHING
                case _:
                    raise _GraphError(property_path, name)

        def read(name: str, /) -> Term:
            return produced(name, term).default_with(lambda: literal(inputs[name].GetDefaultValue()))

        match operation:
            case "image":
                defaults = ("file", "texcoord", "uaddressmode", "vaddressmode", "filtertype")
                if kind not in widths.keys() | {types.Float} or any(read(name) != literal(inputs[name].GetDefaultValue()) for name in authored.keys() & (inputs.keys() - set(defaults))):
                    raise _GraphError(property_path)
                coordinates = read("texcoord")
                files = authored["file"].GetValueProducingAttributes()
                if len(files) != 1:
                    raise _GraphError(property_path)
                (file,) = files
                asset: object = file.Get()
                u, v, sample = map(read, defaults[2:])
                if (
                    file.GetNumTimeSamples()
                    or file.GetTypeName() != types.Asset
                    or not isinstance(asset, sdf.AssetPath)
                    or not asset.path
                    or not isinstance(u, str)
                    or u != v
                    or not isinstance(sample, str)
                ):
                    raise _GraphError(property_path, asset)
                layer = next((spec.layer for spec in file.GetPropertyStack() if spec.HasDefaultValue()), None)
                resolved = asset.resolvedPath or (shade.UdimUtils.ResolveUdimPath(asset.path, layer) if shade.UdimUtils.IsUdimIdentifier(asset.path) else "")
                if not resolved or (not copy_textures and ar.IsPackageRelativePath(resolved)):
                    raise _GraphError(property_path, asset)
                source = shader.GetInput("sourceColorSpace")
                match tuple(source.GetValueProducingAttributes()) if source else ():
                    case (value,) if isinstance(declared := value.Get(), str) and not value.GetNumTimeSamples():
                        encoding = declared
                    case () if not source or unvalued(source.GetAttr().GetPath()):
                        encoding = ""
                    case _:
                        raise _GraphError(property_path, "sourceColorSpace")
                space = space_of(file.GetPath(), source=encoding) if kind in colors else PyOpenColorIO.ROLE_DATA
                coords = uv_frame("")[0] if coordinates is None else coordinates
                tag = Tag(space=option.of_optional(space or None), alpha=option.of_optional(None if kind in colors else "CHANNEL_PACKED"))
                image = image_texture(Loaded(path=resolved, tag=tag), coords, members={"extension": _ADDRESS[u], "interpolation": _FILTER[sample]})
                return _channel(image, 0) if size == 1 else _convert(image, 4, size)
            case _ if operation == _SURFACE:
                return bsdf(
                    {address: _field(socket_type, value) for name in inputs for address, socket_type in (sockets[name],) if (value := read(name)) is not None}, kind=bpy.types.ShaderNodeBsdfOpenPBR
                )
            case _:
                operand_types = tuple(prop.GetTypeAsSdfType().GetSdfType() for prop in inputs.values())
                if operation == "convert" and ((kind not in widths and kind != types.Float) or any(declared not in numeric for declared in operand_types)):
                    raise _GraphError(property_path)
                return _operation(operation, size, tuple(widths.get(declared, 1) for declared in operand_types), tuple(map(read, inputs)), color=kind in colors)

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


def export_hook(*, renamed_uv: bool) -> type[bpy.types.USDHook]:
    """Adds a universal preview to an exported OpenPBR material if the stage lacks one."""
    bpy.utils.expose_bundled_modules()
    sdf, usd, geom, shade, sdr = map(import_module, ("pxr.Sdf", "pxr.Usd", "pxr.UsdGeom", "pxr.UsdShade", "pxr.Sdr"))
    registry = sdr.Registry()
    types = sdf.ValueTypeNames
    bindings = {
        "base_color": "diffuseColor",
        "base_metalness": "metallic",
        "specular_roughness": "roughness",
        "specular_ior": "ior",
        "geometry_opacity": "opacity",
        "coat_weight": "clearcoat",
        "coat_roughness": "clearcoatRoughness",
    }

    def preview(context: _SceneExportContext, /) -> bool:
        prims = tuple(usd.PrimRange.Stage(context.get_stage()))
        if not prims:
            return False
        stage = prims[0].GetStage()
        charts: defaultdict[object, list[set[str]]] = defaultdict(list)
        for prim in prims:
            if prim.IsA(geom.Mesh):
                names = {str(var.GetPrimvarName()) for var in geom.PrimvarsAPI(prim).FindPrimvarsWithInheritance() if var.GetTypeName() == types.TexCoord2fArray}
                subsets = shade.MaterialBindingAPI(prim).GetMaterialBindSubsets()
                materials = (shade.MaterialBindingAPI(bound).ComputeBoundMaterial()[0] for bound in (prim, *(subset.GetPrim() for subset in subsets)))
                for material in materials:
                    if material:
                        charts[material.GetPath()].append(names)

        def author(material_path: object, /) -> bool:
            material = shade.Material.Get(stage, material_path)
            universal = material.GetSurfaceOutput()
            if universal and universal.HasConnectedSource():
                return False
            source, _, _ = material.ComputeSurfaceSource(_CONTEXT)
            definition = registry.GetShaderNodeByIdentifierAndType(source.GetIdAttr().Get(), _CONTEXT) if source else None
            if not definition or definition.GetFunction() != _SURFACE:
                return False
            uv_sets = charts.get(material_path, [])
            common = set.intersection(*uv_sets) if uv_sets else set()
            primary = "st" if renamed_uv and "st" in common else next(iter(common), "") if len(common) == 1 and all(names == common for names in uv_sets) else ""

            def terminal(shader_path: object, name: str, /) -> tuple[object, ...]:
                socket = shade.Shader.Get(stage, shader_path).GetInput(name)
                values = socket.GetValueProducingAttributes() if socket else ()
                return tuple(value.GetPath() for value in values) if len(values) == 1 else ()

            def sampler(path: object, /, *, color: bool) -> tuple[str, str, str, str, str, str] | None:
                attr = stage.GetAttributeAtPath(path)
                image = shade.Shader(attr.GetPrim())
                ident = image.GetIdAttr().Get()
                match ident:
                    case "ND_convert_color4_color3" if color:
                        channel = "rgb"
                    case "ND_extract_color4" | "ND_extract_color3" if not color:
                        index = image.GetInput("index").Get()
                        channel = "rgba"[index] if isinstance(index, int) and 0 <= index < 4 else ""
                    case _:
                        channel = "rgb" if color else "r"
                if ident in {"ND_convert_color4_color3", "ND_extract_color4", "ND_extract_color3"}:
                    upstream = next(map(stage.GetAttributeAtPath, terminal(image.GetPath(), "in")), None)
                    if not upstream or not shade.Output(upstream):
                        return None
                    image = shade.Shader(upstream.GetPrim())
                    ident = image.GetIdAttr().Get()
                match ident, channel:
                    case ("ND_image_color4", "rgb" | "r" | "g" | "b" | "a") | ("ND_image_color3", "rgb" | "r" | "g" | "b") | ("ND_image_float", "r"):
                        pass
                    case _:
                        return None
                if color != (channel == "rgb"):
                    return None
                coordinates = next(map(stage.GetAttributeAtPath, terminal(image.GetPath(), "texcoord")), None)
                chart = primary
                if coordinates:
                    uv = shade.Shader(coordinates.GetPrim())
                    match uv.GetIdAttr().Get() if uv else None:
                        case "ND_geompropvalue_vector2":
                            chart = uv.GetInput("geomprop").Get()
                        case "ND_texcoord_vector2" if not uv.GetInput("index") or uv.GetInput("index").Get() in {None, 0}:
                            pass
                        case _:
                            return None
                file = next(map(stage.GetAttributeAtPath, terminal(image.GetPath(), "file")), None)
                asset = file.Get() if file else None
                if not chart or chart not in common or not asset or not asset.path:
                    return None
                space = usd.ColorSpaceAPI.ComputeColorSpaceName(file, None)
                wrap = {"periodic": "repeat", "clamp": "clamp", "mirror": "mirror"}
                wrapping = tuple(image.GetInput(f"{axis}addressmode") for axis in "uv")
                colors = dict.fromkeys(("", "auto"), "auto") | dict.fromkeys(("srgb_texture", "sRGB"), "sRGB") | dict.fromkeys(("raw", "data", "lin_rec709", "lin_rec709_scene"), "raw")
                encoding = colors.get(space) if ident != "ND_image_float" else "raw"
                if encoding is None or any(port and port.Get() not in wrap for port in wrapping):
                    return None
                u, v = (wrap[port.Get()] if port else "repeat" for port in wrapping)
                return str(asset.path), str(chart), channel, encoding, u, v

            def define(stem: str, identifier: str, /) -> object:
                base = material.GetPath()
                path: object = next(child for index in count() for child in (base.AppendChild(f"{stem}_{index}" if index else stem),) if not stage.GetPrimAtPath(child))
                shader = shade.Shader.Define(stage, path)
                shader.CreateIdAttr(identifier)
                return path

            @cache
            def uv_reader(chart: str, /) -> object:
                path = define("PreviewUV", "UsdPrimvarReader_float2")
                uv = shade.Shader.Get(stage, path)
                uv.CreateInput("varname", types.String).Set(chart)
                uv.CreateOutput("result", types.Float2)
                return path

            @cache
            def texture_reader(path: str, chart: str, space: str, wrap_s: str, wrap_t: str, /) -> object:
                address = define("PreviewTexture", "UsdUVTexture")
                texture = shade.Shader.Get(stage, address)
                for field, data in (("sourceColorSpace", space), ("wrapS", wrap_s), ("wrapT", wrap_t)):
                    texture.CreateInput(field, types.Token).Set(data)
                texture.CreateInput("file", types.Asset).Set(sdf.AssetPath(path))
                uv = shade.Shader.Get(stage, uv_reader(chart))
                texture.CreateInput("st", types.Float2).ConnectToSource(uv.GetOutput("result"))
                return address

            shader = shade.Shader.Get(stage, define("PreviewSurface", "UsdPreviewSurface"))
            for original, name in bindings.items():
                value = next(map(stage.GetAttributeAtPath, terminal(source.GetPath(), original)), None)
                color = original == "base_color"
                kind = types.Color3f if color else types.Float
                if value and shade.Output(value):
                    if sample := sampler(value.GetPath(), color=color):
                        asset, chart, channel, space, wrap_s, wrap_t = sample
                        texture = shade.Shader.Get(stage, texture_reader(asset, chart, space, wrap_s, wrap_t))
                        shader.CreateInput(name, kind).ConnectToSource(texture.CreateOutput(channel, types.Float3 if color else types.Float))
                elif (constant := value.Get() if value else definition.GetShaderInput(original).GetDefaultValue()) is not None:
                    target = shader.CreateInput(name, kind)
                    target.Set(constant)
                    if color and value and (space := usd.ColorSpaceAPI.ComputeColorSpaceName(value, None)):
                        target.GetAttr().SetColorSpace(space)
            return bool(material.CreateSurfaceOutput().ConnectToSource(shader.CreateOutput(shade.Tokens.surface, types.Token)))

        return any(tuple(author(prim.GetPath()) for prim in prims if prim.IsA(shade.Material)))

    name = "OpenPBRPreviewFallback"
    return type(name, (bpy.types.USDHook,), {"bl_idname": name, "bl_label": "OpenPBR Preview", "on_export": staticmethod(preview)})


__all__ = ["export_hook", "import_hook", "imported"]
