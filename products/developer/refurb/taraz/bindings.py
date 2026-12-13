"""Bindings holding state a scope or type should own: module cells of mutable collections, sentinels marking absence by identity, and `functools.partial` values bound as class attributes."""

import collections
from collections.abc import Callable, Iterable
from functools import partial
from itertools import chain, starmap
import weakref

from mypy.nodes import (
    AssignmentExpr,
    AssignmentStmt,
    CallExpr,
    ClassDef,
    ConditionalExpr,
    Decorator,
    DictExpr,
    EllipsisExpr,
    Expression,
    ExpressionStmt,
    FUNC_NO_INFO,
    FuncDef,
    GDEF,
    ListExpr,
    MemberExpr,
    MypyFile,
    NameExpr,
    Node,
    OpExpr,
    OverloadedFuncDef,
    PassStmt,
    RefExpr,
    StarExpr,
    StrExpr,
    TupleExpr,
    TypeInfo,
    Var,
)
from mypy.types import CallableType, get_proper_type, Instance, NoneType, TupleType, Type, UnionType
from refurb.checks.common import extract_typeinfo, get_mypy_type
from refurb.error import Error

from .findings import Finding, fullname, spelled
from .traversal import Collected, descended

# --- [CONSTANTS] ------------------------------------------------------------------------

_EMPTIED = frozenset(map(fullname, (dict, list, set, bytearray)))
_FACTORIES = frozenset(
    map(
        fullname,
        (collections.deque, collections.defaultdict, collections.OrderedDict, collections.Counter, collections.ChainMap, weakref.WeakValueDictionary, weakref.WeakKeyDictionary, weakref.WeakSet),
    )
)
_MARKERS = frozenset(f"__{name}__" for name in ("repr", "str", "format", "bool", "copy", "deepcopy", "reduce", "reduce_ex", "new", "init_subclass"))
_PARTIAL = fullname(partial)

# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorStateBinding(Finding):
    """Binding holding state a scope or type should own: a module cell of a mutable collection, a sentinel marking absence by identity, or a `functools.partial` class attribute, which binds as a method from Python 3.14.

    Bad:

    ```
    _seen: dict[str, int] = {}
    _MISSING = object()


    class Codec:
        decode = partial(convert, strict=True)
    ```

    Good:

    ```
    class Codec:
        decode = staticmethod(partial(convert, strict=True))
    ```
    """

    code = 113
    categories = ("readability",)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _bound(values: Iterable[Expression], /) -> Iterable[Expression]:
    """Values an assignment binds through parentheses, walrus values, both branches of a conditional, the result side of `and` and both sides of `or`."""
    return descended(
        values,
        lambda value: (
            (value.value,)
            if isinstance(value, AssignmentExpr)
            else (value.if_expr, value.else_expr)
            if isinstance(value, ConditionalExpr)
            else (value.right,)
            if isinstance(value, OpExpr) and value.op == "and"
            else (value.left, value.right)
            if isinstance(value, OpExpr) and value.op == "or"
            else ()
        ),
    )


# --- [COMPOSITION] ----------------------------------------------------------------------


