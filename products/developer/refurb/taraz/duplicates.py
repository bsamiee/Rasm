"""Duplicate definitions with matching types, declarations, and operations."""

from collections.abc import Hashable, Mapping
import inspect
from itertools import chain, count, repeat

from mypy.nodes import (
    ARG_POS,
    AssignmentStmt,
    BytesExpr,
    CallExpr,
    ClassDef,
    ComparisonExpr,
    ConditionalExpr,
    Expression,
    ExpressionStmt,
    FloatExpr,
    FuncDef,
    GeneratorExpr,
    IndexExpr,
    IntExpr,
    ListComprehension,
    ListExpr,
    MemberExpr,
    MypyFile,
    NameExpr,
    OpExpr,
    RefExpr,
    ReturnStmt,
    SetComprehension,
    StrExpr,
    SymbolNode,
    TupleExpr,
    UnaryExpr,
    Var,
)
from mypy.types import AnyType, CallableType, get_proper_type
from refurb.error import Error

from .findings import Finding, fullname
from .traversal import descended

# --- [CONSTANTS] ------------------------------------------------------------------------

_REFLECTION = frozenset((*map(fullname, (locals, vars, dir, inspect.currentframe)), "builtins.eval", "builtins.exec", "sys._getframe"))

# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorDuplicateDefinition(Finding):
    """Two definitions in one scope compute the same result with renamed parameters or locals, or perform the same traversal to take its first result and to collect it all.

    Bad:

    ```
    def normalized(label: str) -> str:
        return label.strip().casefold()


    def search_key(query: str) -> str:
        return query.strip().casefold()
    ```

    Good:

    ```
    def search_key(text: str) -> str:
        return text.strip().casefold()
    ```
    """

    code = 116
    categories = ("readability",)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _fingerprint(expr: Expression, bound: Mapping[SymbolNode, int], /) -> Hashable | None:
    """Key a supported expression by its operations and resolved bindings, omitting local names."""

    def branch(held: Expression, scope: Mapping[SymbolNode, int]) -> tuple[Hashable | None, tuple[tuple[Expression, Mapping[SymbolNode, int]], ...]]:
        def shape(parts: tuple[Expression, ...], *operators: Hashable) -> tuple[Hashable, tuple[tuple[Expression, Mapping[SymbolNode, int]], ...]]:
            return (type(held), len(parts), operators), tuple(zip(parts, repeat(scope)))

        match held:
            case NameExpr(node=definition) if definition is not None and definition in scope:
                return (NameExpr, scope[definition]), ()
            case RefExpr(node=definition, fullname=name) if definition is not None and name and definition.fullname == name:
                return (RefExpr, definition), ()
            case MemberExpr(expr=owner, name=member):
                return shape((owner,), member)
            case StrExpr(value=value) | BytesExpr(value=value) | IntExpr(value=value) | FloatExpr(value=value):
                return (type(held), value), ()
            case CallExpr(callee=RefExpr(fullname=name)) if name in _REFLECTION:
                return None, ()
            case CallExpr(callee=callee, args=args, arg_kinds=kinds, arg_names=names, analyzed=None):
                return shape((callee, *args), tuple(kinds), tuple(names))
            case OpExpr(op=operator, left=left, right=right, analyzed=None):
                return shape((left, right), operator)
            case UnaryExpr(op=operator, expr=value):
                return shape((value,), operator)
            case IndexExpr(base=base, index=index, analyzed=None):
                return shape((base, index))
            case ComparisonExpr(operands=operands, operators=operators):
                return shape(tuple(operands), tuple(operators))
            case ConditionalExpr(cond=test, if_expr=yes, else_expr=no):
                return shape((test, yes, no))
            case ListExpr(items=items) | TupleExpr(items=items):
                return shape(tuple(items))
            case ListComprehension(generator=generator) | SetComprehension(generator=generator):
                return shape((generator,))
            case GeneratorExpr(left_expr=value, sequences=[source], indices=[target], condlists=[tests], is_async=[False]):
                capture = target.items if isinstance(target, TupleExpr) else (target,)
                variables = tuple(item.node for item in capture if isinstance(item, NameExpr) and isinstance(item.node, Var))
                if len(variables) != len(capture):
                    return None, ()
                inner = dict(scope) | dict(zip(variables, count(len(scope))))
                return (GeneratorExpr, len(tests) + 2, type(target), len(variables)), ((source, scope), *zip((*tests, value), repeat(inner)))
            case _:
                return None, ()

    keys = tuple(key for key, _ in descended((branch(expr, bound),), lambda held: (branch(*child) for child in held[1])))
    return keys if None not in keys else None


