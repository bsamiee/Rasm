"""Order, simplify and lower expressions into a graph."""

from collections import defaultdict
from collections.abc import Callable, Iterable, Mapping
from functools import cache
from graphlib import TopologicalSorter
from itertools import count, starmap
from types import MappingProxyType
from typing import Final

import bpy
from expression import Error, Some
import msgspec.structs
import numpy
from numpy.typing import NDArray

from rasm.datablocks.rna.values import Value
from rasm.nodes.expressions.terms import broadcast_term, Expr, math, rgba, SCALAR_OPERANDS, Term, xyz
from rasm.nodes.graphs.topology import encode, End, Graph, GraphTree, Link, Node, NodeGroup, ordered_members, ZonePair
from rasm.nodes.trees.editing import native
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.hashes import content_hash
from rasm.records.traversal import reachable

# --- [VALUES] ---------------------------------------------------------------------------

CALCULATIONS: Final[Mapping[object, numpy.ufunc]] = MappingProxyType({
    "ABSOLUTE": numpy.absolute,
    "ADD": numpy.add,
    "ARCSINE": numpy.arcsin,
    "ARCTAN2": numpy.arctan2,
    "CEIL": numpy.ceil,
    "COSINE": numpy.cos,
    "DIVIDE": numpy.divide,
    "EXPONENT": numpy.exp,
    "FLOOR": numpy.floor,
    "GREATER_THAN": numpy.greater,
    "LESS_THAN": numpy.less,
    "MAXIMUM": numpy.maximum,
    "MINIMUM": numpy.minimum,
    "MULTIPLY": numpy.multiply,
    "POWER": numpy.power,
    "SCALE": numpy.multiply,
    "SINE": numpy.sin,
    "SQRT": numpy.sqrt,
    "SUBTRACT": numpy.subtract,
})
CHANNELS: Final[Mapping[str | int, int]] = MappingProxyType({"X": 0, "Y": 1, "Z": 2, "Red": 0, "Green": 1, "Blue": 2, "Alpha": 3, 0: 0, 1: 1, 2: 2, 3: 3})
NEUTRAL: Final[Mapping[numpy.ufunc, float]] = MappingProxyType({numpy.add: 0.0, numpy.divide: 1.0, numpy.multiply: 1.0, numpy.power: 1.0, numpy.subtract: 0.0})

# --- [TYPES] ----------------------------------------------------------------------------

type Inputs = Callable[[Expr], tuple[tuple[str | int, Term], ...]]

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [LOWERING]


