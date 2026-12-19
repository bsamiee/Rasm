"""Iterative topological DAG lowering with O(V) structural-hash memoization, native Blender 5.4 FunctionNode builders, group bodies, Array API namespace, and point-cloud evaluation."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from functools import partial, reduce
from graphlib import TopologicalSorter
import inspect
from itertools import starmap
from math import e
from pathlib import Path
from types import MappingProxyType
from typing import Annotated, Final, get_type_hints, Literal, Protocol, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some, try_downcast
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import ArrayLike, NDArray
from typing_inspection.introspection import AnnotationSource, inspect_annotation

from rasm.records import accumulated, content_hash, Fault, Outcome, paired, reached, Reason, typed

from ..data.ids.evaluation import evaluated_depsgraph
from ..data.ids.ownership import tracked
from ..data.lifecycle.identity import Identity, Key
from ..data.rna.descriptors import written
from ..errors import HostReason
from .graph import End, Expr, Graph, GraphTree, group_input, INPUTS, Link, math, menu, Node, OUTPUTS, RESULT, Scalar, Term, vector, where, widest, xyz, ZonePair
from .interface import base_socket, DATA_TYPES, Interface, InterfacePanel, item_key, new_group, Socket, StockInput
from .reconcile import native, NodeGroup, reconciled

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

PointAttribute = bpy.types.FloatAttribute | bpy.types.IntAttribute | bpy.types.BoolAttribute | bpy.types.FloatVectorAttribute | bpy.types.FloatColorAttribute
type Axis = Literal["X", "Y", "Z"]
type PivotAxis = Literal["AUTO", "X", "Y", "Z"]
type RotationSpace = Literal["GLOBAL", "LOCAL"]
type CompareMode = Literal["ELEMENT", "LENGTH", "AVERAGE", "DOT_PRODUCT", "DIRECTION"]


class Body[**P](Protocol):
    """Named function `grouped` declares as a group, read by its name and declaring module."""

    __name__: str
    __module__: str

    def __call__(self, *args: P.args, **kwargs: P.kwargs) -> Scalar | Mapping[Key, Expr]:
        """Builds the group outputs over its input expressions."""


# --- [CONSTANTS] ------------------------------------------------------------------------

STORED_ATTRIBUTES: Final[Mapping[type[bpy.types.NodeSocket], tuple["rna_enums.AttributeTypeItems", str, int]]] = MappingProxyType({
    bpy.types.NodeSocketFloat: ("FLOAT", "value", 1),
    bpy.types.NodeSocketInt: ("INT", "value", 1),
    bpy.types.NodeSocketBool: ("BOOLEAN", "value", 1),
    bpy.types.NodeSocketVector: ("FLOAT_VECTOR", "vector", 3),
    bpy.types.NodeSocketColor: ("FLOAT_COLOR", "color", 4),
})
COLUMN_SOCKETS: Final[Mapping[int, type[bpy.types.NodeSocket]]] = MappingProxyType({1: bpy.types.NodeSocketFloat, 3: bpy.types.NodeSocketVector, 4: bpy.types.NodeSocketColor})
GEOMETRY_SOCKET: Final = Socket(key="geometry", kind=bpy.types.NodeSocketGeometry)

# --- [MODELS] ---------------------------------------------------------------------------


class Group[**P](msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Owned group `grouped` declares from one body, placed by calling it like the body."""

    body: Body[P]
    group: NodeGroup

    def __call__(self, *args: P.args, **kwargs: P.kwargs) -> Expr:
        """Places the group node over arguments bound like the body, read at its first output."""
        return self.output(self.group.interface.outputs[0].key, *args, **kwargs)

    def output(self, key: Key, /, *args: P.args, **kwargs: P.kwargs) -> Expr:
        """Places the group node over arguments bound like the body, read at the output of `key`."""
        bound = inspect.signature(self.body).bind(*args, **kwargs)
        bound.apply_defaults()
        return placed(self.group, bound.arguments, key)


