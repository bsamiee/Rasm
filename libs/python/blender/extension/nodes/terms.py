"""Algebraic terms that compile to Blender nodes."""

from collections.abc import Callable, Hashable, Iterable, Mapping
from functools import cached_property, reduce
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
from .interface import Interface, Socket
from .items import MenuItem, MenuItems
from .reconcile import NodeGroup
from .sockets import base_socket, DATA_TYPES, StructureType
from .stock import static_kind
from .zones import SocketItem, ZONE_INPUTS, ZoneItems, ZoneSection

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


class Expr(Membered, frozen=True, kw_only=True, eq=False, dict=True):
    """Output socket of one desired node over term inputs, supporting arithmetic, vector/color components, kept roots, and zone pairing."""

    kind: type[bpy.types.Node]
    inputs: tuple[tuple[str | int, Term], ...] = ()
    content: Option[Content] = NOTHING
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


class ClosureSignature(msgspec.Struct, frozen=True, kw_only=True):
    """Native closure arguments and results ordered by their case-sensitive names."""

    inputs: tuple[SocketItem, ...] = ()
    outputs: tuple[SocketItem, ...] = ()

    @classmethod
    def of(cls, interface: Interface, /) -> "ClosureSignature":
        """Projects a group interface's names, classes, shapes, and keys into a closure contract."""

        def port(socket: Socket) -> SocketItem:
            return SocketItem.of(socket.title, socket.refined, structure_type=socket.structure_type or "AUTO", key=socket.key)

        return cls(inputs=tuple(map(port, interface.socket_items("INPUT"))), outputs=tuple(map(port, interface.socket_items("OUTPUT"))))

    @classmethod
    def indexed(cls, *outputs: SocketItem) -> "ClosureSignature":
        """Declares the Index input supplied by Blender's Closure to List node."""
        return cls(inputs=(SocketItem.of("Index", bpy.types.NodeSocketInt, structure_type="SINGLE"),), outputs=outputs)

    @property
    def content(self) -> ZoneItems:
        """Item declaration shared by definitions and evaluations."""
        return ZoneItems(sections=((ZoneSection.INPUT, self.inputs), (ZoneSection.OUTPUT, self.outputs)))


class ForeachResult(msgspec.Struct, frozen=True, kw_only=True):
    """Original geometry with main result fields and separate generation results."""

    geometry: Expr
    main: Mapping[str, Expr]
    generated: Mapping[str, Expr]


# --- [OPERATIONS] ---------------------------------------------------------------------------


def math(operation: "rna_enums.NodeMathItems", /, *operands: Term, clamp: bool = False) -> Expr:
    """Builds Math node of one operation over its enabled inputs in order."""
    return Expr.of(bpy.types.ShaderNodeMath, *operands, socket="Value", members={"operation": operation, "use_clamp": clamp})


def vector(operation: "rna_enums.NodeVecMathItems", /, *operands: Term) -> Expr:
    """Builds Vector Math node of one operation over its enabled inputs in order."""
    scalar = operation in {"DOT_PRODUCT", "DISTANCE", "LENGTH"}
    scale = {"SCALE": 1, "REFRACT": 2}.get(operation)
    broadcast = tuple(operand if index == scale else broadcast_term(operand, bpy.types.NodeSocketVector) for index, operand in enumerate(operands))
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
    """Builds a native Switch with lazy evaluation for a single-value gate."""
    shape = widest(off, on)
    return Expr(
        kind=bpy.types.GeometryNodeSwitch,
        inputs=(("Switch", gate), ("False", broadcast_term(off, shape)), ("True", broadcast_term(on, shape))),
        members={"input_type": DATA_TYPES[shape]},
        socket="Output",
        socket_type=shape,
    )


def enable_output(enable: Term, value: Term, /, *, socket_type: Option[type[bpy.types.NodeSocket]] = NOTHING) -> Expr:
    """Pass the input through when enabled and use the socket default otherwise."""
    shape = socket_type.map(base_socket).default_with(lambda: widest(value))
    return Expr(kind=bpy.types.NodeEnableOutput, inputs=(("Enable", enable), ("Value", value)), members={"data_type": DATA_TYPES[shape]}, socket_type=shape)


