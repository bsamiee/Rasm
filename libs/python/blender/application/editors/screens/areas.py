"""Find editor areas in open windows, act in their context, and convert between their pixels and what they show."""

from collections.abc import Callable, Iterable, Mapping, Sequence
from contextlib import nullcontext
from functools import partial
from itertools import chain
from math import isfinite
from typing import ClassVar, final, Literal, Self, TYPE_CHECKING
from weakref import WeakValueDictionary

import bpy
from bpy_extras.view3d_utils import location_3d_to_region_2d, region_2d_to_location_3d, region_2d_to_origin_3d, region_2d_to_vector_3d
from expression import Error, NOTHING, Ok, Option, option, Some, try_downcast
from expression.collections import seq
from mathutils import Vector
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.operators import call_operator, OperatorFunction, OperatorValue
from rasm.datablocks.rna.conditions import Condition, satisfied
from rasm.datablocks.rna.structs import BpyStruct, context_member
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import written
from rasm.editors.rectangles import Rect
from rasm.editors.theme import Metrics
from rasm.records.faults import combined, Fault, Outcome, Reason, typed

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type Edge = Literal["LEFT", "RIGHT", "TOP", "BOTTOM"]


@final
class AreaRef(msgspec.Struct, frozen=True, kw_only=True, weakref=True):
    """Identity of an area, or of one region in it, that lasts through redraws, layout changes and editor switches of the session."""

    screen_uid: int
    window_address: int
    address: int
    space_address: int
    region_address: int | None = None
    _live: ClassVar[WeakValueDictionary[tuple[int, int, int, int | None], "AreaRef"]] = WeakValueDictionary()

    @classmethod
    def of(cls, window: bpy.types.Window, area: bpy.types.Area, region: bpy.types.Region | None = None, /) -> "Option[AreaRef]":
        """Returns the identity of an area its window still shows, the held one while the area keeps that editor in its history."""
        live = next((candidate for owner in open_windows() if owner == window for candidate in _window_areas(owner) if candidate == area), None)
        if live is None or (active := live.spaces.active) is None:
            return NOTHING
        address, screen = window_screen(window)
        key = address, screen, live.as_pointer(), None if region is None else region.as_pointer()
        prior = cls._live.get(key)
        if prior is not None and _contains_space(live, prior.space_address):
            return Some(prior)
        ref = cls._live[key] = cls(window_address=address, screen_uid=screen, address=key[2], space_address=active.as_pointer(), region_address=key[3])
        return Some(ref)

    def resolve(self) -> "Option[EditorArea]":
        """Returns the area with its referenced region, Nothing once either closed."""
        return next(
            (
                Some(EditorArea(window=window, area=area, region=option.of_optional(region)))
                for window in open_windows()
                if window_screen(window) == (self.window_address, self.screen_uid)
                for area in _window_areas(window)
                if area.as_pointer() == self.address and _contains_space(area, self.space_address)
                for region in ((None,) if self.region_address is None else (candidate for candidate in area.regions if candidate.as_pointer() == self.region_address))
            ),
            NOTHING,
        )


