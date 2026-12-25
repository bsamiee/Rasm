"""Order, simplify and lower expressions into a graph."""

from collections import defaultdict, deque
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

from rasm.datablocks.ids.marks import Key
from rasm.datablocks.rna.values import Value
from rasm.nodes.expressions.terms import broadcast_term, Expr, math, rgba, SCALAR_OPERANDS, Term, xyz
from rasm.nodes.graphs.topology import encode, End, Graph, GraphTree, Link, Node, NodeGroup, ordered_members, ZonePair
from rasm.nodes.trees.editing import native
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.stores import content_hash
from rasm.records.trees import reached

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
    "FLOORED_MODULO": numpy.mod,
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
CHANNELS: Final[Mapping[str | int, int]] = MappingProxyType({name: index for names in (range(4), "XYZ", ("Red", "Green", "Blue", "Alpha")) for index, name in enumerate(names)})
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
        return tuple((address, fitted(settled(term), input_shape(expr, address)) if isinstance(term, Expr) else term) for address, term in stated(expr))

    def arranged(seeds: Iterable[Expr], inputs: Inputs) -> tuple[tuple[Expr, ...], tuple[Expr, ...]]:
        def sources(expr: Expr) -> tuple[Expr, ...]:
            return (*(term for _, term in inputs(expr.occurrence) if isinstance(term, Expr)), *expr.occurrence.paired.to_list())

        views = tuple(reached(seeds, lambda expr: sources(expr) + expr.kept))
        return views, tuple(TopologicalSorter({expr.occurrence: tuple(source.occurrence for source in sources(expr)) for expr in views}).static_order())

    views, upstream_first = arranged(roots, stated)
    deque(map(operands, upstream_first), maxlen=0)
    _, order = arranged((*roots, *(root for view in views for root in (*view.kept, *((view,) if view.key.is_some() else ())))), operands)

    groups = {expr: group for expr in order if isinstance(group := expr.content.to_optional(), NodeGroup)}
    indices: defaultdict[tuple[type[bpy.types.Node], Key | None], count[int]] = defaultdict(count)
    regions = {
        region: next(indices[expr.kind, group.key if (group := groups.get(expr)) is not None else None])
        for region, expr in {expr.region: expr for expr in order if expr.region is not None and expr.key.is_none()}.items()
    }

    def term_form(term: Term) -> tuple[object, ...]:
        match term:
            case Expr():
                return ("key", keyed(term.occurrence), term.socket)
            case End(node=node, socket=socket):
                return ("end", node, socket)
            case _:
                return ("value", term)

    @cache
    def declaration(expr: Expr) -> tuple[object, ...]:
        group = groups.get(expr)
        return (
            expr.kind.__name__,
            ordered_members(expr.paths),
            tuple((address, term_form(term)) for address, term in operands(expr)),
            (group.key, group.graph.kind.__name__, group.single) if group is not None else expr.content.map(lambda content: content.digest_form).to_optional(),
            expr.paired.map(lambda partner: keyed(partner.occurrence)).to_optional(),
        )

    @cache
    def keyed(expr: Expr) -> Key:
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

    def claimed(key: Key, expr: Expr) -> Outcome[tuple[Key, Node]]:
        literals = {address: term for address, term in operands(expr) if not isinstance(term, Expr | End)}
        return native(tree, expr.kind).map(lambda kind: (key, Node(kind=kind, members=expr.paths, inputs=literals, content=expr.content)))

    links = (
        Link(source=End(node=keyed(term.occurrence), socket=term.socket) if isinstance(term, Expr) else term, target=End(node=key, socket=address))
        for key, expr in placed.items()
        for address, term in operands(expr)
        if isinstance(term, Expr | End)
    )
    zones = (ZonePair(input_key=keyed(partner.occurrence), output_key=key) for key, expr in placed.items() for partner in expr.paired.to_list())
    return accumulated(starmap(claimed, placed.items())).bind(lambda nodes: Graph.merged(tree, nodes=nodes, links=links, zones=zones))


# --- [SIMPLIFICATION]


