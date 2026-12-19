"""Algebraic terms that compile to Blender nodes."""

from collections.abc import Callable, Mapping
from functools import reduce
from itertools import starmap
from types import MappingProxyType
from typing import Final, Literal, TYPE_CHECKING

import bpy
from expression import NOTHING, Option, Some
import msgspec

from ..data.lifecycle.identity import Key
from ..data.rna.descriptors import Value
from .content import Content
from .graph import End, INPUTS, Membered, Members
from .items import MenuItem, MenuItems
from .sockets import base_socket, DATA_TYPES, StructureType
from .zones import SocketItem, ZoneItems, ZoneSection

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] --------------------------------------------------------------------------------

type Component = Literal["X", "Y", "Z", "Red", "Green", "Blue", "Alpha"]


type Scalar = Expr | End | float


type Term = Expr | End | Value


type CompareMode = Literal["ELEMENT", "LENGTH", "AVERAGE", "DOT_PRODUCT", "DIRECTION"]

# --- [CONSTANTS] ----------------------------------------------------------------------------

BROADCAST_OPS: Final = frozenset({"ADD", "SUBTRACT", "MULTIPLY", "DIVIDE", "POWER"})


SCALAR_SOCKETS: Final = frozenset({bpy.types.NodeSocketFloat, bpy.types.NodeSocketInt, bpy.types.NodeSocketBool})

# --- [MODELS] -------------------------------------------------------------------------------


class Expr(Membered, frozen=True, kw_only=True, eq=False):
    """Output socket of one desired node over term inputs, supporting arithmetic, vector/color components, kept roots, and Blender 5.4 zone pairing."""

    kind: type[bpy.types.Node]
    inputs: tuple[tuple[str | int, Term], ...] = ()
    content: Option[Content] = NOTHING
    socket: str | int = "Value"
    socket_type: type[bpy.types.NodeSocket] = bpy.types.NodeSocketFloat
    key: Option[Key] = NOTHING
    kept: tuple["Expr", ...] = ()
    paired: Option["Expr"] = NOTHING

    def __post_init__(self) -> None:
        """Uses the base Blender socket class."""
        msgspec.structs.force_setattr(self, "socket_type", base_socket(self.socket_type))

    @classmethod
    def of(
        cls, kind: type[bpy.types.Node], /, *operands: Term, socket: str | int = 0, socket_type: type[bpy.types.NodeSocket] = bpy.types.NodeSocketFloat, members: Members = MappingProxyType({})
    ) -> "Expr":
        """Builds a native node over its enabled inputs in order and selects an output."""
        return cls(kind=kind, inputs=tuple(enumerate(operands)), socket=socket, socket_type=socket_type, members=members)

    def __add__(self, other: Term, /) -> "Expr":
        """Builds the sum node."""
        return combined_op("ADD", self, other)

    def __radd__(self, other: Term, /) -> "Expr":
        """Builds the sum node of a leading term."""
        return combined_op("ADD", other, self)

    def __sub__(self, other: Term, /) -> "Expr":
        """Builds the difference node."""
        return combined_op("SUBTRACT", self, other)

    def __rsub__(self, other: Term, /) -> "Expr":
        """Builds the difference node from a leading term."""
        return combined_op("SUBTRACT", other, self)

    def __mul__(self, other: Term, /) -> "Expr":
        """Builds the product node."""
        return combined_op("MULTIPLY", self, other)

    def __rmul__(self, other: Term, /) -> "Expr":
        """Builds the product node of a leading term."""
        return combined_op("MULTIPLY", other, self)

    def __truediv__(self, other: Term, /) -> "Expr":
        """Builds the quotient node."""
        return combined_op("DIVIDE", self, other)

    def __rtruediv__(self, other: Term, /) -> "Expr":
        """Builds the quotient node of a leading term."""
        return combined_op("DIVIDE", other, self)

    def __pow__(self, other: Term, /) -> "Expr":
        """Builds the power node."""
        return combined_op("POWER", self, other)

    def __rpow__(self, other: Term, /) -> "Expr":
        """Builds the power node of a leading base."""
        return combined_op("POWER", other, self)

    def __mod__(self, other: Term, /) -> "Expr":
        """Builds the floored modulo node."""
        return combined_op("FLOORED_MODULO", self, other)

    def __rmod__(self, other: Term, /) -> "Expr":
        """Builds the floored modulo node of a leading term."""
        return combined_op("FLOORED_MODULO", other, self)

    def __lt__(self, other: Term, /) -> "Expr":
        """Builds the less-than node."""
        return combined_op("LESS_THAN", self, other)

    def __gt__(self, other: Term, /) -> "Expr":
        """Builds the greater-than node."""
        return combined_op("GREATER_THAN", self, other)

    def __neg__(self) -> "Expr":
        """Builds the negation node."""
        return combined_op("MULTIPLY", self, -1.0)

    def __abs__(self) -> "Expr":
        """Takes the magnitude of every component."""
        match self.socket_type:
            case bpy.types.NodeSocketVector:
                return vector("ABSOLUTE", self)
            case bpy.types.NodeSocketColor:
                raise TypeError(f"{self.kind.__name__}.{self.socket} is a color, which has no absolute value")
            case _:
                return math("ABSOLUTE", self)

    def __getitem__(self, component: Component) -> "Expr":
        """Reads one vector or color component."""
        match component:
            case "X" | "Y" | "Z":
                return Expr(kind=bpy.types.ShaderNodeSeparateXYZ, inputs=(("Vector", self),), socket=component)
            case "Red" | "Green" | "Blue" | "Alpha":
                return Expr(kind=bpy.types.ShaderNodeSeparateColor, inputs=((0, self),), members={"mode": "RGB"}, socket=component)

    def at(self, socket: str | int, socket_type: type[bpy.types.NodeSocket] = bpy.types.NodeSocketFloat, /) -> "Expr":
        """Reads another output of the same node."""
        return msgspec.structs.replace(self, socket=socket, socket_type=socket_type)

    def keyed(self, key: Key) -> "Expr":
        """Returns the same node under a stable key."""
        return msgspec.structs.replace(self, key=Some(key))

    def keeping(self, *roots: "Expr") -> "Expr":
        """Returns the same node holding `roots` in every graph it lowers into."""
        return msgspec.structs.replace(self, kept=(*self.kept, *roots))


