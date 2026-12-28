"""Socket expressions, arithmetic, and value shapes."""

from collections.abc import Hashable, Mapping
from functools import cached_property, partialmethod
from types import MappingProxyType
from typing import Annotated, Final, Literal, TYPE_CHECKING, TypeIs

import bpy
from expression import NOTHING, Option, Some
import msgspec.structs

from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.values import Value
from rasm.nodes.graphs.content import NodeSettings
from rasm.nodes.graphs.topology import End, Membered, Members, NodeGroup
from rasm.nodes.interfaces.menus import MenuItems
from rasm.nodes.interfaces.sockets import base_socket, DATA_TYPES, StructureType
from rasm.nodes.interfaces.stock import static_kind
from rasm.nodes.interfaces.zones import ZONE_INPUTS
from rasm.records.fields import Identifier

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

BLENDS: Final[Mapping[str, str]] = MappingProxyType({"ADD": "ADD", "DIVIDE": "DIVIDE", "MAXIMUM": "LIGHTEN", "MINIMUM": "DARKEN", "MULTIPLY": "MULTIPLY", "SUBTRACT": "SUBTRACT"})
OUTPUTS: Final[Mapping[str | int, type[bpy.types.NodeSocket]]] = MappingProxyType({
    "Color": bpy.types.NodeSocketColor,
    **dict.fromkeys(("Hit Normal", "Hit Position", "Normal", "Position", "Vector"), bpy.types.NodeSocketVector),
})
SCALAR_OPERANDS: Final[Mapping[object, int]] = MappingProxyType({"REFRACT": 2, "SCALE": 1})
SCALAR_SOCKETS: Final = (bpy.types.NodeSocketBool, bpy.types.NodeSocketInt, bpy.types.NodeSocketFloat)
TURNS: Final[Mapping[object, str]] = MappingProxyType({None: "EULER_XYZ", (1.0, 0.0, 0.0): "X_AXIS", (0.0, 1.0, 0.0): "Y_AXIS", (0.0, 0.0, 1.0): "Z_AXIS"})
VECTOR_OPERATIONS: Final = frozenset(item.identifier for item in Descriptor.of(bpy.types.ShaderNodeVectorMath, ("operation",), bpy.types.EnumProperty).prop.enum_items)

# --- [TYPES] ----------------------------------------------------------------------------

type Component = Literal["X", "Y", "Z", "Red", "Green", "Blue", "Alpha"]
type Scalar = Expr | End | float
type Term = Expr | End | Value

if TYPE_CHECKING:
    type Input[T] = T | Expr | End
else:
    type Input[T] = Annotated[T, "Value that codecs and panels hold, or the expression a graph reads in its place"]


