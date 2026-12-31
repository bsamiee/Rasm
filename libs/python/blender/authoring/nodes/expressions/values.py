"""Expressions, the values a graph is written in, and the arithmetic, vector, color, matrix and conversion nodes."""

from collections.abc import Hashable, Mapping
from functools import cached_property, partialmethod
from types import MappingProxyType
from typing import Annotated, Final, final, Literal, TYPE_CHECKING, TypeIs

import bpy
import msgspec

from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.values import Value
from rasm.nodes.interfaces.socket_types import base_socket, data_inputs, data_member, DATA_TYPES, declared_sockets, node_form, StructureType
from rasm.nodes.settings.contents import NodeContent
from rasm.records.fields import Identifier

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

BLENDS: Final[Mapping[str, str]] = MappingProxyType({name: name for name in ("ADD", "DIVIDE", "MULTIPLY", "SUBTRACT")} | {"MAXIMUM": "LIGHTEN", "MINIMUM": "DARKEN"})
SCALAR_OPERANDS: Final[Mapping[object, int]] = MappingProxyType({"REFRACT": 2, "SCALE": 1})
SCALAR_SOCKETS: Final = (bpy.types.NodeSocketBool, bpy.types.NodeSocketInt, bpy.types.NodeSocketFloat)
_VECTOR_OPERATIONS: Final = frozenset(item.identifier for item in Descriptor.of(bpy.types.ShaderNodeVectorMath, "operation", bpy.types.EnumProperty).prop.enum_items)

# --- [TYPES] ----------------------------------------------------------------------------

type Component = Literal["X", "Y", "Z", "Red", "Green", "Blue", "Alpha"]

XYZ: Final[tuple[Component, ...]] = ("X", "Y", "Z")
RGB: Final[tuple[Component, ...]] = ("Red", "Green", "Blue")
RGBA: Final[tuple[Component, ...]] = (*RGB, "Alpha")
ROTATION_AXES: Final = MappingProxyType({f"{axis}_AXIS": tuple(float(axis == lane) for lane in XYZ) for axis in XYZ})
_ROTATIONS: Final[Mapping[object, str]] = MappingProxyType({None: "EULER_XYZ", **{axis: mode for mode, axis in ROTATION_AXES.items()}})

if TYPE_CHECKING:
    type Input[T = Value] = T | Expr
else:
    type Input[T = Value] = Annotated[T, Expr]


