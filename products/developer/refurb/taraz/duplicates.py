"""Duplicate definitions with matching types, declarations, and operations."""

from collections.abc import Hashable, Iterable, Mapping
import inspect
from itertools import chain, count, repeat, starmap
from typing import override, Self

from mypy.checker import flatten
from mypy.nodes import (
    ARG_POS,
    AssignmentStmt,
    AwaitExpr,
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

from .edits import Edit
from .rules import File, Rule
from .symbols import fullname
from .traversal import descended, fields

# --- [CONSTANTS] ------------------------------------------------------------------------

_REFLECTION = frozenset((*map(fullname, (locals, vars, dir, inspect.currentframe)), "builtins.eval", "builtins.exec", "sys._getframe"))

# --- [OPERATIONS] -----------------------------------------------------------------------


def _fingerprint(root: Expression, bound: Mapping[SymbolNode, int], /) -> Hashable | None:
    """Key of a supported expression by its operations and resolved bindings, omitting local names."""

    def branch(held: object, scope: Mapping[SymbolNode, int]) -> tuple[Hashable | None, tuple[tuple[object, Mapping[SymbolNode, int]], ...]]:
        match held:
            case RefExpr(fullname=name) if name in _REFLECTION:
                return None, ()
            case NameExpr(node=definition) if definition is not None:
                return (RefExpr, scope.get(definition, definition)), ()
            case MemberExpr(node=definition, fullname=name) if definition is not None and name and definition.fullname == name:
                return (RefExpr, definition), ()
            case MemberExpr(expr=owner, name=member):
                return (MemberExpr, member), ((owner, scope),)
            case GeneratorExpr() | DictionaryComprehension() if not any(held.is_async) and all(isinstance(target, NameExpr) for target in flatten(TupleExpr(held.indices))):
                inner = {**scope, **{target.node: len(scope) + index for index, target in enumerate(flatten(TupleExpr(held.indices))) if isinstance(target, NameExpr) and target.node is not None}}
                output = (held.left_expr,) if isinstance(held, GeneratorExpr) else (held.key, held.value)
                return (type(held), len(held.indices)), (*zip(held.sequences, chain((scope,), repeat(inner))), *zip((*held.indices, held.condlists, *output), repeat(inner)))
            case CallExpr(analyzed=None) | OpExpr(analyzed=None) | IndexExpr(analyzed=None):
                return type(held), tuple(zip(fields(held), repeat(scope)))
            case (AwaitExpr() | BytesExpr() | ComparisonExpr() | ComplexExpr() | ConditionalExpr() | DictExpr() | EllipsisExpr() | FloatExpr() | IntExpr()) | (
                ListComprehension() | ListExpr() | SetComprehension() | SetExpr() | SliceExpr() | StarExpr() | StrExpr() | TupleExpr() | UnaryExpr()
            ):
                return type(held), tuple(zip(fields(held), repeat(scope)))
            case tuple() | list():
                return (tuple, len(held)), tuple(zip(held, repeat(scope)))
            case Expression():
                return None, ()
            case value:
                return (type(value), value), ()

    keys = tuple(key for key, _ in descended((branch(root, bound),), lambda held: starmap(branch, held[1])))
    return keys if None not in keys else None


def _traversed(returned: Expression, /) -> GeneratorExpr | None:
    """The generator a result collects into a tuple, or takes the first item of, alone or as a call's argument."""
    match returned:
        case CallExpr(callee=RefExpr(fullname="builtins.tuple"), args=[GeneratorExpr() as query], arg_kinds=[kind]) if kind is ARG_POS:
            return query
        case (
            CallExpr(callee=RefExpr(fullname="builtins.next"), args=[GeneratorExpr() as query, NameExpr(fullname="builtins.None")], arg_kinds=kinds)
            | CallExpr(args=[CallExpr(callee=RefExpr(fullname="builtins.next"), args=[GeneratorExpr() as query, NameExpr(fullname="builtins.None")], arg_kinds=kinds)], arg_names=[None])
        ) if kinds == [ARG_POS, ARG_POS]:
            return query
        case _:
            return None


def _computed(function: FuncDef, /) -> tuple[Hashable, bool] | None:
    """Key of a typed function of single assignments and a result past one name or literal, and whether it is a traversal callers collect or take the first result of."""
    signature = get_proper_type(function.type)
    steps = function.body.body[isinstance(function.body.body[0], ExpressionStmt) and isinstance(function.body.body[0].expr, StrExpr) :]
    match steps:
        case [ReturnStmt(expr=NameExpr() | StrExpr() | BytesExpr() | IntExpr() | FloatExpr() | ComplexExpr() | EllipsisExpr() | MemberExpr())]:
            return None
        case [*assignments, ReturnStmt(expr=Expression() as returned)] if (
            isinstance(signature, CallableType)
            and not (signature.implicit or signature.variables or function.is_generator or function.is_mypy_only or function.is_decorated)
            and all(argument.initializer is None for argument in function.arguments)
            and not any(isinstance(get_proper_type(argument), AnyType) for argument in signature.arg_types)
        ):
            held = tuple(
                (target.node, step.type, step.rvalue)
                for step in assignments
                if isinstance(step, AssignmentStmt) and len(step.lvalues) == 1 and isinstance(target := step.lvalues[0], NameExpr) and isinstance(target.node, Var) and target.is_new_def
            )
            bound: dict[SymbolNode, int] = dict(zip(chain((argument.variable for argument in function.arguments), (variable for variable, _, _ in held)), count()))
            traversal = _traversed(returned)
            keys = tuple(_fingerprint(value, bound) for value in (*(value for _, _, value in held), traversal or returned))
            types = (
                tuple(zip(signature.arg_kinds, signature.arg_types, (name is None for name in signature.arg_names))),
                tuple(annotation for _, annotation, _ in held),
                function.is_coroutine,
                None if traversal else signature.ret_type,
            )
            return ((types, keys), traversal is not None) if len(held) == len(assignments) and None not in keys else None
        case _:
            return None


# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorDuplicateDefinition(Rule):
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

    @override
    @classmethod
    def found(cls, file: File, /) -> Iterable[Self]:
        """Reports repeated definitions of one module, class, or function body against the first matching computation."""
        named = frozenset(found.callee for found in file.nodes(CallExpr) if any(found.arg_names))
        called = frozenset(found.callee for found in file.nodes(CallExpr))

        def merged(function: FuncDef, owner: FuncDef) -> tuple[Edit, ...]:
            """The repeated function's calls through the first, none where one passes a parameter by name or reads the function as a value."""
            reads = tuple(found for found in file.nodes(NameExpr) if found.node is function)
            return file.inlined(function, function, owner.name) if all(read in called and read not in named for read in reads) else ()

        def repeated(siblings: Iterable[object], inherited: frozenset[str]) -> Iterable[Self]:
            functions = tuple(found for found in siblings if isinstance(found, FuncDef) and not found.name.startswith("__") and found.name not in inherited)
            rows = tuple((*found, function) for function in functions for found in filter(None, (_computed(function),))) if len(functions) > 1 else ()
            original = {key: function for key, _, function in reversed(rows)}
            return (
                cls.at(function, f"`{function.name}` repeats the traversal of `{owner.name}`. Share an iterator and let callers decide how much to consume")
                if traversal
                else cls.at(function, f"`{function.name}` repeats the computation of `{owner.name}`. Keep one definition", merged(function, owner))
                for key, traversal, function in rows
                for owner in (original[key],)
                if owner is not function
            )

        return chain(
            repeated(file.tree.defs, frozenset()),
            chain.from_iterable(repeated(found.defs.body, frozenset(chain.from_iterable(base.names for base in found.info.mro[1:]))) for found in file.nodes(ClassDef)),
            chain.from_iterable(repeated(found.body.body, frozenset()) for found in file.nodes(FuncDef)),
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("ErrorDuplicateDefinition",)
