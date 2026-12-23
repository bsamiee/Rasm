"""Blender listener identities and draw handles that their release calls cannot reach."""

from collections.abc import Iterable
from contextlib import AsyncExitStack, ExitStack
from functools import partial, partialmethod
from itertools import groupby
from typing import override, Self

from mypy.nodes import CallExpr, DictExpr, DictionaryComprehension, Expression, ExpressionStmt, LambdaExpr, ListComprehension, ListExpr, MemberExpr, SetComprehension, SetExpr

from refurb_taraz.modules import Module
from refurb_taraz.rules import Rule
from refurb_taraz.symbols import based, fullname, resolved
from refurb_taraz.traversal import same

# --- [VALUES] ---------------------------------------------------------------------------

_CALLABLE_FACTORIES = frozenset(map(fullname, (partial, partialmethod)))
_OWNER_FACTORIES = _CALLABLE_FACTORIES | frozenset(map(fullname, (object, dict, list, set, bytearray)))

# --- [OPERATIONS] -----------------------------------------------------------------------


def _registry(receiver: Expression, /) -> str:
    """Resolve an application handler list or a class that accepts a draw extension."""
    name = resolved(receiver)
    return name if name.rpartition(".")[0] == "bpy.app.handlers" or based(receiver, *(f"bpy.types.{kind}" for kind in ("Header", "Menu", "Panel", "UIList"))) else ""


def _fresh_callable(value: Expression, /) -> bool:
    return isinstance(value, LambdaExpr) or (isinstance(value, CallExpr) and resolved(value.callee) in _CALLABLE_FACTORIES)


def _fresh_owner(value: Expression, /) -> bool:
    return isinstance(value, LambdaExpr | DictExpr | DictionaryComprehension | ListExpr | ListComprehension | SetExpr | SetComprehension) or (
        isinstance(value, CallExpr) and resolved(value.callee) in _OWNER_FACTORIES
    )


# --- [ENTRY_POINTS] ---------------------------------------------------------------------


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
        released = {
            registry: tuple(callback for _, callback in entries) for registry, entries in groupby(sorted(filter(None, map(release, calls)), key=lambda entry: entry[0]), key=lambda entry: entry[0])
        }
        return (
            *(
                cls.at(call, f"`{file.line(call)}` attaches a callable the module cannot release by identity, pass the same callable to the registry's `remove`")
                for call in calls
                if isinstance(call.callee, MemberExpr) and call.callee.name in {"append", "prepend"}
                if (registry := _registry(call.callee.expr))
                for callback in call.args[:1]
                for fresh in (_fresh_callable(callback),)
                if (fresh or "unregister" in file.tree.names or registry in released) and not any(removed is None or (not fresh and same(callback, removed)) for removed in released.get(registry, ()))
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