def menu(selector: Term | MenuItem, cases: Mapping[MenuItem, Term], /, *, socket_type: Option[type[bpy.types.NodeSocket]] = NOTHING) -> Expr:
    """Builds Menu Switch over items in case order."""
    kind = socket_type.map(base_socket).default_with(lambda: widest(*cases.values()))
    chosen, selected = (None, selector) if isinstance(selector, MenuItem) else (selector, None)
    return Expr(
        kind=bpy.types.GeometryNodeMenuSwitch,
        inputs=(*(() if chosen is None else (("Menu", chosen),)), *enumerate((broadcast_term(value, kind) for value in cases.values()), 1)),
        members={"data_type": DATA_TYPES[kind]},
        content=Some(MenuItems(items=tuple(cases), selected=selected)),
        socket="Output",
        socket_type=kind,
    )


def menus(selector: Term | MenuItem, cases: Mapping[MenuItem, tuple[Term, ...]], /) -> tuple[Expr, *tuple[Expr, ...]]:
    """Selects each column using the same native menu's choice outputs."""
    head, *rest = zip(*cases.values(), strict=True)
    switch = menu(selector, dict(zip(cases, head, strict=True)))
    gates = tuple(switch.at(index, bpy.types.NodeSocketBool) for index in range(1, len(cases) + 1))

    def chosen(column: tuple[Term, ...]) -> Expr:
        initial = menu(None, {}, socket_type=Some(widest(*column)))
        return reduce(lambda held, case: switched(case[0], held, case[1]), zip(gates, column, strict=True), initial)

    return (switch, *map(chosen, rest))


def where(gate: Term, on: Term, off: Term) -> Expr:
    """Selects each pixel by binary mask over both evaluated branches, dropping nonfinite values on the unselected branch."""
    shape = widest(on, off)
    branches = ((off, math("SUBTRACT", 1.0, gate)), (on, gate))
    match shape:
        case bpy.types.NodeSocketColor:
            separated = tuple((Expr.of(bpy.types.ShaderNodeSeparateColor, broadcast_term(branch, shape), members={"mode": "RGB"}), mask) for branch, mask in branches)
            red, green, blue, alpha = (math("ADD", *(math("DIVIDE", parts.at(channel), mask) for parts, mask in separated)) for channel in ("Red", "Green", "Blue", "Alpha"))
            return rgba(red, green, blue, alpha)
        case _:
            operation = vector if shape is bpy.types.NodeSocketVector else math
            return operation("ADD", *(operation("DIVIDE", branch, mask) for branch, mask in branches))


def equal(a: Scalar, b: Scalar, /) -> Expr:
    """Builds exact float Compare of two scalars."""
    return compare("EQUAL", a, b, data_type=bpy.types.NodeSocketFloat, epsilon=0.0)


def group_input(key: Key | Socket, socket_type: type[bpy.types.NodeSocket] = bpy.types.NodeSocketFloat, *, structure_type: StructureType = "AUTO") -> Expr:
    """Reads a Group Input output by its declaration or interface item key."""
    item, shape, structure = (key.key, key.refined, key.structure_type or "AUTO") if isinstance(key, Socket) else (key, socket_type, structure_type)
    return Expr(kind=bpy.types.NodeGroupInput, socket=item, socket_type=shape, structure_type=structure, key=Some(INPUTS))


def xyz(x: Scalar = 0.0, y: Scalar = 0.0, z: Scalar = 0.0) -> Expr:
    """Builds Combine XYZ vector of three scalars."""
    return Expr(kind=bpy.types.ShaderNodeCombineXYZ, inputs=(("X", x), ("Y", y), ("Z", z)), socket="Vector", socket_type=bpy.types.NodeSocketVector)


