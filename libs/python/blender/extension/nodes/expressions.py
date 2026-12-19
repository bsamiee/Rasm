"""Expression namespaces and dependency-ordered graph lowering."""

from functools import cache, partial
from graphlib import CycleError, TopologicalSorter
from math import e
from pathlib import Path
from typing import Final

import bpy
from expression import Error, Some
from expression.extra.result import catch
import msgspec
import numpy

from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.stores import content_hash
from rasm.records.trees import reached

from ..data.lifecycle.identity import Key
from .graph import End, Graph, GraphTree, Link, Node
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
    """Lowers root expressions via iterative topological DAG ordering with O(V) structural-hash memoization and 5.4 zone-pair extraction."""

    @cache
    def child_exprs(expr: Expr) -> tuple[Expr, ...]:
        return (*(term for _, term in expr.inputs if isinstance(term, Expr)), *expr.kept, *expr.paired.to_list())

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

    def collected(order: tuple[Expr, ...]) -> Outcome[Graph]:
        regions = dict.fromkeys(expr.region for expr in order if expr.region is not None and expr.key.is_none())
        ordinal = {region: index for index, region in enumerate(regions)}

        def term_form(term: Term) -> tuple[object, ...]:
            match term:
                case Expr():
                    return ("key", keyed(term), term.socket)
                case End(node=node, socket=socket):
                    return ("end", node, socket)
                case _:
                    return ("value", term)

        @cache
        def declaration(expr: Expr) -> tuple[object, ...]:
            return (
                expr.kind.__name__,
                tuple(sorted(expr.paths.items(), key=lambda row: msgspec.msgpack.encode(row[0]))),
                tuple((address, term_form(term)) for address, term in expr.inputs),
                expr.content.map(lambda content: content.digest_form).to_optional(),
                expr.paired.map(keyed).to_optional(),
            )

        @cache
        def keyed(expr: Expr) -> Key:
            match expr.key:
                case Some(key):
                    return key
                case _:
                    parts = (*declaration(expr), *(() if expr.region is None else (ordinal[expr.region],)))
                    return f"n{content_hash(Expr, msgspec.msgpack.encode(parts, order='deterministic', enc_hook=encode_term)).hex()}"

        keys = {expr: keyed(expr) for expr in order}
        first = {keys[expr]: expr for expr in reversed(order)}
        emitted = tuple(expr for expr in order if expr.key.is_some() or first[keys[expr]] is expr)
        collisions = tuple(
            dict.fromkeys(
                keys[expr] for expr in emitted if expr.key.is_some() and (prior := first[keys[expr]]) is not expr and (prior.region != expr.region or declaration(prior) != declaration(expr))
            )
        )
        if collisions:
            return Error(Fault.of(Reason.OUTSIDE, tree, collisions, member="distinct expression declarations"))
        resolve_kind = cache(partial(native, tree))

        def claimed(expr: Expr) -> Outcome[tuple[Key, Node]]:
            literals = {address: term for address, term in expr.inputs if not isinstance(term, Expr | End)}
            return resolve_kind(expr.kind).map(lambda kind: (keys[expr], Node(kind=kind, members=expr.paths, inputs=literals, content=expr.content)))

        links = (
            Link(source=End(node=keys[term], socket=term.socket) if isinstance(term, Expr) else term, target=End(node=keys[expr], socket=address))
            for expr in emitted
            for address, term in expr.inputs
            if isinstance(term, Expr | End)
        )
        zones = (ZonePair(input_key=keys[partner], output_key=keys[expr]) for expr in emitted for partner in expr.paired.to_list())
        return accumulated(map(claimed, emitted)).bind(lambda nodes: Graph.merged(tree, nodes=nodes, links=links, zones=zones))

    @catch(exception=CycleError)
    def ordered() -> tuple[Expr, ...]:
        return tuple(TopologicalSorter({expr: child_exprs(expr) for expr in reached(roots, child_exprs)}).static_order())

    return ordered().map_error(partial(Fault.of, Reason.INVALID, tree, member="acyclic expression graph")).bind(collected)


# --- [COMPOSITION] --------------------------------------------------------------------------


EXPRESSIONS: Final = ExpressionNamespace()


# --- [EXPORTS] ------------------------------------------------------------------------------

__all__ = ["EXPRESSIONS", "lowered"]
