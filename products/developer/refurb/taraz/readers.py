"""Package-internal module constants and forwarding functions, private class members, and members of private classes whose readers, counted across every file of the project, number one, and private-module exports no other file reads."""

from collections import Counter
from collections.abc import Container, Iterable
from itertools import chain, groupby
from typing import override, Self

import msgspec
from mypy.nodes import (
    AssignmentStmt,
    AwaitExpr,
    BytesExpr,
    CallExpr,
    ClassDef,
    ComparisonExpr,
    ComplexExpr,
    Decorator,
    EllipsisExpr,
    Expression,
    ExpressionStmt,
    FloatExpr,
    FuncDef,
    IfStmt,
    ImportFrom,
    IntExpr,
    MemberExpr,
    NameExpr,
    Node,
    OpExpr,
    OverloadedFuncDef,
    ReturnStmt,
    Statement,
    StrExpr,
    SymbolNode,
    TempNode,
    TupleExpr,
    TypeInfo,
    UnaryExpr,
    Var,
)
from mypy.semanal_shared import find_dataclass_transform_spec
from mypy.types import AnyType, CallableType, Instance, Type, TypeOfAny, TypeType
from mypy.util import correct_relative_import

from refurb_taraz.edits import Edit
from refurb_taraz.modules import Module
from refurb_taraz.rules import Rule
from refurb_taraz.symbols import classed, formals, fullname, resolved, typed
from refurb_taraz.traversal import inert, steps, walked

# --- [VALUES] ---------------------------------------------------------------------------

_NAMING = frozenset((*map(fullname, (getattr, globals, vars)), "operator.attrgetter", "operator.methodcaller"))

# --- [TYPES] ----------------------------------------------------------------------------


class _Read(msgspec.Struct, frozen=True, kw_only=True, gc=False):
    """The typed reader and its use as a value or comparison operand."""

    reader: str | int | None
    value: bool = False
    compared: bool = False


# --- [OPERATIONS] -----------------------------------------------------------------------


def _rebuilt(expression: Expression, /) -> bool:
    """Whether each read of a value builds it again: `False` for a value the compiler folds or a member another name states, `True` for a call, display, lambda, and an operation or tuple over a member."""
    match expression:
        case IntExpr() | FloatExpr() | ComplexExpr() | StrExpr() | BytesExpr() | EllipsisExpr() | NameExpr(fullname="builtins.True" | "builtins.False" | "builtins.None") | MemberExpr(expr=NameExpr()):
            return False
        case UnaryExpr(expr=MemberExpr()) | OpExpr(left=MemberExpr()) | OpExpr(right=MemberExpr()):
            return True
        case UnaryExpr(expr=part) | MemberExpr(expr=MemberExpr() as part):
            return _rebuilt(part)
        case OpExpr(left=left, right=right):
            return _rebuilt(left) or _rebuilt(right)
        case TupleExpr(items=items):
            return any(_rebuilt(item) or isinstance(item, MemberExpr) for item in items)
        case _:
            return True


def _inexact(expression: Expression, /) -> bool:
    match expression:
        case FloatExpr() | ComplexExpr():
            return True
        case UnaryExpr(expr=operand):
            return _inexact(operand)
        case _:
            return False


def _assigned(statement: Statement, /) -> tuple[tuple[NameExpr, Expression], ...]:
    match statement:
        case AssignmentStmt(lvalues=[NameExpr(node=Var(is_initialized_in_class=True, is_classvar=False))], unanalyzed_type=Type(), is_final_def=False) | AssignmentStmt(rvalue=TempNode()):
            return ()
        case AssignmentStmt(lvalues=[NameExpr(node=Var()) as target], rvalue=value):
            return ((target, value),)
        case _:
            return ()


def _hosted(info: TypeInfo, modules: Container[str], /) -> bool:
    """Whether a class derives from a host type: a class outside the project declaring members its host calls back, which builtins and record bases declare none of."""
    return any(
        _hosted(base, modules)
        if base.module_name in modules
        else base.module_name != "builtins"
        and base.dataclass_transform_spec is None
        and find_dataclass_transform_spec(base) is None
        and any(not name.startswith("__") for held in base.mro if held.module_name != "builtins" for name in held.names)
        for base in (instance.type for instance in info.bases)
    )


def _narrowed(declared: Type | SymbolNode | None, /) -> tuple[Type | None, Type | None]:
    """Types a predicate narrows its argument to through `TypeGuard` and `TypeIs`."""
    return (declared.type_guard, declared.type_is) if isinstance(declared, CallableType) else (None, None)