# --- [OPERATIONS] ---------------------------------------------------------------------------


def math(operation: "rna_enums.NodeMathItems", /, *operands: Term, clamp: bool = False) -> Expr:
    """Builds Math node of one operation over its enabled inputs in order."""
    return Expr.of(bpy.types.ShaderNodeMath, *operands, socket="Value", members={"operation": operation, "use_clamp": clamp})


def vector(operation: "rna_enums.NodeVecMathItems", /, *operands: Term) -> Expr:
    """Builds Vector Math node of one operation over its enabled inputs in order."""
    scalar, scaled = operation in {"DOT_PRODUCT", "DISTANCE", "LENGTH"}, operation in {"SCALE", "REFRACT"}
    broadcast = tuple(operand if scaled and index == len(operands) - 1 else broadcast_term(operand, bpy.types.NodeSocketVector) for index, operand in enumerate(operands))
    return Expr.of(
        bpy.types.ShaderNodeVectorMath,
        *broadcast,
        members={"operation": operation},
        socket="Value" if scalar else "Vector",
        socket_type=bpy.types.NodeSocketFloat if scalar else bpy.types.NodeSocketVector,
    )


def mixed(factor: Scalar, a: Term, b: Term, /, *, blend: "rna_enums.RampBlendItems" = "MIX") -> Expr:
    """Builds Mix node of the operands' shape, `a` at factor 0 and `b` at factor 1."""
    return typed_mix(widest(a, b), factor, a, b, blend=blend)


def switched(gate: Scalar, off: Term, on: Term, /) -> Expr:
    """Builds lazy Switch node of the branches' shape over a single-value gate."""
    shape = widest(off, on)
    return Expr(kind=bpy.types.GeometryNodeSwitch, inputs=(("Switch", gate), ("False", off), ("True", on)), members={"input_type": DATA_TYPES[shape]}, socket="Output", socket_type=shape)


def enable_output(enable: Term, value: Term, /, *, socket_type: Option[type[bpy.types.NodeSocket]] = NOTHING) -> Expr:
    """Builds Blender 5.4 `NodeEnableOutput`, passing through `value` when `enable` is true else outputting the socket fallback."""
    shape = socket_type.map(base_socket).default_with(lambda: widest(value))
    return Expr(kind=bpy.types.NodeEnableOutput, inputs=(("Enable", enable), ("Value", value)), members={"data_type": DATA_TYPES[shape]}, socket_type=shape)


