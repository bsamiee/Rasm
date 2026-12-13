"""Traversal for the trees Rasm checks walk: an explicit worklist over operation trees in native preorder, the nodes of chosen kinds one tree holds, a level-by-level descent at any depth, and the template, type-form, and absent nodes refurb's traverser has no overload for, the absent key of a `{**row for row in rows}` comprehension among them."""

from collections import defaultdict
from collections.abc import Callable, Iterable, Iterator
from itertools import chain
from types import NoneType
from typing import override

from expression import Nothing, Some
from expression.collections import seq
from mypy.nodes import Expression, Node, OpExpr, TemplateStrExpr, TypeFormExpr

from refurb.error import Error
from refurb.settings import Settings
from refurb.visitor import RefurbVisitor, TraverserVisitor
from refurb.visitor.traverser import accept

# --- [SERVICES] -------------------------------------------------------------------------


class Traverser(TraverserVisitor):
    """Native traversal with an explicit worklist for operation trees."""

    @override
    def visit_op_expr(self, o: OpExpr) -> None:
        pending: list[Expression] = [o]
        while pending:
            match pending.pop():
                case OpExpr(analyzed=analyzed, left=left, right=right):
                    pending.extend((*(() if analyzed is None else (analyzed,)), right, left))
                case expression:
                    self.accept(expression)


class Collected(RefurbVisitor, Traverser):
    """Nodes of the chosen kinds one tree holds, in the preorder refurb visits them."""

    def __init__(self, root: Node, kinds: Iterable[type[Node]]) -> None:
        """Walks the tree once, holding each node of a chosen kind."""
        super().__init__(defaultdict(list, {kind: [self.record] for kind in kinds}), Settings())
        self.nodes: list[Node] = []
        self.accept(root)

    def record(self, node: Node, _errors: list[Error]) -> None:
        """Holds one node of a chosen kind."""
        self.nodes.append(node)


# --- [OPERATIONS] -----------------------------------------------------------------------


def descended[T](roots: Iterable[T], children: Callable[[T], Iterable[T]], /) -> Iterator[T]:
    """Yields the roots, then the children each level yields, level by level, at any depth without recursion."""
    return (
        node for level in seq.unfold(tuple(roots), lambda level: Some((level, tuple(chain.from_iterable(map(children, level))))) if level else Nothing) for node in level
    )


# --- [COMPOSITION] ----------------------------------------------------------------------


@accept.register
def _template(node: TemplateStrExpr, visitor: TraverserVisitor) -> None:
    for item in node.items:
        match item:
            case tuple():
                value, _, _, spec = item
                visitor.accept(value)
                if spec is not None:
                    visitor.accept(spec)
            case Expression():
                visitor.accept(item)


@accept.register
def _type_form(node: TypeFormExpr, visitor: TraverserVisitor) -> None:
    pass


@accept.register(NoneType)
def _absent(node: None, visitor: TraverserVisitor) -> None:
    pass


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Collected", "Traverser", "descended"]
