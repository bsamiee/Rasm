"""Locate live screen areas by window, space, and region."""

from collections.abc import Callable, Iterable, Mapping
from contextlib import nullcontext
from functools import partial
from itertools import chain
from typing import ClassVar, final, Literal, Self, TYPE_CHECKING
from weakref import WeakValueDictionary

import bpy
from expression import NOTHING, Ok, Option, option, Some
import msgspec

from rasm.datablocks.operators import call_operator, OperatorFunction, OperatorValue
from rasm.datablocks.rna.conditions import Condition, satisfied
from rasm.datablocks.rna.structs import BpyStruct, context_member
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import written
from rasm.records.faults import combined, Fault, Outcome, Reason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type Edge = Literal["LEFT", "RIGHT", "TOP", "BOTTOM"]


@final
class AreaRef(msgspec.Struct, frozen=True, kw_only=True, weakref=True):
    """Session-local identity of an area and a space retained by its editor history."""

    screen_uid: int
    window_address: int
    address: int
    space_address: int
    _live: ClassVar[WeakValueDictionary[tuple[int, int, int], "AreaRef"]] = WeakValueDictionary()

    @classmethod
    def of(cls, window: bpy.types.Window, area: bpy.types.Area, /) -> "Option[AreaRef]":
        """Captures identity from the owning window's live area collection."""
        live = next((candidate for owner in windows() if owner == window for candidate in _window_areas(owner) if candidate == area), None)
        if live is None or (active := live.spaces.active) is None:
            return NOTHING
        address, screen = window_screen(window)
        key = (address, screen, live.as_pointer())
        prior = cls._live.get(key)
        if prior is not None and _contains_space(live, prior.space_address):
            return Some(prior)
        ref = cls(window_address=address, screen_uid=screen, address=key[2], space_address=active.as_pointer())
        cls._live[key] = ref
        return Some(ref)


class Located(msgspec.Struct, frozen=True, kw_only=True):
    """Window, area, and optional region of one host call, the members `Context.temp_override` takes."""

    window: bpy.types.Window
    area: bpy.types.Area
    region: Option[bpy.types.Region] = NOTHING

    @classmethod
    def current(cls, context: bpy.types.Context) -> Outcome[Self]:
        """Returns context window, area, and region, accumulating absences of the first two."""
        return combined(context_member(context, bpy.types.Window), context_member(context, bpy.types.Area)).map(
            lambda window, area: cls(window=window, area=area, region=option.of_optional(context.region))
        )

    @classmethod
    def resolve(cls, ref: AreaRef, *, ui_type: Option[str] = NOTHING, region_address: int | None = None) -> Option[Self]:
        """Resolves a live area and, when supplied, the exact region in that area."""
        return next(
            (
                Some(cls(window=window, area=area, region=option.of_optional(region)))
                for window in windows()
                if window_screen(window) == (ref.window_address, ref.screen_uid)
                for area in _window_areas(window)
                if area.as_pointer() == ref.address and area.ui_type == ui_type.default_value(area.ui_type) and _contains_space(area, ref.space_address)
                for region in ((None,) if region_address is None else (candidate for candidate in area.regions if candidate.as_pointer() == region_address))
            ),
            NOTHING,
        )

    @property
    def ref(self) -> Option[AreaRef]:
        """Session-local reference for this live area."""
        return AreaRef.of(self.window, self.area)

    def within(self, kind: "rna_enums.RegionTypeItems" = "WINDOW") -> Outcome[Self]:
        """Keeps the located region of the requested type or finds the first one."""
        return self.region_of(kind).map(lambda region: msgspec.structs.replace(self, region=Some(region)))

    def region_of(self, kind: "rna_enums.RegionTypeItems" = "WINDOW") -> Outcome[bpy.types.Region]:
        """Returns the located region of the requested type or the area's first match."""
        return self.region.filter(lambda region: region.type == kind).map(Ok).default_with(lambda: region_in(self.area, kind))

    @property
    def override(self) -> bpy.types.ContextTempOverride:
        """Context override of window, area, and region when located."""
        return self.override_region(self.region.to_optional())

    def override_region(self, region: bpy.types.Region | None, /) -> bpy.types.ContextTempOverride:
        """Overrides this window and area with the supplied region, or clears the region."""
        return bpy.context.temp_override(window=self.window, area=self.area, region=region)

    def run(
        self,
        operator: OperatorFunction | str,
        properties: Mapping[str, OperatorValue | set[str] | Option[OperatorValue]] | None = None,
        /,
        *,
        context: "rna_enums.OperatorContextItems" = "EXEC_DEFAULT",
        undo: bool = False,
        accept: frozenset["rna_enums.OperatorReturnItems"] | None = None,
    ) -> Outcome[None]:
        """Runs an operator in the located context with the requested native status policy."""
        invoke = call_operator if accept is None else partial(call_operator, accept=accept)
        return invoke(operator, properties or {}, context=context, undo=undo, override=Some(self.override)).map(lambda _: None)