def lower_expressions(tree: type[GraphTree], *roots: Expr) -> Outcome[Graph]:
    """Lowers expressions into one graph, sharing value nodes and leaving out those that change nothing, private occurrences, keyed nodes and kept roots staying."""
    shader = tree is bpy.types.ShaderNodeTree

    def stated(expr: Expr) -> tuple[tuple[str | int, Term], ...]:
        """Inputs the tree's own node class holds, shader trees combining no opacity."""
        return tuple(row for row in expr.inputs if CHANNELS.get(row[0]) != CHANNELS["Alpha"]) if shader and expr.kind is bpy.types.ShaderNodeCombineColor else expr.inputs

    @cache
    def settled(expr: Expr) -> Term:
        match None if expr.key.is_some() else simplified(expr, operands, shader=shader):
            case Expr(socket_type=shape) as found if shape is expr.socket_type:
                return settled(found)
            case None | Expr() | End():
                return expr
            case constant:
                return constant

    @cache
    def operands(expr: Expr) -> tuple[tuple[str | int, Term], ...]:
        """Keep a literal thickness as the socket default and supply the link the material output reads."""
        values = tuple((address, fitted(settled(term), input_shape(expr, address)) if isinstance(term, Expr) else term) for address, term in stated(expr))
        if expr.kind is bpy.types.ShaderNodeOutputMaterial:
            thickness = (
                (address, Expr(kind=bpy.types.ShaderNodeValue, members={("outputs", 0, "default_value"): float(value)}))
                for address, value in values
                if address in {"Thickness", 3} and isinstance(value, int | float)
            )
            return (*values, *thickness)
        return values

    def arranged(seeds: Iterable[Expr], inputs: Inputs) -> tuple[tuple[Expr, ...], tuple[Expr, ...]]:
        def sources(expr: Expr) -> tuple[Expr, ...]:
            return (*(term for _, term in inputs(expr.occurrence) if isinstance(term, Expr)), *expr.occurrence.paired.to_list())

        views = tuple(reachable(seeds, lambda expr: sources(expr) + expr.kept))
        return views, tuple(TopologicalSorter({expr.occurrence: tuple(source.occurrence for source in sources(expr)) for expr in views}).static_order())

    views, upstream_first = arranged(roots, stated)
    simplest = {expr: operands(expr) for expr in upstream_first}
    _, order = arranged((*roots, *(root for view in views for root in (*view.kept, *((view,) if view.key.is_some() else ())))), lambda expr: simplest[expr] if expr in simplest else operands(expr))

    groups = {expr: group for expr in order if isinstance(group := expr.content.to_optional(), NodeGroup)}
    indices: defaultdict[tuple[type[bpy.types.Node], Identifier | None], count[int]] = defaultdict(count)
    regions = {
        region: next(indices[expr.kind, group.key if (group := groups.get(expr)) is not None else None])
        for region, expr in {expr.region: expr for expr in order if expr.region is not None and expr.key.is_none()}.items()
    }

    @cache
    def wired(expr: Expr) -> tuple[tuple[str | int, End | Value], ...]:
        return tuple((address, End(node=keyed(term.occurrence), socket=term.socket) if isinstance(term, Expr) else term) for address, term in operands(expr))

    @cache
    def declaration(expr: Expr) -> tuple[object, ...]:
        group = groups.get(expr)
        return (
            expr.kind.__name__,
            ordered_members(expr.paths),
            wired(expr),
            (group.key, group.graph.kind.__name__, group.single) if group is not None else expr.content.map(lambda content: content.digest_form).to_optional(),
            expr.paired.map(lambda partner: keyed(partner.occurrence)).to_optional(),
        )

    @cache
    def keyed(expr: Expr) -> Identifier:
        match expr.key:
            case Some(key):
                return key
            case _:
                return f"n{content_hash(Expr, encode((*declaration(expr), *(() if expr.region is None else (regions[expr.region],))))).hex()}"

    def signature(expr: Expr) -> tuple[object, ...]:
        group = groups.get(expr)
        return expr.region, declaration(expr), None if group is None else group.digest_form

    placed = {keyed(expr): expr for expr in order}
    clashing = tuple(dict.fromkeys(key for expr in order if (held := placed[key := keyed(expr)]) is not expr and signature(held) != signature(expr)))
    if clashing:
        return Error(Fault.of(Reason.OUTSIDE, tree, clashing, member="distinct expression declarations"))

    def claimed(key: Identifier, expr: Expr) -> Outcome[tuple[Identifier, Node]]:
        literals = {address: term for address, term in wired(expr) if not isinstance(term, End)}
        return native(tree, expr.kind).map(lambda kind: (key, Node(kind=kind, members=expr.paths, inputs=literals, content=expr.content, derived=expr.key.is_none())))

    links = (Link(source=term, target=End(node=key, socket=address)) for key, expr in placed.items() for address, term in wired(expr) if isinstance(term, End))
    zones = (ZonePair(input_key=keyed(partner.occurrence), output_key=key) for key, expr in placed.items() for partner in expr.paired.to_list())
    return accumulated(starmap(claimed, placed.items())).bind(lambda nodes: Graph.merged(tree, nodes=nodes, links=links, zones=zones))


# --- [SIMPLIFICATION]


def folded(expr: Expr, /) -> Term:
    """Constant or operand a shader expression comes to by its own terms, else the expression."""
    found = simplified(expr, lambda held: held.inputs, shader=True)
    return expr if found is None else found