@final
class Expr(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """Value a graph computes: an output of one node over its inputs, read in arithmetic, by component, or in place of any value a node takes."""

    kind: type[bpy.types.Node]
    inputs: tuple[tuple[str | int, Input], ...] = ()
    members: Mapping[str, Value] = MappingProxyType({})
    content: NodeContent | None = None
    socket: str | int = "Value"
    socket_type: type[bpy.types.NodeSocket] = bpy.types.NodeSocketFloat
    structure_type: StructureType = "AUTO"
    key: Identifier | None = None
    kept: tuple["Expr", ...] = ()
    paired: "Expr | None" = None
    region: Hashable | None = None
    _origin: "Expr | None" = None

    def __post_init__(self) -> None:
        """Holds the base class of a refined socket type."""
        if self.socket_type not in DATA_TYPES:
            msgspec.structs.force_setattr(self, "socket_type", base_socket(self.socket_type))

    @classmethod
    def of(
        cls,
        kind: type[bpy.types.Node],
        /,
        *operands: "Input | tuple[Expr, ...]",
        inputs: Mapping[str, Input] = MappingProxyType({}),
        socket: str | int = 0,
        socket_type: type[bpy.types.NodeSocket] | None = None,
        structure_type: StructureType = "AUTO",
        members: Mapping[str, Value] = MappingProxyType({}),
        **settings: Value,
    ) -> "Expr":
        """Builds any node over its enabled inputs in order and selects an output.

        Args:
            kind: Node class.
            *operands: Input values and expressions. `None` leaves an input its own value, and a tuple of expressions links each of them into an input that takes several.
            inputs: Input values and expressions by name or identifier, for a node whose modes show other inputs. `None` leaves an input its own value here too.
            socket: Output by position, name or identifier.
            socket_type: Class of the output, read from the node as Blender makes it by default. A node class built while Blender registers extensions states it.
            structure_type: Structure of the output where Blender is to be told.
            members: Properties of the node by data path.
            **settings: Properties of the node by name. The type a node carries (`data_type`) follows from the operand it takes there unless one is stated.

        Returns:
            The expression reading the output.
        """
        structured = structure_type != "AUTO" and "structure_type" in kind.bl_rna.properties
        stated = {**members, **settings, **({"structure_type": structure_type} if structured else {})}
        placed = ((index, term) for index, held in enumerate(operands) for term in (held if several(held) else (held,)))
        addressed = tuple((address, term) for address, term in (*placed, *inputs.items()) if term is not None)
        resolved = {**stated, **carried_type(kind, stated, dict(addressed), socket_type)}
        return cls(kind=kind, inputs=addressed, socket=socket, socket_type=socket_type or output_type(kind, socket, resolved), structure_type=structure_type, members=resolved)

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

    def _combined(self, operation: "rna_enums.NodeMathItems", /, *others: Input, reflected: bool = False) -> "Expr":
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

    def __le__(self, other: Input, /) -> "Expr":
        """Reads 1 where this lies at or below another value."""
        return 1.0 - (self > other)

    def __ge__(self, other: Input, /) -> "Expr":
        """Reads 1 where this lies at or above another value."""
        return 1.0 - (self < other)

    __neg__ = partialmethod(_combined, "MULTIPLY", -1.0)
    __abs__ = partialmethod(_combined, "ABSOLUTE")

    def _holding(self, operation: "rna_enums.NodeBooleanMathItems", /, *others: Input[bool]) -> "Expr":
        return Expr.of(bpy.types.FunctionNodeBooleanMath, self, *others, socket_type=bpy.types.NodeSocketBool, operation=operation)

    __and__ = partialmethod(_holding, "AND")
    __or__ = partialmethod(_holding, "OR")
    __invert__ = partialmethod(_holding, "NOT")

    def __matmul__(self, other: Input, /) -> "Expr":
        """Applies this matrix to a point, or after another matrix, as `mathutils.Matrix` does."""
        if socket_type_of(other) is bpy.types.NodeSocketMatrix:
            return Expr.of(bpy.types.FunctionNodeMatrixMultiply, self, other, socket_type=bpy.types.NodeSocketMatrix)
        return Expr.of(bpy.types.FunctionNodeTransformPoint, other, self, socket_type=bpy.types.NodeSocketVector)

    # --- [OUTPUTS]

    def __getitem__(self, component: Component) -> "Expr":
        """Reads one vector or color component."""
        match component:
            case _ if component in XYZ:
                return self._vector_components.at(component, bpy.types.NodeSocketFloat)
            case "Alpha" if self.kind is bpy.types.ShaderNodeCombineColor:
                alpha = next((value for address, value in self.inputs if address in {"Alpha", 3}), 1.0)
                return alpha if isinstance(alpha, Expr) else math("MULTIPLY", alpha, 1.0)
            case "Alpha" if self.kind in {bpy.types.ShaderNodeTexImage, bpy.types.ShaderNodeVertexColor, bpy.types.ShaderNodeAttribute}:
                return self.at("Alpha", bpy.types.NodeSocketFloat)
            case _:
                return self._color_components.at(component, bpy.types.NodeSocketFloat)

    def at(self, socket: str | int, socket_type: type[bpy.types.NodeSocket] | None = None, /, *, structure_type: StructureType | None = None) -> "Expr":
        """Reads an output of this declaration, preserving any known native type and structure."""
        origin = self.occurrence
        held = next((expr for expr in (self, origin) if expr.socket == socket), None)
        stated = (held.socket_type, held.structure_type) if held is not None else None if self.content is None else self.content.outputs.get(socket)
        shape, structure = stated or (socket_type or output_type(self.kind, socket, {**self.members, **carried_type(self.kind, self.members, dict(self.inputs))}), "AUTO")
        return msgspec.structs.replace(self, socket=socket, socket_type=socket_type or shape, structure_type=structure_type or structure, _origin=origin)

    def keyed(self, key: Identifier) -> "Expr":
        """Returns the same node under a stable key."""
        return msgspec.structs.replace(self, key=key)

    def keeping(self, *roots: "Expr") -> "Expr":
        """Returns the same node holding `roots` in every graph it lowers into."""
        return msgspec.structs.replace(self, kept=(*self.kept, *roots))

    @cached_property
    def _color_components(self) -> "Expr":
        return Expr.of(bpy.types.ShaderNodeSeparateColor, self, socket_type=bpy.types.NodeSocketFloat, members={"mode": "RGB"})

    @cached_property
    def _vector_components(self) -> "Expr":
        return Expr.of(bpy.types.ShaderNodeSeparateXYZ, self, socket_type=bpy.types.NodeSocketFloat)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [ARITHMETIC]


def is_vector_operation(operation: object, /) -> TypeIs["rna_enums.NodeVecMathItems"]:
    """Whether Vector Math has an operation of this identifier."""
    return operation in _VECTOR_OPERATIONS


def elementwise(operation: "rna_enums.NodeMathItems", /, *operands: Input) -> Expr:
    """Computes an operation on every component of the shape its operands take, by Math, Vector Math or Mix, colors compared by luminance."""
    match socket_type_of(*operands):
        case bpy.types.NodeSocketVector if is_vector_operation(operation):
            return vector_math(operation, *operands)
        case bpy.types.NodeSocketColor if (blend := BLENDS.get(operation)) is not None:
            return mix(1.0, *operands, blend=blend)
        case bpy.types.NodeSocketColor if operation in {"GREATER_THAN", "LESS_THAN"}:
            return math(operation, *operands)
        case bpy.types.NodeSocketVector | bpy.types.NodeSocketColor as shape:
            raise TypeError(f"{shape.__name__} operands hold no component-wise {operation}")
        case _:
            return math(operation, *operands)


def math(operation: "rna_enums.NodeMathItems", /, *operands: Input, clamp: bool = False) -> Expr:
    """Builds Math node of one operation over its enabled inputs in order."""
    return Expr.of(bpy.types.ShaderNodeMath, *operands, socket="Value", socket_type=bpy.types.NodeSocketFloat, members={"operation": operation, "use_clamp": clamp})


def vector_math(operation: "rna_enums.NodeVecMathItems", /, *operands: Input) -> Expr:
    """Builds Vector Math node of one operation over its enabled inputs in order."""
    socket, shape = ("Value", bpy.types.NodeSocketFloat) if operation in {"DOT_PRODUCT", "DISTANCE", "LENGTH"} else ("Vector", bpy.types.NodeSocketVector)
    terms = (operand if index == SCALAR_OPERANDS.get(operation) else broadcast(operand, bpy.types.NodeSocketVector) for index, operand in enumerate(operands))
    return Expr.of(bpy.types.ShaderNodeVectorMath, *terms, members={"operation": operation}, socket=socket, socket_type=shape)


def mix(
    factor: Input,
    a: Input,
    b: Input,
    /,
    *,
    blend: str = "MIX",
    socket_type: type[bpy.types.NodeSocket] | None = None,
    factor_mode: Literal["UNIFORM", "NON_UNIFORM"] | None = None,
    clamp_factor: bool | None = None,
    clamp_result: bool | None = None,
) -> Expr:
    """Mixes `a` at factor 0 into `b` at factor 1 in the operands' shape or a stated one, a vector factor weighing each component."""
    carrier = base_socket(socket_type or socket_type_of(a, b))
    shape = bpy.types.NodeSocketFloat if carrier in SCALAR_SOCKETS else carrier
    mode = "NON_UNIFORM" if factor_mode is None and shape is bpy.types.NodeSocketVector and socket_type_of(factor) is shape else factor_mode
    weights = broadcast(factor, shape) if mode == "NON_UNIFORM" else factor
    settings = {name: value for name, value in (("factor_mode", mode), ("clamp_factor", clamp_factor), ("clamp_result", clamp_result)) if value is not None}
    return Expr.of(bpy.types.ShaderNodeMix, weights, broadcast(a, shape), broadcast(b, shape), members={"data_type": DATA_TYPES[shape], "blend_type": blend, **settings}, socket_type=shape)


def clamp(value: Input, low: Input[float] = 0.0, high: Input[float] = 1.0, /) -> Expr:
    """Holds every component between two limits, the unit interval unless others are given."""
    if (low, high) == (0.0, 1.0) and socket_type_of(value) in SCALAR_SOCKETS:
        return math("ADD", value, 0.0, clamp=True)
    return elementwise("MINIMUM", elementwise("MAXIMUM", value, low), high)


def positive(value: Input, /) -> Expr:
    """Holds every component at or above zero."""
    return elementwise("MAXIMUM", value, 0.0)


# --- [COMPONENTS]


def combine_xyz(x: Input[float] = 0.0, y: Input[float] = 0.0, z: Input[float] = 0.0) -> Expr:
    """Builds Combine XYZ vector of three scalars."""
    return Expr(kind=bpy.types.ShaderNodeCombineXYZ, inputs=tuple(zip(XYZ, (x, y, z), strict=True)), socket="Vector", socket_type=bpy.types.NodeSocketVector)


def combine_color(red: Input[float], green: Input[float], blue: Input[float], alpha: Input[float] = 1.0) -> Expr:
    """Combines RGB channels and carries opacity as a separate term for shader trees."""
    channels = (red, green, blue) if alpha == 1.0 else (red, green, blue, alpha)
    return Expr(kind=bpy.types.ShaderNodeCombineColor, inputs=tuple(zip(RGBA, channels, strict=False)), members={"mode": "RGB"}, socket=0, socket_type=bpy.types.NodeSocketColor)


def set_alpha(image: Input, alpha: Input, /, *, mask: bool = False) -> Expr:
    """Builds the compositor's Set Alpha node, replacing an image's alpha, or scaling every channel by it as a mask."""
    given = {"Image": image, "Alpha": alpha, "Type": "Apply Mask" if mask else "Replace Alpha"}
    return Expr.of(bpy.types.CompositorNodeSetAlpha, inputs=given, socket="Image", socket_type=bpy.types.NodeSocketColor)


def vector_rotate(value: Input, turn: Input, axis: Input = (0.0, 0.0, 1.0), /, *, center: Input = None, inverted: bool = False) -> Expr:
    """Turns a vector counterclockwise by an angle about an axis, or by three XYZ Euler angles about none."""
    mode = _ROTATIONS.get(axis, "AXIS_ANGLE")
    given = {"Vector": value, "Center": center, "Axis": axis if mode == "AXIS_ANGLE" else None, "Rotation" if mode == "EULER_XYZ" else "Angle": turn}
    return Expr.of(bpy.types.ShaderNodeVectorRotate, inputs=given, socket="Vector", socket_type=bpy.types.NodeSocketVector, rotation_type=mode, invert=inverted)


# --- [MATRICES]


def combine_matrix(cells: Mapping[tuple[int, int], Input[float]], /) -> Expr:
    """Builds Combine Matrix of cells keyed by 1-based `(row, column)`, identity elsewhere."""
    return Expr(
        kind=bpy.types.FunctionNodeCombineMatrix, inputs=tuple((f"Column {column} Row {row}", value) for (row, column), value in cells.items()), socket="Matrix", socket_type=bpy.types.NodeSocketMatrix
    )


def separate_matrix(source: Expr, row: int, column: int, /) -> Expr:
    """Reads one matrix entry by 1-based `(row, column)`."""
    return Expr.of(bpy.types.FunctionNodeSeparateMatrix, source, socket=f"Column {column} Row {row}", socket_type=bpy.types.NodeSocketFloat)


def invert_matrix(source: Expr, /) -> Expr:
    """Inverse of a matrix term, its `Invertible` output beside."""
    return Expr.of(bpy.types.FunctionNodeInvertMatrix, source, socket="Matrix", socket_type=bpy.types.NodeSocketMatrix)


def transform_direction(value: Input, matrix: Expr, /) -> Expr:
    """Applies a matrix to a direction, leaving its translation out."""
    return Expr.of(bpy.types.FunctionNodeTransformDirection, value, matrix, socket_type=bpy.types.NodeSocketVector)


def project_point(value: Input, matrix: Expr, /) -> Expr:
    """Applies a matrix to a point and divides by its perspective."""
    return Expr.of(bpy.types.FunctionNodeProjectPoint, value, matrix, socket_type=bpy.types.NodeSocketVector)


def combine_transform(*, translation: Input | None = None, rotation: Input | None = None, scale: Input | None = None) -> Expr:
    """Builds a 4x4 transform matrix via `FunctionNodeCombineTransform`."""
    given = {"Translation": translation, "Rotation": rotation, "Scale": scale}
    return Expr.of(bpy.types.FunctionNodeCombineTransform, inputs=given, socket="Transform", socket_type=bpy.types.NodeSocketMatrix)


# --- [SHAPES]


def socket_type_of(*terms: Input) -> type[bpy.types.NodeSocket]:
    """Returns the first carrier of several components, or the widest number among the terms."""

    def carrier(term: Input) -> type[bpy.types.NodeSocket]:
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

    return max(map(carrier, terms), key=lambda shape: SCALAR_SOCKETS.index(shape) if shape in SCALAR_SOCKETS else len(SCALAR_SOCKETS), default=bpy.types.NodeSocketFloat)


def broadcast(term: Input, socket_type: type[bpy.types.NodeSocket]) -> Input:
    """Writes a numeric constant in the components of a vector or color as Blender converts it, color opacity reading 1."""
    match term, socket_type:
        case bool(), bpy.types.NodeSocketInt:
            return int(term)
        case (int() | float() as x, int() | float() as y, int() | float() as z, *_), bpy.types.NodeSocketVector:
            return (x, y, z)
        case (int() | float() as x, int() | float() as y, int() | float() as z), bpy.types.NodeSocketColor:
            return (x, y, z, 1.0)
        case (int() | float() as x, int() | float() as y), bpy.types.NodeSocketVector | bpy.types.NodeSocketColor:
            return broadcast((x, y, 0.0), socket_type)
        case (int() | float()) as value, bpy.types.NodeSocketVector:
            return (value, value, value)
        case (int() | float()) as value, bpy.types.NodeSocketColor:
            return (value, value, value, 1.0)
        case _:
            return term


def output_type(kind: type[bpy.types.Node], socket: str | int, members: Mapping[str, Value], /) -> type[bpy.types.NodeSocket]:
    """Socket type of an output by the template of its class, else as Blender makes the node under its modes, a number where the node has no such output yet."""
    template = declared_sockets(kind, output=True).get(socket)
    if template is not None:
        return template
    modes = {name: value for name, value in members.items() if isinstance(value, str) and isinstance(kind.bl_rna.properties.get(name), bpy.types.EnumProperty)}
    return node_form(kind, tuple(sorted(modes.items()))).outputs.get(socket, bpy.types.NodeSocketFloat)


def carried_type(kind: type[bpy.types.Node], members: Mapping[str, Value], inputs: Mapping[str | int, Input], socket_type: type[bpy.types.NodeSocket] | None = None, /) -> Mapping[str, str]:
    """Member giving a node the type of what it carries, from the first operand that says, else from a stated output, none where one is stated or the class has fixed types."""
    member = data_member(kind)
    if member is None or member in members:
        return {}
    shape = next((socket_type_of(inputs[index]) for index in data_inputs(kind) if index in inputs), socket_type)
    return {} if shape is None else node_form(kind, (), base_socket(shape)).data_type


def several(operand: "Input | tuple[Expr, ...]", /) -> TypeIs["tuple[Expr, ...]"]:
    """Whether an operand is a tuple of expressions, one link each."""
    return isinstance(operand, tuple) and any(isinstance(term, Expr) for term in operand)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "BLENDS",
    "RGB",
    "RGBA",
    "ROTATION_AXES",
    "SCALAR_SOCKETS",
    "XYZ",
    "Component",
    "Expr",
    "Input",
    "broadcast",
    "clamp",
    "combine_color",
    "combine_matrix",
    "combine_transform",
    "combine_xyz",
    "elementwise",
    "invert_matrix",
    "is_vector_operation",
    "math",
    "mix",
    "positive",
    "project_point",
    "separate_matrix",
    "set_alpha",
    "socket_type_of",
    "transform_direction",
    "vector_math",
    "vector_rotate",
]