def menu(selector: Term | MenuItem, cases: Mapping[MenuItem, Term], /, *, socket_type: Option[type[bpy.types.NodeSocket]] = NOTHING) -> Expr:
    """Builds Menu Switch over items in case order."""
    kind = socket_type.default_with(lambda: widest(*cases.values()))
    chosen, selected = (None, selector) if isinstance(selector, MenuItem) else (selector, None)
    return Expr(
        kind=bpy.types.GeometryNodeMenuSwitch,
        inputs=(*(() if chosen is None else (("Menu", chosen),)), *enumerate(cases.values(), 1)),
        members={"data_type": DATA_TYPES[kind]},
        content=Some(MenuItems(items=tuple(cases), selected=selected)),
        socket="Output",
        socket_type=kind,
    )


def menus(selector: Term | MenuItem, cases: Mapping[MenuItem, tuple[Term, ...]], /) -> tuple[Expr, *tuple[Expr, ...]]:
    """Selects outputs by one menu through one Menu Switch."""
    head, *rest = zip(*cases.values(), strict=True)
    switch = menu(selector, dict(zip(cases, head, strict=True)))

    def chosen(column: tuple[Term, ...]) -> Expr:
        initial = menu(None, {}, socket_type=Some(widest(*column)))
        return reduce(lambda held, case: switched(switch.at(case[0]), held, case[1]), enumerate(column, 1), initial)

    return (switch, *map(chosen, rest))


def where(gate: Term, on: Term, off: Term) -> Expr:
    """Selects each pixel by binary mask over both evaluated branches, dropping nonfinite values on the unselected branch."""
    shape = widest(on, off)
    inverse = math("SUBTRACT", 1.0, gate)
    match shape:
        case bpy.types.NodeSocketVector:
            return vector("ADD", vector("DIVIDE", broadcast_term(off, shape), inverse), vector("DIVIDE", broadcast_term(on, shape), gate))
        case bpy.types.NodeSocketColor:
            red, green, blue, alpha = (
                where(gate, *(Expr(kind=bpy.types.ShaderNodeSeparateColor, inputs=((0, broadcast_term(branch, shape)),), members={"mode": "RGB"}, socket=channel) for branch in (on, off)))
                for channel in ("Red", "Green", "Blue", "Alpha")
            )
            return rgba(red, green, blue, alpha)
        case _:
            return math("ADD", math("DIVIDE", off, inverse), math("DIVIDE", on, gate))


def equal(a: Scalar, b: Scalar, /) -> Expr:
    """Builds exact float Compare of two scalars."""
    return Expr(
        kind=bpy.types.FunctionNodeCompare, inputs=(("A", a), ("B", b), ("Epsilon", 0.0)), members={"data_type": "FLOAT", "operation": "EQUAL"}, socket="Result", socket_type=bpy.types.NodeSocketBool
    )


def group_input(key: Key, socket_type: type[bpy.types.NodeSocket] = bpy.types.NodeSocketFloat) -> Expr:
    """Reads one Group Input output of the group being built, by interface item key."""
    return Expr(kind=bpy.types.NodeGroupInput, socket=key, socket_type=socket_type, key=Some(INPUTS))


def xyz(x: Scalar = 0.0, y: Scalar = 0.0, z: Scalar = 0.0) -> Expr:
    """Builds Combine XYZ vector of three scalars."""
    return Expr(kind=bpy.types.ShaderNodeCombineXYZ, inputs=(("X", x), ("Y", y), ("Z", z)), socket="Vector", socket_type=bpy.types.NodeSocketVector)


def rgba(red: Scalar, green: Scalar, blue: Scalar, alpha: Scalar = 1.0) -> Expr:
    """Builds Combine Color of RGB channels, an opaque alpha left to the node's default."""
    opacity = () if isinstance(alpha, float) and alpha == 1.0 else (("Alpha", alpha),)
    return Expr(kind=bpy.types.ShaderNodeCombineColor, inputs=(("Red", red), ("Green", green), ("Blue", blue), *opacity), members={"mode": "RGB"}, socket=0, socket_type=bpy.types.NodeSocketColor)


