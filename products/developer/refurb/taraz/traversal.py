"""Nodes of a mypy tree in visit order, through Refurb's visitor completed for the node kinds it omits and for operations nested past the recursion limit."""

from collections.abc import Callable, Iterable, Iterator
from itertools import chain
from types import NoneType
from typing import override

from expression import NOTHING, Some
from expression.collections import Seq
from mypy.nodes import (
    AssignmentExpr,
    AwaitExpr,
    CallExpr,
    ConditionalExpr,
    Expression,
    FuncItem,
    GeneratorExpr,
    ListComprehension,
    Node,
    OpExpr,
    SetComprehension,
    TemplateStrExpr,
    TypeFormExpr,
    YieldExpr,
    YieldFromExpr,
)
from refurb.visitor import TraverserVisitor
from refurb.visitor.mapping import METHOD_NODE_MAPPINGS
from refurb.visitor.traverser import accept

from .symbols import fullname, resolved

# --- [CONSTANTS] ------------------------------------------------------------------------

_IMMUTABLE = frozenset(map(fullname, (str, bytes, int, float, tuple, frozenset, range)))
_EFFECTLESS = frozenset(map(fullname, (abs, bool, callable, isinstance, issubclass, len, ord, type)))

# --- [SERVICES] -------------------------------------------------------------------------


class _Recorder(TraverserVisitor):
    """Walks a tree once, holding each node its visit methods record."""

    def __init__(self, root: Node) -> None:
        super().__init__()
        self.nodes: list[Node] = []
        self.accept(root)


def _recorded(name: str, /) -> Callable[[_Recorder, Node], None]:
    descend = getattr(TraverserVisitor, name)

    def visit(self: _Recorder, o: Node) -> None:
        self.nodes.append(o)
        descend(self, o)

    return visit


class _Tree(_Recorder):
    """Records every node of a tree in preorder."""

    vars().update({name: _recorded(name) for name in METHOD_NODE_MAPPINGS})

    @override
    def visit_call_expr(self, o: CallExpr) -> None:
        self.nodes.append(o)
        for part in (*o.args, o.callee):
            self.accept(part)

    @override
    def visit_op_expr(self, o: OpExpr) -> None:
        for part in descended((o,), lambda part: (*(() if part.analyzed is None else (part.analyzed,)), part.left, part.right) if isinstance(part, OpExpr) else ()):
            (self.nodes.append if isinstance(part, OpExpr) else self.accept)(part)


class _Frame(_Tree):
    """Records the nodes a root evaluates in its own frame: defaults of a function or lambda, and the first iterable of a generator no list or set consumes in place."""

    @override
    def visit_func(self, o: FuncItem) -> None:
        for argument in o.arguments:
            self.accept(argument.initializer)

    @override
    def visit_generator_expr(self, o: GeneratorExpr) -> None:
        self.nodes.append(o)
        self.accept(o.sequences[0])

    @override
    def visit_list_comprehension(self, o: ListComprehension) -> None:
        self.nodes.append(o)
        super().visit_generator_expr(o.generator)

    @override
    def visit_set_comprehension(self, o: SetComprehension) -> None:
        self.nodes.append(o)
        super().visit_generator_expr(o.generator)


# --- [OPERATIONS] -----------------------------------------------------------------------


def walked[N: Node](root: Node, /, *kinds: type[N]) -> tuple[N, ...]:
    """Nodes of the given kinds a tree holds, each once."""
    return tuple(found for found in dict.fromkeys(_Tree(root).nodes) if isinstance(found, kinds))


def evaluated[N: Node](root: Node, /, *kinds: type[N]) -> tuple[N, ...]:
    """Nodes of the given kinds evaluated in the root's own frame."""
    return tuple(found for found in dict.fromkeys(_Frame(root).nodes) if isinstance(found, kinds))


def descended[T](roots: Iterable[T], children: Callable[[T], Iterable[T]], /) -> Iterator[T]:
    """Yields each root, then its children, in preorder at any depth without recursion."""
    return chain.from_iterable(Seq.unfold(lambda pending: Some((pending[0], (*children(pending[0]), *pending[1:]))) if pending else NOTHING, (root,)) for root in roots)


def bound(values: Iterable[Expression], /) -> Iterator[Expression]:
    """Values an assignment can bind: each value, a walrus's own, both branches of a conditional, the result side of `and`, and both sides of `or`."""

    def branches(value: Expression) -> tuple[Expression, ...]:
        match value:
            case AssignmentExpr(value=held) | OpExpr(op="and", right=held):
                return (held,)
            case ConditionalExpr(if_expr=first, else_expr=second) | OpExpr(op="or", left=first, right=second):
                return (first, second)
            case _:
                return ()

    return descended(values, branches)


def fields(node: Node, /) -> tuple[object, ...]:
    """Values a node states, in the order its class patterns bind them, with the asynchronous flags mypy leaves out."""
    return (*(getattr(node, name) for name in getattr(node, "__match_args__", ())), *getattr(node, "is_async", ()))


def same(left: object, right: object, /) -> bool:
    """Whether two expressions hold the same operations over the same bindings."""
    match left, right:
        case Expression(), Expression():
            return type(left) is type(right) and same(fields(left), fields(right))
        case ((tuple() | list()), (tuple() | list())):
            return len(left) == len(right) and all(map(same, left, right))
        case _:
            return left == right


def inert(expression: Expression, /) -> bool:
    """Whether an expression awaits, yields, and binds nothing and calls builtins without effects alone, so it can run once, never, or later with one result."""
    return not walked(expression, AwaitExpr, YieldExpr, YieldFromExpr, AssignmentExpr) and all(
        (name := resolved(call.callee)) in _EFFECTLESS or name.rpartition(".")[0] in _IMMUTABLE for call in walked(expression, CallExpr)
    )


# --- [COMPOSITION] ----------------------------------------------------------------------


@accept.register
def _template(node: TemplateStrExpr, visitor: TraverserVisitor) -> None:
    for part in node.items:
        for value in (part[0], part[3]) if isinstance(part, tuple) else (part,):
            visitor.accept(value)


@accept.register(TypeFormExpr)
@accept.register(NoneType)
def _childless(_node: TypeFormExpr | None, _visitor: TraverserVisitor) -> None:
    pass


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("bound", "descended", "evaluated", "fields", "inert", "same", "walked")