class ExpressionNamespace:
    """Elementwise functions over expressions under their Array API names, `EXPRESSIONS` the namespace a map written over numpy takes."""

    sqrt = staticmethod(partial(math, "SQRT"))
    sin = staticmethod(partial(math, "SINE"))
    cos = staticmethod(partial(math, "COSINE"))
    asin = staticmethod(partial(math, "ARCSINE"))
    atan2 = staticmethod(partial(math, "ARCTAN2"))
    floor = staticmethod(partial(math, "FLOOR"))
    minimum = staticmethod(partial(math, "MINIMUM"))
    maximum = staticmethod(partial(math, "MAXIMUM"))
    logical_or = staticmethod(partial(math, "MAXIMUM"))
    less = staticmethod(partial(math, "LESS_THAN"))
    greater = staticmethod(partial(math, "GREATER_THAN"))
    logical_and = staticmethod(partial(math, "MULTIPLY"))
    where = staticmethod(where)

    @staticmethod
    def negative(x: Expr, /) -> Expr:
        """Negation in the operand's shape."""
        return -x

    @staticmethod
    def abs(x: Expr, /) -> Expr:
        """Magnitude of every component."""
        return abs(x)

    @staticmethod
    def hypot(x1: Expr, x2: Expr, /) -> Expr:
        """Length of the vector of `x1` and `x2`."""
        return vector("LENGTH", xyz(x1, x2))

    @staticmethod
    def log(x: Expr, /) -> Expr:
        """Natural logarithm."""
        return math("LOGARITHM", x, e)

    @staticmethod
    def exp2(x: Expr, /) -> Expr:
        """Two raised to the power."""
        return math("POWER", 2.0, x)

    @staticmethod
    def less_equal(x1: Expr, x2: Expr | float, /) -> Expr:
        """1 where `x1` lies at or below `x2`."""
        return 1.0 - (x1 > x2)

    @staticmethod
    def greater_equal(x1: Expr, x2: Expr | float, /) -> Expr:
        """1 where `x1` lies at or above `x2`."""
        return 1.0 - (x1 < x2)


EXPRESSIONS: Final = ExpressionNamespace()

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [FUNCTION_NODES]


def combine_matrix(cells: Mapping[tuple[int, int], Scalar], /) -> Expr:
    """Builds Blender 5.4 `FunctionNodeCombineMatrix` from 1-based `(row, column)` entries."""
    return Expr(
        kind=bpy.types.FunctionNodeCombineMatrix, inputs=tuple((f"Column {column} Row {row}", value) for (row, column), value in cells.items()), socket="Matrix", socket_type=bpy.types.NodeSocketMatrix
    )


def separate_matrix(source: Expr, row: int, column: int, /) -> Expr:
    """Reads one entry of a matrix through Blender 5.4 `FunctionNodeSeparateMatrix`."""
    return Expr(kind=bpy.types.FunctionNodeSeparateMatrix, inputs=(("Matrix", source),), socket=f"Column {column} Row {row}")


def matrix_multiply(first: Expr, second: Expr, /) -> Expr:
    """Multiplies two 4x4 matrices via Blender 5.4 `FunctionNodeMatrixMultiply`."""
    return Expr(kind=bpy.types.FunctionNodeMatrixMultiply, inputs=(("Matrix", first), ("Matrix_001", second)), socket="Matrix", socket_type=bpy.types.NodeSocketMatrix)


def invert_matrix(source: Expr, /) -> Expr:
    """Inverts a 4x4 matrix via Blender 5.4 `FunctionNodeInvertMatrix` (with sibling `Invertible` output)."""
    return Expr(kind=bpy.types.FunctionNodeInvertMatrix, inputs=(("Matrix", source),), socket="Matrix", socket_type=bpy.types.NodeSocketMatrix)


def transpose_matrix(source: Expr, /) -> Expr:
    """Transposes a 4x4 matrix via Blender 5.4 `FunctionNodeTransposeMatrix`."""
    return Expr(kind=bpy.types.FunctionNodeTransposeMatrix, inputs=(("Matrix", source),), socket="Matrix", socket_type=bpy.types.NodeSocketMatrix)


