"""Socket expressions, arithmetic, and value shapes."""

from collections.abc import Hashable, Iterable, Mapping
from functools import cached_property, partialmethod
from types import MappingProxyType
from typing import Annotated, Final, Literal, TYPE_CHECKING

import bpy
from expression import NOTHING, Option, Some
import msgspec.structs

from rasm.datablocks.ids.marks import Key
from rasm.datablocks.rna.values import Value
from rasm.nodes.graphs.content import NodeSettings
from rasm.nodes.graphs.topology import End, Membered, Members, NodeGroup
from rasm.nodes.interfaces.menus import MenuItems
from rasm.nodes.interfaces.sockets import base_socket, DATA_TYPES, StructureType
from rasm.nodes.interfaces.stock import static_kind
from rasm.nodes.interfaces.zones import ZONE_INPUTS

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

BROADCAST_OPS: Final = frozenset({"ADD", "SUBTRACT", "MULTIPLY", "DIVIDE", "POWER"})
SCALAR_SOCKETS: Final = frozenset({bpy.types.NodeSocketFloat, bpy.types.NodeSocketInt, bpy.types.NodeSocketBool})
TURNS: Final[Mapping[object, str]] = MappingProxyType({None: "EULER_XYZ", (1.0, 0.0, 0.0): "X_AXIS", (0.0, 1.0, 0.0): "Y_AXIS", (0.0, 0.0, 1.0): "Z_AXIS"})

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
    key: Option[Key] = NOTHING
    kept: tuple["Expr", ...] = ()
    paired: Option["Expr"] = NOTHING
    region: Hashable | None = None
    _origin: "Expr | None" = None

    def __post_init__(self) -> None:
        """Uses a base socket class and preserves region and private group occurrences across projections."""
        if self.socket_type not in DATA_TYPES:
            msgspec.structs.force_setattr(self, "socket_type", base_socket(self.socket_type))
        if self.region is None and (self.kind in ZONE_INPUTS or self.content.filter(lambda content: isinstance(content, NodeGroup) and not content.single).is_some()):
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
        shape = socket_type or (static_kind(kind, socket, output=True) if not members else None) or bpy.types.NodeSocketFloat
        return cls(kind=kind, inputs=tuple(enumerate(operands)), socket=socket, socket_type=shape, structure_type=structure_type, members=members)

    @cached_property
    def occurrence(self) -> "Expr":
        """Declaration shared by sibling outputs."""
        origin = self._origin
        return (
            origin
            if origin is not None
            and self.kind is origin.kind
            and self.inputs is origin.inputs
            and self.members is origin.members
            and self.content is origin.content
            and self.paired is origin.paired
            and self.key == origin.key
            and self.region == origin.region
            else self
        )

    # --- [ARITHMETIC]

    def _combined(self, operation: str, other: Term, /, *, reflected: bool = False) -> "Expr":
        """Computes one operation over two terms with Math, Vector Math, or Mix, by the shape both take."""
        a, b = (other, self) if reflected else (self, other)
        match widest(a, b):
            case bpy.types.NodeSocketVector if operation in BROADCAST_OPS:
                return Expr.of(
                    bpy.types.ShaderNodeVectorMath,
                    *(broadcast_term(term, bpy.types.NodeSocketVector) for term in (a, b)),
                    members={"operation": operation},
                    socket="Vector",
                    socket_type=bpy.types.NodeSocketVector,
                )
            case bpy.types.NodeSocketVector:
                raise TypeError(f"Vector operands hold no component-wise {operation}")
            case bpy.types.NodeSocketColor if operation in {"POWER", "FLOORED_MODULO"}:
                raise TypeError(f"Mix nodes hold no {operation} blend")
            case bpy.types.NodeSocketColor if operation in BROADCAST_OPS:
                return mixed(1.0, a, b, blend=operation)
            case _:
                return Expr.of(bpy.types.ShaderNodeMath, a, b, socket="Value", members={"operation": operation, "use_clamp": False})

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

    def __abs__(self) -> "Expr":
        """Takes the magnitude of every component."""
        match self.socket_type:
            case bpy.types.NodeSocketVector:
                return vector("ABSOLUTE", self)
            case bpy.types.NodeSocketColor:
                raise TypeError(f"{self.kind.__name__}.{self.socket} is a color, which has no absolute value")
            case _:
                return math("ABSOLUTE", self)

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
        match self.content, socket:
            case _, address if address == self.socket:
                shape, structure = self.socket_type, self.structure_type
            case Some(NodeGroup(interface=interface)), _:
                ports = interface.socket_items("OUTPUT")
                declared = next((port for index, port in enumerate(ports) if socket in {port.key, index}), None)
                shape, structure = (declared.refined, declared.structure_type or "AUTO") if declared is not None else (bpy.types.NodeSocketFloat, "AUTO")
            case Some(MenuItems()), 0 | "Output" if self.kind is bpy.types.GeometryNodeMenuSwitch:
                shape, structure = origin.socket_type, origin.structure_type
            case Some(MenuItems()), _ if self.kind is bpy.types.GeometryNodeMenuSwitch:
                shape, structure = bpy.types.NodeSocketBool, "AUTO"
            case _:
                shape, structure = socket_type or static_kind(self.kind, socket, output=True) or bpy.types.NodeSocketFloat, "AUTO"
        return msgspec.structs.replace(self, socket=socket, socket_type=socket_type or shape, structure_type=structure_type or structure, _origin=origin)

    def outputs(self, sockets: Iterable[tuple[str, type[bpy.types.NodeSocket]]], /) -> Mapping[str, "Expr"]:
        """Selects named outputs of one native node with their socket types."""
        return MappingProxyType({name: self.at(name, kind) for name, kind in sockets})

    def keyed(self, key: Key) -> "Expr":
        """Returns the same node under a stable key."""
        return msgspec.structs.replace(self, key=Some(key))

    def keeping(self, *roots: "Expr") -> "Expr":
        """Returns the same node holding `roots` in every graph it lowers into."""
        return msgspec.structs.replace(self, kept=(*self.kept, *roots))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [ARITHMETIC]


