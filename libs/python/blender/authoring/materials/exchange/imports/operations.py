"""Blender shader expressions for MaterialX values, arithmetic, normals and closure mixing."""

from collections.abc import Callable, Mapping
from functools import partial
from itertools import chain
from math import e, pi
from types import MappingProxyType
from typing import Final, Literal

import bpy
from msgspec import Struct
from msgspec.structs import replace

from rasm.materials.surfaces.closures import mix_shader
from rasm.materials.surfaces.factors import product
from rasm.materials.surfaces.normals import bump, tangent_normal, uv_frame
from rasm.nodes.expressions.terms import Expr, math, rgba, Scalar, Term, typed_mix, vector, xyz
from rasm.textures.errors import MaterialXError
from rasm.textures.materialx.graph import component_count, component_index

# --- [CONSTANTS] ----------------------------------------------------------------------------

FRAME_AXES: Final = ("tangent", "bitangent", "normal")
VALUE_INPUTS: Final[Mapping[str, tuple[str, ...]]] = MappingProxyType({
    "mix": ("fg", "bg"),
    "rotate2d": ("in",),
    "rotate3d": ("in",),
    **dict.fromkeys(("ifequal", "ifgreater", "ifgreatereq"), ("in1", "in2")),
})


# --- [MODELS] -------------------------------------------------------------------------------


class HeightField(Struct, frozen=True):
    """Height and gain that a normal map turns into a bump."""

    height: Term
    strength: Term


class Opinion(Struct, frozen=True):
    """Color space and unit a scene description states beside a value."""

    space: str = ""
    inherited_space: str = ""
    unit: str = ""


class PortValue(Struct, frozen=True):
    """Translated MaterialX value with its components and the UV charts behind it.

    Attributes:
        value: Expression, literal, or height waiting for its normal map.
        components: Scalar components where the expression alone loses one.
        coordinates: UV charts the value places, an empty name for the active one and `None` for any other origin.
        samples: UV charts of the images the value reads.
        opinion: Scene description metadata of the value's own attribute.
        encoding: Color space of a file name's MaterialX scope.
        unit: MaterialX distance unit.
    """

    value: Term | HeightField
    components: tuple[Scalar, ...] = ()
    coordinates: frozenset[str | None] = frozenset()
    samples: frozenset[str | None] = frozenset()
    opinion: Opinion | None = None
    encoding: str = ""
    unit: str = ""

    @property
    def term(self) -> Term:
        """Expression or literal, refusing a height outside a normal map."""
        match self.value:
            case HeightField():
                raise MaterialXError("heighttonormal requires its Blender normalmap consumer")
            case value:
                return value

    def channel(self, index: int, /) -> Scalar:
        """Reads one scalar component."""
        match self.term, index:
            case _, position if position < len(self.components):
                return self.components[position]
            case Expr(socket_type=bpy.types.NodeSocketColor) as term, position if position < 3:
                return term[("Red", "Green", "Blue")[position]]
            case Expr(socket_type=bpy.types.NodeSocketVector) as term, position if position < 3:
                return term[("X", "Y", "Z")[position]]
            case tuple(components), position if position < len(components) and isinstance(value := components[position], float):
                return value
            case term, 0:
                return scalar_term(term)
            case _:
                raise MaterialXError("missing MaterialX component", index)


# --- [OPERATIONS] ---------------------------------------------------------------------------


# --- [VALUES]


def scalar_term(term: Term, /) -> Scalar:
    """Narrows a term to a scalar operand."""
    match term:
        case Expr() | float():
            return term
        case bool() | int():
            return float(term)
        case _:
            raise MaterialXError("expected a MaterialX scalar", term)


def packed_value(components: tuple[Scalar, ...], /, *, color: bool) -> PortValue:
    """Combines scalar components into a vector or color, keeping each component readable."""
    match components:
        case (value,):
            return PortValue(value)
        case (x, y):
            return PortValue(xyz(x, y), components)
        case (x, y, z) | (x, y, z, _):
            return PortValue(rgba(x, y, z, *components[3:]) if color else xyz(x, y, z), components)
        case _:
            raise MaterialXError("unsupported MaterialX width", len(components))


