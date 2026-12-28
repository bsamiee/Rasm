"""Show drawings as pictures in a layout, painted off screen between redraws."""

from collections.abc import Callable, Generator, Hashable
from contextlib import contextmanager
from dataclasses import dataclass, field
from functools import cached_property, partial
from typing import Self

import bpy
from expression import NOTHING, Ok, Option, Some
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.addons.addon import Addon
from rasm.addons.operators.operator import Draw
from rasm.addons.registration.declarations import Declarations
from rasm.datablocks.rna.structs import BpyStruct
from rasm.editors.drawing.canvas import Canvas, GPU_OBJECTS
from rasm.editors.drawing.offscreen import Offscreen
from rasm.editors.drawing.overlays import RedrawTrigger, triggered
from rasm.editors.previews import PREVIEWS
from rasm.editors.screens.areas import AreaRef, EditorArea
from rasm.editors.theme import Metrics
from rasm.records.faults import Outcome

# --- [TYPES] ----------------------------------------------------------------------------


@dataclass(frozen=True, slots=True, kw_only=True)
class _Painting[S]:
    """Scheduled paint of one picture for the region that asked first."""

    slot: Hashable
    key: Hashable
    region: AreaRef
    picture: "Picture[S]" = field(compare=False)
    addon: Addon = field(compare=False)

    def advanced(self) -> Outcome[Option[Self]]:
        previews = PREVIEWS[self.addon]

        def painted(area: EditorArea) -> Outcome[Option[Self]]:
            with area.override:
                planes = (self.picture.painted(self.addon, Canvas.of(area.area, region)) for region in area.region.to_list())
                written = (plane.bind(lambda pixels: previews.written(self.slot, self.key, pixels, notify=self.picture.redraw)) for plane in planes)
                return next(written, Ok(NOTHING)).map(lambda _: NOTHING)

        return Ok(NOTHING) if previews.read(self.slot, self.key).is_some() else self.region.resolve().map(painted).default_value(Ok(NOTHING))


class Picture[S](msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Drawing of a state shown as a picture, painted again when a trigger fires or the interface scale changes.

    `size` gives its pixels and `scale` its height in the layout, in units of a button. It leaves an empty space while `read` returns no state.
    """

    slot: Hashable
    read: Callable[[Addon, Metrics], Outcome[Option[S]]]
    paint: Callable[[S, Canvas], None]
    size: Callable[[Metrics], tuple[int, int]]
    scale: float
    triggers: tuple[RedrawTrigger, ...] = ()

    @cached_property
    def _shown_in(self) -> set[AreaRef]:
        return set()

    def redraw(self) -> Outcome[None]:
        """Redraws the regions showing the picture."""
        for ref in tuple(self._shown_in):
            match ref.resolve().bind(lambda area: area.region):
                case Some(region):
                    region.tag_redraw()
                case _:
                    self._shown_in.discard(ref)
        return Ok(None)

    def painted(self, addon: Addon, canvas: Canvas, /) -> Outcome[Option[NDArray[numpy.float32]]]:
        """Paints the current state at the canvas's sizes and colors, Nothing while there is none."""
        width, height = self.size(canvas.metrics)
        surface = Offscreen(width=width, height=height)
        return self.read(addon, canvas.metrics).bind(lambda found: found.map(lambda state: surface.drawn(canvas, partial(self.paint, state)).map(Some)).default_value(Ok(NOTHING)))

    def declarations(self, addon: Addon, /) -> Declarations:
        """Acquires the previews, the shaders and what paints the picture again."""

        def stale() -> Outcome[None]:
            return PREVIEWS[addon].dropped(self.slot, notify=self.redraw).bind(lambda _: self.redraw())

        @contextmanager
        def tracked() -> Generator[Outcome[None]]:
            try:
                yield Ok(None)
            finally:
                self._shown_in.clear()

        return (PREVIEWS, GPU_OBJECTS, tracked(), *triggered(addon, self.triggers, stale))

    def drawn(self, _addon: Addon, /) -> Outcome[Draw[BpyStruct]]:
        """Returns the draw of the last painted picture."""
        return Ok(self._shown)

    def _shown(self, layout: bpy.types.UILayout, context: bpy.types.Context, _data: BpyStruct, addon: Addon) -> None:
        metrics, previews = Metrics.read(context), PREVIEWS[addon]
        key = metrics.scale, metrics.pixel_size
        region = EditorArea.current(context).to_option().bind(lambda area: area.region_ref)
        current = previews.read(self.slot, key)
        for preview in current.default_with(lambda: previews.get(self.slot)).to_list():
            layout.template_icon(icon_value=preview.icon_id, scale=self.scale)
        for ref in region.to_list():
            self._shown_in.add(ref)
            if current.is_none() and not bpy.app.background:
                addon.log.faults(addon.scheduler.run(_Painting(slot=self.slot, key=key, region=ref, picture=self, addon=addon), later=True))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Picture"]