def rgba(red: Scalar, green: Scalar, blue: Scalar, alpha: Scalar = 1.0) -> Expr:
    """Combines RGB channels and carries opacity as a separate term for shader trees."""
    opacity = () if alpha == 1.0 else (("Alpha", alpha),)
    return Expr(kind=bpy.types.ShaderNodeCombineColor, inputs=(("Red", red), ("Green", green), ("Blue", blue), *opacity), members={"mode": "RGB"}, socket=0, socket_type=bpy.types.NodeSocketColor)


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


def typed_mix(socket_type: type[bpy.types.NodeSocket], factor: Term, a: Term, b: Term, *, blend: str) -> Expr:
    """Builds typed `ShaderNodeMix` over `factor`, `a`, and `b`."""
    shape = bpy.types.NodeSocketFloat if socket_type in SCALAR_SOCKETS else socket_type
    return Expr.of(bpy.types.ShaderNodeMix, factor, broadcast_term(a, shape), broadcast_term(b, shape), members={"data_type": DATA_TYPES[shape], "blend_type": blend}, socket_type=shape)


def combined_op(operation: str, a: Term, b: Term) -> Expr:
    """Dispatches binary arithmetic/comparison across Math, Vector Math, or Mix nodes by operand shape."""
    shape = widest(a, b)
    match shape:
        case bpy.types.NodeSocketVector if operation in BROADCAST_OPS:
            return Expr.of(
                bpy.types.ShaderNodeVectorMath, broadcast_term(a, shape), broadcast_term(b, shape), members={"operation": operation}, socket="Vector", socket_type=bpy.types.NodeSocketVector
            )
        case bpy.types.NodeSocketVector:
            raise TypeError(f"Vector operands hold no component-wise {operation}")
        case bpy.types.NodeSocketColor if operation in {"POWER", "FLOORED_MODULO"}:
            raise TypeError(f"Mix nodes hold no {operation} blend")
        case bpy.types.NodeSocketColor if operation in BROADCAST_OPS:
            return typed_mix(shape, 1.0, a, b, blend=operation)
        case _:
            return Expr(kind=bpy.types.ShaderNodeMath, inputs=((0, a), (1, b)), members={"operation": operation, "use_clamp": False})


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


def float_to_int(value: Scalar, /, *, rounding_mode: "rna_enums.NodeFloatToIntItems" = "ROUND") -> Expr:
    """Round a scalar to an integer using the chosen rounding mode."""
    return Expr.of(bpy.types.FunctionNodeFloatToInt, value, members={"rounding_mode": rounding_mode}, socket_type=bpy.types.NodeSocketInt)


def integer_math(operation: "rna_enums.NodeIntegerMathItems", /, *operands: Term) -> Expr:
    """Apply integer arithmetic to enabled operands in socket order."""
    return Expr.of(bpy.types.FunctionNodeIntegerMath, *operands, members={"operation": operation}, socket_type=bpy.types.NodeSocketInt)


def boolean_math(operation: "rna_enums.NodeBooleanMathItems", /, *operands: Term) -> Expr:
    """Apply Boolean logic to enabled operands in socket order."""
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
    dot: Scalar | None = None,
) -> Expr:
    """Compares native operands with optional tolerance, angle, or dot-product threshold."""
    carrier = base_socket(data_type) if data_type is not None else widest(a, b)
    exact = operation in {"EQUAL", "NOT_EQUAL"}
    shape: type[bpy.types.NodeSocket]
    match carrier, operation:
        case _, "BRIGHTER" | "DARKER":
            shape = bpy.types.NodeSocketColor
        case bpy.types.NodeSocketBool, _:
            shape = bpy.types.NodeSocketInt
        case bpy.types.NodeSocketColor, _ if not exact:
            shape = bpy.types.NodeSocketVector
        case _:
            shape = carrier
    vector_mode = shape is bpy.types.NodeSocketVector
    extras = tuple(
        (address, value)
        for address, value, enabled in (
            ("Epsilon", epsilon, exact and shape in {bpy.types.NodeSocketFloat, bpy.types.NodeSocketVector, bpy.types.NodeSocketColor}),
            ("Angle", angle, vector_mode and mode == "DIRECTION"),
            ("C", dot, vector_mode and mode == "DOT_PRODUCT"),
        )
        if value is not None and enabled
    )
    return Expr(
        kind=bpy.types.FunctionNodeCompare,
        inputs=(("A", broadcast_term(a, shape)), ("B", broadcast_term(b, shape)), *extras),
        members={"data_type": DATA_TYPES[shape], "mode": mode, "operation": operation},
        socket="Result",
        socket_type=bpy.types.NodeSocketBool,
    )