def widest(*terms: Term) -> type[bpy.types.NodeSocket]:
    """Returns the first socket class holding more than a scalar among terms, else the first non-float scalar class."""

    def of(term: Term) -> type[bpy.types.NodeSocket]:
        match term:
            case Expr(socket_type=shape):
                return shape
            case bool():
                return bpy.types.NodeSocketBool
            case str():
                return bpy.types.NodeSocketString
            case (_, _, _):
                return bpy.types.NodeSocketVector
            case (_, _, _, _):
                return bpy.types.NodeSocketColor
            case _:
                return bpy.types.NodeSocketFloat

    shapes = tuple(map(of, terms))
    return next((shape for shape in shapes if shape not in SCALAR_SOCKETS), next((shape for shape in shapes if shape is not bpy.types.NodeSocketFloat), bpy.types.NodeSocketFloat))


def typed_mix(socket_type: type[bpy.types.NodeSocket], factor: Term, a: Term, b: Term, *, blend: str) -> Expr:
    """Builds typed `ShaderNodeMix` over `factor`, `a`, and `b`."""
    shape = bpy.types.NodeSocketFloat if socket_type in SCALAR_SOCKETS else socket_type
    return Expr.of(bpy.types.ShaderNodeMix, factor, a, b, members={"data_type": DATA_TYPES[shape], "blend_type": blend}, socket_type=shape)


def combined_op(operation: str, a: Term, b: Term) -> Expr:
    """Dispatches binary arithmetic/comparison across Math, Vector Math, or Mix nodes by operand shape."""
    shape = widest(a, b)
    match shape:
        case bpy.types.NodeSocketVector if operation in BROADCAST_OPS:
            return Expr(
                kind=bpy.types.ShaderNodeVectorMath,
                inputs=((0, broadcast_term(a, shape)), (1, broadcast_term(b, shape))),
                members={"operation": operation},
                socket="Vector",
                socket_type=bpy.types.NodeSocketVector,
            )
        case bpy.types.NodeSocketVector:
            raise TypeError(f"Vector operands hold no component-wise {operation}")
        case bpy.types.NodeSocketColor if operation in {"POWER", "FLOORED_MODULO"}:
            raise TypeError(f"Mix nodes hold no {operation} blend")
        case bpy.types.NodeSocketColor if operation in BROADCAST_OPS:
            return typed_mix(shape, 1.0, broadcast_term(a, shape), broadcast_term(b, shape), blend=operation)
        case _:
            return Expr(kind=bpy.types.ShaderNodeMath, inputs=((0, a), (1, b)), members={"operation": operation, "use_clamp": False})


def broadcast_term(term: Term, socket_type: type[bpy.types.NodeSocket]) -> Term:
    """Broadcasts numeric literals into 3D vectors or opaque RGBA colors when combined with vector/color expressions."""
    match term, socket_type:
        case (int() | float()) as value, bpy.types.NodeSocketVector if not isinstance(value, bool):
            return (value, value, value)
        case (int() | float()) as value, bpy.types.NodeSocketColor if not isinstance(value, bool):
            return (value, value, value, 1.0)
        case _:
            return term


def float_to_int(value: Scalar, /, *, rounding_mode: "rna_enums.NodeFloatToIntItems" = "ROUND") -> Expr:
    """Converts a float scalar to an integer via Blender 5.4 `FunctionNodeFloatToInt`."""
    return Expr.of(bpy.types.FunctionNodeFloatToInt, value, members={"rounding_mode": rounding_mode}, socket_type=bpy.types.NodeSocketInt)


def integer_math(operation: "rna_enums.NodeIntegerMathItems", /, *operands: Term) -> Expr:
    """Builds Blender 5.4 `FunctionNodeIntegerMath` over its enabled integer inputs in order."""
    return Expr.of(bpy.types.FunctionNodeIntegerMath, *operands, members={"operation": operation}, socket_type=bpy.types.NodeSocketInt)


def boolean_math(operation: "rna_enums.NodeBooleanMathItems", /, *operands: Term) -> Expr:
    """Builds Blender 5.4 `FunctionNodeBooleanMath` over its enabled boolean inputs in order."""
    return Expr.of(bpy.types.FunctionNodeBooleanMath, *operands, members={"operation": operation}, socket_type=bpy.types.NodeSocketBool)