# --- [NORMALS]


def shading_frame(axis: str, chart: str = "", /) -> Expr:
    """Reads the shading normal, or the tangent or bitangent of a UV chart."""
    match axis:
        case "normal":
            return Expr.of(bpy.types.ShaderNodeNewGeometry, socket="Normal", socket_type=bpy.types.NodeSocketVector)
        case "tangent":
            return uv_frame(chart)[1]
        case _:
            return tangent_normal((0.5, 1.0, 0.5, 1.0), uv_map=chart)


def normal_map(
    inputs: Mapping[str, PortValue], gain_width: int, chart: str, /, *, base: Literal["ORIGINAL", "DISPLACED"] | None = None, invert: object = None, filter_width: object = None
) -> PortValue:
    """Reconstruct height, tangent-space or explicitly oriented normal inputs."""
    sample, scale = (inputs[key] for key in ("in", "scale"))
    normal, tangent, bitangent = (inputs[key].term for key in ("normal", "tangent", "bitangent"))
    unidentified = frozenset((None,))
    if isinstance(sample.value, HeightField) and gain_width == 1 and tangent is None and bitangent is None and isinstance(invert, bool):
        distance = scale.term
        return PortValue(
            bump(
                sample.value.height,
                distance=product(distance, -1.0) if invert else distance,
                strength=sample.value.strength,
                normal=normal,
                filter_width=float(filter_width) if isinstance(filter_width, int | float) else None,
                invert=invert,
            ),
            coordinates=unidentified,
        )
    flat = (0.5, 0.5, 1.0)
    gains = xyz(scale.channel(0), scale.channel(gain_width - 1), 1.0)
    mask = math("GREATER_THAN", vector("DOT_PRODUCT", sample.term, sample.term), 0.0)
    encoded = vector("MULTIPLY_ADD", vector("SUBTRACT", sample.term, flat), vector("SCALE", gains, mask), flat)
    authored = tangent, bitangent, normal
    match authored:
        case (None, None, None):
            return PortValue(tangent_normal(encoded, uv_map=chart, base=base), coordinates=unidentified)
        case _:
            signed = PortValue(vector("MULTIPLY_ADD", encoded, (2.0, 2.0, 2.0), (-1.0, -1.0, -1.0)))
            x, y, z = (vector("SCALE", term if term is not None else shading_frame(axis, chart), signed.channel(index)) for index, (axis, term) in enumerate(zip(FRAME_AXES, authored, strict=True)))
            return PortValue(vector("NORMALIZE", vector("ADD", vector("ADD", x, y), z)), coordinates=unidentified)


# --- [CLOSURES]


def mixed_values(factor: Term, back: Term, front: Term, /) -> Term:
    """Mixes numbers without clamping, or closures where an absent side is black."""
    match back, front:
        case Expr(socket_type=bpy.types.NodeSocketShader), Expr(socket_type=bpy.types.NodeSocketShader):
            return mix_shader(factor, back, front)
        case (Expr(socket_type=bpy.types.NodeSocketShader), None) | (None, Expr(socket_type=bpy.types.NodeSocketShader)):
            return Expr.of(bpy.types.ShaderNodeMixShader, factor, back, front, socket_type=bpy.types.NodeSocketShader)
        case None, None:
            return None
        case _:
            native = typed_mix(bpy.types.NodeSocketFloat, factor, back, front, blend="MIX")
            return replace(native, members={**native.members, "clamp_factor": False})


def added_shaders(*closures: Term) -> Term:
    """Adds the present closures."""
    match tuple(closure for closure in closures if closure is not None):
        case ():
            return None
        case (closure,):
            return closure
        case present:
            return Expr.of(bpy.types.ShaderNodeAddShader, *present, socket_type=bpy.types.NodeSocketShader)


# --- [ARITHMETIC]