def _forwarded(declaration: Node, /) -> CallExpr | None:
    """Call a function or method makes as its one step, passing every parameter past its receiver through unchanged and in order, none where it does more, as a predicate does that narrows to a type its callee leaves out."""
    function = declaration.func if isinstance(declaration, Decorator) else declaration
    match function, steps(function) if isinstance(function, FuncDef) else ():
        case (
            FuncDef(arguments=arguments, info=info, is_static=static),
            [ReturnStmt(expr=(CallExpr() as call) | AwaitExpr(expr=CallExpr() as call)) | ExpressionStmt(expr=(CallExpr() as call) | AwaitExpr(expr=CallExpr() as call))],
        ) if [(argument.variable, argument.kind.is_star()) for argument in arguments[bool(info) and not static :]] == [
            (argument.node if isinstance(argument, NameExpr) else None, kind.is_star()) for argument, kind in zip(call.args, call.arg_kinds)
        ] and _narrowed(function.type) in {(None, None), _narrowed(typed(call.callee))}:
            return call
        case _:
            return None


def _units(statement: Statement, /) -> tuple[tuple[str | int | None, Node, bool], ...]:
    """Parts of a module statement, each with its reader and whether it holds names as values."""
    match statement:
        case FuncDef() | OverloadedFuncDef():
            return ((statement.fullname, statement, False),)
        case Decorator(func=function, decorators=decorators):
            return tuple((statement.fullname, part, part is not function) for part in (function, *decorators))
        case ClassDef(defs=block):
            return (
                *((statement.fullname, part, True) for part in (*statement.base_type_exprs, *statement.decorators, *statement.keywords.values())),
                *((member.fullname if isinstance(member, FuncDef | Decorator | OverloadedFuncDef) else member.line, member, False) for member in block.body),
            )
        case IfStmt(expr=[ComparisonExpr(operands=[NameExpr(name="__name__"), StrExpr(value="__main__")])]):
            return ((None, statement, True),)
        case _:
            return ((statement.line, statement, False),)


# --- [ENTRY_POINTS] ---------------------------------------------------------------------


