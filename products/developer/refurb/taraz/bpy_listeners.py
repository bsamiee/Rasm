"""Blender listener identities and draw handles that their release calls cannot reach."""

from collections.abc import Iterable
from contextlib import AsyncExitStack, ExitStack
from functools import partial, partialmethod
from typing import override, Self

from mypy.nodes import CallExpr, DictExpr, DictionaryComprehension, Expression, ExpressionStmt, LambdaExpr, ListComprehension, ListExpr, MemberExpr, SetComprehension, SetExpr

from .modules import Module
from .rules import Rule
from .symbols import based, classed, fullname, resolved
from .traversal import same

# --- [OPERATIONS] -----------------------------------------------------------------------


def _registry(receiver: Expression, /) -> str:
    """Resolve an application handler list or a class that accepts a draw extension."""
    name = resolved(receiver)
    match name.rpartition(".")[0], classed(receiver):
        case "bpy.app.handlers", _:
            return name
        case _, info if info is not None and any(info.has_base(f"bpy.types.{kind}") for kind in ("Header", "Menu", "Panel", "UIList")):
            return name
        case _:
            return ""


def _fresh_callable(value: Expression, /) -> bool:
    match value:
        case LambdaExpr():
            return True
        case CallExpr(callee=callee):
            return resolved(callee) in {fullname(partial), fullname(partialmethod)}
        case _:
            return False


def _fresh_owner(value: Expression, /) -> bool:
    match value:
        case DictExpr() | DictionaryComprehension() | ListExpr() | ListComprehension() | SetExpr() | SetComprehension():
            return True
        case CallExpr(callee=callee):
            return resolved(callee) in map(fullname, (object, dict, list, set, bytearray)) or _fresh_callable(value)
        case _:
            return _fresh_callable(value)


# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorUnreleasedListener(Rule):
    """An application handler or draw extension without a matching release, a discarded draw handle, or a subscription using a fresh owner.

    Use the same callback with `remove`, the returned draw handle with `draw_handler_remove`, and the subscription owner with `clear_by_owner`.
    """

    code = 131
    categories = ("bpy",)

    @override
    @classmethod
    def found(cls, file: Module, /) -> Iterable[Self]:
        def release(call: CallExpr) -> tuple[str, Expression | None] | None:
            match call:
                case CallExpr(callee=MemberExpr(name="remove", expr=receiver), args=[callback]) if name := _registry(receiver):
                    return name, callback
                case CallExpr(callee=MemberExpr(name="clear", expr=receiver), args=[]) if name := _registry(receiver):
                    return name, None
                case CallExpr(callee=MemberExpr(name="callback", expr=stack), args=[MemberExpr(name="remove", expr=receiver), callback]) if based(
                    stack, fullname(ExitStack), fullname(AsyncExitStack)
                ) and (name := _registry(receiver)):
                    return name, callback
                case _:
                    return None

        calls = file.nodes(CallExpr)
        released = tuple(entry for entry in map(release, calls) if entry is not None)
        return (
            *(
                cls.at(call, f"`{file.line(call)}` attaches a callable the module cannot release by identity, pass the same callable to the registry's `remove`")
                for call in calls
                if isinstance(call.callee, MemberExpr) and call.callee.name in {"append", "prepend"}
                if (registry := _registry(call.callee.expr))
                for callback in call.args[:1]
                if (_fresh_callable(callback) or "unregister" in file.tree.names or any(owner == registry for owner, _ in released))
                and not any(owner == registry and (removed is None or (not _fresh_callable(callback) and same(callback, removed))) for owner, removed in released)
            ),
            *(
                cls.at(call, f"`{file.line(call)}` releases a callable built at the call, pass the callable used during attachment")
                for call in calls
                if isinstance(call.callee, MemberExpr) and call.callee.name == "remove" and _registry(call.callee.expr) and any(map(_fresh_callable, call.args[:1]))
            ),
            *(
                cls.at(call, f"`{file.line(call)}` discards the draw handle, pass it to `draw_handler_remove` at unregistration")
                for statement in file.nodes(ExpressionStmt)
                if isinstance(call := statement.expr, CallExpr) and isinstance(call.callee, MemberExpr)
                if call.callee.name == "draw_handler_add" and based(call.callee.expr, "bpy.types.Space")
            ),
            *(
                cls.at(call, f"`{file.line(call)}` subscribes under a fresh owner, retain it for `bpy.msgbus.clear_by_owner`")
                for _, call in file.calls(("bpy.msgbus.subscribe_rna",))
                for name, owner in zip(call.arg_names, call.args, strict=True)
                if name == "owner" and _fresh_owner(owner)
            ),
        )