class Expr(Membered, frozen=True, kw_only=True, eq=False, dict=True):
    """Output socket of one desired node over term inputs, supporting arithmetic, vector/color components, kept roots, and zone pairing."""

    kind: type[bpy.types.Node]
    inputs: tuple[tuple[str | int, Term], ...] = ()
    content: Option[NodeGroup | NodeSettings] = NOTHING
    socket: str | int = "Value"
    socket_type: type[bpy.types.NodeSocket] = bpy.types.NodeSocketFloat
    structure_type: StructureType = "AUTO"
    key: Option[Identifier] = NOTHING
    kept: tuple["Expr", ...] = ()
    paired: Option["Expr"] = NOTHING
    region: Hashable | None = None
    _origin: "Expr | None" = None

    def __post_init__(self) -> None:
        """Uses a base socket class and preserves region and private group occurrences across projections."""
        if self.socket_type not in DATA_TYPES:
            msgspec.structs.force_setattr(self, "socket_type", base_socket(self.socket_type))
        group = self.content.to_optional()
        if self.region is None and (self.kind in ZONE_INPUTS or (isinstance(group, NodeGroup) and not group.single)):
            msgspec.structs.force_setattr(self, "region", object())

    @classmethod
    def of(
        cls,
        kind: type[bpy.types.Node],
        /,
        *operands: Term,
        socket: str | int = 0,
        socket_type: type[bpy.types.NodeSocket] | None = None,
        structure_type: StructureType = "AUTO",
        members: Members = MappingProxyType({}),
    ) -> "Expr":
        """Builds a native node over its enabled inputs in order and selects an output."""
        shape = socket_type or output_shape(kind, socket)
        return cls(kind=kind, inputs=tuple(enumerate(operands)), socket=socket, socket_type=shape, structure_type=structure_type, members=members)

    @property
    def declaration(self) -> tuple[object, ...]:
        """What outputs of one node have in common."""
        return self.kind, self.inputs, self.members, self.content, self.paired, self.key, self.region

    @cached_property
    def occurrence(self) -> "Expr":
        """Declaration shared by sibling outputs."""
        origin = self._origin
        return origin if origin is not None and self.declaration == origin.declaration else self

    # --- [ARITHMETIC]

    def _combined(self, operation: "rna_enums.NodeMathItems", /, *others: Term, reflected: bool = False) -> "Expr":
        return elementwise(operation, *others, self) if reflected else elementwise(operation, self, *others)

    __add__ = partialmethod(_combined, "ADD")
    __radd__ = partialmethod(_combined, "ADD", reflected=True)
    __sub__ = partialmethod(_combined, "SUBTRACT")
    __rsub__ = partialmethod(_combined, "SUBTRACT", reflected=True)
    __mul__ = partialmethod(_combined, "MULTIPLY")
    __rmul__ = partialmethod(_combined, "MULTIPLY", reflected=True)
    __truediv__ = partialmethod(_combined, "DIVIDE")
    __rtruediv__ = partialmethod(_combined, "DIVIDE", reflected=True)
    __pow__ = partialmethod(_combined, "POWER")
    __rpow__ = partialmethod(_combined, "POWER", reflected=True)
    __mod__ = partialmethod(_combined, "FLOORED_MODULO")
    __rmod__ = partialmethod(_combined, "FLOORED_MODULO", reflected=True)
    __lt__ = partialmethod(_combined, "LESS_THAN")
    __gt__ = partialmethod(_combined, "GREATER_THAN")
    __neg__ = partialmethod(_combined, "MULTIPLY", -1.0)
    __abs__ = partialmethod(_combined, "ABSOLUTE")

    # --- [OUTPUTS]

    def __getitem__(self, component: Component) -> "Expr":
        """Reads one vector or color component."""
        match component:
            case "X" | "Y" | "Z":
                return self._vector_components.at(component, bpy.types.NodeSocketFloat)
            case "Alpha" if self.kind is bpy.types.ShaderNodeCombineColor:
                alpha = next((value for address, value in self.inputs if address in {"Alpha", 3}), 1.0)
                return alpha if isinstance(alpha, Expr) else math("MULTIPLY", alpha, 1.0)
            case "Alpha" if self.kind in {bpy.types.ShaderNodeTexImage, bpy.types.ShaderNodeVertexColor, bpy.types.ShaderNodeAttribute}:
                return self.at("Alpha", bpy.types.NodeSocketFloat)
            case _:
                return self._color_components.at(component, bpy.types.NodeSocketFloat)

    @cached_property
    def _color_components(self) -> "Expr":
        return Expr.of(bpy.types.ShaderNodeSeparateColor, self, members={"mode": "RGB"})

    @cached_property
    def _vector_components(self) -> "Expr":
        return Expr.of(bpy.types.ShaderNodeSeparateXYZ, self)

    def at(self, socket: str | int, socket_type: type[bpy.types.NodeSocket] | None = None, /, *, structure_type: StructureType | None = None) -> "Expr":
        """Reads an output of this declaration, preserving any known native type and structure."""
        origin = self.occurrence
        shape: type[bpy.types.NodeSocket]
        structure: StructureType
        match self.content:
            case _ if socket == self.socket:
                shape, structure = self.socket_type, self.structure_type
            case Some(NodeGroup(interface=interface)) if (port := next((port for index, port in enumerate(interface.socket_items("OUTPUT")) if socket in {port.key, index}), None)) is not None:
                shape, structure = port.refined, port.structure_type or "AUTO"
            case Some(MenuItems()):
                shape, structure = (origin.socket_type, origin.structure_type) if socket in {0, "Output"} else (bpy.types.NodeSocketBool, "AUTO")
            case _:
                shape, structure = output_shape(self.kind, socket), "AUTO"
        return msgspec.structs.replace(self, socket=socket, socket_type=socket_type or shape, structure_type=structure_type or structure, _origin=origin)

    def keyed(self, key: Identifier) -> "Expr":
        """Returns the same node under a stable key."""
        return msgspec.structs.replace(self, key=Some(key))

    def keeping(self, *roots: "Expr") -> "Expr":
        """Returns the same node holding `roots` in every graph it lowers into."""
        return msgspec.structs.replace(self, kept=(*self.kept, *roots))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [ARITHMETIC]