def rotated(value: Term, amount: Term, axis: Term = (0.0, 0.0, 1.0), /) -> Expr:
    """Rotates a vector by MaterialX's clockwise degrees."""
    return Expr(
        kind=bpy.types.ShaderNodeVectorRotate,
        inputs=(("Vector", value), ("Axis", axis), ("Angle", product(amount, -pi / 180.0))),
        members={"rotation_type": "AXIS_ANGLE"},
        socket=0,
        socket_type=bpy.types.NodeSocketVector,
    )


VECTOR_OPERATIONS: Final[Mapping[str, Callable[[*tuple[Term, ...]], Expr]]] = MappingProxyType({
    **{mode.lower(): partial(vector, mode) for mode in ("ADD", "SUBTRACT", "MULTIPLY", "DIVIDE", "NORMALIZE", "DISTANCE")},
    "absval": partial(vector, "ABSOLUTE"),
    "dotproduct": partial(vector, "DOT_PRODUCT"),
    "crossproduct": partial(vector, "CROSS_PRODUCT"),
    "magnitude": partial(vector, "LENGTH"),
    "min": partial(vector, "MINIMUM"),
    "max": partial(vector, "MAXIMUM"),
})
SCALAR_OPERATIONS: Final[Mapping[str, Callable[[*tuple[Term, ...]], Term]]] = MappingProxyType({
    **{mode.lower(): partial(math, mode) for mode in ("ADD", "SUBTRACT", "MULTIPLY", "DIVIDE", "POWER", "FLOOR", "CEIL", "SQRT", "SIGN", "ROUND", "TRUNC")},
    "atan2": partial(math, "ARCTAN2"),
    "absval": partial(math, "ABSOLUTE"),
    "min": partial(math, "MINIMUM"),
    "max": partial(math, "MAXIMUM"),
    "sin": partial(math, "SINE"),
    "cos": partial(math, "COSINE"),
    "tan": partial(math, "TANGENT"),
    "asin": partial(math, "ARCSINE"),
    "acos": partial(math, "ARCCOSINE"),
    "exp": partial(math, "EXPONENT"),
    "modulo": partial(math, "FLOORED_MODULO"),
    "clamp": partial(Expr.of, bpy.types.ShaderNodeClamp),
    "remap": partial(Expr.of, bpy.types.ShaderNodeMapRange, members={"clamp": False}),
})


def _scalar(name: str, *terms: Term) -> Term:
    match name, terms:
        case "smoothstep", (value, low, high):
            return Expr.of(bpy.types.ShaderNodeMapRange, value, low, high, 0.0, 1.0, members={"interpolation_type": "SMOOTHSTEP"})
        case "mix", (front, back, factor):
            return mixed_values(factor, back, front)
        case "ln", (value,):
            return math("LOGARITHM", value, e)
        case "invert", (value, amount):
            return math("SUBTRACT", amount, value)
        case (("ifequal" | "ifgreater" | "ifgreatereq"), (left, right, held, other)):
            match name:
                case "ifequal":
                    condition = math("COMPARE", left, right, 0.0)
                case "ifgreater":
                    condition = math("GREATER_THAN", left, right)
                case _:
                    condition = math("SUBTRACT", 1.0, math("LESS_THAN", left, right))
            return mixed_values(condition, other, held)
        case _ if (operation := SCALAR_OPERATIONS.get(name)) is not None:
            return operation(*terms)
        case _:
            raise MaterialXError("unsupported scalar operation", name, len(terms))