def combine_bundle(items: Mapping[str, tuple[type[bpy.types.NodeSocket], Term]], /, *, define_signature: bool = False) -> Expr:
    """Pack named values into a typed bundle."""
    ports = tuple((SocketItem.of(name, kind), term) for name, (kind, term) in items.items())
    return Expr(
        kind=bpy.types.NodeCombineBundle,
        inputs=_wired(ZoneSection.BUNDLE, ports),
        members={"define_signature": define_signature},
        content=Some(ZoneItems.of(ZoneSection.BUNDLE, (item for item, _ in ports))),
        socket="Bundle",
        socket_type=bpy.types.NodeSocketBundle,
    )


def separate_bundle(bundle: Expr, items: Mapping[str, type[bpy.types.NodeSocket]], /, *, define_signature: bool = False) -> Mapping[str, Expr]:
    """Return the output expression for each named bundle item."""
    ports = tuple(starmap(SocketItem.of, items.items()))
    root = Expr(kind=bpy.types.NodeSeparateBundle, inputs=(("Bundle", bundle),), members={"define_signature": define_signature}, content=Some(ZoneItems.of(ZoneSection.BUNDLE, ports)))
    return _project(root, ZoneSection.BUNDLE, ports)


def get_bundle_item(bundle: Expr, path: Term, socket_type: type[bpy.types.NodeSocket], /, *, remove: Term = False, structure_type: StructureType = "AUTO") -> Expr:
    """Read a typed bundle item by path. Sibling outputs expose the bundle and whether the item exists."""
    base = base_socket(socket_type)
    return Expr(
        kind=bpy.types.NodeGetBundleItem,
        inputs=(("Bundle", bundle), ("Path", path), ("Remove", remove)),
        members={"socket_type": DATA_TYPES[base], "structure_type": structure_type},
        socket="Item",
        socket_type=base,
        structure_type=structure_type,
    )


def store_bundle_item(bundle: Expr, path: Term, item: Term, socket_type: type[bpy.types.NodeSocket], /, *, structure_type: StructureType = "AUTO") -> Expr:
    """Store a value at the given bundle path."""
    base = base_socket(socket_type)
    return Expr(
        kind=bpy.types.NodeStoreBundleItem,
        inputs=(("Bundle", bundle), ("Path", path), ("Item", item)),
        members={"socket_type": DATA_TYPES[base], "structure_type": structure_type},
        socket="Bundle",
        socket_type=bpy.types.NodeSocketBundle,
    )


def capture(geometry: Term, domain: "rna_enums.AttributeDomainItems", fields: Mapping[str, Expr], /, *, selection: Term = True) -> tuple[Expr, Mapping[str, Expr]]:
    """Evaluates fields on a geometry domain and returns the geometry and anonymous attributes."""
    ports = tuple(SocketItem.of(name, field.socket_type) for name, field in fields.items())
    node = Expr(
        kind=bpy.types.GeometryNodeCaptureAttribute,
        inputs=(("Geometry", geometry), ("Selection", selection), *_bind(ZoneSection.CAPTURE, ports, fields)),
        content=Some(ZoneItems.of(ZoneSection.CAPTURE, ports)),
        members={"domain": domain},
        socket="Geometry",
        socket_type=bpy.types.NodeSocketGeometry,
    )
    return node, _project(node, ZoneSection.CAPTURE, ports, structure_type="FIELD")