def elementwise(operation: "rna_enums.NodeMathItems", /, *operands: Term) -> Expr:
    """Computes an operation on every component of the shape its operands take, by Math, Vector Math or Mix, colors compared by luminance."""
    match widest(*operands):
        case bpy.types.NodeSocketVector if componentwise(operation):
            return vector(operation, *operands)
        case bpy.types.NodeSocketColor if (blend := BLENDS.get(operation)) is not None:
            return mixed(1.0, *operands, blend=blend)
        case bpy.types.NodeSocketColor if operation in {"GREATER_THAN", "LESS_THAN"}:
            return math(operation, *operands)
        case bpy.types.NodeSocketVector | bpy.types.NodeSocketColor as shape:
            raise TypeError(f"{shape.__name__} operands hold no component-wise {operation}")
        case _:
            return math(operation, *operands)


def componentwise(operation: str, /) -> TypeIs["rna_enums.NodeVecMathItems"]:
    """Whether Vector Math computes an operation on every component."""
    return operation in VECTOR_OPERATIONS


def math(operation: "rna_enums.NodeMathItems", /, *operands: Term, clamp: bool = False) -> Expr:
    """Builds Math node of one operation over its enabled inputs in order."""
    return Expr.of(bpy.types.ShaderNodeMath, *operands, socket="Value", members={"operation": operation, "use_clamp": clamp})


def vector(operation: "rna_enums.NodeVecMathItems", /, *operands: Term) -> Expr:
    """Builds Vector Math node of one operation over its enabled inputs in order."""
    socket, shape = ("Value", bpy.types.NodeSocketFloat) if operation in {"DOT_PRODUCT", "DISTANCE", "LENGTH"} else ("Vector", bpy.types.NodeSocketVector)
    broadcast = (operand if index == SCALAR_OPERANDS.get(operation) else broadcast_term(operand, bpy.types.NodeSocketVector) for index, operand in enumerate(operands))
    return Expr.of(bpy.types.ShaderNodeVectorMath, *broadcast, members={"operation": operation}, socket=socket, socket_type=shape)


def mixed(
    factor: Term,
    a: Term,
    b: Term,
    /,
    *,
    blend: str = "MIX",
    socket_type: type[bpy.types.NodeSocket] | None = None,
    factor_mode: Literal["UNIFORM", "NON_UNIFORM"] | None = None,
    clamp_factor: bool | None = None,
    clamp_result: bool | None = None,
) -> Expr:
    """Mixes `a` at factor 0 into `b` at factor 1 in the operands' shape or a stated one, a vector factor weighing each component."""
    carrier = base_socket(socket_type or widest(a, b))
    shape = bpy.types.NodeSocketFloat if carrier in SCALAR_SOCKETS else carrier
    mode = "NON_UNIFORM" if factor_mode is None and shape is bpy.types.NodeSocketVector and widest(factor) is shape else factor_mode
    weights = broadcast_term(factor, shape) if mode == "NON_UNIFORM" else factor
    settings = {name: value for name, value in (("factor_mode", mode), ("clamp_factor", clamp_factor), ("clamp_result", clamp_result)) if value is not None}
    return Expr.of(bpy.types.ShaderNodeMix, weights, broadcast_term(a, shape), broadcast_term(b, shape), members={"data_type": DATA_TYPES[shape], "blend_type": blend, **settings}, socket_type=shape)


def clamped(value: Term, low: Scalar = 0.0, high: Scalar = 1.0, /) -> Expr:
    """Holds every component between two limits, the unit interval unless others are given."""
    match widest(value), low, high:
        case shape, 0.0, 1.0 if shape in SCALAR_SOCKETS:
            return math("ADD", value, 0.0, clamp=True)
        case _:
            return elementwise("MINIMUM", elementwise("MAXIMUM", value, low), high)


def positive(value: Term, /) -> Expr:
    """Holds every component at or above zero."""
    return elementwise("MAXIMUM", value, 0.0)


def float_to_int(value: Scalar, /, *, rounding_mode: "rna_enums.NodeFloatToIntItems" = "ROUND") -> Expr:
    """Round a scalar to an integer using the chosen rounding mode."""
    return Expr.of(bpy.types.FunctionNodeFloatToInt, value, members={"rounding_mode": rounding_mode}, socket_type=bpy.types.NodeSocketInt)


def integer_math(operation: "rna_enums.NodeIntegerMathItems", /, *operands: Term) -> Expr:
    """Apply integer arithmetic to enabled operands in socket order."""
    return Expr.of(bpy.types.FunctionNodeIntegerMath, *operands, members={"operation": operation}, socket_type=bpy.types.NodeSocketInt)


