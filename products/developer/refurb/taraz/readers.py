"""Package-internal module names and private class members whose readers, counted across every file of the run, number one, and private-module exports no other file reads."""

from collections import Counter
from collections.abc import Iterable
from itertools import chain, groupby
from typing import override, Self

import msgspec
from mypy.nodes import (
    AssignmentStmt,
    BytesExpr,
    CallExpr,
    ClassDef,
    ComparisonExpr,
    ComplexExpr,
    Decorator,
    EllipsisExpr,
    Expression,
    FloatExpr,
    FuncDef,
    IfStmt,
    ImportFrom,
    IntExpr,
    ListExpr,
    MemberExpr,
    NameExpr,
    Node,
    OpExpr,
    OverloadedFuncDef,
    Statement,
    StrExpr,
    TempNode,
    TupleExpr,
    UnaryExpr,
    Var,
)
from mypy.types import Type
from mypy.util import correct_relative_import

from .edits import Edit
from .rules import File, Rule
from .symbols import fullname, resolved
from .traversal import evaluated, inert, walked

# --- [CONSTANTS] ------------------------------------------------------------------------

_NAMING = frozenset((*map(fullname, (getattr, globals, vars)), "operator.attrgetter", "operator.methodcaller"))

# --- [MODELS] ---------------------------------------------------------------------------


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


# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorNameReaders(Rule):
    """Package-internal module function or constant, or private class member, read once by one function, method, or statement across the member or by none, a private name another file reads, or a private module's `__all__` name no other file reads.

    Candidates are module functions, constants, and private class members no base declares, each read under the scope mypy resolves for it: its module, or the class whose body declares a member read through an instance, a class, or `self`.
    A name an entry exports, an `__all__` name of a module an entry exports or of a module with no private path part, a class field an annotation declares, and a constant each read builds again with a reader outside import time are no candidates.

    Bad:

    ```
    def _scaled(value: float) -> float:
        return value * 2.0


    def area(width: float, height: float) -> float:
        return _scaled(width) * height


    __all__ = ["area", "helper"]
    ```

    Good:

    ```
    def area(width: float, height: float) -> float:
        return width * 2.0 * height


    __all__ = ["area"]
    ```
    """

    code = 106
    categories = ("readability",)

    @override
    @classmethod
    def found(cls, file: File, /) -> Iterable[Self]:
        """Reports a candidate read once, a private candidate nothing reads, another module's private name the file imports or reads through that module, and a private module's `__all__` name no other file reads."""
        node, module, project = file.tree, file.tree.fullname, file.project
        entry = node.is_package_init_file()
        deferred = file.version >= (3, 14) or node.is_future_flag_set("annotations")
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
                else not info.is_enum and name.startswith("_") and not name.endswith("_") and not info.names[name].plugin_generated and not any(name in base.names for base in info.mro[1:])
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
                    f"`{name}` has one reader, rebuild `{use.reader if isinstance(use.reader, str) else f'{module}:{use.reader}'}` to perform its steps and delete it",
                    file.inlined(declaration, declaration.node, file.text(value))
                    if value is not None
                    and isinstance(declaration, NameExpr)
                    and isinstance(declaration.node, Var)
                    and inert(value)
                    and (not _rebuilt(value) or any(found.node is declaration.node and found is not declaration for part in node.defs for found in evaluated(part, NameExpr)))
                    else (),
                )
                for (scope, name), declaration, value in declared
                if (scope, name) not in project.imported
                if (project.loads.get((module, name), 0) <= len(reads.get((scope, name), ())) if scope == module else project.members.get(name, frozenset()) <= {module})
                for uses in ((*reads.get((scope, name), ()), *(_Read(reader=line) for line in project.annotations.get((scope, name), ()) if deferred or declaration.line < line)),)
                if len(uses) == 1
                for use in uses
                if use.reader not in {None, f"{scope}.{name}"}
                if (not use.value if value is None else (isinstance(use.reader, int) or not _rebuilt(value)) and not (use.compared and _inexact(value)))
            ),
            (
                cls.at(declaration, f"`{name}` has no reader, delete it", (Edit.of(declaration),) if name not in project.spelled and not computed and (value is None or inert(value)) else ())
                for (scope, name), declaration, value in declared
                if name.startswith("_") and (scope, name) not in project.imported and (scope, name) not in project.annotations
                if ((module, name) not in project.loads if scope == module else (scope, name) not in reads and name not in project.members)
            ),
            (
                cls.at(found, f"`{name}` is read outside `{source}`, rebuild its reader around the capability the owning module exposes")
                for (source, name), found in outside.items()
                if source != module and source in project.modules and name.startswith("_") and not name.startswith("__") and f"{source}.{name}" not in project.modules
            ),
            (
                cls.at(item, f"`{item.value}` has no reader outside its file, remove it from `__all__`", (Edit.of(item),))
                for target, value in (() if entry or not any(part.startswith("_") for part in module.split(".")) else chain.from_iterable(map(_assigned, node.defs)))
                if target.name == "__all__" and isinstance(value, ListExpr | TupleExpr)
                for item in value.items
                if isinstance(item, StrExpr) and (module, item.value) not in project.public and (module, item.value) not in project.imported
            ),
        )