def simplified(expr: Expr, operands: Inputs, /, *, shader: bool) -> Term:
    """Constant, operand or shorter node an expression comes to over simplified operands, none where it stays as it is."""
    inputs, members, shape = dict(operands(expr.occurrence)), expr.paths, expr.socket_type
    terms = tuple(inputs.values()) if tuple(inputs) == tuple(range(len(inputs))) else ()

    def channels(source: Term) -> dict[int, Term]:
        match source:
            case Expr(kind=bpy.types.ShaderNodeCombineXYZ | bpy.types.ShaderNodeCombineColor) if operation(source) == "RGB":
                return {CHANNELS[address]: term for address, term in operands(source.occurrence)}
            case tuple(constant):
                return {index: lane for index, lane in enumerate(constant) if isinstance(lane, int | float)}
            case _:
                return {}

    def shorter(name: str, *held: Term) -> Expr:
        return msgspec.structs.replace(expr, inputs=tuple(enumerate(held)), members={**members, ("operation",): name})

    match expr.kind, operation(expr), terms:
        case bpy.types.ShaderNodeMath | bpy.types.ShaderNodeVectorMath, "MULTIPLY_ADD", (a, b, c):
            product = computed("MULTIPLY", shape, a, b, shader=shader)
            return shorter("ADD", product, c) if product is not None else shorter("MULTIPLY", a, b) if uniform(c) == 0.0 else None
        case bpy.types.ShaderNodeMath | bpy.types.ShaderNodeVectorMath, name, _:
            match computed(name, shape, *terms, shader=shader):
                case found if not bool(members.get(("use_clamp",))):
                    return found
                case int() | float() as number:
                    return min(max(number, 0.0), 1.0)
                case Expr(kind=bpy.types.ShaderNodeMath) as source if source.key.is_none():
                    return msgspec.structs.replace(source, members={**source.paths, ("use_clamp",): True})
                case _:
                    return None
        case bpy.types.ShaderNodeMix, "MIX", (factor, a, b) if a == b and spare(factor, shader=shader):
            return a
        case bpy.types.ShaderNodeMix, "MIX", (int() | float() as factor, int() | float() | tuple() as a, int() | float() | tuple() as b) if 0.0 <= factor <= 1.0:
            first, second = map(components, (a, b))
            return constant(first + factor * (second - first), shape)
        case bpy.types.ShaderNodeMix, "MIX" | "ADD" | "SUBTRACT" | "MULTIPLY" | "DIVIDE", (factor, a, b) if uniform(factor) == 0.0 and spare(b, shader=shader):
            return a
        case bpy.types.ShaderNodeMix, "MIX", (factor, a, b) if uniform(factor) == 1.0 and spare(a, shader=shader):
            return b
        case bpy.types.ShaderNodeMix, "ADD" | "SUBTRACT" | "MULTIPLY" | "DIVIDE" as blend, (factor, a, b) if uniform(factor) == 1.0:
            found = computed(blend, shape, a, b, shader=shader)
            return found if shader or found is a else None
        case bpy.types.ShaderNodeSeparateXYZ | bpy.types.ShaderNodeSeparateColor, "RGB", (source,):
            lanes = channels(source)
            found = lanes.pop(CHANNELS[expr.socket], None)
            return found if all(spare(lane, shader=shader) for lane in lanes.values() if lane is not found) else None
        case bpy.types.ShaderNodeCombineXYZ | bpy.types.ShaderNodeCombineColor, "RGB", _:
            lanes = channels(expr)
            numbers = tuple(term for term in (*(lanes.get(index, 0.0) for index in range(3)), lanes.get(3, 1.0)) if isinstance(term, int | float))
            return broadcast_term(numbers, shape) if len(numbers) == 4 else None
        case _:
            return None


def operation(expr: Expr, /) -> Value:
    """Member naming what an arithmetic, mix or channel node does, none for a mix that clamps its result."""
    match expr.kind:
        case bpy.types.ShaderNodeMath | bpy.types.ShaderNodeVectorMath:
            return expr.paths.get(("operation",), "ADD")
        case bpy.types.ShaderNodeMix if expr.socket_type is not bpy.types.NodeSocketColor:
            return "MIX"
        case bpy.types.ShaderNodeMix:
            return None if bool(expr.paths.get(("clamp_result",))) else expr.paths.get(("blend_type",), "MIX")
        case _:
            return expr.paths.get(("mode",), "RGB")


