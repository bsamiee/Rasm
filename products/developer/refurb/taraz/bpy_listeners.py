"""Blender handlers, draw callbacks, and message bus subscriptions no release can reach."""

from collections.abc import Iterable
from functools import partial, partialmethod
from itertools import chain
from typing import override, Self

from mypy.nodes import CallExpr, Expression, ExpressionStmt, IndexExpr, LambdaExpr, MemberExpr, RefExpr, Var

from .rules import File, Rule
from .symbols import classed, fullname, resolved

# --- [CONSTANTS] ------------------------------------------------------------------------

_HANDLERS = "bpy.app.handlers"
_ATTACHES = frozenset(("append", "prepend"))
_RELEASES = frozenset((
    "remove",
    "discard",
    "unregister",
    "disconnect",
    "unsubscribe",
    "removeHandler",
    "remove_listener",
    "remove_handler",
    "remove_callback",
    "remove_done_callback",
    "draw_handler_remove",
))
_FRESH = frozenset(map(fullname, (partial, partialmethod)))
_EXTENDED = tuple(f"bpy.types.{name}" for name in ("Header", "Menu", "Panel"))

# --- [OPERATIONS] -----------------------------------------------------------------------


def _fresh(argument: Expression, /) -> bool:
    """Whether an argument builds a callable no other expression holds: a lambda or a `partial`."""
    return isinstance(argument, LambdaExpr) or (isinstance(argument, CallExpr) and resolved(argument.callee) in _FRESH)


def _made(argument: Expression, /) -> bool:
    """Whether an argument builds its callable at the call, a `persistent` mark aside, which returns the function it marks."""
    return isinstance(argument, LambdaExpr) or (isinstance(argument, CallExpr) and resolved(argument.callee) != f"{_HANDLERS}.persistent")


# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorUnreleasedListener(Rule):
    """Handler, draw callback, or subscription Blender holds past unregistration, as no name the module releases holds it.

    Bad:

    ```
    bpy.app.handlers.load_post.append(lambda _: reset())
    bpy.types.SpaceView3D.draw_handler_add(drawn, (), "WINDOW", "POST_PIXEL")
    ```

    Good:

    ```
    bpy.app.handlers.load_post.append(reset)
    handle = bpy.types.SpaceView3D.draw_handler_add(drawn, (), "WINDOW", "POST_PIXEL")
    ```
    """

    code = 131
    categories = ("bpy",)

    @override
    @classmethod
    def found(cls, file: File, /) -> Iterable[Self]:
        """Reports attaches of a fresh callable or to a registry the module never releases from, releases of a fresh callable, discarded draw handles, and subscriptions owned by a fresh value."""

        def registry(receiver: Expression) -> bool:
            """Whether a receiver is an application handler list or an interface class Blender draws extensions of."""
            match receiver:
                case RefExpr(node=Var(fullname=name)):
                    return name.rpartition(".")[0] == _HANDLERS
                case RefExpr():
                    return (info := classed(receiver)) is not None and any(map(info.has_base, _EXTENDED))
                case _:
                    return False

        calls = tuple((call, call.callee) for call in file.nodes(CallExpr) if isinstance(call.callee, MemberExpr))
        released = frozenset(resolved(found.expr) for found in file.nodes(MemberExpr) if found.name == "remove")
        statements = frozenset(found.expr for found in file.nodes(ExpressionStmt))
        return chain(
            (
                cls.at(call, f"`{file.line(call)}` attaches a callable the module cannot release, bind it to a module function and remove that function at unregistration")
                for call, callee in calls
                if callee.name in _ATTACHES and registry(callee.expr) and (any(map(_made, call.args[:1])) or resolved(callee.expr) not in released)
            ),
            (
                cls.at(call, f"`{file.line(call)}` releases a callable built at the call, which matches no attached callable, release the function the attach passed")
                for call, callee in calls
                if callee.name in _RELEASES and any(map(_fresh, call.args[:1]))
            ),
            (
                cls.at(call, f"`{file.line(call)}` discards the draw handle, bind it and pass it to `draw_handler_remove` at unregistration")
                for call, callee in calls
                if callee.name == "draw_handler_add" and call in statements and (info := classed(callee.expr)) is not None and info.has_base("bpy.types.Space")
            ),
            (
                cls.at(call, f"`{file.line(call)}` subscribes under an owner no name holds, bind the owner and pass it to `bpy.msgbus.clear_by_owner` at unregistration")
                for _, call in file.calls(("bpy.msgbus.subscribe_rna",))
                for name, argument in zip(call.arg_names, call.args, strict=True)
                if name == "owner" and not isinstance(argument, RefExpr | IndexExpr)
            ),
        )
