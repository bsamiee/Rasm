"""Blender registration of RNA property factories wrapped in typing metadata."""

import ast
from collections.abc import Iterable
from typing import override, Self

from mypy.nodes import ClassDef, ListExpr, NameExpr, RefExpr, TupleExpr, TypeInfo

from .modules import Module
from .rules import Rule
from .symbols import special

# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorAnnotatedRegistration(Rule):
    """Blender reads deferred property definitions directly from class annotations.

    An `Annotated` declaration around a `bpy.props` factory leaves the property unregistered, including classes passed to `register_classes_factory`.
    """

    code = 118
    categories = ("bpy",)

    @override
    @classmethod
    def found(cls, file: Module, /) -> Iterable[Self]:
        calls = file.calls(("bpy.utils.register_class", "bpy.utils.register_classes_factory"))
        if not calls:
            return ()

        def symbol(node: ast.expr, /) -> str:
            match node:
                case ast.Name(id=name) if (definition := file.tree.names.get(name)) is not None:
                    return definition.fullname
                case ast.Attribute(value=receiver, attr=name) if owner := symbol(receiver):
                    return f"{owner}.{name}"
                case _:
                    return ""

        classes = {(node.lineno, node.name): node for node in ast.walk(file.source.tree) if isinstance(node, ast.ClassDef)}
        known = {definition.info: classes.get((definition.line, definition.name)) for definition in file.nodes(ClassDef)}
        sequences = {target.node: value.items for _, target, value in file.bindings if isinstance(target, NameExpr) and isinstance(value, TupleExpr | ListExpr) and file.written[target.node] == 1}
        return (
            cls.at(registered, f"`{target.name}` wraps RNA property `{field.target.id}` in `Annotated`, expose the `bpy.props` call directly to register it")
            for owner, call in calls
            for argument in call.args[:1]
            for registered in (
                (argument,)
                if owner.endswith(".register_class")
                else argument.items
                if isinstance(argument, TupleExpr | ListExpr)
                else sequences.get(argument.node, ())
                if isinstance(argument, RefExpr)
                else ()
            )
            if isinstance(registered, RefExpr) and isinstance(target := registered.node, TypeInfo)
            if (definition := known.get(target)) is not None
            for field in definition.body
            if isinstance(field, ast.AnnAssign) and isinstance(field.target, ast.Name)
            if isinstance(annotation := field.annotation, ast.Subscript) and symbol(annotation.value) in special("Annotated")
            if any(isinstance(metadata, ast.Call) and (factory := symbol(metadata.func)).startswith("bpy.props.") and factory.endswith("Property") for metadata in ast.walk(annotation.slice))
        )
