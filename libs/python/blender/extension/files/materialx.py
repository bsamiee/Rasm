"""Editable Blender surfaces from the OpenPBR render context of USD materials."""

from collections.abc import Callable, Iterable, Mapping
from contextlib import ExitStack
from functools import cache
from graphlib import CycleError, TopologicalSorter
from math import pi
from pathlib import Path
from typing import Final, Protocol, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Some
from expression.collections import seq
from msgspec.structs import replace
import PyOpenColorIO

from rasm.imaging.color.identifiers import named_space
from rasm.imaging.color.processors import space_processor
from rasm.records.faults import Fault, Faults, Outcome, Reason
from rasm.records.trees import reached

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
from .shading import ar, authored_layer, color_space, COLORS, component, CONTEXT, gf, GraphError, IMAGE_INPUTS, input_value, operation, sdf, sdr, shade, source, SURFACE, TYPES, usd, WIDTHS

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class _MaterialImportContext(Protocol):
    def import_texture(self, asset_path: str, /) -> tuple[str, bool]: ...


class _SceneImportContext(Protocol):
    def get_stage(self) -> object: ...
    def get_prim_map(self) -> dict[object, list[bpy.types.ID]]: ...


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
        case 1, 2 | 3, Expr() | float():
            return xyz(term, term, term if target == 3 else 0.0)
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


def _normal_map(values: Mapping[str, Term], scale_width: int, chart: str, /) -> Expr:
    encoded, scale = values["in"], values["scale"]
    flat = (0.5, 0.5, 1.0)
    gains = (_channel(scale, 0), _channel(scale, 1)) if scale_width == 2 else (scale, scale)
    color: Term
    match encoded, gains:
        case (0.0, 0.0, 0.0), _:
            color = flat
        case _, ((Expr() | float()) as x, (Expr() | float()) as y):
            gain = (1.0, 1.0, 1.0) if gains == (1.0, 1.0) else xyz(x, y, 1.0)
            factor = vector("SCALE", gain, math("GREATER_THAN", vector("DOT_PRODUCT", encoded, encoded), 0.0)) if isinstance(encoded, Expr) else gain
            color = vector("MULTIPLY_ADD", vector("SUBTRACT", encoded, flat), factor, flat)
        case _:
            raise GraphError(scale)
    axes = ("tangent", "bitangent", "normal")
    match tuple(values[axis] for axis in axes):
        case (None, None, None):
            return tangent_normal(_field("RGBA", color), uv_map=chart)
        case authored:
            direction = vector("MULTIPLY_ADD", color, (2.0, 2.0, 2.0), (-1.0, -1.0, -1.0))
            frame = (_frame(axis, chart) if term is None else term for axis, term in zip(axes, authored, strict=True))
            x, y, z = (vector("SCALE", axis, _channel(direction, index)) for index, axis in enumerate(frame))
            return vector("NORMALIZE", vector("ADD", vector("ADD", x, y), z))


def _frame(axis: str, chart: str, /) -> Expr:
    match axis:
        case "normal":
            return Expr.of(bpy.types.ShaderNodeNewGeometry, socket="Normal", socket_type=bpy.types.NodeSocketVector)
        case "tangent":
            return uv_frame(chart)[1]
        case _:
            return tangent_normal((0.5, 1.0, 0.5, 1.0), uv_map=chart)


def _field(socket_type: str, value: Term, /) -> Term:
    match socket_type, value:
        case "RGBA", (float(x), float(y), float(z)):
            return (x, y, z, 1.0)
        case "VECTOR", (float(x), float(y), float(z)):
            return xyz(x, y, z)
        case _:
            return value