def simplified(expr: Expr, operands: Inputs, /, *, shader: bool) -> Term:
    """Constant, operand or shorter node an expression comes to over simplified operands, none where it stays as it is."""
    inputs, members, shape = dict(operands(expr.occurrence)), expr.paths, expr.socket_type
    terms = tuple(inputs.values()) if tuple(inputs) == tuple(range(len(inputs))) else ()

    def channels(source: Term) -> dict[int, Term]:
        match source:
            case Expr(kind=bpy.types.ShaderNodeCombineXYZ | bpy.types.ShaderNodeCombineColor) if plain(source):
                return {CHANNELS[address]: term for address, term in operands(source.occurrence)}
            case tuple() as constant:
                return {index: lane for index, lane in enumerate(constant) if isinstance(lane, int | float)}
            case _:
                return {}

    def shorter(operation: str, *held: Term) -> Expr:
        return msgspec.structs.replace(expr, inputs=tuple(enumerate(held)), members={**members, ("operation",): operation})

    match expr.kind, terms:
        case bpy.types.ShaderNodeMath | bpy.types.ShaderNodeVectorMath, (a, b, c) if members.get(("operation",)) == "MULTIPLY_ADD":
            product = computed("MULTIPLY", shape, a, b, shader=shader)
            return shorter("ADD", product, c) if product is not None else shorter("MULTIPLY", a, b) if uniform(c) == 0.0 else None
        case bpy.types.ShaderNodeMath | bpy.types.ShaderNodeVectorMath, _:
            found = computed(members.get(("operation",)), shape, *terms, shader=shader)
            return limited(found) if bool(members.get(("use_clamp",))) else found
        case bpy.types.ShaderNodeMix, (factor, a, b) if not bool(members.get(("clamp_result",))):
            return blended(members.get(("blend_type",), "MIX") if shape is bpy.types.NodeSocketColor else "MIX", shape, factor, a, b, shader=shader)
        case bpy.types.ShaderNodeSeparateXYZ | bpy.types.ShaderNodeSeparateColor, (source,) if plain(expr):
            lanes = channels(source)
            found = lanes.pop(CHANNELS[expr.socket], None)
            return found if all(spare(lane, shader=shader) for lane in lanes.values() if lane is not found) else None
        case bpy.types.ShaderNodeCombineXYZ | bpy.types.ShaderNodeCombineColor, _ if plain(expr):
            lanes = channels(expr)
            numbers = tuple(term for term in (*(lanes.get(index, 0.0) for index in range(3)), lanes.get(3, 1.0)) if isinstance(term, int | float))
            return broadcast_term(numbers, shape) if len(numbers) == 4 else None
        case _:
            return None


def computed(operation: Value, shape: type[bpy.types.NodeSocket], /, *terms: Term, shader: bool) -> Term:
    """An operation over constants in Blender's precision, or the operand that decides it alone, none where the node has to run."""
    calculate = CALCULATIONS.get(operation)
    if calculate is None or calculate.nin != len(terms):
        return None

    if all(isinstance(term, int | float | tuple) for term in terms):
        with numpy.errstate(all="ignore"):
            lanes = calculate(*(numpy.asarray(term[:3] if isinstance(term, tuple) else term, numpy.float32) for term in terms)).astype(float)
        if numpy.isfinite(lanes).all():
            return broadcast_term(tuple(lanes.tolist()) if lanes.ndim else lanes.item(), shape)

    absorbing = operation in {"MULTIPLY", "SCALE"} or (operation == "DIVIDE" and shape is not bpy.types.NodeSocketColor)
    match terms:
        case a, b if uniform(b) == NEUTRAL.get(calculate, numpy.nan):
            return a
        case a, b if uniform(a) == (numpy.nan if calculate.identity is None else calculate.identity):
            return b
        case a, b if absorbing and 0.0 in {uniform(a), uniform(b)} and spare(a, shader=shader) and spare(b, shader=shader):
            return broadcast_term(0.0, shape)
        case _:
            return None


def limited(found: Term, /) -> Term:
    """Clamps a constant, or the Math node that computes a term, in place of adding a node for it."""
    match found:
        case int() | float():
            return min(max(found, 0.0), 1.0)
        case Expr(kind=bpy.types.ShaderNodeMath) if found.key.is_none():
            return msgspec.structs.replace(found, members={**found.paths, ("use_clamp",): True})
        case _:
            return None


def blended(blend: Value, shape: type[bpy.types.NodeSocket], factor: Term, a: Term, b: Term, /, *, shader: bool) -> Term:
    """Side a constant factor selects, or the arithmetic a full factor leaves, which outside shader trees keeps the opacity of `a`."""
    match blend, uniform(factor):
        case "MIX" | "ADD" | "SUBTRACT" | "MULTIPLY" | "DIVIDE", 0.0 if spare(b, shader=shader):
            return a
        case "MIX", 1.0 if spare(a, shader=shader):
            return b
        case "ADD" | "SUBTRACT" | "MULTIPLY" | "DIVIDE", 1.0:
            found = computed(blend, shape, a, b, shader=shader)
            return found if shader or found is a else None
        case _:
            return None


# --- [OPERANDS]


def plain(expr: Expr, /) -> bool:
    """Whether a node splits or combines channels as they are, in place of hue, saturation, value or lightness."""
    return expr.paths.get(("mode",), "RGB") == "RGB"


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

__all__ = ["lower_expressions"]