class ErrorNameReaders(Rule):
    """Package-internal constant or forwarding function, of a module or a class, read once by one function, method, or statement across the member or by none, a private name another file reads, or a private module's `__all__` name no other file reads.

    Candidates are module constants and functions, private class members, and members of a private class, each read under the scope mypy resolves for it: its module, or the class whose body declares a member read through an instance, a class, or `self`.
    A function or method reports one reader only where it forwards, its one step a call passing every parameter past its receiver through unchanged, as a function doing more names a decision or stage and reports only where private and unread.
    A member overriding a base or protocol member, marked `@override`, or redeclared by a subclass, a member a protocol declares where a call passes its class to a parameter naming that protocol, and every member of a class a call passes to a callee mypy cannot type are no candidates.
    Members of an enum, a protocol, a class deriving from a host type outside the run, or a class with a base mypy cannot resolve are no candidates.
    A name an entry exports, a member of a class whose instance a public name holds, an `__all__` name of a module an entry exports or of a module with no private path part, a class field an annotation declares, and a constant each read rebuilds with a reader outside import time are no candidates.

    Bad:

    ```
    def _rounded(value: float) -> int:
        return round(value)


    def area(width: float, height: float) -> float:
        return _rounded(width) * height


    __all__ = ["area", "helper"]
    ```

    Good:

    ```
    def area(width: float, height: float) -> float:
        return round(width) * height


    __all__ = ["area"]
    ```
    """

    code = 106
    categories = ("readability",)

    @override
    @classmethod
    def found(cls, file: Module, /) -> Iterable[Self]:
        """Reports a candidate read once, a private candidate nothing reads, another module's private name the file imports or reads through that module, and a private module's `__all__` name no other file reads."""
        node, module, project = file.tree, file.tree.fullname, file.project
        entry = node.is_package_init_file()
        contracts = frozenset((
            *(
                (info.fullname, name)
                for call in file.nodes(CallExpr)
                for passed in ({index: info for index, info in enumerate(map(classed, call.args)) if info is not None and info.module_name == module},)
                if passed
                for callee in (typed(call.callee),)
                for index, members in (dict.fromkeys(passed, (AnyType(TypeOfAny.special_form),)) if callee is None or isinstance(callee, AnyType) else formals(call)).items()
                if index in passed
                for info in (passed[index],)
                for member in members
                for protocol in (member.item if isinstance(member, TypeType) else member,)
                for name in (info.names if isinstance(protocol, AnyType) else protocol.type.protocol_members if isinstance(protocol, Instance) and protocol.type.is_protocol else ())
            ),
            *((base.fullname, name) for found in file.nodes(ClassDef) for base in found.info.mro[1:] for name in found.info.names),
        ))
        exposed = frozenset(
            held.node.type.type.fullname for name, held in node.names.items() if (module, name) in project.public and isinstance(held.node, Var) and isinstance(held.node.type, Instance)
        )
        declared = tuple(
            ((scope, name), declaration, value)
            for scope, info, body in (() if entry else ((module, None, node.defs), *((found.info.fullname, found.info, found.defs.body) for found in node.defs if isinstance(found, ClassDef))))
            for assigned in (tuple(chain.from_iterable(map(_assigned, body))),)
            for once in (Counter(target.name for target, _ in assigned),)
            for declaration, value in (
                *((target, value) for target, value in assigned if once[target.name] == 1),
                *((member, None) for member in body if isinstance(member, FuncDef) or (info is not None and isinstance(member, Decorator) and not member.decorators)),
            )
            for name in (declaration.name,)
            if (scope, name) not in project.public
            if (
                not name.startswith("__")
                if info is None
                else (name.startswith("_") or info.name.startswith("_"))
                and not name.endswith("_")
                and not (info.is_enum or info.is_protocol or info.fallback_to_any or info.names[name].plugin_generated)
                and not (isinstance(member := declaration.func if isinstance(declaration, Decorator) else declaration, FuncDef) and member.is_explicit_override)
                and not any(name in base.names for base in info.mro[1:])
                and (info.fullname, name) not in contracts
                and info.fullname not in exposed
                and not _hosted(info, project.modules)
            )
        )
        callees = frozenset(call.callee for call in file.nodes(CallExpr))
        computed = any(not any(isinstance(arg, StrExpr) for arg in call.args) for _, call in file.calls(_NAMING))
        operands = frozenset(chain.from_iterable(found.operands for found in file.nodes(ComparisonExpr)))
        read = tuple(
            ((scope, name), reference, _Read(reader=reader, value=held or reference not in callees, compared=reference in operands))
            for reader, unit, held in chain.from_iterable(map(_units, node.defs))
            for reference in walked(unit, NameExpr, MemberExpr)
            if not reference.is_new_def
            for scope, dot, name in (resolved(reference).rpartition("."),)
            if dot
        )
        reads = {key: tuple(use for _, _, use in group) for key, group in groupby(sorted(read, key=lambda found: found[0]), key=lambda found: found[0])}
        outside: dict[tuple[str, str], Node] = {
            **{key: reference for key, reference, _ in reversed(read) if isinstance(reference, MemberExpr)},
            **{(correct_relative_import(module, found.relative, found.id, entry)[0], name): found for found in node.imports if isinstance(found, ImportFrom) for name, _ in found.names},
        }
        return chain(
            (
                cls.at(
                    declaration,
                    f"`{name}` has one reader, rebuild `{reader}` to perform its steps and delete it"
                    if call is None
                    else f"`{name}` forwards its parameters to `{file.text(call.callee)}` for one reader, call it in `{reader}` and delete `{name}`",
                    file.inlined(declaration, declaration.node, value)
                    if value is not None
                    and isinstance(declaration, NameExpr)
                    and isinstance(declaration.node, Var)
                    and inert(value)
                    and (not _rebuilt(value) or any(found is not declaration and found in file.outer for found in file.references.get(declaration.node, ())))
                    else (),
                )
                for (scope, name), declaration, value in declared
                for call in (_forwarded(declaration),)
                if value is not None or call is not None
                if (scope, name) not in project.imported
                if (project.loads.get((module, name), 0) <= len(reads.get((scope, name), ())) if scope == module else project.members.get(name, frozenset()) <= {module})
                for uses in ((*reads.get((scope, name), ()), *(_Read(reader=line) for line in project.annotations.get((scope, name), ()) if file.deferred or declaration.line < line)),)
                if len(uses) == 1
                for use in uses
                if use.reader not in {None, f"{scope}.{name}"}
                for reader in (use.reader if isinstance(use.reader, str) else f"{module}:{use.reader}",)
                if (not use.value if value is None else (isinstance(use.reader, int) or not _rebuilt(value)) and not (use.compared and _inexact(value)))
            ),
            (
                cls.at(declaration, f"`{name}` has no reader, delete it", (Edit.of(declaration),) if name not in project.spelled and not computed and (value is None or inert(value)) else ())
                for (scope, name), declaration, value in declared
                if (name.startswith("_") or (scope != module and scope.rpartition(".")[2].startswith("_"))) and (scope, name) not in project.imported and (scope, name) not in project.annotations
                if ((module, name) not in project.loads if scope == module else (scope, name) not in reads and name not in project.members)
            ),
            (
                cls.at(found, f"`{name}` is read outside `{source}`, rebuild its reader around the capability the owning module exposes")
                for (source, name), found in outside.items()
                if project.modules.get(source, module) != module and name.startswith("_") and not name.startswith("__") and f"{source}.{name}" not in project.modules
            ),
            (
                cls.at(item, f"`{item.value}` has no reader outside its file, remove it from `__all__`", (Edit.of(item),))
                for item in (() if entry or not any(part.startswith("_") for part in module.split(".")) else file.exports)
                if item not in file.reexports and (module, item.value) not in project.public and (module, item.value) not in project.imported
            ),
        )