def _operation(name: str, output: str, width: int, widths: Mapping[str, int], inputs: Mapping[str, Term], /, *, color: bool) -> Term:
    values = tuple(inputs[key] for key in ("in", "in1", "in2", "iny", "inx") if key in inputs)
    shape = bpy.types.NodeSocketColor if color else bpy.types.NodeSocketFloat if width == 1 else bpy.types.NodeSocketVector
    match name, width, inputs:
        case "constant", _, {"value": value}:
            return value
        case "convert", _, {"in": value}:
            return _convert(value, widths["in"], width)
        case "extract" | "separate2" | "separate3" | "separate4", 1, {"in": term} if (channel := component(name, output, widths["in"], index=inputs.get("index"))) is not None:
            return _channel(term, channel)
        case "combine2", 2, {"in1": (Expr() | float()) as x, "in2": (Expr() | float()) as y}:
            return xyz(x, y)
        case "combine3", 3, {"in1": (Expr() | float()) as x, "in2": (Expr() | float()) as y, "in3": (Expr() | float()) as z}:
            return rgba(x, y, z) if color else xyz(x, y, z)
        case "texcoord", 2, {"index": 0}:
            return uv_frame("")[0]
        case "geompropvalue", 2, {"geomprop": str(chart), "default": (0.0, 0.0, 0.0)} if chart:
            return uv_frame(chart)[0]
        case "geompropvalue", 1 | 3, {"geomprop": str(attribute), "default": 0.0 | (0.0, 0.0, 0.0)} if attribute:
            return Expr.of(
                bpy.types.ShaderNodeAttribute,
                socket={bpy.types.NodeSocketColor: "Color", bpy.types.NodeSocketFloat: "Factor", bpy.types.NodeSocketVector: "Vector"}[shape],
                socket_type=shape,
                members={"attribute_name": attribute, "attribute_type": "GEOMETRY"},
            )
        case "position", 3, {"space": "object"}:
            return Expr.of(bpy.types.ShaderNodeTexCoord, socket="Object", socket_type=shape)
        case ("normal", 3, {"space": "world"}) | ("tangent" | "bitangent", 3, {"space": "world", "index": 0}):
            return _frame(name, "")
        case ("rotate2d", 2, {"in": direction, "amount": angle}) | ("rotate3d", 3, {"in": direction, "amount": angle, "axis": _}):
            radians = math("MULTIPLY", angle, -pi / 180.0)
            return Expr(
                kind=bpy.types.ShaderNodeVectorRotate,
                inputs=(("Vector", direction), ("Axis", inputs.get("axis", (0.0, 0.0, 1.0))), ("Angle", radians)),
                members={"rotation_type": "AXIS_ANGLE"},
                socket=0,
                socket_type=bpy.types.NodeSocketVector,
            )
        case "transformnormal" | "transformvector" | "transformpoint", 3, {"in": term, "fromspace": str(origin), "tospace": str(target)} if {origin, target} <= {"world", "object"}:
            return Expr.of(
                bpy.types.ShaderNodeVectorTransform,
                term,
                socket_type=bpy.types.NodeSocketVector,
                members={"vector_type": name.removeprefix("transform").upper(), "convert_from": origin.upper(), "convert_to": target.upper()},
            )
        case "clamp", 1, {"in": value, "low": low, "high": high}:
            return Expr.of(bpy.types.ShaderNodeClamp, value, low, high)
        case "smoothstep", 1, {"in": value, "low": float(low), "high": float(high)} if low < high:
            return Expr.of(bpy.types.ShaderNodeMapRange, value, low, high, 0.0, 1.0, members={"interpolation_type": "SMOOTHSTEP"})
        case "remap", 1, {"in": value, "inlow": float(low), "inhigh": float(high), "outlow": bottom, "outhigh": top} if low != high:
            return Expr.of(bpy.types.ShaderNodeMapRange, value, low, high, bottom, top, members={"clamp": False})
        case "mix", 1 | 2 | 3, {"fg": front, "bg": back, "mix": weight} if widths["mix"] == 1:
            mixed = typed_mix(shape, weight, back, front, blend="MIX")
            return replace(mixed, members={**mixed.members, "clamp_factor": False})
        case "ifgreater" | "ifgreatereq", 1 | 2 | 3, {"value1": left, "value2": right, "in1": yes, "in2": no} if widths["value1"] == 1:
            weight = math("GREATER_THAN", left, right) if name == "ifgreater" else math("SUBTRACT", 1.0, math("LESS_THAN", left, right))
            return weight if (yes, no) == (1.0, 0.0) else typed_mix(shape, weight, no, yes, blend="MIX")
        case _, 1, _ if name in _MATH and all(size == 1 for size in widths.values()):
            return math(_MATH[name], *values)
        case _, 2, {"in1": left, "in2": (Expr() | float()) as right} if name in _VECTOR and widths["in1"] == 2 and widths["in2"] == 1:
            return vector(_VECTOR[name], left, (right, right, 0.0) if isinstance(right, float) else xyz(right, right))
        case _, 1 | 2 | 3, _ if name in _VECTOR and any(size in {2, 3} for size in widths.values()):
            return vector(_VECTOR[name], *values)
        case _:
            raise GraphError(name, output, widths)


