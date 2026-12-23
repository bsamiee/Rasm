"""Blender registration of RNA property factories wrapped in typing metadata."""

import ast
from collections.abc import Iterable
from typing import override, Self

from mypy.nodes import ClassDef, Expression, ListExpr, RefExpr, SymbolTableNode, TupleExpr, TypeInfo

from refurb_taraz.edits import dotted
from refurb_taraz.modules import Module
from refurb_taraz.rules import Rule
from refurb_taraz.symbols import special

# --- [ENTRY_POINTS] ---------------------------------------------------------------------


class ErrorAnnotatedRegistration(Rule):
    """Blender reads deferred property definitions directly from class annotations.

    An `Annotated` declaration around a `bpy.props` factory leaves the property unregistered, including classes passed to `register_classes_factory`.
    """

    code = 118
    categories = ("bpy",)

    @override
    @classmethod
    def found(cls, file: Module, /) -> Iterable[Self]:
        def symbol(node: ast.expr, /) -> str:
            name, dot, suffix = dotted(node).partition(".")
            match file.tree.names.get(name):
                case SymbolTableNode(fullname=str(fullname)) if fullname:
                    return f"{fullname}{dot}{suffix}"
                case _:
                    return ""

        def members(argument: Expression, /) -> Iterable[Expression]:
            held = file.assigned_once.get(argument.node) if isinstance(argument, RefExpr) and argument.node is not None else argument
            return held.items if isinstance(held, TupleExpr | ListExpr) else ()

        calls = file.calls(("bpy.utils.register_class", "bpy.utils.register_classes_factory"))
        if not calls:
            return ()
        classes = {(node.lineno, node.name): node for node in ast.walk(file.source.tree) if isinstance(node, ast.ClassDef)}
        known = {definition.info: source for definition in file.nodes(ClassDef) if (source := classes.get((definition.line, definition.name))) is not None}
        annotated = special("Annotated")
        return (
            cls.at(registered, f"`{target.name}` wraps RNA property `{field.target.id}` in `Annotated`, expose the `bpy.props` call directly to register it")
            for owner, call in calls
            for argument in call.args[:1]
            for registered in ((argument,) if owner.endswith(".register_class") else members(argument))
            if isinstance(registered, RefExpr) and isinstance(target := registered.node, TypeInfo)
            if (definition := known.get(target)) is not None
            for field in definition.body
            if isinstance(field, ast.AnnAssign) and isinstance(field.target, ast.Name)
            if isinstance(annotation := field.annotation, ast.Subscript) and symbol(annotation.value) in annotated
            if any(isinstance(metadata, ast.Call) and (factory := symbol(metadata.func)).startswith("bpy.props.") and factory.endswith("Property") for metadata in ast.walk(annotation.slice))
        )