def compare(
    operation: "rna_enums.NodeCompareOperationItems",
    a: Term,
    b: Term,
    /,
    *,
    data_type: type[bpy.types.NodeSocket] | None = None,
    mode: CompareMode = "ELEMENT",
    epsilon: Scalar | None = None,
    angle: Scalar | None = None,
) -> Expr:
    """Builds Blender 5.4 `FunctionNodeCompare` over typed operands `a` and `b`."""
    shape = base_socket(data_type) if data_type is not None else widest(a, b)
    extras = (*(() if epsilon is None else (("Epsilon", epsilon),)), *(() if angle is None else (("Angle", angle),)))
    return Expr(
        kind=bpy.types.FunctionNodeCompare,
        inputs=((0, a), (1, b), *extras),
        members={"data_type": DATA_TYPES[shape], "mode": mode, "operation": operation},
        socket="Result",
        socket_type=bpy.types.NodeSocketBool,
    )


def combine_bundle(items: Mapping[str, tuple[type[bpy.types.NodeSocket], Term]], /, *, define_signature: bool = False) -> Expr:
    """Builds Blender 5.4 `NodeCombineBundle` packing named typed values into a `NodeSocketBundle`."""
    specs = tuple(SocketItem.of(name, kind) for name, (kind, _) in items.items())
    return Expr(
        kind=bpy.types.NodeCombineBundle,
        inputs=tuple((name, term) for name, (_, term) in items.items()),
        members={"define_signature": define_signature},
        content=Some(ZoneItems.of(ZoneSection.BUNDLE, specs)),
        socket="Bundle",
        socket_type=bpy.types.NodeSocketBundle,
    )


def separate_bundle(bundle: Expr, items: Mapping[str, type[bpy.types.NodeSocket]], /, *, define_signature: bool = False) -> Mapping[str, Expr]:
    """Builds Blender 5.4 `NodeSeparateBundle`, returning one output `Expr` per named bundle item."""
    specs = tuple(starmap(SocketItem.of, items.items()))
    root = Expr(
        kind=bpy.types.NodeSeparateBundle,
        inputs=(("Bundle", bundle),),
        members={"define_signature": define_signature},
        content=Some(ZoneItems.of(ZoneSection.BUNDLE, specs)),
        socket=next(iter(items), "Bundle"),
        socket_type=next(iter(items.values()), bpy.types.NodeSocketFloat),
    )
    return MappingProxyType({name: root.at(name, kind) for name, kind in items.items()})


def get_bundle_item(bundle: Expr, path: Term, socket_type: type[bpy.types.NodeSocket], /, *, remove: Term = False, structure_type: StructureType = "AUTO") -> Expr:
    """Builds Blender 5.4 `NodeGetBundleItem` reading a typed item by path from `bundle`, with `Exists` and `Bundle` sibling outputs."""
    base = base_socket(socket_type)
    return Expr(
        kind=bpy.types.NodeGetBundleItem,
        inputs=(("Bundle", bundle), ("Path", path), ("Remove", remove)),
        members={"socket_type": DATA_TYPES[base], "structure_type": structure_type},
        socket="Item",
        socket_type=base,
    )


def store_bundle_item(bundle: Expr, path: Term, item: Term, socket_type: type[bpy.types.NodeSocket], /, *, structure_type: StructureType = "AUTO") -> Expr:
    """Builds Blender 5.4 `NodeStoreBundleItem` writing `item` at `path` into `bundle`."""
    base = base_socket(socket_type)
    return Expr(
        kind=bpy.types.NodeStoreBundleItem,
        inputs=(("Bundle", bundle), ("Path", path), ("Item", item)),
        members={"socket_type": DATA_TYPES[base], "structure_type": structure_type},
        socket="Bundle",
        socket_type=bpy.types.NodeSocketBundle,
    )


