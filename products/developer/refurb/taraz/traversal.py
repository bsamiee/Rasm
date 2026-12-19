"""Nodes of a mypy tree in visit order, through Refurb's visitor completed for the node kinds it omits and for operations nested past the recursion limit."""

from collections.abc import Callable, Iterable, Iterator
from functools import lru_cache, partial, reduce
from itertools import chain
from types import NoneType
from typing import override

from expression import NOTHING, Some
from expression.collections import Seq, seq
from mypy.nodes import (
    AssignmentExpr,
    AwaitExpr,
    CallExpr,
    ConditionalExpr,
    DictionaryComprehension,
    Expression,
    ExpressionStmt,
    FuncItem,
    GeneratorExpr,
    ListComprehension,
    ListExpr,
    Node,
    OpExpr,
    SetComprehension,
    StarExpr,
    Statement,
    StrExpr,
    TemplateStrExpr,
    TupleExpr,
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

# --- [TYPES] ----------------------------------------------------------------------------

type _Pending[T] = tuple[T, _Pending[T]] | None

# --- [SERVICES] -------------------------------------------------------------------------


class _Children(TraverserVisitor):
    """Holds each node it visits in place of descending into it, a function's shared visit aside."""

    vars().update({name: lambda self, o: self.nodes.append(o) for name in METHOD_NODE_MAPPINGS if name != "visit_func"})

    def __init__(self) -> None:
        super().__init__()
        self.nodes: list[Node] = []


class _Opening(TraverserVisitor):
    """Runs Refurb's own descent into the one node it visits, over the visitor holding its children."""

    def __init__(self, children: _Children) -> None:
        super().__init__()
        self.children = children

    @override
    def __getattribute__(self, name: str) -> object:
        return partial(getattr(TraverserVisitor, name), object.__getattribute__(self, "children"))


# --- [OPERATIONS] -----------------------------------------------------------------------


def descended[T](roots: Iterable[T], children: Callable[[T], Iterable[T]], /) -> Iterator[T]:
    """Yields each root, then its children, in preorder at any depth without recursion."""

    def pushed(parts: Iterable[T], pending: _Pending[T]) -> _Pending[T]:
        return reduce(lambda rest, part: (part, rest), reversed(tuple(parts)), pending)

    return iter(Seq.unfold(lambda pending: NOTHING if pending is None else Some((pending[0], pushed(children(pending[0]), pending[1]))), pushed(roots, None)))


@lru_cache(maxsize=1 << 16)
def _held(node: Node, /) -> list[Node]:
    children = _Children()
    accept(node, _Opening(children))
    return children.nodes


def _framed(node: Node, /) -> Iterable[Node]:
    """Children a node evaluates in its own frame: defaults of a function or lambda, and the first iterable of a generator no list or set consumes in place."""
    match node:
        case FuncItem(arguments=arguments):
            return (argument.initializer for argument in arguments if argument.initializer is not None)
        case ListComprehension(generator=generator) | SetComprehension(generator=generator):
            return _held(generator)
        case GeneratorExpr(sequences=[first, *_]):
            return (first,)
        case _:
            return _held(node)


def walked[N: Node](root: Node, /, *kinds: type[N]) -> tuple[N, ...]:
    """Nodes of the given kinds a tree holds, each once."""
    return tuple(found for found in dict.fromkeys(descended((root,), _held)) if isinstance(found, kinds))


def evaluated[N: Node](root: Node, /, *kinds: type[N]) -> tuple[N, ...]:
    """Nodes of the given kinds evaluated in the root's own frame."""
    return tuple(found for found in dict.fromkeys(descended((root,), _framed)) if isinstance(found, kinds))


def iteration(comprehension: GeneratorExpr | DictionaryComprehension, /) -> tuple[Expression, ...]:
    """Result expressions, inner iterables, and filters evaluated per iteration."""
    output = (comprehension.left_expr,) if isinstance(comprehension, GeneratorExpr) else tuple(filter(None, (comprehension.key, comprehension.value)))
    return (*output, *comprehension.sequences[1:], *chain.from_iterable(comprehension.condlists))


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


def paired(target: Expression, value: Expression | None, /) -> tuple[tuple[Expression, Expression | None], ...]:
    """Each target an assignment binds at any depth of its pattern, with the value it takes where the source spells one."""
    match target, value:
        case ((TupleExpr(items=targets) | ListExpr(items=targets)), (TupleExpr(items=values) | ListExpr(items=values))) if len(targets) == len(values) and not any(
            isinstance(part, StarExpr) for part in (*targets, *values)
        ):
            return tuple(chain.from_iterable(map(paired, targets, values)))
        case ((TupleExpr(items=targets) | ListExpr(items=targets)), _):
            return tuple(chain.from_iterable(paired(part, None) for part in targets))
        case StarExpr(expr=part), _:
            return paired(part, None)
        case _:
            return ((target, value),)


def steps(function: FuncItem, /) -> tuple[Statement, ...]:
    """Statements of a function body past its docstring."""
    match function.body.body:
        case [ExpressionStmt(expr=StrExpr()), *rest] | rest:
            return tuple(rest)


def fields(node: Node, /) -> tuple[object, ...]:
    """Values a node states, in the order its class patterns bind them, with the asynchronous flags mypy leaves out, less its own note that a starred item may stand there."""
    return (node.expr,) if isinstance(node, StarExpr) else (*(getattr(node, name) for name in getattr(node, "__match_args__", ())), *getattr(node, "is_async", ()))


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
    return all(
        isinstance(part, CallExpr) and ((name := resolved(part.callee)) in _EFFECTLESS or name.rpartition(".")[0] in _IMMUTABLE)
        for part in walked(expression, AwaitExpr, YieldExpr, YieldFromExpr, AssignmentExpr, CallExpr)
    )


# --- [COMPOSITION] ----------------------------------------------------------------------


@accept.register
def _template(node: TemplateStrExpr, visitor: TraverserVisitor) -> None:
    seq.iter(visitor.accept)(chain.from_iterable(filter(None, (part[0], part[3])) if isinstance(part, tuple) else (part,) for part in node.items))


@accept.register(TypeFormExpr)
@accept.register(NoneType)
def _childless(_node: TypeFormExpr | None, _visitor: TraverserVisitor) -> None:
    pass


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("bound", "descended", "evaluated", "fields", "inert", "iteration", "paired", "same", "steps", "walked")