def matrix_determinant(source: Expr, /) -> Expr:
    """Computes a 4x4 matrix determinant via Blender 5.4 `FunctionNodeMatrixDeterminant`."""
    return Expr(kind=bpy.types.FunctionNodeMatrixDeterminant, inputs=(("Matrix", source),), socket="Determinant", socket_type=bpy.types.NodeSocketFloat)


def matrix_svd(source: Expr, /, *, output: Literal["U", "S", "V"] = "S") -> Expr:
    """Computes singular value decomposition via Blender 5.4 `FunctionNodeMatrixSVD` (`U`, `S`, or `V`)."""
    socket_type = bpy.types.NodeSocketVector if output == "S" else bpy.types.NodeSocketMatrix
    return Expr(kind=bpy.types.FunctionNodeMatrixSVD, inputs=(("Matrix", source),), socket=output, socket_type=socket_type)


def combine_transform(*, translation: Term | None = None, rotation: Term | None = None, scale: Term | None = None) -> Expr:
    """Builds a 4x4 transform matrix via Blender 5.4 `FunctionNodeCombineTransform`."""
    entries = tuple((name, value) for name, value in (("Translation", translation), ("Rotation", rotation), ("Scale", scale)) if value is not None)
    return Expr(kind=bpy.types.FunctionNodeCombineTransform, inputs=entries, socket="Transform", socket_type=bpy.types.NodeSocketMatrix)


def separate_transform(source: Expr, /, *, output: Literal["Translation", "Rotation", "Scale"] = "Translation") -> Expr:
    """Decomposes a 4x4 transform matrix via Blender 5.4 `FunctionNodeSeparateTransform`."""
    socket_type = bpy.types.NodeSocketRotation if output == "Rotation" else bpy.types.NodeSocketVector
    return Expr(kind=bpy.types.FunctionNodeSeparateTransform, inputs=(("Transform", source),), socket=output, socket_type=socket_type)


def project_point(point: Term, matrix_expr: Expr, /) -> Expr:
    """Projects a 3D point with perspective division via Blender 5.4 `FunctionNodeProjectPoint`."""
    return Expr(kind=bpy.types.FunctionNodeProjectPoint, inputs=(("Vector", point), ("Transform", matrix_expr)), socket="Vector", socket_type=bpy.types.NodeSocketVector)


def transform_point(point: Term, matrix_expr: Expr, /) -> Expr:
    """Transforms a 3D point by a 4x4 matrix via Blender 5.4 `FunctionNodeTransformPoint`."""
    return Expr(kind=bpy.types.FunctionNodeTransformPoint, inputs=(("Vector", point), ("Transform", matrix_expr)), socket="Vector", socket_type=bpy.types.NodeSocketVector)


def transform_direction(direction: Term, matrix_expr: Expr, /) -> Expr:
    """Transforms a 3D direction vector without translation via Blender 5.4 `FunctionNodeTransformDirection`."""
    return Expr(kind=bpy.types.FunctionNodeTransformDirection, inputs=(("Direction", direction), ("Transform", matrix_expr)), socket="Direction", socket_type=bpy.types.NodeSocketVector)


def euler_to_rotation(euler: Term, /) -> Expr:
    """Converts Euler angles to a rotation via Blender 5.4 `FunctionNodeEulerToRotation`."""
    return Expr(kind=bpy.types.FunctionNodeEulerToRotation, inputs=(("Euler", euler),), socket="Rotation", socket_type=bpy.types.NodeSocketRotation)


def axis_angle_to_rotation(axis: Term, angle: Scalar, /) -> Expr:
    """Converts an axis and angle to a rotation via Blender 5.4 `FunctionNodeAxisAngleToRotation`."""
    return Expr(kind=bpy.types.FunctionNodeAxisAngleToRotation, inputs=(("Axis", axis), ("Angle", angle)), socket="Rotation", socket_type=bpy.types.NodeSocketRotation)


