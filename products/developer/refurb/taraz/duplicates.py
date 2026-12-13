"""Duplicate definitions with matching types, declarations, and operations."""

from collections.abc import Hashable, Mapping
import inspect
from itertools import chain, count, repeat, starmap

from mypy.checker import flatten
from mypy.nodes import (
    ARG_POS,
    AssignmentStmt,
    AwaitExpr,
    Block,
    BytesExpr,
    CallExpr,
    ClassDef,
    ComparisonExpr,
    ComplexExpr,
    ConditionalExpr,
    DictExpr,
    DictionaryComprehension,
    EllipsisExpr,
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
    SetExpr,
    SliceExpr,
    StarExpr,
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
    """Sibling functions repeat a computation with renamed bindings or share a traversal to collect every result and take its first.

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

    def branch(held: Expression | None, scope: Mapping[SymbolNode, int]) -> tuple[Hashable | None, tuple[tuple[Expression | None, Mapping[SymbolNode, int]], ...]]:
        def shape(parts: tuple[Expression | None, ...], *operators: Hashable) -> tuple[Hashable, tuple[tuple[Expression | None, Mapping[SymbolNode, int]], ...]]:
            return (type(held), len(parts), operators), tuple(zip(parts, repeat(scope)))

        match held:
            case RefExpr(fullname=name) if name in _REFLECTION:
                return None, ()
            case NameExpr(node=definition) if definition is not None:
                slot = scope.get(definition)
                return ((RefExpr, definition) if slot is None else (NameExpr, slot)), ()
            case MemberExpr(node=definition, fullname=name) if definition is not None and name and definition.fullname == name:
                return (RefExpr, definition), ()
            case MemberExpr(expr=owner, name=member):
                return shape((owner,), member)
            case StrExpr(value=value) | BytesExpr(value=value) | IntExpr(value=value) | FloatExpr(value=value) | ComplexExpr(value=value):
                return (type(held), value), ()
            case EllipsisExpr() | None:
                return type(held), ()
            case CallExpr(callee=callee, args=args, arg_kinds=kinds, arg_names=names, analyzed=None):
                return shape((callee, *args), tuple(kinds), tuple(names))
            case OpExpr(op=operator, left=left, right=right, analyzed=None):
                return shape((left, right), operator)
            case UnaryExpr(op=operator, expr=value):
                return shape((value,), operator)
            case AwaitExpr(expr=value) | StarExpr(expr=value):
                return shape((value,))
            case IndexExpr(base=base, index=index, analyzed=None):
                return shape((base, index))
            case SliceExpr(begin_index=start, end_index=stop, stride=step):
                return shape((start, stop, step))
            case ComparisonExpr(operands=operands, operators=operators):
                return shape(tuple(operands), tuple(operators))
            case ConditionalExpr(cond=test, if_expr=yes, else_expr=no):
                return shape((test, yes, no))
            case ListExpr(items=items) | TupleExpr(items=items) | SetExpr(items=items):
                return shape(tuple(items))
            case DictExpr(items=pairs):
                return shape(tuple(chain.from_iterable(pairs)))
            case ListComprehension(generator=generator) | SetComprehension(generator=generator):
                return shape((generator,))
            case GeneratorExpr() | DictionaryComprehension() if not any(held.is_async):
                targets = tuple(chain.from_iterable(map(flatten, held.indices)))
                variables = tuple(item.node for item in targets if isinstance(item, NameExpr) and isinstance(item.node, Var))
                match len(variables) == len(targets):
                    case False:
                        return None, ()
                    case True:
                        pass
                inner = dict(chain(scope.items(), zip(dict.fromkeys(variables), count(len(scope)))))
                output = (held.left_expr,) if isinstance(held, GeneratorExpr) else (held.key, held.value)
                nested = chain(held.indices, *held.condlists, output)
                return (type(held), tuple(map(len, held.condlists))), (*zip(held.sequences, chain((scope,), repeat(inner))), *zip(nested, repeat(inner)))
            case _:
                return None, ()

    keys = tuple(key for key, _ in descended((branch(expr, bound),), lambda held: starmap(branch, held[1])))
    return keys if None not in keys else None


# --- [COMPOSITION] ----------------------------------------------------------------------


def check(node: MypyFile | ClassDef | FuncDef, errors: list[Error]) -> None:
    """Report repeated sibling definitions against the first matching computation."""

    def returned(function: FuncDef, /) -> tuple[Hashable, bool] | None:
        """The function's computation, with a flag for a traversal across collection or first-result callers."""
        match get_proper_type(function.type):
            case CallableType(implicit=False, variables=[]) as signature if (
                not (function.is_generator or function.is_mypy_only or function.is_decorated)
                and not any(argument.initializer is not None for argument in function.arguments)
                and not any(isinstance(get_proper_type(argument), AnyType) for argument in signature.arg_types)
            ):
                pass
            case _:
                return None
        match function.body.body:
            case [ExpressionStmt(expr=StrExpr()), *steps]:
                pass
            case steps:
                pass
        match steps:
            case [ReturnStmt(expr=NameExpr() | StrExpr() | BytesExpr() | IntExpr() | FloatExpr() | ComplexExpr() | EllipsisExpr() | MemberExpr())]:
                return None
            case [*assignments, ReturnStmt(expr=Expression() as returned)]:
                locals_ = tuple(
                    (lhs.node, step.type, step.rvalue)
                    for step in assignments
                    if isinstance(step, AssignmentStmt) and len(step.lvalues) == 1 and isinstance(lhs := step.lvalues[0], NameExpr) and isinstance(lhs.node, Var) and lhs.is_new_def
                )
                match len(locals_) == len(assignments):
                    case False:
                        return None
                    case True:
                        pass
                arguments = (argument.variable for argument in function.arguments)
                bind: dict[SymbolNode, int] = dict(zip(chain(arguments, (symbol for symbol, _, _ in locals_)), count()))
                consumed = returned.args[0] if isinstance(returned, CallExpr) and returned.arg_kinds == [ARG_POS] and isinstance(returned.args[0], CallExpr) else returned
                traversal: GeneratorExpr | None
                match returned, consumed:
                    case CallExpr(callee=RefExpr(fullname=name), args=[GeneratorExpr() as query], arg_kinds=[kind]), _ if name == fullname(tuple) and kind is ARG_POS:
                        traversal = query
                    case _, CallExpr(callee=RefExpr(fullname=name), args=[GeneratorExpr() as query, NameExpr(fullname="builtins.None")], arg_kinds=[kind, default]) if (
                        name == fullname(next) and kind is default is ARG_POS
                    ):
                        traversal = query
                    case _:
                        traversal = None
                keys = (*(_fingerprint(rhs, bind) for _, _, rhs in locals_), _fingerprint(returned if traversal is None else traversal, bind))
                types = (
                    tuple(zip(signature.arg_kinds, signature.arg_types, (name is None for name in signature.arg_names))),
                    tuple(annotation for _, annotation, _ in locals_),
                    function.is_coroutine,
                    None if traversal is not None else signature.ret_type,
                )
                return ((types, keys), traversal is not None) if None not in keys else None
            case _:
                return None

    match node:
        case MypyFile(defs=siblings) | ClassDef(defs=Block(body=siblings)) | FuncDef(body=Block(body=siblings)):
            pass
    functions = tuple(
        function
        for function in siblings
        if isinstance(function, FuncDef) and not function.name.startswith("__") and (not isinstance(node, ClassDef) or not any(function.name in base.names for base in node.info.mro[1:]))
    )
    rows = tuple((key, traversal, function) for function in functions if (found := returned(function)) is not None for key, traversal in (found,)) if len(functions) > 1 else ()
    original = {key: function for key, _, function in reversed(rows)}
    errors.extend(
        ErrorDuplicateDefinition.from_node(
            function,
            f"`{function.name}` repeats the traversal of `{owner.name}`. Share an iterator and let callers decide how much to consume"
            if traversal
            else f"`{function.name}` repeats the computation of `{owner.name}`. Keep one definition",
        )
        for key, traversal, function in rows
        for owner in (original[key],)
        if owner is not function
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("ErrorDuplicateDefinition", "check")