def _textures(node: Expr, load: Callable[[str], tuple[str, bool]], /) -> Expr:
    imported = cache(load)

    def local(content: Content, /) -> Content:
        match content:
            case Loaded(path=path) if ar.IsPackageRelativePath(str(path)):
                filename, temporary = imported(str(path))
                return replace(content, path=filename, packed=temporary)
            case _:
                return content

    def children(expr: Expr, /) -> tuple[Expr, ...]:
        return tuple(value for _, value in expr.inputs if isinstance(value, Expr))

    resolved: dict[Expr, Expr] = {}
    for expr in TopologicalSorter({expr: children(expr) for expr in reached((node,), children)}).static_order():
        resolved[expr] = replace(expr, content=expr.content.map(local), inputs=tuple((address, resolved[value] if isinstance(value, Expr) else value) for address, value in expr.inputs))
    return resolved[node]


def _graph(registry: object, root: object, sockets: Mapping[str, tuple[str, str]], config: PyOpenColorIO.Config, /, *, copy_textures: bool) -> Term:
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

    readers: dict[object, tuple[str, str, object, dict[str, object], dict[str, tuple[object, object | None]], object | None]] = {}
    connections: dict[object, dict[str, object]] = {}
    terms: dict[object, Term] = {}
    order: TopologicalSorter[object] = TopologicalSorter()
    pending = [root]
    path = usd.Attribute.GetPath(root)
    while pending:
        attr = pending.pop()
        address = usd.Attribute.GetPath(attr)
        if address in readers:
            continue
        shader, schema, output = operation(registry, attr)
        name = sdr.ShaderNode.GetFunction(schema)
        inputs = {key: sdr.ShaderNode.GetShaderInput(schema, key) for key in sdr.ShaderNode.GetShaderInputNames(schema)}
        authored = {port.GetBaseName() for port in shade.Shader.GetInputs(shader)}
        extra = authored - inputs.keys() - ({"sourceColorSpace"} if name == "image" else set())
        if extra:
            raise GraphError(address, "unregistered MaterialX inputs", sorted(extra))
        arguments = {key: input_value(shader, schema, key) for key in inputs}
        encoding = source(shade.Shader.GetInput(shader, "sourceColorSpace")) if name == "image" else None
        readers[address] = (name, output, usd.Attribute.GetTypeName(attr), inputs, arguments, encoding)
        upstream = {key: attr for key, (_, attr) in arguments.items() if attr is not None and shade.Output(attr)}
        connections[address] = {key: usd.Attribute.GetPath(attr) for key, attr in upstream.items()}
        order.add(address, *connections[address].values())
        pending.extend(upstream.values())

    def sample_inputs(address: object, /) -> Iterable[object]:
        ports = connections[address]
        keys: tuple[str, ...]
        match readers[address][0]:
            case "image" | "normalmap":
                return ()
            case "mix":
                keys = ("fg", "bg")
            case "ifgreater" | "ifgreatereq":
                keys = ("in1", "in2")
            case "rotate2d" | "rotate3d":
                keys = ("in",)
            case _:
                return ports.values()
        return tuple(ports[key] for key in keys if key in ports)

    def coordinate_origin(address: object, /) -> tuple[str | None, ...]:
        match terms[address], readers[address][0]:
            case Expr(kind=bpy.types.ShaderNodeUVMap, members={"uv_map": str(name)}), _:
                return (name,)
            case _, "geompropvalue" | "image" | "normal" | "tangent" | "bitangent" | "position" | "normalmap":
                return (None,)
            case _:
                return ()

    @cache
    def image_charts(address: object, /) -> frozenset[str | None]:
        _, _, _, _, arguments, _ = readers[address]
        match connections[address].get("texcoord"):
            case None:
                return frozenset(("" if arguments["texcoord"] == (None, None) else None,))
            case coordinates:
                upstream = reached((coordinates,), lambda node: () if readers[node][0] == "image" else connections[node].values())
                return frozenset(name for node in upstream for name in coordinate_origin(node)) or frozenset((None,))

    def normal_chart(address: object, /) -> str:
        ports = connections[address]
        upstream = reached((ports["in"],), sample_inputs) if "in" in ports else ()
        charts = frozenset(chart for node in upstream if readers[node][0] == "image" for chart in image_charts(node))
        match tuple(charts):
            case ():
                return ""
            case (str(name),):
                return name
            case _:
                raise GraphError("normal texture requires one identifiable UV chart", tuple(sorted(repr(chart) for chart in charts)))

    def build(address: object, /) -> Term:
        name, output, kind, inputs, arguments, encoding = readers[address]
        size = WIDTHS.get(kind, int(kind == TYPES.Float))
        ports = connections[address]
        values = {
            key: terms[ports[key]] if key in ports else literal(value, color_space(attr) if attr is not None and usd.Attribute.GetTypeName(attr) in COLORS else "")
            for key, (value, attr) in arguments.items()
            if key != "file" or name != "image"
        }
        match name:
            case "image":
                if kind not in WIDTHS.keys() | {TYPES.Float} or any(values[key] != literal(sdr.ShaderProperty.GetDefaultValue(inputs[key])) for key in inputs.keys() - set(IMAGE_INPUTS)):
                    raise GraphError("image uses an unsupported format, layer, default, or frame sequence")
                asset, file = arguments["file"]
                u, v, sample = (values[key] for key in IMAGE_INPUTS[2:])
                if file is None or not isinstance(asset, sdf.AssetPath) or not asset.path or not isinstance(u, str) or u != v or not isinstance(sample, str):
                    raise GraphError("image requires a static asset and matching U/V address modes", asset, u, v)
                origin = authored_layer(file)
                resolved = asset.resolvedPath or (shade.UdimUtils.ResolveUdimPath(asset.path, origin) if shade.UdimUtils.IsUdimIdentifier(asset.path) else "")
                if not resolved or (not copy_textures and ar.IsPackageRelativePath(resolved)):
                    raise GraphError(usd.Attribute.GetPath(file), "unresolved or unpacked image asset", asset.path)
                explicit = usd.Attribute.Get(encoding) if encoding is not None else ""
                if not isinstance(explicit, str):
                    raise GraphError(usd.Attribute.GetPath(encoding), "invalid image color space")
                space = color_space(file, explicit=explicit) if kind in COLORS else PyOpenColorIO.ROLE_DATA
                encoding_name = named_space(config, space) if space else NOTHING
                if space and encoding_name.is_none():
                    raise GraphError(usd.Attribute.GetPath(file), "unknown image color space", space)
                coords = values["texcoord"]
                tag = Tag(space=encoding_name.map(PyOpenColorIO.ColorSpace.getName), alpha=Some("CHANNEL_PACKED"))
                image = image_texture(Loaded(path=resolved, tag=tag), uv_frame("")[0] if coords is None else coords, members={"extension": _ADDRESS[u], "interpolation": _FILTER[sample]})
                return _channel(image, 0) if size == 1 else _convert(image, 4, size)
            case "normalmap" if size == 3:
                scale_type = sdr.ShaderProperty.GetTypeAsSdfType(inputs["scale"]).GetSdfType()
                chart = normal_chart(address) if values["tangent"] is None or values["bitangent"] is None else ""
                return _normal_map(values, WIDTHS.get(scale_type, int(scale_type == TYPES.Float)), chart)
            case _ if name == SURFACE:
                return bsdf({socket: _field(socket_type, value) for key, value in values.items() if value is not None for socket, socket_type in (sockets[key],)}, kind=bpy.types.ShaderNodeBsdfOpenPBR)
            case _:
                operand_types = {key: sdr.ShaderProperty.GetTypeAsSdfType(prop).GetSdfType() for key, prop in inputs.items()}
                if name == "convert" and ((kind not in WIDTHS and kind != TYPES.Float) or operand_types["in"] not in numeric):
                    raise GraphError("unsupported MaterialX conversion", operand_types["in"], kind)
                return _operation(name, output, size, {key: WIDTHS.get(kind, int(kind in numeric)) for key, kind in operand_types.items()}, values, color=kind in COLORS)

    try:
        for address in order.static_order():
            try:
                terms[address] = build(address)
            except (GraphError, KeyError) as cause:
                raise GraphError(address, *cause.args) from cause
    except CycleError as cause:
        raise GraphError(path, "cyclic shader connections", cause.args[1]) from cause
    return terms[path]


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
        if not output:
            return Error(Fault.of(Reason.ABSENT, str(material.GetPath()), member="MaterialX surface output"))
        sources: tuple[object, ...] = tuple(output.GetValueProducingAttributes(shaderOutputsOnly=True))
        if len(sources) != 1:
            return Error(Fault.of(Reason.OUTSIDE, str(output.GetAttr().GetPath()), sources, member="one composed surface shader"))
        for terminal in (material.GetDisplacementOutput(CONTEXT), material.GetVolumeOutput(CONTEXT)):
            if terminal and terminal.GetAttr().GetConnections():
                return Error(Fault.of(Reason.OUTSIDE, str(terminal.GetAttr().GetPath()), terminal.GetAttr().GetConnections(), member="editable OpenPBR surface"))
        (attr,) = sources
        try:
            result = _graph(registry, attr, sockets, config, copy_textures=copy_textures)
        except (GraphError, KeyError) as cause:
            return Error(Fault.of(Reason.OUTSIDE, str(material.GetPath()), cause, member="editable OpenPBR graph"))
        if isinstance(result, Expr) and result.kind is shader_kind:
            return Ok(result)
        return Error(Fault.of(Reason.OUTSIDE, str(usd.Attribute.GetPath(attr)), member="OpenPBR surface"))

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

    def selected() -> tuple[object, ...]:
        stage = usd.Stage.Open(str(path))
        prims = (stage.GetPrimAtPath(material_path),) if material_path is not None else stage.Traverse()
        return tuple(material for prim in prims if (material := shade.Material(prim)))

    def install(materials: tuple[object, ...], /) -> Outcome[bpy.types.Material]:
        match materials:
            case (material,):
                name = shade.Material.GetPrim(material).GetName()
                return _planner(copy_textures=False)(material).bind(
                    lambda node: kept_block(
                        attempt(path, bpy.data.materials.new, name), lambda held: tree_of(held).map(lambda tree: tree.nodes.clear()).bind(lambda _: _installed(held, node, identity))
                    )
                )
            case _:
                return Error(Fault.of(Reason.OUTSIDE, path, tuple(str(shade.Material.GetPath(material)) for material in materials), member=material_path or "one MaterialX material"))

    return attempt(path, selected).bind(install)