def quaternion_to_rotation(w: Scalar, x: Scalar, y: Scalar, z: Scalar, /) -> Expr:
    """Converts quaternion components `(W, X, Y, Z)` to a rotation via Blender 5.4 `FunctionNodeQuaternionToRotation`."""
    return Expr(kind=bpy.types.FunctionNodeQuaternionToRotation, inputs=(("W", w), ("X", x), ("Y", y), ("Z", z)), socket="Rotation", socket_type=bpy.types.NodeSocketRotation)


def axes_to_rotation(primary: Term, secondary: Term, /, *, primary_axis: Axis = "Z", secondary_axis: Axis = "X") -> Expr:
    """Constructs a rotation from primary and secondary basis axes via Blender 5.4 `FunctionNodeAxesToRotation`."""
    return Expr(
        kind=bpy.types.FunctionNodeAxesToRotation,
        inputs=(("Primary Axis", primary), ("Secondary Axis", secondary)),
        members={"primary_axis": primary_axis, "secondary_axis": secondary_axis},
        socket="Rotation",
        socket_type=bpy.types.NodeSocketRotation,
    )


def align_rotation_to_vector(rotation: Term, target_vector: Term, /, *, factor: Scalar = 1.0, axis: Axis = "Z", pivot_axis: PivotAxis = "AUTO") -> Expr:
    """Aligns a rotation toward a vector via Blender 5.4 `FunctionNodeAlignRotationToVector`."""
    return Expr(
        kind=bpy.types.FunctionNodeAlignRotationToVector,
        inputs=(("Rotation", rotation), ("Factor", factor), ("Vector", target_vector)),
        members={"axis": axis, "pivot_axis": pivot_axis},
        socket="Rotation",
        socket_type=bpy.types.NodeSocketRotation,
    )


def invert_rotation(rotation: Term, /) -> Expr:
    """Inverts a rotation via Blender 5.4 `FunctionNodeInvertRotation`."""
    return Expr(kind=bpy.types.FunctionNodeInvertRotation, inputs=(("Rotation", rotation),), socket="Rotation", socket_type=bpy.types.NodeSocketRotation)


def rotate_rotation(rotation: Term, rotate_by: Term, /, *, rotation_space: RotationSpace = "GLOBAL") -> Expr:
    """Composes two rotations via Blender 5.4 `FunctionNodeRotateRotation`."""
    return Expr(
        kind=bpy.types.FunctionNodeRotateRotation,
        inputs=(("Rotation", rotation), ("Rotate By", rotate_by)),
        members={"rotation_space": rotation_space},
        socket="Rotation",
        socket_type=bpy.types.NodeSocketRotation,
    )


def rotate_vector(value: Term, rotation: Term, /) -> Expr:
    """Rotates a 3D vector via Blender 5.4 `FunctionNodeRotateVector`."""
    return Expr(kind=bpy.types.FunctionNodeRotateVector, inputs=(("Vector", value), ("Rotation", rotation)), socket="Vector", socket_type=bpy.types.NodeSocketVector)


def rotation_to_euler(rotation: Term, /) -> Expr:
    """Converts a rotation to XYZ Euler angles via Blender 5.4 `FunctionNodeRotationToEuler`."""
    return Expr(kind=bpy.types.FunctionNodeRotationToEuler, inputs=(("Rotation", rotation),), socket="Euler", socket_type=bpy.types.NodeSocketVector)


def rotation_to_axis_angle(rotation: Term, /, *, output: Literal["Axis", "Angle"] = "Axis") -> Expr:
    """Converts a rotation to axis-angle via Blender 5.4 `FunctionNodeRotationToAxisAngle`."""
    socket_type = bpy.types.NodeSocketVector if output == "Axis" else bpy.types.NodeSocketFloat
    return Expr(kind=bpy.types.FunctionNodeRotationToAxisAngle, inputs=(("Rotation", rotation),), socket=output, socket_type=socket_type)


def rotation_to_quaternion(rotation: Term, /, *, output: Literal["W", "X", "Y", "Z"] = "W") -> Expr:
    """Converts a rotation to quaternion component `output` via Blender 5.4 `FunctionNodeRotationToQuaternion`."""
    return Expr(kind=bpy.types.FunctionNodeRotationToQuaternion, inputs=(("Rotation", rotation),), socket=output, socket_type=bpy.types.NodeSocketFloat)