class EditorArea(msgspec.Struct, frozen=True, kw_only=True):
    """An editor in its window, and one of its regions where a call acts in that region."""

    window: bpy.types.Window
    area: bpy.types.Area
    region: Option[bpy.types.Region] = NOTHING

    @classmethod
    def current(cls, context: bpy.types.Context) -> Outcome[Self]:
        """Returns the context's window, area and region, with a fault for each of the first two it lacks."""
        return combined(context_member(context, bpy.types.Window), context_member(context, bpy.types.Area)).map(
            lambda window, area: cls(window=window, area=area, region=option.of_optional(context.region))
        )

    @property
    def ref(self) -> Option[AreaRef]:
        """Identity of the area."""
        return AreaRef.of(self.window, self.area)

    @property
    def region_ref(self) -> Option[AreaRef]:
        """Identity of the area with its region, Nothing without one."""
        return self.region.bind(partial(AreaRef.of, self.window, self.area))

    # --- [REGIONS]

    def region_of(self, kind: "rna_enums.RegionTypeItems" = "WINDOW") -> Outcome[bpy.types.Region]:
        """Returns the held region when it is of the type, else the area's first of it."""
        return (
            self.region
            .filter(lambda region: region.type == kind)
            .or_else_with(lambda: option.of_optional(next((region for region in self.area.regions if region.type == kind), None)))
            .to_result_with(partial(Fault.of, Reason.ABSENT, self.area, member=kind))
        )

    def within(self, kind: "rna_enums.RegionTypeItems" = "WINDOW") -> Outcome[Self]:
        """Returns the area with its region of a type."""
        return self.region_of(kind).map(lambda region: msgspec.structs.replace(self, region=Some(region)))

    # --- [CALLS]

    @property
    def override(self) -> bpy.types.ContextTempOverride:
        """Context override of the window, area and region."""
        return bpy.context.temp_override(window=self.window, area=self.area, region=self.region.to_optional())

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
        """Runs an operator as if invoked here, refusing a return status outside `accept`."""
        invoke = call_operator if accept is None else partial(call_operator, accept=accept)
        return invoke(operator, properties or {}, context=context, undo=undo, override=Some(self.override)).map(lambda _: None)

    def retyped(self, ui_type: str, /) -> Outcome[Option[Value | BpyStruct]]:
        """Switches the area to an editor type and returns the type it replaced."""
        with msgspec.structs.replace(self, region=NOTHING).override:
            return written(self.area, ("ui_type",), ui_type)

    def flip_region(self, side: Edge, /) -> Outcome[None]:
        """Moves the region to a side of the area along the axis it is aligned on."""
        axis = ("LEFT", "RIGHT") if side in {"LEFT", "RIGHT"} else ("TOP", "BOTTOM")

        def moved(region: bpy.types.Region) -> Outcome[None]:
            match region.alignment:
                case aligned if aligned == side:
                    return Ok(None)
                case aligned if aligned in axis:
                    return self.run(bpy.ops.screen.region_flip)
                case aligned:
                    return Error(Fault.of(Reason.OUTSIDE, self.area, aligned, member=", ".join(axis)))

        return self.region.to_result_with(partial(Fault.of, Reason.ABSENT, self.area, member="region")).bind(moved)

    def show_quad_view(self, *, shown: bool) -> Outcome[None]:
        """Splits a 3D View into its four views, or joins them."""
        match self.area.spaces.active:
            case bpy.types.SpaceView3D(region_quadviews=views):
                return Ok(None) if bool(len(views)) == shown else self.within().bind(lambda at: at.run(bpy.ops.screen.region_quadview))
            case _:
                return Error(Fault.of(Reason.ABSENT, self.area, member=bpy.types.SpaceView3D))

    # --- [COORDINATES]

    @property
    def view_scale(self) -> float:
        """View2D units per editor unit, the interface scale in a node editor and 1 elsewhere."""
        return Metrics.read().scale if self.area.type == "NODE_EDITOR" else 1.0

    def to_view(self, x: float, y: float, /) -> Option[tuple[float, float]]:
        """Maps a region pixel to editor coordinates (node positions, frames and channels, image shares), Nothing without a region."""
        scale = self.view_scale

        def viewed(region: bpy.types.Region) -> tuple[float, float]:
            across, up = region.view2d.region_to_view(x, y)
            return across / scale, up / scale

        return self.region.map(viewed)

    def from_view(self, rect: Rect, /) -> Option[Rect]:
        """Maps a rectangle in editor coordinates to region pixels, past the region's edges too."""
        scale = self.view_scale
        return self.region.bind(lambda region: view_rect(region, Rect(rect.x * scale, rect.y * scale, rect.width * scale, rect.height * scale)))

    def project(self, point: Vector, /) -> Option[Vector]:
        """Maps a world point to region pixels of a 3D View, Nothing behind a perspective view."""
        return self._view3d().bind(lambda view: option.of_optional(try_downcast(Vector, location_3d_to_region_2d(*view, point))))

    def unproject(self, point: Sequence[float], depth: Vector, /) -> Option[Vector]:
        """Maps a region pixel of a 3D View to the world point as deep into the view as another."""
        return self._view3d().map(lambda view: region_2d_to_location_3d(*view, point, depth))

    def ray(self, point: Sequence[float], /, *, clamp: float | None = None) -> Option[tuple[Vector, Vector]]:
        """Returns the world-space origin and unit direction a region pixel of a 3D View looks along."""
        return self._view3d().starmap(lambda region, view: (region_2d_to_origin_3d(region, view, point, clamp=clamp), region_2d_to_vector_3d(region, view, point)))

    def _view3d(self) -> Option[tuple[bpy.types.Region, bpy.types.RegionView3D]]:
        return self.region.bind(lambda region: option.of_optional(try_downcast(bpy.types.RegionView3D, region.data)).map(lambda view: (region, view)))

    # --- [PIXELS]

    def screenshot(self, rect: Rect | None = None, /, *, use_alpha: bool = False) -> Outcome[NDArray[numpy.uint8]]:
        """Returns what the window shows of the region, or of the area without one, as RGBA with the top row first."""
        shown: bpy.types.Region | bpy.types.Area = self.region.to_optional() or self.area
        bounds = Rect(shown.x, shown.y, shown.width, shown.height)
        x, y, width, height = (bounds if rect is None else rect.translated(bounds.x, bounds.y).intersection(bounds)).pixels
        if min(width, height) <= 0:
            return Error(Fault.of(Reason.OUTSIDE, shown, rect, member="non-empty rectangle inside it"))
        shot = bpy_call(self.window, self.window.screenshot, region=((x, y), (x + width, y + height)), use_alpha=use_alpha)
        return shot.bind(lambda held: typed(memoryview, self.window, held)).map(lambda rows: numpy.asarray(rows, dtype=numpy.uint8)[::-1].copy())


