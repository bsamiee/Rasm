"""Bind native gizmo targets to computed values."""

from collections.abc import Callable
from typing import final, Self

import bpy
from expression import Error, NOTHING, Ok, Option
import msgspec

from rasm.addons.lifecycle.identity import Identity
from rasm.datablocks.errors import BlenderReason
from rasm.editors.layout.members import Member
from rasm.records.faults import Fault, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------

type TargetValue = float | tuple[float, ...]
type TargetUpdate[S] = Callable[[Option[S]], Outcome[None]]
type Target[S] = Member | TargetHandler[S]


@final
class TargetHandler[S = bpy.types.Context](msgspec.Struct, frozen=True, kw_only=True):
    """Computed target read and written through the state captured for its gesture."""

    get: Callable[[S], TargetValue]
    set: Callable[[S, TargetValue], Outcome[None]]
    range: Option[Callable[[S], tuple[float, float]]] = NOTHING
    fallback: Option[TargetValue] = NOTHING

    @classmethod
    def vector(
        cls,
        *,
        read: Callable[[S], tuple[float, ...]],
        write: Callable[[S, tuple[float, ...]], Outcome[None]],
        fallback: Option[tuple[float, ...]] = NOTHING,
        limits: Option[Callable[[S], tuple[float, float]]] = NOTHING,
    ) -> Self:
        """Binds a Blender array target to a tuple setter."""
        return cls(
            get=read, fallback=fallback, range=limits, set=lambda state, value: write(state, value) if isinstance(value, tuple) else Error(Fault.of(Reason.OUTSIDE, value, member="array target"))
        )

    @classmethod
    def scalar(cls, *, read: Callable[[S], float], write: Callable[[S, float], Outcome[None]], fallback: Option[float] = NOTHING, limits: Option[Callable[[S], tuple[float, float]]] = NOTHING) -> Self:
        """Binds a Blender scalar target to a float setter."""
        return cls(
            get=read, fallback=fallback, range=limits, set=lambda state, value: Error(Fault.of(Reason.OUTSIDE, value, member="scalar target")) if isinstance(value, tuple) else write(state, value)
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def computed[S](handler: TargetHandler[S], key: str, identity: Identity, fallback: TargetValue, gizmo: bpy.types.Gizmo) -> TargetUpdate[S]:
    """Binds the computed native target to a gesture snapshot and refreshes its displayed value."""
    snapshot: Option[S] = NOTHING
    value = fallback
    synchronized = False

    def get() -> TargetValue:
        return value

    def set_value(changed: TargetValue) -> None:
        nonlocal value, synchronized
        value, synchronized = changed, False
        identity.telemetry.faulted(snapshot.map(lambda held: handler.set(held, changed)).default_value(Ok(None)))

    def extent() -> tuple[float, float]:
        return snapshot.map2(lambda state, limits: limits(state), handler.range).default_value((0.0, 0.0))

    def sync(held: Option[S]) -> Outcome[None]:
        nonlocal snapshot, value, synchronized
        snapshot = held
        next_value = snapshot.map(handler.get).default_value(fallback)
        if synchronized and value == next_value:
            return Ok(None)
        value = next_value
        attached = gizmo_call(gizmo, key, lambda: gizmo.target_set_handler(key, get=get, set=set_value, range=extent if handler.range.is_some() else None))
        synchronized = isinstance(attached, Ok)
        return attached

    return sync


def gizmo_call[T](owner: bpy.types.Gizmo | bpy.types.GizmoGroup, member: str, action: Callable[[], T]) -> Outcome[T]:
    """Calls a native gizmo operation and retains its failure and target member."""
    try:
        return Ok(action())
    except (RuntimeError, TypeError, ValueError) as error:
        return Error(Fault.of(BlenderReason.REFUSED, owner, error, member=member))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Target", "TargetHandler", "TargetUpdate", "TargetValue", "computed"]
