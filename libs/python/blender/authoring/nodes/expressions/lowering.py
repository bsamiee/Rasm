"""Order, simplify and lower expressions into a graph."""

from collections import defaultdict
from collections.abc import Callable, Mapping
from functools import cache, partial
from graphlib import CycleError, TopologicalSorter
from itertools import count
from types import MappingProxyType
from typing import Final

import bpy
from expression import Error, Some
from expression.extra.result import catch
import msgspec.structs
import numpy

from rasm.datablocks.ids.marks import Key
from rasm.datablocks.rna.values import Value
from rasm.nodes.expressions.terms import broadcast_term, Expr, math, Term, xyz
from rasm.nodes.graphs.topology import encode, End, Graph, GraphTree, Link, Node, NodeGroup, ordered_members, ZonePair
from rasm.nodes.trees.editing import native
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.stores import content_hash
from rasm.records.trees import reached

# --- [VALUES] ---------------------------------------------------------------------------

CALCULATIONS: Final[Mapping[object, numpy.ufunc]] = MappingProxyType({
    "ABSOLUTE": numpy.absolute,
    "ADD": numpy.add,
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
NEUTRAL: Final[Mapping[object, tuple[float | None, float | None]]] = MappingProxyType({
    "ADD": (0.0, 0.0),
    "DIVIDE": (None, 1.0),
    "MULTIPLY": (1.0, 1.0),
    "POWER": (None, 1.0),
    "SCALE": (None, 1.0),
    "SUBTRACT": (None, 0.0),
})
CHANNELS: Final[Mapping[str | int, int]] = MappingProxyType({"X": 0, "Y": 1, "Z": 2, "Red": 0, "Green": 1, "Blue": 2})

# --- [TYPES] ----------------------------------------------------------------------------

type Inputs = Callable[[Expr], tuple[tuple[str | int, Term], ...]]

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [LOWERING]


def lower_expressions(tree: type[GraphTree], *roots: Expr) -> Outcome[Graph]:
    """Lowers expressions into one graph, sharing value nodes, preserving private occurrences and leaving out nodes that change nothing."""
    shader = tree is bpy.types.ShaderNodeTree

    @cache
    def stated(expr: Expr) -> tuple[tuple[str | int, Term], ...]:
        return tuple((address, term) for address, term in expr.inputs if address not in {"Alpha", 3}) if shader and expr.kind is bpy.types.ShaderNodeCombineColor else expr.inputs

    @cache
    def simplest(expr: Expr) -> Term:
        return expr if expr.key.is_some() or expr.kept or expr.region is not None else simplified(expr, operands, shader=shader)

    @cache
    def operands(expr: Expr) -> tuple[tuple[str | int, Term], ...]:
        return tuple((address, fitted(term, simplest(term), input_shape(expr, address)) if isinstance(term, Expr) else term) for address, term in stated(expr))

    @catch(exception=CycleError)
    def arranged(inputs: Inputs) -> tuple[tuple[Expr, ...], tuple[Expr, ...]]:
        def sources(expr: Expr) -> tuple[Expr, ...]:
            return (*(term for _, term in inputs(expr.occurrence) if isinstance(term, Expr)), *expr.occurrence.paired.to_list())

        views = tuple(reached(roots, lambda expr: sources(expr) + expr.kept))
        return views, tuple(TopologicalSorter({expr.occurrence: tuple(source.occurrence for source in sources(expr)) for expr in views}).static_order())

    def collected(views: tuple[Expr, ...], order: tuple[Expr, ...]) -> Outcome[Graph]:
        if missing := tuple(expr.socket for expr in views if shader and expr.kind is bpy.types.ShaderNodeSeparateColor and expr.socket in {"Alpha", 3}):
            return Error(Fault.of(Reason.ABSENT, bpy.types.ShaderNodeSeparateColor, member=missing[0]))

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
                    parts = (*declaration(expr), *(() if expr.region is None else (regions[expr.region],)))
                    return f"n{content_hash(Expr, encode(parts)).hex()}"

        by_key = {keyed(expr): expr for expr in order}

        def differs(held: Expr, expr: Expr) -> bool:
            first, second = groups.get(held), groups.get(expr)
            return ((expr.key.is_some() or held.key.is_some()) and (held.region != expr.region or declaration(held) != declaration(expr))) or (
                first is not second and first is not None and second is not None and first.digest_form != second.digest_form
            )

        collisions = tuple(dict.fromkeys(keyed(expr) for expr in order if (held := by_key[keyed(expr)]) is not expr and differs(held, expr)))
        if collisions:
            return Error(Fault.of(Reason.OUTSIDE, tree, collisions, member="distinct expression declarations"))
        emitted = by_key.values()
        resolve_kind = cache(partial(native, tree))

        def claimed(expr: Expr) -> Outcome[tuple[Key, Node]]:
            literals = {address: term for address, term in operands(expr) if not isinstance(term, Expr | End)}
            return resolve_kind(expr.kind).map(lambda kind: (keyed(expr), Node(kind=kind, members=expr.paths, inputs=literals, content=expr.content)))

        links = (
            Link(source=End(node=keyed(term.occurrence), socket=term.socket) if isinstance(term, Expr) else term, target=End(node=keyed(expr), socket=address))
            for expr in emitted
            for address, term in operands(expr)
            if isinstance(term, Expr | End)
        )
        zones = (ZonePair(input_key=keyed(partner.occurrence), output_key=keyed(expr)) for expr in emitted for partner in expr.paired.to_list())
        return accumulated(map(claimed, emitted)).bind(lambda nodes: Graph.merged(tree, nodes=nodes, links=links, zones=zones))

    return (
        arranged(stated)
        .map(lambda found: tuple(map(operands, found[1])))
        .bind(lambda _: arranged(operands))
        .map_error(partial(Fault.of, Reason.INVALID, tree, member="acyclic expression graph"))
        .bind(lambda found: collected(*found))
    )


# --- [SIMPLIFICATION]


def simplified(expr: Expr, operands: Inputs, /, *, shader: bool) -> Term:
    """What a node comes to over its simplified operands: a number, one operand, a shorter node, or itself."""
    inputs = dict(operands(expr.occurrence))
    addresses, terms = tuple(inputs), tuple(inputs.values())
    members, shape = expr.paths, expr.socket_type
    match expr.kind, terms:
        case bpy.types.ShaderNodeMath | bpy.types.ShaderNodeVectorMath, _ if addresses == tuple(range(len(terms))) and expr.socket in {"Value", "Vector"}:
            operation = members.get(("operation",))
            found = accumulated_product(expr, *terms) if operation == "MULTIPLY_ADD" and len(terms) == 3 else combined(operation, shape, *terms)
            result = limited(found) if members.get(("use_clamp",)) else found
        case bpy.types.ShaderNodeMix, (factor, a, b) if addresses == (0, 1, 2) and not members.get(("clamp_result",)):
            color = shape is bpy.types.NodeSocketColor
            result = blended(members.get(("blend_type",)) if color else "MIX", factor, a, b, whole=shader or not color)
            result = result if not isinstance(result, Expr) or result.socket_type is shape else None
        case bpy.types.ShaderNodeSeparateXYZ | bpy.types.ShaderNodeSeparateColor, (source,) if expr.socket in CHANNELS and members.get(("mode",), "RGB") == "RGB":
            result = component(source, expr.socket, operands)
        case bpy.types.ShaderNodeCombineXYZ, (float() | int(), float() | int(), float() | int()) if addresses == ("X", "Y", "Z"):
            result = terms
        case _:
            result = None
    return expr if result is None else result


def combined(operation: Value, shape: type[bpy.types.NodeSocket], /, *terms: Term) -> Term:
    """Computes an operation over numbers in Blender's precision, or passes on the operand a neutral number leaves as it is."""
    numbers = tuple(numeric(term) for term in terms)
    calculate = CALCULATIONS.get(operation)
    if calculate is not None and calculate.nin == len(terms) and None not in numbers:
        with numpy.errstate(all="ignore"):
            found = calculate(*(numpy.asarray(number, numpy.float32) for number in numbers))
        lanes = tuple(map(float, numpy.broadcast_to(found, 3 if shape is bpy.types.NodeSocketVector else 1)))
        return None if not numpy.isfinite(lanes).all() else lanes if len(lanes) == 3 else lanes[0]

    zero = (0.0, 0.0, 0.0) if shape is bpy.types.NodeSocketVector else 0.0
    match terms, tuple(map(uniform, numbers)), NEUTRAL.get(operation, (None, None)):
        case (Expr(socket_type=kind) as a, _), (_, float(second)), (_, float(right)) if second == right and kind is shape:
            return a
        case (_, Expr(socket_type=kind) as b), (float(first), _), (float(left), _) if first == left and kind is shape:
            return b
        case _, (0.0, _) | (_, 0.0), _ if operation in {"DIVIDE", "MULTIPLY", "SCALE"}:
            return zero
        case (Expr() as a, Expr() as b), _, _ if operation == "SUBTRACT" and a.occurrence is b.occurrence and a.socket == b.socket:
            return zero
        case _:
            return None


def accumulated_product(expr: Expr, a: Term, b: Term, c: Term, /) -> Term:
    """Drops the half of a multiply-add that changes nothing."""

    def shorter(operation: str, *terms: Term) -> Expr:
        return msgspec.structs.replace(expr, inputs=tuple(enumerate(terms)), members={**expr.paths, ("operation",): operation})

    match combined("MULTIPLY", expr.socket_type, a, b):
        case None:
            return shorter("MULTIPLY", a, b) if uniform(numeric(c)) == 0.0 else None
        case product:
            total = combined("ADD", expr.socket_type, product, c)
            return shorter("ADD", product, c) if total is None else total


def limited(found: Term, /) -> Term:
    """Clamps a number, or the Math node that computes a term, in place of adding a node for it."""
    match found:
        case float():
            return min(max(found, 0.0), 1.0)
        case Expr(kind=bpy.types.ShaderNodeMath) if found.key.is_none() and not found.kept:
            settled = found.paths.get(("use_clamp",)) or found.paths.get(("operation",)) in {"LESS_THAN", "GREATER_THAN", "COMPARE"}
            return found if settled else msgspec.structs.replace(found, members={**found.paths, ("use_clamp",): True})
        case _:
            return None


def blended(blend: Value, factor: Term, a: Term, b: Term, /, *, whole: bool) -> Term:
    """Side a constant factor selects, `b` alone where the mix takes all of its channels, as a color mix keeps the alpha of `a`."""
    match blend, uniform(numeric(factor)), (uniform(numeric(a)), uniform(numeric(b))), NEUTRAL.get(blend, (None, None)):
        case _, 0.0, _, _:
            return a
        case "MIX", 1.0, _, _ if whole:
            return b
        case _, 1.0, (_, float(second)), (_, float(right)) if second == right:
            return a
        case _, 1.0, (float(first), _), (float(left), _) if first == left and whole:
            return b
        case _:
            return None


def component(source: Term, channel: str | int, operands: Inputs, /) -> Term:
    """Channel of a constant or of the node that combined it."""
    match source:
        case tuple():
            lane = source[CHANNELS[channel]]
            return float(lane) if isinstance(lane, float | int) else None
        case Expr(kind=bpy.types.ShaderNodeCombineXYZ | bpy.types.ShaderNodeCombineColor) if source.key.is_none() and not source.kept and source.paths.get(("mode",), "RGB") == "RGB":
            held = dict(operands(source.occurrence)).get(channel)
            return held if isinstance(held, float) or (isinstance(held, Expr) and held.socket_type is bpy.types.NodeSocketFloat) else None
        case _:
            return None


def fitted(term: Expr, found: Term, shape: type[bpy.types.NodeSocket] | None, /) -> Term:
    """Writes a computed number into an input of known shape, and hands any other input one node that holds it."""
    match found:
        case Expr():
            return found
        case float() if shape is None:
            return math("ADD", found, 0.0)
        case (float() | int() as x, float() | int() as y, float() | int() as z) if shape is None or term.socket_type is not shape:
            return xyz(x, y, z)
        case _:
            return term if shape is None else broadcast_term(found, shape)


def input_shape(expr: Expr, address: str | int, /) -> type[bpy.types.NodeSocket] | None:
    """Carrier an input of an arithmetic node takes, none for nodes that state no shape."""
    match expr.kind, address:
        case bpy.types.ShaderNodeMath | bpy.types.ShaderNodeCombineXYZ | bpy.types.ShaderNodeCombineColor, _:
            return bpy.types.NodeSocketFloat
        case bpy.types.ShaderNodeVectorMath, _:
            return bpy.types.NodeSocketFloat if (expr.paths.get(("operation",)), address) in {("SCALE", 1), ("REFRACT", 2)} else bpy.types.NodeSocketVector
        case bpy.types.ShaderNodeMix, 0:
            return bpy.types.NodeSocketVector if expr.paths.get(("factor_mode",)) == "NON_UNIFORM" else bpy.types.NodeSocketFloat
        case bpy.types.ShaderNodeMix, int():
            return expr.socket_type
        case bpy.types.ShaderNodeSeparateXYZ, _:
            return bpy.types.NodeSocketVector
        case _:
            return None


def numeric(term: Term, /) -> float | tuple[float, ...] | None:
    """Constant number or three lanes of a term, none for a connected one."""
    match term:
        case bool():
            return None
        case int() | float():
            return float(term)
        case (float() | int() as x, float() | int() as y, float() | int() as z, *_):
            return float(x), float(y), float(z)
        case _:
            return None


def uniform(number: float | tuple[float, ...] | None, /) -> float | None:
    """Value every lane shares."""
    match number:
        case (x, y, z):
            return x if x == y == z else None
        case tuple():
            return None
        case _:
            return number


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["lower_expressions"]