def float_to_int(value: Scalar, /, *, rounding_mode: "rna_enums.NodeFloatToIntItems" = "ROUND") -> Expr:
    """Converts a float scalar to an integer via Blender 5.4 `FunctionNodeFloatToInt`."""
    return Expr(kind=bpy.types.FunctionNodeFloatToInt, inputs=((0, value),), members={"rounding_mode": rounding_mode}, socket=0, socket_type=bpy.types.NodeSocketInt)


def integer_math(operation: "rna_enums.NodeIntegerMathItems", /, *operands: Term) -> Expr:
    """Builds Blender 5.4 `FunctionNodeIntegerMath` over its enabled integer inputs in order."""
    return Expr(kind=bpy.types.FunctionNodeIntegerMath, inputs=tuple(enumerate(operands)), members={"operation": operation}, socket=0, socket_type=bpy.types.NodeSocketInt)


def boolean_math(operation: "rna_enums.NodeBooleanMathItems", /, *operands: Term) -> Expr:
    """Builds Blender 5.4 `FunctionNodeBooleanMath` over its enabled boolean inputs in order."""
    return Expr(kind=bpy.types.FunctionNodeBooleanMath, inputs=tuple(enumerate(operands)), members={"operation": operation}, socket=0, socket_type=bpy.types.NodeSocketBool)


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


# --- [LOWERING]


def lowered(tree: type[GraphTree], *roots: Expr) -> Outcome[Graph]:
    """Lowers root expressions via iterative topological DAG ordering with O(V) structural-hash memoization and 5.4 zone-pair extraction."""

    def child_exprs(expr: Expr) -> tuple[Expr, ...]:
        return tuple(child for child in (*(term for _, term in expr.inputs if isinstance(term, Expr)), *expr.kept, *expr.paired.to_list()))

    def encode_term(obj: object) -> object:
        match obj:
            case bpy.types.ID():
                library = obj.library.filepath if obj.library is not None else ""
                return ("bpy.types.ID", type(obj).__name__, obj.name, library)
            case Path():
                return ("Path", str(obj))
            case numpy.generic():
                return obj.item()
            case _:
                raise TypeError(f"Unsupported expression value for structural hashing: {type(obj).__name__}")

    nodes = reached(roots, child_exprs)
    nodes_by_id = {id(expr): expr for expr in nodes}
    deps = {id(expr): tuple(id(child) for child in child_exprs(expr)) for expr in nodes}
    topo_order = tuple(TopologicalSorter(deps).static_order())

    def step(state: tuple[dict[int, Key], set[Key], list[int]], node_id: int) -> tuple[dict[int, Key], set[Key], list[int]]:
        keys_by_id, seen_keys, emitted_ids = state
        expr = nodes_by_id[node_id]

        def term_form(term: Term) -> tuple[object, ...]:
            match term:
                case Expr():
                    return ("key", keys_by_id[id(term)], term.socket)
                case End(node=node, socket=socket):
                    return ("end", node, socket)
                case _:
                    return ("value", term)

        paired_ref = expr.paired.map(lambda partner: keys_by_id[id(partner)]).to_optional()
        parts = (
            expr.kind.__name__,
            tuple(expr.members.items()),
            tuple((address, term_form(term)) for address, term in expr.inputs),
            expr.content.map(lambda content: content.digest_form).to_optional(),
            paired_ref,
        )
        structural_key = f"n{content_hash(Expr, msgspec.msgpack.encode(parts, order='deterministic', enc_hook=encode_term)).hex()}"
        assigned_key = expr.key.default_value(structural_key)
        keys_by_id[node_id] = assigned_key
        if expr.key.is_some() or assigned_key not in seen_keys:
            seen_keys.add(assigned_key)
            emitted_ids.append(node_id)
        return keys_by_id, seen_keys, emitted_ids

    keys_by_id, _, emitted_ids = reduce(step, topo_order, ({}, set(), []))

    def claimed(node_id: int) -> Outcome[Graph]:
        expr = nodes_by_id[node_id]
        key = keys_by_id[node_id]
        literals = {address: term for address, term in expr.inputs if not isinstance(term, Expr | End)}
        zones = tuple(ZonePair(input_key=keys_by_id[id(partner)], output_key=key) for partner in expr.paired.to_list())
        return native(tree, expr.kind).map(lambda kind: Graph(kind=tree, nodes={key: Node(kind=kind, members=expr.members, inputs=literals, content=expr.content)}, zones=zones))

    links = tuple(
        dict.fromkeys(
            Link(source=End(node=keys_by_id[id(term)], socket=term.socket) if isinstance(term, Expr) else term, target=End(node=keys_by_id[node_id], socket=address))
            for node_id in emitted_ids
            for expr in (nodes_by_id[node_id],)
            for address, term in expr.inputs
            if isinstance(term, Expr | End)
        )
    )
    return accumulated(map(claimed, emitted_ids)).bind(lambda claims: Graph.merged(tree, (*claims, Graph(kind=tree, links=links))))


