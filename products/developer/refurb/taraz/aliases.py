"""Module bindings, imports, and `type` statements that give existing declarations another name."""

from collections.abc import Iterable
from itertools import chain
from typing import override, Self

from mypy.nodes import (
    AssignmentStmt,
    CallExpr,
    Decorator,
    FuncDef,
    GDEF,
    Import,
    ImportFrom,
    IndexExpr,
    MemberExpr,
    MypyFile,
    NameExpr,
    OverloadedFuncDef,
    RefExpr,
    StarExpr,
    TupleExpr,
    TypeAlias,
    TypeAliasStmt,
    TypeInfo,
    Var,
)
from mypy.types import get_proper_type, Instance

from refurb_taraz.modules import Module
from refurb_taraz.rules import Rule
from refurb_taraz.symbols import named, special, TYPING
from refurb_taraz.traversal import walked

# --- [ENTRY_POINTS] ---------------------------------------------------------------------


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
    def found(cls, file: Module, /) -> Iterable[Self]:
        """Reports relays of typed declarations and final names, including literal unpacking and chained assignments, renaming imports, and renaming `type` statements."""
        alone = {found.lvalues[0]: found for found in file.nodes(AssignmentStmt) if len(found.lvalues) == 1}
        module, project = file.tree.fullname, file.project
        executed = frozenset(found.node for found in file.nodes(NameExpr) if isinstance(found.node, TypeAlias))

        def renamed(statement: TypeAliasStmt) -> bool:
            """Whether a `type` statement renames a declaration.

            Returns:
                True where it names a class or alias again, or forwards a generic class its own parameters or names an instantiation one site of its module reads, and each subscript it holds evaluates or no runtime read meets it.
                Subscripts evaluate on interpreters reading annotations eagerly over generic aliases, typing special forms, `type`, classes whose MRO declares `__class_getitem__`, and generic classes of `typing` or of the project.
                A class stubs alone make generic (`numpy.generic`, `bpy.types.bpy_prop_collection`) raises `TypeError` there.
            """
            value, alias = statement.value.expr(), statement.alias_node
            references = walked(value, NameExpr, MemberExpr)
            match value:
                case _ if any(
                    reference.node is alias or (isinstance(reference.node, TypeInfo) and reference.node.module_name == module and reference.node.defn.line > statement.line) for reference in references
                ):
                    return False
                case RefExpr():
                    return True
                case IndexExpr(base=RefExpr(fullname=head), index=index) if head not in special("Annotated", "Literal") and not walked(value, StarExpr, CallExpr):
                    key = (module, statement.name.name)
                    arguments = index.items if isinstance(index, TupleExpr) else [index]
                    forwarded = bool(statement.type_args) and [part.name if isinstance(part, NameExpr) else None for part in arguments] == [parameter.name for parameter in statement.type_args]
                    once = project.loads.get(key, 0) <= 1 and key not in project.imported and key not in project.public
                    return (forwarded or once) and (
                        all(
                            (isinstance(node, TypeAlias) and bool(node.alias_tvars))
                            or (isinstance(node, Var) and isinstance(form := get_proper_type(node.type), Instance) and form.type.fullname == "typing._SpecialForm")
                            or (
                                info is not None
                                and (
                                    info.fullname == "builtins.type"
                                    or any("__class_getitem__" in held.names for held in info.mro)
                                    or (info.is_generic() and (info.module_name in TYPING or info.module_name in project.modules))
                                )
                            )
                            for found in walked(value, IndexExpr)
                            for node in (found.base.node if isinstance(found.base, RefExpr) else None,)
                            for info in (named(node),)
                        )
                        or (alias not in executed and file.deferred)
                    )
                case _:
                    return False

        return chain(
            (
                cls.at(
                    target,
                    f"`{target.name}` renames `{file.line(source)}`, use the owning declaration directly",
                    file.inlined(alone[target], target.node, source) if target in alone and target.node is not None else (),
                )
                for found, target, source in file.bindings
                if found.unanalyzed_type is None
                and isinstance(target, NameExpr)
                and target.kind == GDEF
                and (isinstance(source, NameExpr) or (isinstance(source, MemberExpr) and isinstance(source.expr, RefExpr) and isinstance(source.expr.node, MypyFile)))
                and file.written[target.node] == 1
                and (
                    (isinstance(source.node, MypyFile | TypeAlias | TypeInfo | FuncDef | OverloadedFuncDef | Decorator) and file.written[source.node] == 0)
                    or (isinstance(source.node, Var) and source.node.is_final and file.written[source.node] <= 1)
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