def repeat_zone(
    iterations: Term,
    items: tuple[tuple[str, type[bpy.types.NodeSocket], Term], ...],
    body: Callable[[Expr, Mapping[str, Expr]], Mapping[str, Term]],
    /,
    *,
    inspection_index: int = 0,
    key: Option[Key] = NOTHING,
) -> Mapping[str, Expr]:
    """Carries values through Blender's Repeat region."""
    return _carry(
        (bpy.types.GeometryNodeRepeatInput, bpy.types.GeometryNodeRepeatOutput),
        ZoneSection.REPEAT,
        ((SocketItem.of(name, kind), value) for name, kind, value in items),
        ("Iteration", bpy.types.NodeSocketInt),
        body,
        key,
        initial=(("Iterations", iterations),),
        members={"inspection_index": inspection_index},
    )


def simulation_zone(
    state: Iterable[tuple[SocketItem, Term]], body: Callable[[Expr, Mapping[str, Expr]], Mapping[str, Term]], /, *, skip: Term = False, key: Option[Key] = NOTHING
) -> Mapping[str, Expr]:
    """Carries simulation state through frame updates, using Blender's capture domain for each declared field."""
    return _carry(
        (bpy.types.GeometryNodeSimulationInput, bpy.types.GeometryNodeSimulationOutput), ZoneSection.STATE, state, ("Delta Time", bpy.types.NodeSocketFloat), body, key, final=(("Skip", skip),)
    )


def closure_zone(signature: ClosureSignature, body: Callable[[Mapping[str, Expr]], Mapping[str, Term]], /, *, define_signature: bool = False, key: Option[Key] = NOTHING) -> Expr:
    """Defines a native closure value from a signature and a body."""
    entry = _entry(bpy.types.NodeClosureInput, key)
    args = _project(entry, ZoneSection.INPUT, signature.inputs)
    return _exit(bpy.types.NodeClosureOutput, entry, key, signature.content, {"define_signature": define_signature}, *_bind(ZoneSection.OUTPUT, signature.outputs, body(args))).at(
        "Closure", bpy.types.NodeSocketClosure
    )


def evaluate_closure(closure: Expr, signature: ClosureSignature, inputs: Mapping[str, Term], /, *, define_signature: bool = False) -> Mapping[str, Expr]:
    """Invokes a closure with the same signature used to define it or describe its asset contract."""
    node = Expr(
        kind=bpy.types.NodeEvaluateClosure,
        inputs=(("Closure", closure), *_bind(ZoneSection.INPUT, signature.inputs, inputs)),
        members={"define_signature": define_signature},
        content=Some(signature.content),
    )
    return _project(node, ZoneSection.OUTPUT, signature.outputs)


def to_lists(count: Term, source: Expr | Mapping[str, Term], outputs: Iterable[SocketItem], /) -> Mapping[str, Expr]:
    """Evaluates indexed fields or an indexed closure and projects Blender list outputs."""
    ports = tuple(outputs)
    section = ZoneSection.LIST
    kind, operands, items = (
        (bpy.types.GeometryNodeClosureToList, (("Closure", source),), ports)
        if isinstance(source, Expr)
        else (bpy.types.GeometryNodeFieldToList, _bind(section, ports, source), tuple(msgspec.structs.replace(port, structure_type="AUTO") for port in ports))
    )
    node = Expr(kind=kind, inputs=(("Count", count), *operands), content=Some(ZoneItems.of(section, items)))
    return _project(node, section, ports, structure_type="LIST")