def boolean_math(operation: "rna_enums.NodeBooleanMathItems", /, *operands: Term) -> Expr:
    """Apply Boolean logic to enabled operands in socket order."""
    return Expr.of(bpy.types.FunctionNodeBooleanMath, *operands, members={"operation": operation}, socket_type=bpy.types.NodeSocketBool)


# --- [COMPONENTS]


def xyz(x: Scalar = 0.0, y: Scalar = 0.0, z: Scalar = 0.0) -> Expr:
    """Builds Combine XYZ vector of three scalars."""
    return Expr(kind=bpy.types.ShaderNodeCombineXYZ, inputs=(("X", x), ("Y", y), ("Z", z)), socket="Vector", socket_type=bpy.types.NodeSocketVector)


def rgba(red: Scalar, green: Scalar, blue: Scalar, alpha: Scalar = 1.0) -> Expr:
    """Combines RGB channels and carries opacity as a separate term for shader trees."""
    opacity = () if alpha == 1.0 else (("Alpha", alpha),)
    return Expr(kind=bpy.types.ShaderNodeCombineColor, inputs=(("Red", red), ("Green", green), ("Blue", blue), *opacity), members={"mode": "RGB"}, socket=0, socket_type=bpy.types.NodeSocketColor)


def rotated(value: Term, turn: Term, axis: Term = (0.0, 0.0, 1.0), /, *, center: Term = None, inverted: bool = False) -> Expr:
    """Turns a vector counterclockwise by an angle about an axis, or by three XYZ Euler angles about none."""
    mode = TURNS.get(axis, "AXIS_ANGLE")
    given = (("Vector", value), ("Center", center), ("Axis", axis if mode == "AXIS_ANGLE" else None), ("Rotation" if mode == "EULER_XYZ" else "Angle", turn))
    return Expr(
        kind=bpy.types.ShaderNodeVectorRotate,
        inputs=tuple((address, term) for address, term in given if term is not None),
        members={"rotation_type": mode, "invert": inverted},
        socket="Vector",
        socket_type=bpy.types.NodeSocketVector,
    )


# --- [SHAPES]


def widest(*terms: Term) -> type[bpy.types.NodeSocket]:
    """Returns the first carrier of several components, or the widest number among the terms."""

    def carrier(term: Term) -> type[bpy.types.NodeSocket]:
        match term:
            case Expr(socket_type=shape):
                return shape
            case bool():
                return bpy.types.NodeSocketBool
            case int():
                return bpy.types.NodeSocketInt
            case str():
                return bpy.types.NodeSocketString
            case (_, _, _):
                return bpy.types.NodeSocketVector
            case (_, _, _, _):
                return bpy.types.NodeSocketColor
            case _:
                return bpy.types.NodeSocketFloat

    shapes = tuple(map(carrier, terms))
    composite = tuple(shape for shape in shapes if shape not in SCALAR_SOCKETS)
    return composite[0] if composite else max(shapes, key=SCALAR_SOCKETS.index, default=bpy.types.NodeSocketFloat)


def output_shape(kind: type[bpy.types.Node], socket: str | int, /) -> type[bpy.types.NodeSocket]:
    """Carrier of an output by its static declaration, else by the name stock nodes share for it."""
    return static_kind(kind, socket, output=True) or OUTPUTS.get(socket, bpy.types.NodeSocketFloat)


def broadcast_term(term: Term, socket_type: type[bpy.types.NodeSocket]) -> Term:
    """Writes a numeric constant in the components of a vector or color as Blender converts it, color opacity reading 1."""
    match term, socket_type:
        case bool(), bpy.types.NodeSocketInt:
            return int(term)
        case (int() | float() as x, int() | float() as y, int() | float() as z, *_), bpy.types.NodeSocketVector:
            return (x, y, z)
        case (int() | float() as x, int() | float() as y, int() | float() as z), bpy.types.NodeSocketColor:
            return (x, y, z, 1.0)
        case (int() | float()) as value, bpy.types.NodeSocketVector:
            return (value, value, value)
        case (int() | float()) as value, bpy.types.NodeSocketColor:
            return (value, value, value, 1.0)
        case _:
            return term


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "Component",
    "Expr",
    "Input",
    "Scalar",
    "Term",
    "boolean_math",
    "broadcast_term",
    "clamped",
    "float_to_int",
    "integer_math",
    "math",
    "mixed",
    "positive",
    "rgba",
    "rotated",
    "vector",
    "widest",
    "xyz",
]
