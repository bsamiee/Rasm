"""Module bindings, imports, and `type` statements that give existing declarations another name."""

from collections import Counter
from collections.abc import Iterable
from itertools import chain
from typing import override, Self

from mypy.nodes import (
    AssignmentExpr,
    AssignmentStmt,
    CallExpr,
    Decorator,
    DelStmt,
    Expression,
    ForStmt,
    FuncDef,
    GDEF,
    Import,
    ImportFrom,
    IndexExpr,
    MemberExpr,
    MypyFile,
    NameExpr,
    Node,
    OperatorAssignmentStmt,
    OverloadedFuncDef,
    RefExpr,
    StarExpr,
    TryStmt,
    TupleExpr,
    TypeAlias,
    TypeAliasStmt,
    TypeInfo,
    Var,
    WithStmt,
)
from mypy.patterns import AsPattern, MappingPattern, StarredPattern
from mypy.types import get_proper_type, Instance

from .rules import File, Rule
from .traversal import paired, walked

# --- [CONSTANTS] ------------------------------------------------------------------------

_TYPING = frozenset(("typing", "typing_extensions"))
_DOMAINS = frozenset(f"{module}.{name}" for module in _TYPING for name in ("Annotated", "Literal"))

# --- [OPERATIONS] -----------------------------------------------------------------------


def _evaluates(index: IndexExpr, modules: frozenset[str], /) -> bool:
    """Whether subscripting an index's base runs on interpreters that evaluate annotations eagerly.

    Returns:
        True for generic aliases, typing special forms, `type`, classes whose MRO declares `__class_getitem__`, and generic classes of `typing` or of the run,
        and False for a class stubs alone make generic (`numpy.generic`, `bpy.types.bpy_prop_collection`), which raises `TypeError` there.
    """
    node = index.base.node if isinstance(index.base, RefExpr) else None
    info = node if isinstance(node, TypeInfo) else proper.type if isinstance(node, TypeAlias) and isinstance(proper := get_proper_type(node.target), Instance) else None
    return (
        (isinstance(node, TypeAlias) and bool(node.alias_tvars))
        or (isinstance(node, Var) and isinstance(form := get_proper_type(node.type), Instance) and form.type.fullname == "typing._SpecialForm")
        or (
            info is not None
            and (
                info.fullname == "builtins.type" or any("__class_getitem__" in held.names for held in info.mro) or (info.is_generic() and (info.module_name in _TYPING or info.module_name in modules))
            )
        )
    )


def _named(target: Expression | None, value: Expression | None, /) -> Iterable[tuple[RefExpr, Expression | None]]:
    """Module names and members of imported modules a target binds."""
    return (
        (part, held if isinstance(part, NameExpr) else None)
        for part, held in (() if target is None else paired(target, value))
        if (isinstance(part, NameExpr) and part.kind == GDEF) or (isinstance(part, MemberExpr) and isinstance(part.expr, RefExpr) and isinstance(part.expr.node, MypyFile))
    )


def _writes(found: Node, /) -> Iterable[tuple[RefExpr, Expression | None]]:
    match found:
        case AssignmentStmt(lvalues=names, rvalue=value, unanalyzed_type=annotation):
            return chain.from_iterable(_named(name, value if annotation is None else None) for name in names)
        case TryStmt(vars=names) | WithStmt(target=names):
            return chain.from_iterable(_named(name, None) for name in names)
        case (
            AssignmentExpr(target=name)
            | AsPattern(name=name)
            | DelStmt(expr=name)
            | ForStmt(index=name)
            | MappingPattern(rest=name)
            | OperatorAssignmentStmt(lvalue=name)
            | StarredPattern(capture=name)
        ):
            return _named(name, None)
        case _:
            return ()


# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorAliasedBinding(Rule):
    """A module binding, an `as` clause, or a `type` statement gives a resolved declaration a second name.

    `type` statements renaming a class or alias, forwarding a generic class its own parameters, or naming an instantiation one site of its module reads and no other module imports are second names.
    Statements naming an `Annotated` or `Literal` domain, a union, or a class declared below them name a concept.

    Bad:

    ```
    from pathlib import Path as File

    Filename = Path

    type Pairs[K, V] = dict[K, V]
    ```

    Good:

    ```
    from pathlib import Path
    ```
    """

    code = 115
    categories = ("readability",)

    @override
    @classmethod
    def found(cls, file: File, /) -> Iterable[Self]:
        """Reports relays of typed declarations and final names, including literal unpacking and chained assignments, renaming imports, and renaming `type` statements."""
        bindings = tuple(
            chain.from_iterable(map(_writes, file.nodes(AssignmentExpr, AssignmentStmt, AsPattern, DelStmt, ForStmt, MappingPattern, OperatorAssignmentStmt, StarredPattern, TryStmt, WithStmt)))
        )
        writes = Counter(target.fullname for target, _ in bindings)
        alone = {found.lvalues[0]: found for found in file.nodes(AssignmentStmt) if len(found.lvalues) == 1}
        module, project = file.tree.fullname, file.project
        executed = frozenset(found.node for found in file.nodes(NameExpr) if isinstance(found.node, TypeAlias))

        def renamed(statement: TypeAliasStmt) -> bool:
            """Whether a `type` statement names a class or alias again, or forwards a generic class its own parameters or names an instantiation one site of its module reads, where each subscript it holds evaluates or no runtime read meets it."""
            value, alias = statement.value.expr(), statement.alias_node
            references = walked(value, NameExpr, MemberExpr)
            match value:
                case _ if any(
                    reference.node is alias or (isinstance(reference.node, TypeInfo) and reference.node.module_name == module and reference.node.defn.line > statement.line) for reference in references
                ):
                    return False
                case RefExpr():
                    return True
                case IndexExpr(base=RefExpr(fullname=head), index=index) if head not in _DOMAINS and not walked(value, StarExpr, CallExpr):
                    key = (module, statement.name.name)
                    arguments = index.items if isinstance(index, TupleExpr) else [index]
                    forwarded = bool(statement.type_args) and [part.name if isinstance(part, NameExpr) else None for part in arguments] == [parameter.name for parameter in statement.type_args]
                    once = project.loads.get(key, 0) <= 1 and key not in project.imported and key not in project.public
                    return (forwarded or once) and (
                        all(_evaluates(found, project.modules) for found in walked(value, IndexExpr))
                        or (alias not in executed and (file.version >= (3, 14) or file.tree.is_future_flag_set("annotations")))
                    )
                case _:
                    return False

        return chain(
            (
                cls.at(
                    target,
                    f"`{target.name}` renames `{file.line(source)}`, use the owning declaration directly",
                    file.inlined(alone[target], target.node, file.text(source)) if target in alone and target.node is not None else (),
                )
                for target, source in bindings
                if isinstance(target, NameExpr)
                and (isinstance(source, NameExpr) or (isinstance(source, MemberExpr) and isinstance(source.expr, RefExpr) and isinstance(source.expr.node, MypyFile)))
                and writes[target.fullname] == 1
                and (
                    (isinstance(source.node, MypyFile | TypeAlias | TypeInfo | FuncDef | OverloadedFuncDef | Decorator) and writes[source.fullname] == 0)
                    or (isinstance(source.node, Var) and source.node.is_final and writes[source.fullname] <= 1)
                )
            ),
            (
                cls.at(site, f"`{alias}` renames `{name}`, import the declared name and read it through its module where another binding holds that name")
                for site, alias, name in chain(
                    ((found, alias, name) for found in file.nodes(Import) for name, alias in found.ids), ((found, alias, name) for found in file.nodes(ImportFrom) for name, alias in found.names)
                )
                if alias is not None and alias != name
            ),
            (
                cls.at(statement, f"`{statement.name.name}` renames `{file.text(statement.value.expr())}`, spell the type at its use or declare a record for the concept")
                for statement in file.nodes(TypeAliasStmt)
                if renamed(statement)
            ),
        )
