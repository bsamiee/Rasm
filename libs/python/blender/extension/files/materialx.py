"""Editable Blender surfaces from the OpenPBR render context of USD materials."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from functools import cache
from importlib import import_module
from math import pi
from typing import Final, Protocol, TYPE_CHECKING

import bpy
from expression import NOTHING, Option, option, Some
from expression.collections import seq
from msgspec.structs import replace
import PyOpenColorIO

from rasm.records.faults import Fault, Outcome, Reason

from ..data.ids.images import Tag
from ..data.ids.ownership import retained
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


def _graph(material_prim: object, path: object, sockets: Mapping[str, tuple[str, str]], /) -> Term:
    shade = import_module("pxr.UsdShade")
    sdf = import_module("pxr.Sdf")
    gf = import_module("pxr.Gf")
    registry = import_module("pxr.Sdr").Registry()
    stage = shade.Material(material_prim).GetPrim().GetStage()
    types = sdf.ValueTypeNames
    colors = {types.Color3f, types.Color4f}
    widths = {types.Float2: 2, types.Float3: 3, types.Float4: 4, types.Color3f: 3, types.Color4f: 4}
    numeric = widths.keys() | {types.Float, types.Int, types.Bool}

    def literal(value: object, /) -> Term:
        match value:
            case None | bool() | int() | float() | str():
                return value
            case gf.Vec2f():
                return (float(value[0]), float(value[1]), 0.0)
            case gf.Vec3f() | gf.Vec4f():
                return tuple(map(float, value))
            case _:
                raise _GraphError(value)

    @cache
    def term(property_path: object, /) -> Term:
        attr = stage.GetAttributeAtPath(property_path)
        output = shade.Output(attr)
        if not output and attr.GetColorSpace():
            raise _GraphError(property_path)
        if not output:
            return literal(attr.Get())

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
        if authored.keys() - inputs.keys():
            raise _GraphError(property_path, authored.keys() - inputs.keys())

        def produced[T](name: str, resolve: Callable[[object], T], /) -> Option[T]:
            port = authored.get(name)
            match tuple(port.GetValueProducingAttributes()) if port else ():
                case (value,) if value.GetTypeName() == inputs[name].GetTypeAsSdfType().GetSdfType() and not value.GetNumTimeSamples():
                    return Some(resolve(value.GetPath()))
                case () if not port or not (port.GetAttr().HasAuthoredValueOpinion() or port.GetAttr().GetConnections()):
                    return NOTHING
                case _:
                    raise _GraphError(property_path, name)

        def read(name: str, /) -> Term:
            return produced(name, term).default_with(lambda: literal(inputs[name].GetDefaultValue()))

        match operation:
            case "image":
                defaults = ("file", "texcoord", "uaddressmode", "vaddressmode", "filtertype")
                if kind not in widths.keys() | {types.Float} or any(read(name) != literal(inputs[name].GetDefaultValue()) for name in authored.keys() - set(defaults)):
                    raise _GraphError(property_path)
                coordinates = read("texcoord")
                file = produced("file", stage.GetAttributeAtPath).default_value(None)
                if file is None or not file:
                    raise _GraphError(property_path)
                asset = file.Get()
                u, v, sample = map(read, defaults[2:])
                if not isinstance(asset, sdf.AssetPath) or not asset.path or not isinstance(u, str) or u != v or not isinstance(sample, str):
                    raise _GraphError(property_path, asset)
                layer = next((spec.layer for spec in file.GetPropertyStack() if spec.HasDefaultValue()), None)
                resolved = asset.resolvedPath or (shade.UdimUtils.ResolveUdimPath(asset.path, layer) if shade.UdimUtils.IsUdimIdentifier(asset.path) else "")
                if not resolved:
                    raise _GraphError(property_path, asset)
                space = file.GetColorSpace() if kind in colors else PyOpenColorIO.ROLE_DATA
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


def import_hook(identity: Identity, /, *, copy_textures: bool) -> type[bpy.types.USDHook]:
    """Builds a scoped USD hook for editable OpenPBR materials."""
    bpy.utils.expose_bundled_modules()
    shade = import_module("pxr.UsdShade")
    registry = import_module("pxr.Sdr").Registry()
    shader_kind = bpy.types.ShaderNodeBsdfOpenPBR
    with bpy.data.temp_data() as data:
        node = data.node_groups.new(shader_kind.__name__, rna_definition(bpy.types.ShaderNodeTree).identifier).nodes.new(rna_definition(shader_kind).identifier)
        sockets = {socket.identifier.lower().replace(" ", "_"): (socket.identifier, socket.type) for socket in node.inputs}

    @cache
    def planned(prim: object, /) -> Expr | None:
        output = shade.Material(prim).GetSurfaceOutput(_CONTEXT)
        sources = output.GetValueProducingAttributes(shaderOutputsOnly=True) if output else ()
        match tuple(sources):
            case (attr,) if (schema := registry.GetShaderNodeByIdentifierAndType(shade.Shader(attr.GetPrim()).GetIdAttr().Get(), _CONTEXT)) and schema.GetFunction() == _SURFACE:
                try:
                    result = _graph(prim, attr.GetPath(), sockets)
                    return result if isinstance(result, Expr) else None
                except (_GraphError, RecursionError, KeyError) as cause:
                    identity.telemetry.logged(Fault.of(Reason.OUTSIDE, attr.GetPath(), cause, member="editable OpenPBR graph"))
        return None

    def poll(_context: _MaterialImportContext, source: object, /) -> bool:
        return planned(shade.Material(source).GetPrim()) is not None

    def imported(context: _MaterialImportContext, material: bpy.types.Material, source: object, /) -> bool:
        node = planned(shade.Material(source).GetPrim())
        if node is None:
            return False

        def install(tree: bpy.types.ShaderNodeTree, /) -> Outcome[bool]:
            before = frozenset(tree.nodes)
            with ExitStack() as changes:
                changes.callback(lambda: seq.iter(tree.nodes.remove)(tuple(held for held in tree.nodes if held not in before)))
                return retained(
                    attempt(source, lambda: _textures(node, context.import_texture) if copy_textures else node)
                    .bind(lambda localized: surface(material, localized, identity, scope=Some(changes)))
                    .bind(lambda _: arrange_tree(tree, identity))
                    .map(lambda _: True),
                    changes,
                )

        return identity.telemetry.settled(tree_of(material).bind(install)).is_some()

    name = identity.name(bpy.types.USDHook, "open_pbr")
    return type(name, (bpy.types.USDHook,), {"bl_idname": name, "bl_label": "OpenPBR Surface", "material_import_poll": staticmethod(poll), "on_material_import": staticmethod(imported)})


__all__ = ["import_hook"]
