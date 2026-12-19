"""Expression namespaces and dependency-ordered graph lowering."""

from collections import defaultdict
from functools import cache, partial
from graphlib import CycleError, TopologicalSorter
from itertools import count
from math import e
from typing import Final

import bpy
from expression import Error, Some
from expression.extra.result import catch

from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.stores import content_hash
from rasm.records.trees import reached

from ..data.lifecycle.identity import Key
from .graph import encode, End, Graph, GraphTree, Link, Node, ordered_members
from .reconcile import NodeGroup
from .terms import Expr, math, Term, vector, where, xyz
from .trees import native
from .zones import ZonePair

# --- [MODELS] -------------------------------------------------------------------------------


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


# --- [OPERATIONS] ---------------------------------------------------------------------------


def lowered(tree: type[GraphTree], *roots: Expr) -> Outcome[Graph]:
    """Lowers expressions into one graph, sharing value nodes and preserving private occurrences."""
    shader = tree is bpy.types.ShaderNodeTree

    @cache
    def operands(expr: Expr) -> tuple[tuple[str | int, Term], ...]:
        return tuple((address, value) for address, value in expr.inputs if address not in {"Alpha", 3}) if shader and expr.kind is bpy.types.ShaderNodeCombineColor else expr.inputs

    @cache
    def dependencies(expr: Expr) -> tuple[Expr, ...]:
        return (*(term for _, term in operands(expr) if isinstance(term, Expr)), *expr.paired.to_list())

    views = tuple(reached(roots, lambda expr: dependencies(expr.occurrence) + expr.kept))
    declarations = {expr.occurrence: tuple(term.occurrence for term in dependencies(expr.occurrence)) for expr in views}
    missing = tuple(dict.fromkeys(expr.socket for expr in views if shader and expr.kind is bpy.types.ShaderNodeSeparateColor and expr.socket in {"Alpha", 3}))

    def collected(order: tuple[Expr, ...]) -> Outcome[Graph]:
        @cache
        def claimed_group(expr: Expr) -> NodeGroup | None:
            content = expr.content.to_optional()
            return content if isinstance(content, NodeGroup) else None

        def group_key(expr: Expr) -> Key | None:
            held = claimed_group(expr)
            return held.key if held is not None else None

        indices: defaultdict[tuple[type[bpy.types.Node], Key | None], count[int]] = defaultdict(count)
        regions = {region: next(indices[expr.kind, group_key(expr)]) for region, expr in {expr.region: expr for expr in order if expr.region is not None and expr.key.is_none()}.items()}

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
            group = claimed_group(expr)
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
            first, second = claimed_group(held), claimed_group(expr)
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

    @catch(exception=CycleError)
    def ordered() -> tuple[Expr, ...]:
        return tuple(TopologicalSorter(declarations).static_order())

    return (
        Error(Fault.of(Reason.ABSENT, bpy.types.ShaderNodeSeparateColor, member=missing[0]))
        if missing
        else ordered().map_error(partial(Fault.of, Reason.INVALID, tree, member="acyclic expression graph")).bind(collected)
    )


# --- [COMPOSITION] --------------------------------------------------------------------------


EXPRESSIONS: Final = ExpressionNamespace()


# --- [EXPORTS] ------------------------------------------------------------------------------

__all__ = ["EXPRESSIONS", "lowered"]