# --- [GROUPS]


def built(key: Key, interface: Interface, outputs: Mapping[Key, Term], kind: type[GraphTree], /, *, name: Option[str] = NOTHING) -> Outcome[NodeGroup]:
    """Builds group around output terms, adding Group Input node for interface inputs or panels."""
    entered = (Graph(kind=kind, nodes={INPUTS: Node(kind=bpy.types.NodeGroupInput)}),) if interface.inputs or interface.panels else ()

    def held(body: Graph) -> Outcome[Graph]:
        read = frozenset(link.source.socket for link in body.links if link.source.node == INPUTS)
        unread = tuple(entry[0] for item_k, entry, _, _ in interface.walked() if item_k not in read and not isinstance(entry, InterfacePanel) and entry[1] == "INPUT")
        menus = tuple(menu(End(node=INPUTS, socket=socket.key), dict.fromkeys(socket.items, 0.0)).keyed(item_key(INPUTS, socket.key)) for socket in unread if socket.items)
        stocks = tuple(
            Expr(kind=stock.node, inputs=((stock.input, End(node=INPUTS, socket=socket.key)),)).keyed(item_key(INPUTS, socket.key))
            for socket in unread
            if isinstance(stock := socket.kind, StockInput) and socket.base is bpy.types.NodeSocketMenu
        )
        return lowered(kind, *menus, *stocks).bind(lambda selected: Graph.merged(kind, (*entered, body, selected)))

    output = Expr(kind=bpy.types.NodeGroupOutput, inputs=tuple(outputs.items()), members={"is_active_output": True}, key=Some(OUTPUTS))
    return (
        interface
        .warm()
        .bind(lambda _: lowered(kind, output))
        .bind(held)
        .map(lambda graph: NodeGroup(key=key, name=name.default_with(lambda: bpy.path.display_name(key)), interface=interface, graph=graph))
    )


def placed(group: NodeGroup, inputs: Mapping[Key, Term], output: Key) -> Expr:
    """Places a group node pointed at the group over operands by input item key, read at one output item."""
    socket = {socket.key: socket for socket in group.interface.outputs}[output]
    return Expr(kind=bpy.types.ShaderNodeGroup, inputs=tuple(inputs.items()), content=Some(group), socket=output, socket_type=socket.refined)