def check(node: MypyFile, errors: list[Error]) -> None:
    """Reports each module statement binding an empty mutable collection or a mutable collection factory's result, each module or class binding of `object()` or a marker class instance, and each `functools.partial` value bound as a class attribute outside a record field."""
    nodes = Collected(node, (AssignmentStmt, CallExpr, ClassDef, Decorator, FuncDef)).nodes
    functions = tuple(found for found in nodes if isinstance(found, FuncDef))
    classes = tuple(found for found in nodes if isinstance(found, ClassDef))
    local = frozenset(chain.from_iterable(Collected(function.body, (AssignmentStmt, Decorator)).nodes for function in functions))
    nested = frozenset(
        item for definition in classes for inner in Collected(definition.defs, (ClassDef,)).nodes if isinstance(inner, ClassDef) for item in Collected(inner.defs, (AssignmentStmt, Decorator)).nodes
    )
    declared = tuple(chain.from_iterable((*function.type.arg_types, function.type.ret_type) if isinstance(function.type, CallableType) else () for function in functions)) + tuple(
        found.type for found in nodes if isinstance(found, AssignmentStmt) and found.type is not None
    )

    def parts(declaration: Type) -> tuple[Type, ...]:
        """Types a declared type holds, an alias left unexpanded as it may name itself."""
        match declaration:
            case Instance(args=items) | UnionType(items=items) | TupleType(items=items):
                return tuple(items)
            case CallableType(arg_types=items, ret_type=returned):
                return (*items, returned)
            case _:
                return ()

    optional = frozenset(
        member.type
        for proper in map(get_proper_type, descended(declared, parts))
        if isinstance(proper, UnionType) and any(isinstance(get_proper_type(item), NoneType) for item in proper.items)
        for member in map(get_proper_type, proper.items)
        if isinstance(member, Instance)
    )

    def marker(info: TypeInfo) -> bool:
        """Whether a class of this module derives `object` alone and declares only markers: `pass`, docstrings, `...`, `__slots__`, and identity dunders."""
        definition = info.defn
        return (
            info.module_name == node.fullname
            and info not in optional
            and not definition.keywords
            and definition.metaclass is None
            and all(isinstance(base, RefExpr) and base.fullname == "builtins.object" for base in definition.base_type_exprs)
            and all(
                isinstance(statement, PassStmt)
                or (isinstance(statement, ExpressionStmt) and isinstance(statement.expr, StrExpr | EllipsisExpr))
                or (isinstance(statement, AssignmentStmt) and all(isinstance(target, NameExpr) and target.name == "__slots__" for target in statement.lvalues))
                or (isinstance(statement, FuncDef | Decorator | OverloadedFuncDef) and statement.name in _MARKERS)
                for statement in definition.defs.body
            )
        )

    def sentinel(value: Expression) -> bool:
        match value:
            case CallExpr(callee=RefExpr(fullname="builtins.object"), args=[]):
                return True
            case CallExpr(callee=NameExpr(node=TypeInfo() as info), args=[]):
                return marker(info)
            case _:
                return False

    def partial_value(value: Expression) -> bool:
        found = get_mypy_type(value)
        info = extract_typeinfo(get_proper_type(found) if isinstance(found, Type) else found)
        return isinstance(value, CallExpr) and info is not None and info.has_base(_PARTIAL)

    owners = frozenset(
        function.arguments[0].variable for function in functions if function.arguments and function.info is not FUNC_NO_INFO and (function.is_class or function.name == "__init_subclass__")
    )

    def owner(target: Expression) -> bool:
        """Whether an expression names a class: a reference to it, or the class parameter of a class method or `__init_subclass__`."""
        return isinstance(target, RefExpr) and (isinstance(target.node, TypeInfo) or (isinstance(target.node, Var) and target.node in owners))

    def cells(found: Node) -> tuple[tuple[Node, str], ...]:
        match found:
            case AssignmentStmt(lvalues=[NameExpr(name=name)], rvalue=value) if name != "__all__" and (
                (isinstance(value, DictExpr | ListExpr) and not value.items)
                or (isinstance(value, CallExpr) and isinstance(value.callee, RefExpr) and ((value.callee.fullname in _EMPTIED and not value.args) or value.callee.fullname in _FACTORIES))
            ):
                return ((found, f"`{spelled(node, found)}` holds process state in a module cell, yield state from a scope-owned resource and pass values to reading operations as arguments"),)
            case _:
                return ()

    def sentinels(found: Node) -> tuple[tuple[Node, Expression], ...]:
        match found:
            case AssignmentStmt(lvalues=[NameExpr() as target, *_], rvalue=value) if found not in local and any(map(sentinel, _bound((value,)))):
                return ((found, target),)
            case AssignmentStmt(lvalues=[TupleExpr() | ListExpr() as target], rvalue=TupleExpr(items=items) | ListExpr(items=items)) if found not in local and any(map(sentinel, _bound(items))):
                return ((found, target),)
            case _:
                return ()

    def bindings(target: Expression, value: Expression, selected: Callable[[Expression], bool]) -> tuple[Expression, ...]:
        """Partial values bound to selected leaves of an assignment."""
        match target, value:
            case ((TupleExpr(items=targets) | ListExpr(items=targets)), (TupleExpr(items=items) | ListExpr(items=items))) if len(targets) == len(items) and not any(
                isinstance(part, StarExpr) for part in targets
            ):
                return tuple(chain.from_iterable(bindings(part, item, selected) for part, item in zip(targets, items)))
            case _, _ if selected(target):
                return tuple(filter(partial_value, _bound((value,))))
            case _:
                return ()

    def attributes(definition: ClassDef) -> tuple[Expression, ...]:
        """Partial values a class body binds by name, less the fields of a record class, and the bare partial decorators of its methods."""
        record = "dataclass" in definition.info.metadata

        def named(statement: Node) -> tuple[Expression, ...]:
            match statement:
                case AssignmentStmt(unanalyzed_type=Type()) if record and not any(
                    isinstance(target, NameExpr) and isinstance(target.node, Var) and target.node.is_classvar for target in statement.lvalues
                ):
                    return ()
                case AssignmentStmt(lvalues=targets, rvalue=value):
                    return tuple(chain.from_iterable(bindings(target, value, lambda part: isinstance(part, NameExpr)) for target in targets))
                case Decorator(original_decorators=[RefExpr(node=TypeInfo() as info) as head, *_]) if info.has_base(_PARTIAL):
                    return (head,)
                case _:
                    return ()

        return tuple(chain.from_iterable(named(found) for found in Collected(definition.defs, (AssignmentStmt, Decorator)).nodes if found not in local and found not in nested))

    def outside(found: Node) -> tuple[Expression, ...]:
        """Partial values bound onto a class outside its body: an attribute assignment, `setattr`, or the namespace of a `type` call."""
        match found:
            case AssignmentStmt(lvalues=targets, rvalue=value):
                return tuple(chain.from_iterable(bindings(target, value, lambda part: isinstance(part, MemberExpr) and owner(part.expr)) for target in targets))
            case CallExpr(callee=RefExpr(fullname="builtins.setattr"), args=[target, _, value]) if owner(target):
                return tuple(filter(partial_value, _bound((value,))))
            case CallExpr(callee=RefExpr(fullname="builtins.type"), args=[_, _, DictExpr(items=items)]):
                return tuple(filter(partial_value, _bound(value for _, value in items)))
            case CallExpr(callee=RefExpr(fullname="builtins.type"), args=[_, _, CallExpr(callee=RefExpr(fullname="builtins.dict"), args=values)]):
                return tuple(filter(partial_value, _bound(values)))
            case _:
                return ()

    errors.extend((
        *starmap(
            ErrorStateBinding.from_node,
            chain.from_iterable(
                cells(found) for found in nodes if isinstance(found, AssignmentStmt) and found not in local and all(isinstance(target, NameExpr) and target.kind == GDEF for target in found.lvalues)
            ),
        ),
        *(
            ErrorStateBinding.from_node(
                found, f"`{spelled(node, target)}` is a sentinel that marks absence by identity, use `Option[<T>]` with `Nothing`, and `<T> | None` or `UnsetType = UNSET` on fields msgspec decodes"
            )
            for found, target in chain.from_iterable(map(sentinels, nodes))
        ),
        *(
            ErrorStateBinding.from_node(
                value,
                f"`{spelled(node, value)}` as a class attribute binds as a method from Python 3.14 and stays unbound below it, wrap it in `staticmethod` for an unbound call or `enum.member` for an enum member, else write `functools.partialmethod`",
            )
            for value in dict.fromkeys(chain(chain.from_iterable(map(attributes, classes)), chain.from_iterable(map(outside, nodes))))
        ),
    ))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("ErrorStateBinding", "check")