class AreaQuery(msgspec.Struct, frozen=True, kw_only=True):
    """Active space class, `ui_type`, and active space condition."""

    space: type[bpy.types.Space]
    ui_type: Option[str] = NOTHING
    shows: Option[Condition] = NOTHING

    def matches(self, area: bpy.types.Area) -> bool:
        """Returns whether the area's active space is of the class, its `ui_type` matches, and the condition holds over that space."""
        active = area.spaces.active
        return isinstance(active, self.space) and all(area.ui_type == kind for kind in self.ui_type.to_list()) and satisfied(self.shows, bpy.context, Some(active))

    def located(self, windows: Iterable[bpy.types.Window]) -> tuple[Located, ...]:
        """Returns matching areas, largest first, each matched under its own override."""
        return tuple(sorted(self._matching(windows), key=_area_size, reverse=True))

    def first(self, windows: Iterable[bpy.types.Window], *, where: Callable[[Located], bool] | None = None) -> Outcome[Located]:
        """Returns the largest area meeting an optional window and editor predicate."""
        return option.of_optional(max(filter(where, self._matching(windows)), key=_area_size, default=None)).to_result_with(
            partial(Fault.of, Reason.ABSENT, "WindowManager.windows", member=self.ui_type.default_value(self.space.__name__))
        )

    def _matching(self, windows: Iterable[bpy.types.Window]) -> Iterable[Located]:
        def matched(at: Located) -> bool:
            with at.within().default_value(at).override if self.shows.is_some() else nullcontext():
                return self.matches(at.area)

        return filter(matched, _locations(windows))


# --- [OPERATIONS] -----------------------------------------------------------------------


def windows() -> Iterable[bpy.types.Window]:
    """Iterates all native windows across active window managers."""
    return (window for manager in bpy.data.window_managers for window in manager.windows)


def window_screen(window: bpy.types.Window) -> tuple[int, int]:
    """Returns the window address and active screen session UID."""
    return window.as_pointer(), window.screen.session_uid


def areas(windows: Iterable[bpy.types.Window]) -> tuple[Located, ...]:
    """Returns every screen and global area of the windows."""
    return tuple(_locations(windows))


def _locations(windows: Iterable[bpy.types.Window]) -> Iterable[Located]:
    return (Located(window=window, area=area) for window in windows for area in _window_areas(window))


def _window_areas(window: bpy.types.Window, /) -> Iterable[bpy.types.Area]:
    return chain(window.screen.areas, window.global_areas)


def _contains_space(area: bpy.types.Area, address: int) -> bool:
    return any(space.as_pointer() == address for space in area.spaces)


def _area_size(at: Located) -> int:
    return at.area.width * at.area.height


def region_in(area: bpy.types.Area, kind: "rna_enums.RegionTypeItems" = "WINDOW") -> Outcome[bpy.types.Region]:
    """Returns the area's first region of a type."""
    return option.of_optional(next((region for region in area.regions if region.type == kind), None)).to_result_with(partial(Fault.of, Reason.ABSENT, area, member=kind))


def reached[T](ref: Option[AreaRef], revert: Callable[[Located], Outcome[T]]) -> Outcome[None]:
    """Reverts an area while it is live."""
    return ref.bind(Located.resolve).map(lambda at: revert(at).map(lambda _: None)).default_value(Ok(None))


def retyped(kind: str, at: Located) -> Outcome[Option[Value | BpyStruct]]:
    """Switches the area to the requested native editor type under its override."""
    with at.override_region(None):
        return written(at.area, ("ui_type",), kind)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["AreaQuery", "AreaRef", "Edge", "Located", "areas", "reached", "region_in", "retyped", "windows"]