def repeat_zone(
    iterations: Term,
    items: tuple[tuple[str, type[bpy.types.NodeSocket], Term], ...],
    body: Callable[[Expr, Mapping[str, Expr]], Mapping[str, Term]],
    /,
    *,
    inspection_index: int = 0,
    key: Option[Key] = NOTHING,
) -> Mapping[str, Expr]:
    """Builds a paired Blender 5.4 Repeat Zone (`GeometryNodeRepeatInput` + `GeometryNodeRepeatOutput`), returning final output `Expr`s keyed by item name."""
    specs = tuple(SocketItem.of(name, kind) for name, kind, _ in items)
    input_key = key.map(lambda base: f"{base}_in")
    output_key = key.map(lambda base: f"{base}_out")
    zone_input = Expr(
        kind=bpy.types.GeometryNodeRepeatInput,
        inputs=(("Iterations", iterations), *((name, initial) for name, _, initial in items)),
        socket="Iteration",
        socket_type=bpy.types.NodeSocketInt,
        key=input_key,
    )
    state_in = MappingProxyType({name: zone_input.at(name, kind) for name, kind, _ in items})
    updated = body(zone_input, state_in)
    zone_output = Expr(
        kind=bpy.types.GeometryNodeRepeatOutput,
        inputs=tuple((name, updated[name]) for name, _, _ in items),
        members={"inspection_index": inspection_index},
        content=Some(ZoneItems.of(ZoneSection.REPEAT, specs)),
        socket=items[0][0],
        socket_type=items[0][1],
        key=output_key,
        paired=Some(zone_input),
    )
    return MappingProxyType({name: zone_output.at(name, kind) for name, kind, _ in items})


def closure_zone(
    inputs: tuple[tuple[str, type[bpy.types.NodeSocket]], ...],
    outputs: tuple[tuple[str, type[bpy.types.NodeSocket]], ...],
    body: Callable[[Mapping[str, Expr]], Mapping[str, Term]],
    /,
    *,
    define_signature: bool = False,
    key: Option[Key] = NOTHING,
) -> Expr:
    """Builds a paired Blender 5.4 Closure Zone (`NodeClosureInput` + `NodeClosureOutput`), returning its `NodeSocketClosure` output `Expr`."""
    in_specs = tuple(starmap(SocketItem.of, inputs))
    out_specs = tuple(starmap(SocketItem.of, outputs))
    zone_input = Expr(kind=bpy.types.NodeClosureInput, socket=inputs[0][0] if inputs else 0, socket_type=inputs[0][1] if inputs else bpy.types.NodeSocketFloat, key=key.map(lambda base: f"{base}_in"))
    args = MappingProxyType({name: zone_input.at(name, kind) for name, kind in inputs})
    results = body(args)
    return Expr(
        kind=bpy.types.NodeClosureOutput,
        inputs=tuple((name, results[name]) for name, _ in outputs),
        members={"define_signature": define_signature},
        content=Some(ZoneItems(sections=((ZoneSection.INPUT, in_specs), (ZoneSection.OUTPUT, out_specs)))),
        socket="Closure",
        socket_type=bpy.types.NodeSocketClosure,
        key=key.map(lambda base: f"{base}_out"),
        paired=Some(zone_input),
    )


def evaluate_closure(
    closure: Expr, inputs: tuple[tuple[str, type[bpy.types.NodeSocket], Term], ...], outputs: tuple[tuple[str, type[bpy.types.NodeSocket]], ...], /, *, define_signature: bool = False
) -> Mapping[str, Expr]:
    """Builds Blender 5.4 `NodeEvaluateClosure`, returning output `Expr`s keyed by output name."""
    in_specs = tuple(SocketItem.of(name, kind) for name, kind, _ in inputs)
    out_specs = tuple(starmap(SocketItem.of, outputs))
    node = Expr(
        kind=bpy.types.NodeEvaluateClosure,
        inputs=(("Closure", closure), *((name, term) for name, _, term in inputs)),
        members={"define_signature": define_signature},
        content=Some(ZoneItems(sections=((ZoneSection.INPUT, in_specs), (ZoneSection.OUTPUT, out_specs)))),
        socket=outputs[0][0] if outputs else 0,
        socket_type=outputs[0][1] if outputs else bpy.types.NodeSocketFloat,
    )
    return MappingProxyType({name: node.at(name, kind) for name, kind in outputs})


# --- [EXPORTS] ------------------------------------------------------------------------------

__all__ = [
    "CompareMode",
    "Component",
    "Expr",
    "Scalar",
    "Term",
    "boolean_math",
    "closure_zone",
    "combine_bundle",
    "compare",
    "enable_output",
    "equal",
    "evaluate_closure",
    "float_to_int",
    "get_bundle_item",
    "group_input",
    "integer_math",
    "math",
    "menu",
    "menus",
    "mixed",
    "repeat_zone",
    "rgba",
    "separate_bundle",
    "store_bundle_item",
    "switched",
    "typed_mix",
    "vector",
    "where",
    "widest",
    "xyz",
]