def grouped[**P](*, kind: type[GraphTree], key: Option[Key] = NOTHING) -> Callable[[Body[P]], Group[P]]:
    """Declares a body as an owned group of `kind`, built once at declaration and called like the body to place its group node."""

    def declared(body: Body[P]) -> Group[P]:
        name = body.__name__.lstrip("_")
        owned_key = key.default_with(lambda: item_key(body.__module__.rpartition(".")[2].lstrip("_"), name))
        hints = get_type_hints(body, include_extras=True)
        metadata = {param: inspect_annotation(annotation, annotation_source=AnnotationSource.ANY, unpack_type_aliases="eager").metadata for param, annotation in hints.items()}
        signature = inspect.signature(body)

        def annotated(param: str) -> Option[type[bpy.types.NodeSocket]]:
            return option.of_optional(next((held for held in metadata.get(param, ()) if isinstance(held, type) and issubclass(held, bpy.types.NodeSocket)), None))

        def parameter(held: inspect.Parameter) -> Socket:
            bounds = tuple(meta for meta in metadata.get(held.name, ()) if isinstance(meta, msgspec.Meta))
            socket = Socket.of(held.name, Annotated[float, *bounds] if bounds else float, None if held.default is inspect.Parameter.empty else held.default).value
            return annotated(held.name).map(lambda shape: msgspec.structs.replace(socket, kind=shape)).default_value(socket)

        def assembled(inputs: tuple[Socket, ...]) -> Outcome[NodeGroup]:
            bound = inspect.BoundArguments(signature, {entry.key: group_input(entry.key, entry.refined) for entry in inputs})
            match body(*bound.args, **bound.kwargs):
                case Expr() | End() | int() | float() as value:
                    outputs: Mapping[Key, Term] = {RESULT: value}
                    result = annotated("return")
                case values:
                    outputs = values
                    result = NOTHING
            interface = Interface(inputs=inputs, outputs=tuple(Socket(key=item, kind=result.default_with(partial(widest, term))) for item, term in outputs.items()))
            return built(owned_key, interface, outputs, kind, name=Some(bpy.path.display_name(key.default_value(name))))

        match assembled(tuple(map(parameter, signature.parameters.values()))):
            case Ok(group):
                return Group(body=body, group=group)
            case Error(faults):
                raise LookupError(owned_key, faults)

    return declared


# --- [EVALUATION]


def column(name: str, socket_type: type[bpy.types.NodeSocket] = bpy.types.NodeSocketFloat) -> Expr:
    """Reads one named per-point column `sampled` writes, as `socket_type`."""
    return Expr(kind=bpy.types.GeometryNodeInputNamedAttribute, inputs=(("Name", name),), members={"data_type": STORED_ATTRIBUTES[socket_type][0]}, socket="Attribute", socket_type=socket_type)


