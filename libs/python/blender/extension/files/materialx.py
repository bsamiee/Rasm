"""Editable Blender surfaces from the OpenPBR render context of USD materials."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from functools import cache
from graphlib import CycleError, TopologicalSorter
from importlib import import_module
from math import pi
from pathlib import Path
from typing import Final, Protocol, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, option, Some
from expression.collections import seq
from msgspec import Struct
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
from ..data.rna.properties import length_scale
from ..errors import attempt
from ..materials.closures import bsdf, displacement, mix_shader, product, surface, tangent_normal, uv_frame
from ..materials.textures import image_texture
from ..nodes.content import Content
from ..nodes.images import Loaded
from ..nodes.layout import arrange_tree
from ..nodes.terms import Expr, math, rgba, Scalar, Term, typed_mix, vector, xyz
from ..nodes.trees import tree_of
from ..render.color.spaces import working_space
from .shading import (
    ar,
    authored_layer,
    blender_layer,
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

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums
    from MaterialX.PyMaterialXCore import Document, Input, PortElement

# --- [TYPES] ----------------------------------------------------------------------------


class _MaterialImportContext(Protocol):
    def import_texture(self, asset_path: str, /) -> tuple[str, bool]: ...


class _SceneImportContext(Protocol):
    def get_stage(self) -> object: ...
    def get_prim_map(self) -> dict[object, list[bpy.types.ID]]: ...


class _Material(Struct, frozen=True):
    surface: Expr
    displacement: Expr | None = None


class _Value(Struct, frozen=True):
    term: Term
    coordinates: frozenset[str | None] = frozenset()
    samples: frozenset[str | None] = frozenset()
    fourth: Scalar | None = None

    def channel(self, index: int, /) -> Scalar:
        return self.fourth if index == 3 and self.fourth is not None else _channel(self.term, index)


class _Binding(Struct, frozen=True, kw_only=True):
    definition: object
    name: str
    output: str
    kind: object
    inputs: Mapping[str, object]
    arguments: Mapping[str, tuple[object, object | None]]
    connections: Mapping[str, object]
    encoding: object | None
    chart: str | None


# --- [CONSTANTS] ------------------------------------------------------------------------

_ADDRESS: Final = {"periodic": "REPEAT", "clamp": "EXTEND", "constant": "CLIP", "mirror": "MIRROR"}
_FILTER: Final = {"closest": "Closest", "linear": "Linear", "cubic": "Cubic"}
_VALUE_PORTS: Final = {"mix": ("fg", "bg"), "place2d": ("texcoord",), **dict.fromkeys(("ifequal", "ifgreater", "ifgreatereq"), ("in1", "in2")), **dict.fromkeys(("rotate2d", "rotate3d"), ("in",))}
_DISTANCES: Final = {"transmission_depth": "centimeter", "subsurface_radius": "centimeter", "thin_film_thickness": "micron"}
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


def _scalar(value: Term, /) -> Scalar:
    match value:
        case Expr() | float():
            return value
        case bool() | int():
            return float(value)
        case _:
            raise GraphError("expected a scalar MaterialX operand", value)


def _packed(channels: tuple[Scalar, ...], /, *, color: bool) -> _Value:
    match channels:
        case (value,):
            return _Value(value)
        case (x, y):
            return _Value(xyz(x, y))
        case (x, y, z, *fourth):
            return _Value(rgba(x, y, z) if color else xyz(x, y, z), fourth=next(iter(fourth), None))
        case _:
            raise GraphError("unsupported MaterialX channel count", len(channels))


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
        case "convert", 1 | 2 | 3, {"in": value} if widths["in"]:
            return _convert(value, widths["in"], width)
        case "geompropvalue", 1 | 2 | 3, {"geomprop": str(attribute), "default": 0.0 | (0.0, 0.0, 0.0)} if attribute:
            return Expr.of(
                bpy.types.ShaderNodeAttribute,
                socket={bpy.types.NodeSocketColor: "Color", bpy.types.NodeSocketFloat: "Factor", bpy.types.NodeSocketVector: "Vector"}[shape],
                socket_type=shape,
                members={"attribute_name": attribute, "attribute_type": "GEOMETRY"},
            )
        case "position", 3, {"space": "object" | "world" as space}:
            return Expr.of(bpy.types.ShaderNodeTexCoord if space == "object" else bpy.types.ShaderNodeNewGeometry, socket="Object" if space == "object" else "Position", socket_type=shape)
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
        case "remap", 1, {"in": value, "inlow": low, "inhigh": high, "outlow": bottom, "outhigh": top} if low != high:
            return Expr.of(bpy.types.ShaderNodeMapRange, value, low, high, bottom, top, members={"clamp": False})
        case "mix", 0, {"fg": Expr(socket_type=bpy.types.NodeSocketShader) as front, "bg": Expr(socket_type=bpy.types.NodeSocketShader) as back, "mix": weight}:
            return mix_shader(weight, back, front)
        case "mix", 1 | 2 | 3, {"fg": front, "bg": back, "mix": weight} if widths["mix"] == 1:
            mixed = typed_mix(shape, weight, back, front, blend="MIX")
            return replace(mixed, members={**mixed.members, "clamp_factor": False})
        case "ifequal", _, {"value1": bool(left), "value2": bool(right), "in1": yes, "in2": no}:
            return yes if left == right else no
        case "ifequal" | "ifgreater" | "ifgreatereq", 1 | 2 | 3, {"value1": left, "value2": right, "in1": yes, "in2": no} if widths["value1"] == 1:
            weight = {
                "ifgreater": lambda: math("GREATER_THAN", left, right),
                "ifgreatereq": lambda: math("SUBTRACT", 1.0, math("LESS_THAN", left, right)),
                "ifequal": lambda: math("COMPARE", left, right, 0.0),
            }[name]()
            return weight if (yes, no) == (1.0, 0.0) else typed_mix(shape, weight, no, yes, blend="MIX")
        case _, 1, _ if name in _MATH and all(size == 1 for size in widths.values()):
            return math(_MATH[name], *values)
        case _, 2, {"in1": left, "in2": (Expr() | float()) as right} if name in _VECTOR and widths["in1"] == 2 and widths["in2"] == 1:
            return vector(_VECTOR[name], left, (right, right, 0.0) if isinstance(right, float) else xyz(right, right))
        case _, 1 | 2 | 3, _ if name in _VECTOR and any(size in {2, 3} for size in widths.values()):
            return vector(_VECTOR[name], *values)
        case _:
            raise GraphError(name, output, widths)


def _textures(material: _Material, load: Callable[[str], tuple[str, bool]], /) -> _Material:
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
    roots = tuple(expr for expr in (material.surface, material.displacement) if expr is not None)
    for expr in TopologicalSorter({expr: children(expr) for expr in reached(roots, children)}).static_order():
        resolved[expr] = replace(expr, content=expr.content.map(local), inputs=tuple((address, resolved[value] if isinstance(value, Expr) else value) for address, value in expr.inputs))
    return _Material(resolved[material.surface], resolved.get(material.displacement) if material.displacement is not None else None)


def _graph(
    registry: object,
    roots: tuple[object, ...],
    sockets: Mapping[str, tuple[str, str]],
    config: PyOpenColorIO.Config,
    library: "Document",
    units: Mapping[str, float],
    unit_of: Callable[[object], str],
    charts: frozenset[str],
    scene_scale: float,
    /,
    *,
    copy_textures: bool,
) -> tuple[Term, ...]:
    working = working_space()
    mx = import_module("MaterialX")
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
            case gf.Vec2f() | mx.Vector2():
                return (float(value[0]), float(value[1]), 0.0)
            case gf.Vec3f() | gf.Vec4f() if space and space != PyOpenColorIO.ROLE_DATA:
                components = list(map(float, value))
                return (*processor(space).applyRGB(components[:3]), *components[3:])
            case gf.Vec3f() | gf.Vec4f():
                return tuple(map(float, value))
            case mx.Vector3() | mx.Vector4() | mx.Color3() | mx.Color4():
                return tuple(value[index] for index in range(len(value)))
            case _:
                raise GraphError(value)

    @cache
    def read(attr: object, /) -> _Binding:
        shader, definition, output = operation(registry, attr)
        name = sdr.ShaderNode.GetFunction(definition)
        inputs = ports(definition)
        authored = {port.GetBaseName() for port in shade.Shader.GetInputs(shader)}
        supplemental = {"sourceColorSpace"} if name == "image" else set()
        extra = authored - inputs.keys() - supplemental
        if extra:
            raise GraphError(usd.Attribute.GetPath(attr), "unregistered MaterialX inputs", sorted(extra))
        frame = usd.Prim.GetCustomDataByKey(shade.Shader.GetPrim(shader), "blender:normalChart") if name == "normalmap" else None
        chart = frame if isinstance(frame, str) else None
        arguments = {key: (None, None) if chart is not None and key in {"tangent", "bitangent"} else input_value(shader, definition, key) for key in inputs}
        connections = {key: attr for key, (_, attr) in arguments.items() if attr is not None and shade.Output(attr)}
        encoding = source(shade.Shader.GetInput(shader, "sourceColorSpace")) if name == "image" else None
        return _Binding(
            definition=definition, name=name, output=output, kind=usd.Attribute.GetTypeName(attr), inputs=inputs, arguments=arguments, connections=connections, encoding=encoding, chart=chart
        )

    def dependencies(attr: object, /) -> tuple[object, ...]:
        return tuple(read(attr).connections.values())

    def type_width(kind: object, /) -> int:
        return WIDTHS.get(kind, int(kind in numeric))

    @cache
    def ports(definition: object, /) -> dict[str, object]:
        return {key: sdr.ShaderNode.GetShaderInput(definition, key) for key in sdr.ShaderNode.GetShaderInputNames(definition)}

    @cache
    def registered(identifier: str, /) -> object:
        definition = sdr.Registry.GetShaderNodeByIdentifierAndType(registry, identifier, CONTEXT)
        if not definition:
            raise GraphError("unregistered MaterialX implementation node", identifier)
        return definition

    def translated(definition: object, output: str, kind: object, operands: Mapping[str, _Value], /) -> _Value:
        name = sdr.ShaderNode.GetFunction(definition)
        widths = {key: type_width(sdr.ShaderProperty.GetTypeAsSdfType(port).GetSdfType()) for key, port in ports(definition).items()}
        size, color = type_width(kind), kind in COLORS
        values = {key: value.term for key, value in operands.items()}
        if name == "constant":
            return operands["value"]
        if (channel := component(name, output, widths.get("in", 0), index=values.get("index"))) is not None:
            return _Value(operands["in"].channel(channel))
        if name == f"combine{size}" and size in {2, 3, 4}:
            return _packed(tuple(_scalar(values[f"in{index + 1}"]) for index in range(size)), color=color)
        if name == "switch" and isinstance(which := values.get("which"), (int, float)) and (selected := operands.get(f"in{int(which) + 1}")) is not None:
            return selected
        try:
            componentwise = _MATH.keys() | {"clamp", "remap", "smoothstep"}
            operations = componentwise | {"mix", "ifequal", "ifgreater", "ifgreatereq"} if size == 4 else componentwise - _VECTOR.keys()
            if size > 1 and name in operations:
                return _packed(
                    tuple(
                        _scalar(_operation(name, output, 1, dict.fromkeys(widths, 1), {key: value.channel(index) if widths[key] > 1 else value.term for key, value in operands.items()}, color=False))
                        for index in range(size)
                    ),
                    color=color,
                )
            return _Value(_operation(name, output, size, widths, values, color=color))
        except GraphError:
            identifier = sdr.ShaderNode.GetIdentifier(definition)
            implementation = option.of_optional(library.getNodeDef(identifier)).map(lambda declaration: declaration.getImplementation()).to_optional()
            if not isinstance(implementation, mx.NodeGraph) or not (result := implementation.getOutput(output)):
                raise

            def connection(port: "PortElement", /) -> _Value:
                name = port.getNodeName()
                if not name:
                    raise GraphError(identifier, "unbound MaterialX implementation output")
                return evaluate(name, port.getOutputString())

            @cache
            def evaluate(node_name: str, selected: str, /) -> _Value:
                node = implementation.getNode(node_name)
                declaration = node.getNodeDef()
                definition = registered(declaration.getName())
                name = selected or next(iter(sdr.ShaderNode.GetShaderOutputNames(definition)))
                result = sdr.ShaderNode.GetShaderOutput(definition, name).GetTypeAsSdfType().GetSdfType()

                def bound(port: "Input", /) -> _Value:
                    authored = node.getInput(port.getName())
                    if authored and (interface := authored.getInterfaceName()):
                        return operands[interface]
                    if authored and authored.getConnectedNode():
                        return connection(authored)
                    return _Value(literal((authored or port).getValue()))

                return translated(definition, name, result, {port.getName(): bound(port) for port in declaration.getActiveInputs()})

            return connection(result)

    def image(binding: _Binding, values: Mapping[str, Term], /) -> Expr:
        inputs, arguments, encoding = binding.inputs, binding.arguments, binding.encoding
        if any(key in binding.connections or value != sdr.ShaderProperty.GetDefaultValue(inputs[key]) for key, (value, _) in arguments.items() if key not in IMAGE_INPUTS):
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
        space = color_space(file, explicit=explicit, inherit=binding.kind in COLORS) or (PyOpenColorIO.ROLE_DATA if binding.kind not in COLORS else "")
        encoding_name = named_space(config, space) if space else NOTHING
        if space and encoding_name.is_none():
            raise GraphError(usd.Attribute.GetPath(file), "unknown image color space", space)
        tag = Tag(space=encoding_name.map(PyOpenColorIO.ColorSpace.getName), alpha=Some("CHANNEL_PACKED"))
        coordinates = values["texcoord"]
        return image_texture(Loaded(path=resolved, tag=tag), uv_frame("")[0] if coordinates is None else coordinates, members={"extension": _ADDRESS[u], "interpolation": _FILTER[sample]})

    def authored_unit(*ports: object) -> str:
        return next((unit for port in ports if port and (unit := unit_of(port))), "")

    def distance(name: str, term: Term, consumer: object, owner: object, /) -> Term:
        unit = _DISTANCES.get(name)
        if unit is None:
            return term
        declared = authored_unit(consumer, owner)
        layer = authored_layer(owner)
        native = blender_layer(layer)
        target = units["micron"] if unit == "micron" else scene_scale
        scale = geom.GetStageMetersPerUnit(usd.Attribute.GetPrim(owner).GetStage()) if not declared and native and unit != "micron" else units[declared or unit]
        return term if scale == target else product(term, scale / target)

    def build(attr: object, /) -> _Value:
        binding = read(attr)
        definition, name, output, kind = binding.definition, binding.name, binding.output, binding.kind
        inputs, arguments, connections, chart = binding.inputs, binding.arguments, binding.connections, binding.chart
        size = WIDTHS.get(kind, int(kind == TYPES.Float))
        operands = {
            key: lowered[connections[key]] if key in connections else _Value(literal(value, color_space(owner) if owner is not None and usd.Attribute.GetTypeName(owner) in COLORS else ""))
            for key, (value, owner) in arguments.items()
            if key != "file" or name != "image"
        }
        values = {key: value.term for key, value in operands.items()}
        significant = tuple(operands[key] for key in _VALUE_PORTS.get(name, operands) if key in operands)
        coordinates = frozenset(chart for value in significant for chart in value.coordinates)
        samples = frozenset(chart for value in significant for chart in value.samples)
        widths = {key: type_width(sdr.ShaderProperty.GetTypeAsSdfType(prop).GetSdfType()) for key, prop in inputs.items() if name in {"normalmap", "displacement"}}
        match name, values:
            case "image", {"texcoord": texcoord} if size:
                chart = frozenset(("",)) if texcoord is None else operands["texcoord"].coordinates or frozenset((None,))
                sampled = image(binding, values)
                return _Value(_channel(sampled, 0) if size == 1 else _convert(sampled, 4, size), frozenset((None,)), chart)
            case "normalmap", _ if size == 3:
                legacy = blender_layer(authored_layer(attr))
                provenance = operands["in"].samples
                authored = (chart,) if chart is not None else ()
                inferred = tuple(provenance) if legacy and (values["tangent"] is None or values["bitangent"] is None) else ()
                match authored or inferred:
                    case ():
                        chart = ""
                    case (str(chart),):
                        pass
                    case _:
                        raise GraphError("normal texture requires one identifiable UV chart", provenance)
                return _Value(_normal_map(values, widths["scale"], chart), frozenset((None,)))
            case "texcoord", {"index": 0} if size == 2:
                return _Value(uv_frame("")[0], frozenset(("",)))
            case "geompropvalue", {"geomprop": str(chart), "default": (0.0, 0.0, 0.0)} if size == 2 and chart in charts:
                return _Value(uv_frame(chart)[0], frozenset((chart,)))
            case "displacement", {"displacement": height, "scale": gain}:
                owner = arguments["displacement"][1]
                consumer = shade.Shader.GetInput(shade.Shader(usd.Attribute.GetPrim(attr)), "displacement").GetAttr()
                held_unit = authored_unit(consumer, owner)
                stage = usd.Attribute.GetPrim(attr).GetStage()
                meters_per_unit = scene_scale if stage.GetRootLayer().GetFileFormat() == sdf.FileFormat.FindByExtension("mtlx") else geom.GetStageMetersPerUnit(stage)
                scale = product(gain, units[held_unit] / meters_per_unit) if held_unit else gain
                match widths["displacement"]:
                    case 1:
                        return _Value(displacement(height, scale=scale))
                    case 3:
                        return _Value(Expr.of(bpy.types.ShaderNodeVectorDisplacement, height, 0.0, scale, socket_type=bpy.types.NodeSocketVector, members={"space": "TANGENT"}))
                    case _:
                        raise GraphError("unsupported MaterialX displacement operand", widths["displacement"])
            case _, _ if name == SURFACE:
                shader = shade.Shader(usd.Attribute.GetPrim(attr))
                return _Value(
                    bsdf(
                        {
                            socket: _field(socket_type, distance(key, value, shade.Shader.GetInput(shader, key).GetAttr(), arguments[key][1] or attr))
                            for key, value in values.items()
                            if value is not None
                            for socket, socket_type in (sockets[key],)
                        },
                        kind=bpy.types.ShaderNodeBsdfOpenPBR,
                    )
                )
            case _, _:
                value = translated(definition, output, kind, operands)
                origins = frozenset((None,)) if name in {"geompropvalue", "normal", "tangent", "bitangent", "position"} else coordinates
                return _Value(value.term, origins, samples, value.fourth)

    lowered: dict[object, _Value] = {}
    try:
        for attr in TopologicalSorter({attr: dependencies(attr) for attr in reached(roots, dependencies)}).static_order():
            try:
                lowered[attr] = build(attr)
            except (GraphError, KeyError) as cause:
                raise GraphError(usd.Attribute.GetPath(attr), *cause.args) from cause
    except CycleError as cause:
        raise GraphError(usd.Attribute.GetPath(roots[0]), "cyclic shader connections", tuple(map(usd.Attribute.GetPath, cause.args[1]))) from cause
    return tuple(lowered[root].term for root in roots)


def _planner(*, copy_textures: bool) -> Callable[[object], Outcome[_Material]]:
    registry = sdr.Registry()
    config = PyOpenColorIO.GetCurrentConfig()
    shader_kind = bpy.types.ShaderNodeBsdfOpenPBR
    scene = bpy.context.scene
    mx = import_module("MaterialX")
    library = mx.createDocument()
    search = mx.getDefaultDataSearchPath()
    mx.loadLibraries(tuple(map(mx.FilePath, mx.getDefaultDataLibraryFolders())), search, library)
    units = mx.LinearUnitConverter.create(library.getUnitTypeDef("distance")).getUnitScale()
    scene_scale = length_scale(scene.unit_settings) if scene is not None else units["meter"]
    with bpy.data.temp_data() as data:
        node = data.node_groups.new(shader_kind.__name__, rna_definition(bpy.types.ShaderNodeTree).identifier).nodes.new(rna_definition(shader_kind).identifier)
        sockets = {socket.identifier.lower().replace(" ", "_"): (socket.identifier, socket.type) for socket in node.inputs}

    @cache
    def document(path: str, /) -> "Document":
        source: Document = mx.createDocument()
        mx.readFromXmlFile(source, mx.FilePath(path), search)
        source.setDataLibrary(library)
        return source

    def distance_unit(attr: object, /) -> str:
        declared = usd.Attribute.GetCustomDataByKey(attr, "unit")
        if isinstance(declared, str):
            return declared
        layer = authored_layer(attr)
        path = str(sdf.Layer.realPath.__get__(layer))
        if not path or sdf.Layer.GetFileFormat(layer) != sdf.FileFormat.FindByExtension("mtlx"):
            return ""
        source = document(path)
        spec = next(spec for spec in usd.Attribute.GetPropertyStack(attr) if spec.layer == layer)
        names = spec.path.GetPrimPath().pathString.strip("/").split("/")
        original = next((node for index in range(len(names)) if isinstance(node := source.getDescendant("/".join(names[index:])), mx.Node)), None)
        if not isinstance(original, mx.Node):
            return ""
        match shade.Input(attr), original.getCategory():
            case port, "surfacematerial" if port:
                fields = (node.getInput(port.GetBaseName()) for node in mx.getShaderNodes(original))
            case port, _ if port:
                fields = (original.getInput(port.GetBaseName()),)
            case _, "constant":
                fields = (original.getInput("value"),)
            case _:
                fields = (original.getOutput(shade.Output(attr).GetBaseName()),)
        match tuple(dict.fromkeys(value.getActiveUnit() for value in fields if value and value.getActiveUnit())):
            case (str(unit),):
                return unit
            case ():
                return ""
            case units:
                raise GraphError(usd.Attribute.GetPath(attr), "ambiguous MaterialX distance units", units)

    @cache
    def charts(stage: object, /) -> frozenset[str]:
        return frozenset(
            uv.GetPrimvarName() for prim in usd.Stage.Traverse(stage) if geom.Mesh(prim) for uv in geom.PrimvarsAPI(prim).GetPrimvarsWithValues() if uv.GetTypeName() == TYPES.TexCoord2fArray
        )

    def terminal(output: object, /) -> tuple[object, ...]:
        match tuple(shade.Output.GetValueProducingAttributes(output, shaderOutputsOnly=True)) if output else ():
            case () if not output or not shade.Output.GetAttr(output).GetConnections():
                return ()
            case (producer,):
                return (producer,)
            case sources:
                raise GraphError(shade.Output.GetAttr(output).GetPath(), "expected one composed shader producer", sources)

    @cache
    def planned(prim: object, /) -> Outcome[_Material]:
        material = shade.Material(prim)
        try:
            roots = terminal(material.GetSurfaceOutput(CONTEXT))
            if not roots:
                return Error(Fault.of(Reason.ABSENT, str(material.GetPath()), member="MaterialX surface output"))
            volume = terminal(material.GetVolumeOutput(CONTEXT))
            if volume:
                return Error(Fault.of(Reason.OUTSIDE, str(usd.Attribute.GetPath(volume[0])), member="editable MaterialX volume"))
            relief = terminal(material.GetDisplacementOutput(CONTEXT))
            stage = shade.Material.GetPrim(material).GetStage()
            match _graph(registry, (*roots, *relief), sockets, config, library, units, distance_unit, charts(stage), scene_scale, copy_textures=copy_textures):
                case (Expr(socket_type=bpy.types.NodeSocketShader) as shader,):
                    return Ok(_Material(shader))
                case (Expr(socket_type=bpy.types.NodeSocketShader) as shader, Expr(socket_type=bpy.types.NodeSocketVector) as offset):
                    return Ok(_Material(shader, offset))
                case _:
                    return Error(Fault.of(Reason.OUTSIDE, str(usd.Attribute.GetPath(roots[0])), member="editable MaterialX material terminals"))
        except (GraphError, KeyError, RuntimeError, TypeError) as cause:
            return Error(Fault.of(Reason.OUTSIDE, str(material.GetPath()), cause, member="editable OpenPBR graph"))

    return planned


def _installed(material: bpy.types.Material, node: _Material, identity: Identity, /, *, localize: Callable[[str], tuple[str, bool]] | None = None) -> Outcome[bpy.types.Material]:
    def install(tree: bpy.types.ShaderNodeTree, /) -> Outcome[bpy.types.Material]:
        before = frozenset(tree.nodes)
        if any(isinstance(held, bpy.types.ShaderNodeOutputMaterial) and held.inputs is not None and any(socket.is_linked for socket in held.inputs) for held in before):
            return Error(Fault.of(Reason.OUTSIDE, material, "a connected material output", member="an unbound material output"))
        with ExitStack() as changes:
            changes.callback(lambda: seq.iter(tree.nodes.remove)(tuple(held for held in tree.nodes if held not in before)))
            planned = Ok(node) if localize is None else attempt(material, _textures, node, localize)
            return retained(
                planned.bind(
                    lambda localized: surface(
                        material, localized.surface, identity, displacement=localized.displacement, method="DISPLACEMENT" if localized.displacement is not None else None, scope=Some(changes)
                    )
                ).bind(lambda built: arrange_tree(tree, identity).map(lambda _: built) if not before else Ok(built)),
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