def import_hook(identity: Identity, /, *, copy_textures: bool, report: Callable[[str, Faults | None], None]) -> type[bpy.types.USDHook]:
    """Builds a USD hook for editable OpenPBR materials."""
    planned = _planner(copy_textures=copy_textures)
    installed: dict[object, Outcome[bpy.types.Material]] = {}

    def poll(_context: _MaterialImportContext, source: object, /) -> bool:
        return planned(source).is_ok()

    def install(context: _MaterialImportContext, material: bpy.types.Material, source: object, /) -> bool:
        result = planned(source).bind(lambda node: _installed(material, node, identity, localize=context.import_texture if copy_textures else None))
        installed[shade.Material.GetPath(source)] = result
        return result.is_ok()

    def completed(context: _SceneImportContext, /) -> bool:
        stage = context.get_stage()
        imported = {path for path, ids in context.get_prim_map().items() if any(isinstance(held, bpy.types.Material) for held in ids)}
        for path in imported | installed.keys():
            match installed.get(path):
                case Ok():
                    report(str(path), None)
                case Error(faults):
                    report(str(path), faults)
                case None:
                    match planned(shade.Material(usd.Stage.GetPrimAtPath(stage, path))):
                        case Error(faults):
                            report(str(path), faults)
                        case Ok():
                            report(str(path), Fault.of(Reason.FAILED, str(path), "Blender skipped editable material installation"))
        return True

    name = identity.name(bpy.types.USDHook, "open_pbr")
    return type(
        name,
        (bpy.types.USDHook,),
        {"bl_idname": name, "bl_label": "OpenPBR Surface", "material_import_poll": staticmethod(poll), "on_material_import": staticmethod(install), "on_import": staticmethod(completed)},
    )


__all__ = ["import_hook", "imported"]