def sampled(identity: Identity, columns: Mapping[str, ArrayLike], *roots: Expr) -> Outcome[tuple[NDArray[numpy.float32], ...]]:
    """Evaluates expressions over named per-point columns through stock geometry nodes over a scratch point cloud."""
    label = ".sampled"
    held = {name: numpy.ascontiguousarray(values, dtype=numpy.float32) for name, values in columns.items()}
    count = len(next(iter(held.values()), numpy.zeros(0)))
    names = tuple(f"{label}_{index}" for index in range(len(roots)))
    stored = reduce(
        lambda geometry, pair: Expr(
            kind=bpy.types.GeometryNodeStoreNamedAttribute,
            inputs=(("Geometry", geometry), ("Name", pair[0]), ("Value", pair[1])),
            members={"data_type": STORED_ATTRIBUTES[pair[1].socket_type][0], "domain": "POINT"},
            socket="Geometry",
            socket_type=bpy.types.NodeSocketGeometry,
        ),
        zip(names, roots),
        group_input(GEOMETRY_SOCKET.key, bpy.types.NodeSocketGeometry),
    )

    def scratched(scratch: ExitStack) -> Outcome[tuple[NDArray[numpy.float32], ...]]:
        scene = bpy.data.scenes.new(label)
        cloud = bpy.data.pointclouds.new(label)
        holder = bpy.data.objects.new(label, cloud)
        scratch.callback(bpy.data.batch_remove, ids=(holder, cloud, scene))
        scene.collection.objects.link(holder)
        cloud.resize(count)
        attributes = cloud.attributes

        def attributed(name: str, values: NDArray[numpy.float32]) -> Outcome[None]:
            kind, member, _ = STORED_ATTRIBUTES[COLUMN_SOCKETS[1 if values.ndim == 1 else values.shape[1]]]
            found = option.of_optional(attributes.get(name)).default_with(lambda: attributes.new(name, kind, "POINT"))
            return (
                catch(found.data.foreach_set, exception=TypeError)(member, values.ravel()).map_error(partial(Fault.of, HostReason.REFUSED, found))
                if isinstance(found, PointAttribute)
                else Error(Fault.of(HostReason.REFUSED, found, found.data_type))
            )

        def column_read(points: bpy.types.PointCloud, name: str, socket_type: type[bpy.types.NodeSocket]) -> Outcome[NDArray[numpy.float32]]:
            _, member, width = STORED_ATTRIBUTES[socket_type]
            values = numpy.empty(count * width, dtype=numpy.float32)

            def read(attribute: PointAttribute) -> Outcome[NDArray[numpy.float32]]:
                return (
                    catch(attribute.data.foreach_get, exception=TypeError)(member, values)
                    .map_error(partial(Fault.of, HostReason.REFUSED, attribute))
                    .map(lambda _: values if width == 1 else values.reshape(count, width))
                )

            return (
                catch(lambda: points.attributes[name], exception=KeyError)()
                .map_error(partial(Fault.of, Reason.ABSENT, points.attributes, member=name))
                .bind(lambda found: read(found) if isinstance(found, PointAttribute) else Error(Fault.of(HostReason.REFUSED, found, found.data_type)))
            )

        def geometry_read(tree: bpy.types.NodeTree) -> Outcome[tuple[NDArray[numpy.float32], ...]]:
            return (
                typed(bpy.types.NodesModifier, holder.modifiers, holder.modifiers.new("Field", "NODES"))
                .bind(lambda modifier: written(modifier, ("node_group",), tree))
                .bind(lambda _: evaluated_depsgraph(scene.view_layers[0]))
                .bind(lambda depsgraph: catch(holder.evaluated_get(depsgraph).evaluated_geometry, exception=TypeError)().map_error(partial(Fault.of, HostReason.REFUSED, holder)))
                .bind(
                    lambda geometry: (
                        option
                        .of_optional(try_downcast(bpy.types.PointCloud, geometry.pointcloud))
                        .to_result_with(lambda: Fault.of(Reason.ABSENT, geometry, member="pointcloud"))
                        .bind(lambda points: accumulated(column_read(points, name, root.socket_type) for name, root in zip(names, roots)))
                    )
                )
            )

        interface = Interface(inputs=(GEOMETRY_SOCKET,), outputs=(msgspec.structs.replace(GEOMETRY_SOCKET, key=RESULT),))
        return (
            accumulated(starmap(attributed, held.items()))
            .bind(
                lambda _: paired(
                    built(label, interface, {RESULT: stored}, bpy.types.GeometryNodeTree, name=Some(label)), tracked(scratch, bpy.data.node_groups.remove, new_group(bpy.types.GeometryNodeTree, label))
                )
            )
            .bind(lambda pair: reconciled(*pair, identity).map(lambda _: pair[1]))
            .bind(geometry_read)
        )

    with ExitStack() as scratch:
        return scratched(scratch)


# --- [COMPOSITION] ----------------------------------------------------------------------

POSITION: Final = column("position", bpy.types.NodeSocketVector)
W: Final = column("w")

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "EXPRESSIONS",
    "POSITION",
    "Axis",
    "Body",
    "CompareMode",
    "ExpressionNamespace",
    "Group",
    "PivotAxis",
    "RotationSpace",
    "W",
    "align_rotation_to_vector",
    "axes_to_rotation",
    "axis_angle_to_rotation",
    "boolean_math",
    "built",
    "column",
    "combine_matrix",
    "combine_transform",
    "compare",
    "euler_to_rotation",
    "float_to_int",
    "grouped",
    "integer_math",
    "invert_matrix",
    "invert_rotation",
    "lowered",
    "matrix_determinant",
    "matrix_multiply",
    "matrix_svd",
    "placed",
    "project_point",
    "quaternion_to_rotation",
    "rotate_rotation",
    "rotate_vector",
    "rotation_to_axis_angle",
    "rotation_to_euler",
    "rotation_to_quaternion",
    "sampled",
    "separate_matrix",
    "separate_transform",
    "transform_direction",
    "transform_point",
    "transpose_matrix",
]
