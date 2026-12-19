"""RNA enum item tuples passed to Blender without their stored numbers."""

from collections.abc import Iterable
from typing import override, Self

from mypy.nodes import CallExpr, ConditionalExpr, Expression, FuncDef, GeneratorExpr, ListComprehension, ListExpr, MemberExpr, NameExpr, RefExpr, ReturnStmt, StarExpr, TupleExpr

from .edits import Edit
from .modules import Module
from .rules import Rule
from .symbols import based, fullname, resolved
from .traversal import descended, evaluated

# --- [CONSTANTS] ------------------------------------------------------------------------

_FIELDS = ("identifier", "name", "description", "icon", "value")

# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorEnumItemWithoutValue(Rule):
    """An RNA item value is lost when its tuple becomes input to `bpy.props.EnumProperty`.

    Blender numbers three-element tuples by position. In a four-element tuple the fourth field is the number. Include both `icon` and `value` to preserve the original item.
    """

    code = 130
    categories = ("bpy",)

    @override
    @classmethod
    def found(cls, file: Module, /) -> Iterable[Self]:
        bindings = {target.node: value for _, target, value in file.bindings if isinstance(target, NameExpr) and target.node is not None and file.written[target.node] == 1 and value is not None}

        def children(value: Expression) -> tuple[Expression, ...]:
            match value:
                case TupleExpr(items=items) | ListExpr(items=items):
                    return tuple(items)
                case ListComprehension(generator=GeneratorExpr(left_expr=item)) | GeneratorExpr(left_expr=item) | StarExpr(expr=item):
                    return (item,)
                case ConditionalExpr(if_expr=first, else_expr=second):
                    return first, second
                case CallExpr(callee=callee, args=[part]) if resolved(callee) in {fullname(list), fullname(tuple)}:
                    return (part,)
                case CallExpr(callee=RefExpr(node=FuncDef() as function)) | RefExpr(node=FuncDef() as function):
                    return tuple(step.expr for step in evaluated(function.body, ReturnStmt) if step.expr is not None)
                case RefExpr(node=variable) if variable in bindings:
                    return (bindings[variable],)
                case _:
                    return ()

        roots = (argument for _, call in file.calls(("bpy.props.EnumProperty",)) for name, argument in zip(call.arg_names, call.args, strict=True) if name == "items")
        reachable = dict.fromkeys(
            part
            for part, _ in descended(
                ((root, frozenset()) for root in roots), lambda entry: ((child, entry[1] | {entry[0]}) for child in children(entry[0]) if child is not entry[0] and child not in entry[1])
            )
        )
        return (
            cls.at(
                found,
                f"`{file.text(found)}` drops `{receiver.name}.value`, include it after the icon to preserve Blender's enum number",
                (Edit.of(found, f"({', '.join(f'{receiver.name}.{field}' for field in _FIELDS)})"),),
            )
            for found in reachable
            if isinstance(found, TupleExpr)
            if len(found.items) in {3, 4} and isinstance(head := found.items[0], MemberExpr) and isinstance(receiver := head.expr, NameExpr)
            if all(isinstance(item, MemberExpr) and item.name == field and isinstance(item.expr, NameExpr) and item.expr.node is receiver.node for item, field in zip(found.items, _FIELDS))
            if based(receiver, "bpy.types.EnumPropertyItem")
        )