class AreaQuery(msgspec.Struct, frozen=True, kw_only=True):
    """Editors of a space class, narrowed by editor type and by a condition on what they show."""

    space: type[bpy.types.Space] = bpy.types.Space
    ui_type: str | None = None
    shows: Condition | None = None

    def matches(self, area: bpy.types.Area) -> bool:
        """Returns whether an area's active editor meets the query in the current context."""
        active = area.spaces.active
        return isinstance(active, self.space) and self.ui_type in {None, area.ui_type} and satisfied(option.of_optional(self.shows), bpy.context, Some(active))

    def areas(self, windows: Iterable[bpy.types.Window] | None = None) -> tuple[EditorArea, ...]:
        """Returns matching areas of the windows, every open one by default, largest first."""
        return tuple(sorted(self._matching(windows), key=_area_size, reverse=True))

    def largest(self, windows: Iterable[bpy.types.Window] | None = None, *, where: Callable[[EditorArea], bool] | None = None) -> Outcome[EditorArea]:
        """Returns the largest matching area that also meets `where`."""
        return option.of_optional(max(filter(where, self._matching(windows)), key=_area_size, default=None)).to_result_with(
            partial(Fault.of, Reason.ABSENT, "WindowManager.windows", member=self.ui_type or self.space.__name__)
        )

    def redraw(self, *, region: "rna_enums.RegionTypeItems | None" = None) -> None:
        """Tags every matching area, or its regions of one type, to draw again."""
        for at in self._matching(None):
            seq.iter(lambda held: held.tag_redraw())((at.area,) if region is None else (held for held in at.area.regions if held.type == region))

    def _matching(self, windows: Iterable[bpy.types.Window] | None) -> Iterable[EditorArea]:
        def matched(at: EditorArea) -> bool:
            with nullcontext() if self.shows is None else at.within().default_value(at).override:
                return self.matches(at.area)

        return filter(matched, (EditorArea(window=window, area=area) for window in (open_windows() if windows is None else windows) for area in _window_areas(window)))


# --- [OPERATIONS] -----------------------------------------------------------------------


def view_rect(region: bpy.types.Region, rect: Rect, /) -> Option[Rect]:
    """Maps a View2D rectangle to unrounded region pixels, past the region's edges too, Nothing while the view has no extent."""
    view = region.view2d
    left, bottom = view.region_to_view(0.0, 0.0)
    right, top = view.region_to_view(region.width, region.height)
    width, height = right - left, top - bottom
    if min(width, height, region.width, region.height) <= 0 or not all(map(isfinite, (left, bottom, width, height))):
        return NOTHING
    across, up = region.width / width, region.height / height
    return Some(Rect((rect.x - left) * across, (rect.y - bottom) * up, rect.width * across, rect.height * up))


def open_windows() -> tuple[bpy.types.Window, ...]:
    """Returns every open window."""
    return tuple(window for manager in context_member(bpy.context, bpy.types.WindowManager).to_option().to_list() for window in manager.windows)


def window_screen(window: bpy.types.Window) -> tuple[int, int]:
    """Returns the window address and the session UID of its screen."""
    return window.as_pointer(), window.screen.session_uid


def _window_areas(window: bpy.types.Window, /) -> Iterable[bpy.types.Area]:
    return chain(window.screen.areas, window.global_areas)


def _contains_space(area: bpy.types.Area, address: int) -> bool:
    return any(space.as_pointer() == address for space in area.spaces)


def _area_size(at: EditorArea) -> int:
    return at.area.width * at.area.height


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["AreaQuery", "AreaRef", "EditorArea", "view_rect"]
