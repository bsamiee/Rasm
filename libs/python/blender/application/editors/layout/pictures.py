"""Render cached offscreen pictures for native UI layouts."""

from collections.abc import Callable, Generator, Hashable
from contextlib import contextmanager
from dataclasses import dataclass, field
from functools import cached_property, partial
from typing import Self

import bpy
from expression import NOTHING, Ok, Option, Some
from expression.collections import seq
import numpy
from numpy.typing import NDArray
from rasm.editors.drawing.handlers import Refresh, refreshing
from rasm.editors.drawing.programs import PROGRAMS
from rasm.editors.resources.previews import PREVIEWS
from rasm.editors.resources.theme import Metrics

from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.acquisitions import Tier
from rasm.addons.registration.declarations import Acquisitions
from rasm.datablocks.rna.structs import BpyStruct
from rasm.editors.drawing.canvas import Canvas
from rasm.editors.drawing.offscreen import Offscreen
from rasm.editors.layout.rows import ConditionalRow, RowDraw
from rasm.editors.screens.areas import AreaRef, Located
from rasm.records.faults import Outcome

# --- [TYPES] ----------------------------------------------------------------------------


@dataclass(frozen=True, slots=True, kw_only=True)
class PictureRenderStep[S]:
    """Deduplicated off-draw work step rendering a `Picture` into `PREVIEWS` and tagging only its owning region."""

    slot: Hashable
    key: Hashable
    ref: AreaRef
    region_address: int
    picture: "Picture[S]" = field(compare=False)
    identity: Identity = field(compare=False)

    def advanced(self) -> Outcome[Option[Self]]:
        """Renders off-draw when `PREVIEWS` still misses `(slot, key)`, tagging only the owning region on completion."""
        previews = PREVIEWS[self.identity]
        if previews.read(self.slot, self.key).is_some():
            return Ok(NOTHING)

        def render_in(located: Located) -> Outcome[Option[Self]]:
            with located.override:
                return located.region.map(
                    lambda region: (
                        self.picture
                        .rendered(Canvas.of(located.area, region))
                        .bind(lambda plane: previews.written(self.slot, self.key, plane, notify=Some(self.picture.tag_owners)))
                        .map(lambda _: NOTHING)
                    )
                ).default_value(Ok(NOTHING))

        return Located.resolve(self.ref, region_address=self.region_address).map(render_in).default_value(Ok(NOTHING))


class Picture[S](ConditionalRow, frozen=True, kw_only=True, dict=True):
    """Part rendered strictly off-draw via `Scheduler` into `PREVIEWS`; `Panel.draw()` only reads cached `icon_id` and tags only the owning region."""

    slot: Hashable
    read: Callable[[Metrics], Outcome[Option[S]]]
    paint: Callable[[S, Canvas], None]
    size: Callable[[Metrics], tuple[int, int]]
    scale: float
    refreshes: tuple[Refresh, ...] = ()

    @cached_property
    def _owners(self) -> set[tuple[AreaRef, int]]:
        """Areas and region addresses displaying the picture."""
        return set()

    def tag_owners(self) -> Outcome[None]:
        """Tags only regions that previously displayed this picture via `Region.tag_redraw()`."""

        def tag_one(entry: tuple[AreaRef, int]) -> None:
            ref, address = entry
            match Located.resolve(ref, region_address=address).bind(lambda live: live.region):
                case Some(region):
                    region.tag_redraw()
                case _:
                    self._owners.discard(entry)

        seq.iter(tag_one)(tuple(self._owners))
        return Ok(None)

    def acquisitions(self, identity: Identity, /) -> Acquisitions:
        """Owns preview collection, draw programs, owner-tracking scope, and refresh sources."""

        def refreshed() -> Outcome[None]:
            return PREVIEWS[identity].dropped(self.slot, notify=Some(self.tag_owners)).bind(lambda _: self.tag_owners())

        @contextmanager
        def owners_scope() -> Generator[Outcome[None]]:
            try:
                yield Ok(None)
            finally:
                self._owners.clear()

        return (PREVIEWS, PROGRAMS, (Tier.RESOURCES, owners_scope()), *refreshing(identity, self.refreshes, refreshed))

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Returns the draw reading cached `icon_id` from `PREVIEWS` and scheduling missing previews off-draw."""
        return Ok(partial(self.shown, identity))

    def rendered(self, canvas: Canvas) -> Outcome[Option[NDArray[numpy.float32]]]:
        """Renders the part's current state off-draw at its size in the canvas's metrics and theme, Nothing while the part holds no state."""
        width, height = self.size(canvas.metrics)
        return self.read(canvas.metrics).bind(
            lambda found: found.map(lambda state: Offscreen(width=width, height=height).drawn(canvas, partial(self.paint, state)).map(Some)).default_value(Ok(NOTHING))
        )

    def shown(self, identity: Identity, layout: bpy.types.UILayout, _holder: BpyStruct, context: bpy.types.Context) -> None:
        """Reads cached `icon_id` from `PREVIEWS` (zero `Offscreen` draws or GPU allocations in `draw()`) and enqueues missing previews on `Scheduler`."""
        metrics = Metrics.read(context)
        previews = PREVIEWS[identity]
        key = (metrics.scale, metrics.pixel_size)
        window, area, region = context.window, context.area, context.region
        owner = AreaRef.of(window, area).map(lambda ref: (ref, region.as_pointer())) if window is not None and area is not None and region is not None else NOTHING
        seq.iter(self._owners.add)(owner.to_list())
        cached = previews.read(self.slot, key)
        seq.iter(lambda preview: layout.template_icon(icon_value=preview.icon_id, scale=self.scale))(cached.default_with(lambda: previews.get(self.slot)).to_list())
        if cached.is_none() and not bpy.app.background and isinstance(owner, Some):
            ref, address = owner.value
            identity.telemetry.faulted(identity.scheduler.waiting(PictureRenderStep(slot=self.slot, key=key, ref=ref, region_address=address, picture=self, identity=identity)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Picture"]