def native_operation(name: str, output: str, kind: str, inputs: Mapping[str, PortValue], widths: Mapping[str, int], /) -> PortValue:
    """Translate a MaterialX operation into native nodes, splitting components for scalar inputs."""
    size, color = component_count(kind), kind.startswith("color")
    values = {key: value.term for key, value in inputs.items()}
    width = widths.get("in", 0)
    channel = component_index(name, output, width, index=values.get("index"))
    carriers = tuple(inputs[key] for key in VALUE_INPUTS.get(name, inputs))
    coordinates = frozenset(chain.from_iterable(value.coordinates for value in carriers))
    samples = frozenset(chain.from_iterable(value.samples for value in carriers))
    unidentified = frozenset((None,))

    def carried(value: PortValue) -> PortValue:
        return replace(value, coordinates=coordinates, samples=samples)

    match name, values:
        case "constant", _:
            return inputs["value"]
        case _, _ if channel is not None:
            return carried(PortValue(inputs["in"].channel(channel)))
        case "combine2" | "combine3" | "combine4", _:
            return carried(packed_value(tuple(map(scalar_term, values.values())), color=color))
        case "switch", {"which": (int() | float()) as selection}:
            return inputs.get(f"in{int(selection) + 1}", inputs["in1"])
        case "convert", {"in": value} if width == size == 1:
            match kind, value:
                case "boolean", bool() | int() | float():
                    return PortValue(bool(value))
                case "boolean", _:
                    return carried(PortValue(math("SUBTRACT", 1.0, math("COMPARE", value, 0.0, 0.0))))
                case "integer", bool() | int() | float():
                    return PortValue(int(value))
                case "integer", _:
                    return carried(PortValue(math("TRUNC", value)))
                case _, _:
                    return carried(PortValue(scalar_term(value)))
        case "texcoord", {"index": 0}:
            return PortValue(uv_frame("")[0], coordinates=frozenset(("",)))
        case "geompropvalue", {"geomprop": str(attribute), "default": 0 | (0.0, 0.0, 0.0) | (0.0, 0.0, 0.0, 0.0) | (0.0, 0.0, 0.0, 1.0)} if attribute and (0 < size < 4 or color):
            socket, shape = ("Color", bpy.types.NodeSocketColor) if color else ("Factor", bpy.types.NodeSocketFloat) if size == 1 else ("Vector", bpy.types.NodeSocketVector)
            node = Expr.of(bpy.types.ShaderNodeAttribute, socket=socket, socket_type=shape, members={"attribute_name": attribute, "attribute_type": "GEOMETRY"})
            components = (*(PortValue(node).channel(index) for index in range(3)), node.at("Alpha")) if size == 4 else ()
            return PortValue(node, components, coordinates=unidentified)
        case "position", {"space": "object"}:
            return PortValue(Expr.of(bpy.types.ShaderNodeTexCoord, socket="Object", socket_type=bpy.types.NodeSocketVector), coordinates=unidentified)
        case "position", {"space": "world"}:
            return PortValue(Expr.of(bpy.types.ShaderNodeNewGeometry, socket="Position", socket_type=bpy.types.NodeSocketVector), coordinates=unidentified)
        case ("normal", {"space": "world"}) | ("tangent" | "bitangent", {"space": "world", "index": 0}):
            return PortValue(shading_frame(name), coordinates=unidentified)
        case (("rotate2d" | "rotate3d"), _):
            return carried(PortValue(rotated(*values.values())))
        case "transformnormal" | "transformvector" | "transformpoint", {"in": term, "fromspace": str(origin), "tospace": str(target)} if {origin, target} <= {"world", "object"}:
            return carried(
                PortValue(
                    Expr.of(
                        bpy.types.ShaderNodeVectorTransform,
                        term,
                        socket_type=bpy.types.NodeSocketVector,
                        members={"vector_type": name.removeprefix("transform").upper(), "convert_from": origin.upper(), "convert_to": target.upper()},
                    )
                )
            )
        case _, _ if name in VECTOR_OPERATIONS and not color and max(widths.values(), default=0) in {2, 3} and (size == 3 or name not in SCALAR_OPERATIONS):
            return carried(PortValue(VECTOR_OPERATIONS[name](*values.values())))
        case _, _ if size <= 1:
            return carried(PortValue(_scalar(name, *values.values())))
        case _, _ if size > 1 and max(widths.values(), default=0) <= size:
            rows = (tuple(value.channel(index) if widths[key] > 1 else value.term for key, value in inputs.items()) for index in range(size))
            return carried(packed_value(tuple(scalar_term(_scalar(name, *row)) for row in rows), color=color))
        case _:
            raise MaterialXError("unsupported MaterialX operation", name, output, widths)


# --- [EXPORTS] ------------------------------------------------------------------------------

__all__ = ["FRAME_AXES", "HeightField", "Opinion", "PortValue", "added_shaders", "mixed_values", "native_operation", "normal_map", "packed_value", "shading_frame"]
