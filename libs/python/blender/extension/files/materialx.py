"""Editable Blender surfaces from the OpenPBR render context of USD materials."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from functools import cache
from math import pi
from pathlib import Path
from typing import Final, Protocol, TYPE_CHECKING

import bpy
from expression import Error, Ok, option, Some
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
from ..render.color.spaces import working_space
from ..scene.materials import bsdf, surface, tangent_normal, uv_frame
from ..scene.textures import image_texture
from .shading import ar, authored_layer, color_space, COLORS, component, CONTEXT, gf, GraphError, IMAGE_INPUTS, sdf, sdr, shade, source, SURFACE, TYPES, usd, WIDTHS

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class _MaterialImportContext(Protocol):
    def import_texture(self, asset_path: str, /) -> tuple[str, bool]: ...


# --- [CONSTANTS] ------------------------------------------------------------------------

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
            raise GraphError(term, index)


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
            raise GraphError(source, target)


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
        raise GraphError("normal map UV layers", tuple(sorted(names)))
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
            raise GraphError(scale)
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
        case "extract" | "separate2" | "separate3" | "separate4", 1, (term, *index) if (channel := component(operation, output, widths[0], index=next(iter(index), None))) is not None:
            return _channel(term, channel)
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
            raise GraphError(operation, width, widths)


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


def _graph(registry: object, material: object, path: object, sockets: Mapping[str, tuple[str, str]], config: PyOpenColorIO.Config, /, *, copy_textures: bool) -> Term:
    stage = shade.Material(material).GetPrim().GetStage()
    working = working_space()
    numeric = WIDTHS.keys() | {TYPES.Float, TYPES.Int, TYPES.Bool}

    @cache
    def processor(space: str, /) -> PyOpenColorIO.CPUProcessor:
        match space_processor(config, space, working):
            case Ok(cpu):
                return cpu
            case Error(faults):
                raise GraphError(faults)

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
                raise GraphError(value)

    @cache
    def term(property_path: object, /) -> Term:
        attr = stage.GetAttributeAtPath(property_path)
        output = shade.Output(attr)
        if not output:
            return literal(attr.Get(), color_space(attr) if attr.GetTypeName() in COLORS else "")

        shader = shade.Shader(attr.GetPrim())
        schema = sdr.Registry.GetShaderNodeByIdentifierAndType(registry, shader.GetIdAttr().Get(), CONTEXT)
        output_name = output.GetBaseName()
        if schema and property_path == path and output_name == shade.Tokens.surface:
            (output_name,) = schema.GetShaderOutputNames()
        definition = schema.GetShaderOutput(output_name) if schema else None
        if definition is None or definition.GetTypeAsSdfType().GetSdfType() != attr.GetTypeName():
            raise GraphError(property_path)

        operation = schema.GetFunction()
        inputs = {name: schema.GetShaderInput(name) for name in schema.GetShaderInputNames()}
        authored = {port.GetBaseName(): port for port in shader.GetInputs()}
        kind = attr.GetTypeName()
        size = WIDTHS.get(kind, 1)
        extra = authored.keys() - inputs.keys() - ({"sourceColorSpace"} if operation == "image" else set())
        if extra:
            raise GraphError(property_path, extra)

        def value_of(name: str, /) -> object | None:
            port = authored.get(name)
            if port and port.GetTypeName() != inputs[name].GetTypeAsSdfType().GetSdfType():
                raise GraphError(property_path, name)
            return source(port)

        def read(name: str, /) -> Term:
            value = value_of(name)
            return term(usd.Attribute.GetPath(value)) if value is not None else literal(inputs[name].GetDefaultValue())

        match operation:
            case "image":
                if kind not in WIDTHS.keys() | {TYPES.Float} or any(read(name) != literal(inputs[name].GetDefaultValue()) for name in authored.keys() & (inputs.keys() - set(IMAGE_INPUTS))):
                    raise GraphError(property_path)
                file = value_of("file")
                asset: object = usd.Attribute.Get(file) if file is not None and not shade.Output(file) else None
                u, v, sample = map(read, IMAGE_INPUTS[2:])
                if file is None or not isinstance(asset, sdf.AssetPath) or not asset.path or not isinstance(u, str) or u != v or not isinstance(sample, str):
                    raise GraphError(property_path, asset)
                origin = authored_layer(file)
                resolved = asset.resolvedPath or (shade.UdimUtils.ResolveUdimPath(asset.path, origin) if shade.UdimUtils.IsUdimIdentifier(asset.path) else "")
                if not resolved or (not copy_textures and ar.IsPackageRelativePath(resolved)):
                    raise GraphError(property_path, asset)
                declared_space = authored.get("sourceColorSpace")
                space_attr = source(declared_space)
                encoding = usd.Attribute.Get(space_attr) if space_attr is not None else ""
                if not isinstance(encoding, str):
                    raise GraphError(space_attr)
                space = color_space(file, explicit=encoding) if kind in COLORS else PyOpenColorIO.ROLE_DATA
                coords = read("texcoord")
                tag = Tag(space=option.of_optional(space or None), alpha=option.of_optional(None if kind in COLORS else "CHANNEL_PACKED"))
                image = image_texture(Loaded(path=resolved, tag=tag), uv_frame("")[0] if coords is None else coords, members={"extension": _ADDRESS[u], "interpolation": _FILTER[sample]})
                return _channel(image, 0) if size == 1 else _convert(image, 4, size)
            case _ if operation == SURFACE:
                return bsdf(
                    {address: _field(socket_type, value) for name in inputs for address, socket_type in (sockets[name],) if (value := read(name)) is not None}, kind=bpy.types.ShaderNodeBsdfOpenPBR
                )
            case _:
                operand_types = tuple(prop.GetTypeAsSdfType().GetSdfType() for prop in inputs.values())
                if operation == "convert" and ((kind not in WIDTHS and kind != TYPES.Float) or any(declared not in numeric for declared in operand_types)):
                    raise GraphError(property_path)
                return _operation(operation, output_name, size, tuple(WIDTHS.get(declared, 1) for declared in operand_types), tuple(map(read, inputs)), color=kind in COLORS)

    return term(path)


def _planner(*, copy_textures: bool) -> Callable[[object], Outcome[Expr]]:
    registry = sdr.Registry()
    config = PyOpenColorIO.GetCurrentConfig()
    shader_kind = bpy.types.ShaderNodeBsdfOpenPBR
    with bpy.data.temp_data() as data:
        node = data.node_groups.new(shader_kind.__name__, rna_definition(bpy.types.ShaderNodeTree).identifier).nodes.new(rna_definition(shader_kind).identifier)
        sockets = {socket.identifier.lower().replace(" ", "_"): (socket.identifier, socket.type) for socket in node.inputs}

    @cache
    def planned(prim: object, /) -> Outcome[Expr]:
        material = shade.Material(prim)
        output = material.GetSurfaceOutput(CONTEXT)
        sources = output.GetValueProducingAttributes(shaderOutputsOnly=True) if output else ()
        match tuple(sources):
            case (attr,) if (schema := registry.GetShaderNodeByIdentifierAndType(shade.Shader(attr.GetPrim()).GetIdAttr().Get(), CONTEXT)) and schema.GetFunction() == SURFACE:
                try:
                    result = _graph(registry, material, attr.GetPath(), sockets, config, copy_textures=copy_textures)
                    if isinstance(result, Expr):
                        return Ok(result)
                except (GraphError, RecursionError, KeyError) as cause:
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


__all__ = ["import_hook", "imported"]
