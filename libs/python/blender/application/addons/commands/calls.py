"""Extension command arguments, binding, and callable metadata."""

from collections.abc import Callable
from functools import partial
import inspect
from pathlib import Path
from types import FunctionType, MethodType

import bpy
import msgspec

from rasm.addons.commands.results import Answer
from rasm.addons.lifecycle.identity import Identity
from rasm.records.faults import Outcome

# --- [TYPES] ----------------------------------------------------------------------------


class Call[T: bpy.types.PropertyGroup](msgspec.Struct, frozen=True, kw_only=True):
    """Body invocation with context, operator properties, chosen paths, and `Operator.options` runtime flags."""

    identity: Identity
    context: bpy.types.Context
    properties: T
    paths: tuple[Path, ...] = ()
    options: bpy.types.OperatorOptions | None = None


class BoundBody[S, T: bpy.types.PropertyGroup](msgspec.Struct, frozen=True):
    """Body running a step over what the call's identity binds, keyed and described by the step it wraps."""

    binding: Callable[[Identity], Outcome[S]]
    step: Callable[[S, Call[T]], Outcome[Answer]]

    def __call__(self, call: Call[T], /) -> Outcome[Answer]:
        """Resolve the caller's binding before running the command."""
        return self.binding(call.identity).bind(lambda bound: self.step(bound, call))


# --- [OPERATIONS] -----------------------------------------------------------------------


def documented[**P, R](run: Callable[P, R], /) -> tuple[str, str]:
    """Returns callable metadata through wrappers, partials, and bound bodies."""
    unwrapped: object = inspect.unwrap(run)
    match unwrapped:
        case partial(func=func) | BoundBody(step=func):
            return documented(func)
        case FunctionType() | MethodType() as found:
            return found.__name__, inspect.getdoc(found) or ""
        case _:
            return type(unwrapped).__name__, inspect.getdoc(unwrapped) or ""


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["BoundBody", "Call"]
