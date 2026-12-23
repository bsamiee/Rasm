"""Order expression dependencies and lower them into a graph."""

from collections import defaultdict
from functools import cache, partial
from graphlib import CycleError, TopologicalSorter
from itertools import count

import bpy
from expression import Error, Some
from expression.extra.result import catch

from rasm.datablocks.ids.marks import Key
from rasm.nodes.expressions.terms import Expr, Term
from rasm.nodes.graphs.topology import encode, End, Graph, GraphTree, Link, Node, NodeGroup, ordered_members, ZonePair
from rasm.nodes.trees.editing import native
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.stores import content_hash
from rasm.records.trees import reached

# --- [OPERATIONS] -----------------------------------------------------------------------


def lower_expressions(tree: type[GraphTree], *roots: Expr) -> Outcome[Graph]:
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

    @catch(exception=CycleError)
    def ordered() -> tuple[Expr, ...]:
        return tuple(TopologicalSorter(declarations).static_order())

    return (
        Error(Fault.of(Reason.ABSENT, bpy.types.ShaderNodeSeparateColor, member=missing[0]))
        if missing
        else ordered().map_error(partial(Fault.of, Reason.INVALID, tree, member="acyclic expression graph")).bind(collected)
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["lower_expressions"]