def foreach_zone(
    geometry: Term,
    fields: Iterable[tuple[SocketItem, Term]],
    main: Iterable[SocketItem],
    generated: Iterable[SocketItem],
    body: Callable[[Expr, Expr | None, Mapping[str, Expr]], tuple[Mapping[str, Term], Mapping[str, Term]]],
    /,
    *,
    domain: "rna_enums.AttributeDomainItems" = "POINT",
    selection: Term = True,
    inspection_index: int = 0,
    key: Option[Key] = NOTHING,
) -> ForeachResult:
    """Applies a body on selected elements and returns original geometry, main fields, and joined generated geometry with its fields."""
    entries = tuple(fields)
    inputs, main_ports, generated_ports = tuple(item for item, _ in entries), tuple(main), tuple(generated)
    entry = _entry(bpy.types.GeometryNodeForeachGeometryElementInput, key, ("Geometry", geometry), ("Selection", selection), *_wired(ZoneSection.INPUT, entries))
    original, new = body(
        entry.at("Index", bpy.types.NodeSocketInt, structure_type="SINGLE"),
        None if domain == "CORNER" else entry.at("Element", bpy.types.NodeSocketGeometry),
        _project(entry, ZoneSection.INPUT, inputs, structure_type="SINGLE"),
    )
    output = _exit(
        bpy.types.GeometryNodeForeachGeometryElementOutput,
        entry,
        key,
        ZoneItems(sections=((ZoneSection.INPUT, inputs), (ZoneSection.MAIN, main_ports), (ZoneSection.GENERATION, generated_ports))),
        {"domain": domain, "inspection_index": inspection_index},
        *_bind(ZoneSection.MAIN, main_ports, original),
        *_bind(ZoneSection.GENERATION, generated_ports, new),
    )
    return ForeachResult(
        geometry=output.at("Geometry", bpy.types.NodeSocketGeometry),
        main=_project(output, ZoneSection.MAIN, main_ports, structure_type="FIELD"),
        generated=_project(output, ZoneSection.GENERATION, generated_ports),
    )


def _bind(section: ZoneSection, ports: Iterable[SocketItem], terms: Mapping[str, Term], /) -> tuple[tuple[str, Term], ...]:
    return _wired(section, ((item, terms[item.address]) for item in ports))


def _wired(section: ZoneSection, operands: Iterable[tuple[SocketItem, Term]], /) -> tuple[tuple[str, Term], ...]:
    return tuple((section.address(item), value) for item, value in operands)


def _project(node: Expr, section: ZoneSection, ports: Iterable[SocketItem], /, *, structure_type: StructureType | None = None) -> Mapping[str, Expr]:
    return MappingProxyType({item.address: node.at(section.address(item), item.kind, structure_type=item.structure_type if structure_type is None else structure_type) for item in ports})


def _entry(kind: type[bpy.types.Node], key: Option[Key], /, *inputs: tuple[str, Term]) -> Expr:
    return Expr(kind=kind, inputs=inputs, key=key.map(lambda base: f"{base}_in"))


def _exit(kind: type[bpy.types.Node], entry: Expr, key: Option[Key], items: ZoneItems, members: Members, /, *inputs: tuple[str, Term]) -> Expr:
    return Expr(kind=kind, inputs=inputs, members=members, content=Some(items), key=key.map(lambda base: f"{base}_out"), paired=Some(entry))


def _carry(
    pair: tuple[type[bpy.types.Node], type[bpy.types.Node]],
    section: ZoneSection,
    state: Iterable[tuple[SocketItem, Term]],
    step: tuple[str, type[bpy.types.NodeSocket]],
    body: Callable[[Expr, Mapping[str, Expr]], Mapping[str, Term]],
    key: Option[Key],
    /,
    *,
    initial: tuple[tuple[str, Term], ...] = (),
    final: tuple[tuple[str, Term], ...] = (),
    members: Members = MappingProxyType({}),
) -> Mapping[str, Expr]:
    entering, leaving = pair
    operands = tuple(state)
    ports = tuple(item for item, _ in operands)
    entry = _entry(entering, key, *initial, *_wired(section, operands))
    result = body(entry.at(*step), _project(entry, section, ports))
    output = _exit(leaving, entry, key, ZoneItems.of(section, ports), members, *final, *_bind(section, ports, result))
    return _project(output, section, ports)


# --- [EXPORTS] ------------------------------------------------------------------------------

__all__ = [
    "ClosureSignature",
    "CompareMode",
    "Component",
    "Expr",
    "ForeachResult",
    "Scalar",
    "Term",
    "boolean_math",
    "capture",
    "closure_zone",
    "combine_bundle",
    "compare",
    "enable_output",
    "equal",
    "evaluate_closure",
    "float_to_int",
    "foreach_zone",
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
    "simulation_zone",
    "store_bundle_item",
    "switched",
    "to_lists",
    "typed_mix",
    "vector",
    "where",
    "widest",
    "xyz",
]