def _returned(function: FuncDef, /) -> tuple[Hashable, bool] | None:
    """The function's computation with a flag for queries that take one item."""
    signature = get_proper_type(function.type)
    match function.body.body:
        case [ExpressionStmt(expr=StrExpr()), *steps]:
            pass
        case steps:
            pass
    if (
        not isinstance(signature, CallableType)
        or signature.implicit
        or function.is_coroutine
        or function.is_generator
        or function.is_mypy_only
        or function.is_decorated
        or signature.variables
        or any(argument.initializer is not None for argument in function.arguments)
        or any(isinstance(get_proper_type(argument), AnyType) for argument in signature.arg_types)
    ):
        return None
    match steps:
        case [*assignments, ReturnStmt(expr=Expression() as returned)]:
            locals_ = tuple(
                (lhs, rhs)
                for step in assignments
                if isinstance(step, AssignmentStmt) and step.type is None and len(step.lvalues) == 1 and isinstance(lhs := step.lvalues[0], NameExpr) and isinstance(lhs.node, Var) and lhs.is_new_def
                for rhs in (step.rvalue,)
            )
            arguments = tuple(argument.variable for argument in function.arguments)
            bind = dict(zip(chain(arguments, (lhs.node for lhs, _ in locals_ if lhs.node is not None)), range(len(arguments) + len(locals_))))
            if len(locals_) != len(assignments):
                return None
            consumed = returned.args[0] if isinstance(returned, CallExpr) and returned.arg_kinds == [ARG_POS] and isinstance(returned.args[0], CallExpr) else returned
            terminal: tuple[GeneratorExpr, bool] | None
            match returned, consumed:
                case CallExpr(callee=RefExpr(fullname=name), args=[GeneratorExpr() as query], arg_kinds=[kind]), _ if name == fullname(tuple) and kind is ARG_POS:
                    terminal = query, False
                case _, CallExpr(callee=RefExpr(fullname=name), args=[GeneratorExpr() as query, NameExpr(fullname="builtins.None")], arg_kinds=[kind, default]) if (
                    name == fullname(next) and kind is default is ARG_POS
                ):
                    terminal = query, True
                case _:
                    terminal = None
            expression, first = terminal if terminal is not None else (returned, False)
            keys = (*(_fingerprint(rhs, bind) for _, rhs in locals_), _fingerprint(expression, bind))
            if None in keys or (not assignments and isinstance(expression, NameExpr | StrExpr | BytesExpr | IntExpr | FloatExpr | MemberExpr)):
                return None
            types = (tuple(signature.arg_kinds), tuple(signature.arg_types), None if terminal is not None else signature.ret_type)
            return (types, keys), first
        case _:
            return None


# --- [COMPOSITION] ----------------------------------------------------------------------


def check(node: MypyFile | ClassDef, errors: list[Error]) -> None:
    """Report repeated sibling definitions against the first matching computation."""
    siblings = node.defs if isinstance(node, MypyFile) else node.defs.body
    rows = tuple(
        (key, first, function)
        for function in siblings
        if isinstance(function, FuncDef) and not function.name.startswith("__") and (found := _returned(function)) is not None
        for key, first in (found,)
    )
    original = {key: function for key, _, function in reversed(rows)}
    variants = {(key, first): function for key, first, function in reversed(rows)}
    errors.extend(
        ErrorDuplicateDefinition.from_node(
            function,
            f"`{function.name}` repeats the traversal of `{owner.name}`. Share an iterator and let callers decide how much to consume"
            if (key, not first) in variants
            else f"`{function.name}` repeats the computation of `{owner.name}`. Keep one definition",
        )
        for key, first, function in rows
        for owner in (original[key],)
        if owner is not function
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("ErrorDuplicateDefinition", "check")