@numpy.errstate(all="ignore")
def computed(name: Value, shape: type[bpy.types.NodeSocket], /, *terms: Term, shader: bool) -> Term:
    """An operation over constants in Blender's precision, or the operand that decides it alone, none where the node has to run."""
    calculate = CALCULATIONS.get(name)
    numbers = tuple(components(term) for term in terms if isinstance(term, int | float | tuple))
    match terms:
        case _ if calculate is None or calculate.nin != len(terms):
            return None
        case _ if len(numbers) == len(terms) and numpy.isfinite(lanes := calculate(*numbers)).all():
            return constant(lanes, shape)
        case a, b if uniform(b) == NEUTRAL.get(calculate, numpy.nan):
            return a
        case a, b if uniform(a) == (numpy.nan if calculate.identity is None else calculate.identity):
            return b
        case (Expr() as a, Expr() as b) if name == "SUBTRACT" and a.occurrence is b.occurrence and a.socket == b.socket and spare(a, shader=shader):
            return broadcast_term(0.0, shape)
        case a, b if (name in {"MULTIPLY", "SCALE"} or (name == "DIVIDE" and shape is not bpy.types.NodeSocketColor)) and 0.0 in {uniform(a), uniform(b)}:
            return broadcast_term(0.0, shape) if spare(a, shader=shader) and spare(b, shader=shader) else None
        case _:
            return None


# --- [OPERANDS]


def components(term: Term, /) -> NDArray[numpy.float32]:
    """Lanes of a constant in Blender's precision, without opacity."""
    return numpy.asarray(term[:3] if isinstance(term, tuple) else term, numpy.float32)


def constant(lanes: NDArray[numpy.float32 | numpy.bool], shape: type[bpy.types.NodeSocket], /) -> Term:
    """Writes computed lanes as the literal a socket shape takes."""
    held = lanes.astype(float)
    return broadcast_term(tuple(held.tolist()) if held.ndim else held.item(), shape)


def spare(term: Term, /, *, shader: bool) -> bool:
    """Whether a result may leave an operand out. Outside shader trees a connected one also gives it its canvas, grid or list."""
    match term:
        case Expr(structure_type=structure):
            return shader or structure == "SINGLE"
        case End():
            return shader
        case _:
            return True


def fitted(found: Term, shape: type[bpy.types.NodeSocket] | None, /) -> Term:
    """Writes a constant into an input whose shape holds it, and gives any other input one node that does."""
    match found, shape:
        case Expr() | End(), _:
            return found
        case (int() | float(), bpy.types.NodeSocketFloat) | (int() | float() | tuple(), bpy.types.NodeSocketVector | bpy.types.NodeSocketColor):
            return broadcast_term(found, shape)
        case (float() | int() as x, float() | int() as y, float() | int() as z), _:
            return xyz(x, y, z)
        case (float() | int() as red, float() | int() as green, float() | int() as blue, float() | int() as alpha), _:
            return rgba(red, green, blue, alpha)
        case _:
            return math("ADD", found, 0.0)


def input_shape(expr: Expr, address: str | int, /) -> type[bpy.types.NodeSocket] | None:
    """Carrier an input takes, none for nodes that state no shape."""
    match expr.kind, address:
        case bpy.types.ShaderNodeMath | bpy.types.ShaderNodeCombineXYZ | bpy.types.ShaderNodeCombineColor, _:
            return bpy.types.NodeSocketFloat
        case bpy.types.ShaderNodeVectorMath, int():
            return bpy.types.NodeSocketFloat if SCALAR_OPERANDS.get(expr.paths.get(("operation",))) == address else bpy.types.NodeSocketVector
        case bpy.types.ShaderNodeSeparateXYZ, _:
            return bpy.types.NodeSocketVector
        case bpy.types.ShaderNodeSeparateColor, _:
            return bpy.types.NodeSocketColor
        case bpy.types.ShaderNodeMix, 0:
            return bpy.types.NodeSocketVector if expr.paths.get(("factor_mode",)) == "NON_UNIFORM" else bpy.types.NodeSocketFloat
        case (bpy.types.ShaderNodeMix | bpy.types.GeometryNodeMenuSwitch, int()) | (bpy.types.GeometryNodeSwitch, "False" | "True"):
            return expr.socket_type
        case _:
            return None


def uniform(term: Term, /) -> float | None:
    """Number every channel of a constant holds, opacity aside."""
    match term:
        case int() | float():
            return float(term)
        case (int() | float() as x, y, z, *_) if x == y == z:
            return float(x)
        case _:
            return None


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["folded", "lower_expressions"]