def math(operation: "rna_enums.NodeMathItems", /, *operands: Term, clamp: bool = False) -> Expr:
    """Builds Math node of one operation over its enabled inputs in order."""
    return Expr.of(bpy.types.ShaderNodeMath, *operands, socket="Value", members={"operation": operation, "use_clamp": clamp})


def vector(operation: "rna_enums.NodeVecMathItems", /, *operands: Term) -> Expr:
    """Builds Vector Math node of one operation over its enabled inputs in order."""
    socket, shape = ("Value", bpy.types.NodeSocketFloat) if operation in {"DOT_PRODUCT", "DISTANCE", "LENGTH"} else ("Vector", bpy.types.NodeSocketVector)
    scale = {"SCALE": 1, "REFRACT": 2}.get(operation)
    broadcast = (operand if index == scale else broadcast_term(operand, bpy.types.NodeSocketVector) for index, operand in enumerate(operands))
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
        case bpy.types.NodeSocketVector, _, _:
            return vector("MINIMUM", vector("MAXIMUM", value, low), high)
        case _, 0.0, 1.0:
            return math("ADD", value, 0.0, clamp=True)
        case _:
            return math("MINIMUM", math("MAXIMUM", value, low), high)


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
    """Returns the first non-scalar carrier, or the widest numeric carrier among the terms."""

    def of(term: Term) -> type[bpy.types.NodeSocket]:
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

    shapes = tuple(map(of, terms))
    return next(
        (shape for shape in shapes if shape not in SCALAR_SOCKETS),
        next((shape for shape in (bpy.types.NodeSocketFloat, bpy.types.NodeSocketInt, bpy.types.NodeSocketBool) if shape in shapes), bpy.types.NodeSocketFloat),
    )


def broadcast_term(term: Term, socket_type: type[bpy.types.NodeSocket]) -> Term:
    """Broadcasts numeric literals into 3D vectors or opaque RGBA colors when combined with vector/color expressions."""
    match term, socket_type:
        case bool(value), bpy.types.NodeSocketInt:
            return int(value)
        case (float() | int() as red, float() | int() as green, float() | int() as blue, _), bpy.types.NodeSocketVector:
            return (red, green, blue)
        case (int() | float()) as value, bpy.types.NodeSocketVector if not isinstance(value, bool):
            return (value, value, value)
        case (int() | float()) as value, bpy.types.NodeSocketColor if not isinstance(value, bool):
            return (value, value, value, 1.0)
        case _:
            return term


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Component", "Expr", "Input", "Scalar", "Term", "boolean_math", "broadcast_term", "clamped", "float_to_int", "integer_math", "math", "mixed", "rgba", "rotated", "vector", "widest", "xyz"]
