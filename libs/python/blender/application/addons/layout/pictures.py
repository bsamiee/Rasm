"""Show drawings as pictures in a layout, painted off screen between redraws."""

from collections.abc import Callable, Generator, Hashable
from contextlib import contextmanager
from functools import cached_property, partial

import bpy
from expression import NOTHING, Ok, Option, Some
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.addons.addon import Addon
from rasm.addons.drawing.canvas import Canvas
from rasm.addons.drawing.offscreen import Offscreen
from rasm.addons.drawing.overlays import RedrawTrigger, triggered
from rasm.addons.icons import PREVIEWS
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.operators.operator import Draw
from rasm.addons.registration.declarations import Declarations
from rasm.addons.screens.areas import AreaRef, EditorArea
from rasm.addons.theme import Metrics
from rasm.datablocks.rna.structs import BpyStruct
from rasm.records.faults import Outcome

# --- [TYPES] ----------------------------------------------------------------------------


class Picture[S](msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Drawing in a layout, read and drawn as an `Overlay` is, and painted again when a trigger fires or the interface scale changes.

    Its size counts button heights. Blender centers it in a square, and leaves that empty while `read` returns no state.
    """

    key: Hashable
    read: Callable[[Addon, bpy.types.Context], Outcome[Option[S]]]
    draw: Callable[[S, Canvas], object]
    width: float
    height: float
    triggers: tuple[RedrawTrigger, ...] = ()

    @cached_property
    def _regions(self) -> Resource[tuple[set[AreaRef], Callable[[AreaRef, Hashable], None]]]:
        """Regions showing the picture, and what paints it for one of them on the next pass of the main loop."""

        def painted(addon: Addon, ref: AreaRef, sizes: Hashable, /) -> Outcome[Option[str]]:
            previews = PREVIEWS[addon]

            def paint(area: EditorArea) -> Outcome[Option[str]]:
                with area.override:
                    planes = (self.painted(addon, Canvas.of(area.area, region)) for region in (() if area.region is None else (area.region,)))
                    written = (plane.bind(lambda pixels: previews.written(self.key, sizes, pixels, notify=partial(self.redraw, addon))) for plane in planes)
                    return next(written, Ok(NOTHING)).map(lambda _: NOTHING)

            return Ok(NOTHING) if previews.read(self.key, sizes).is_some() else ref.resolve().map(paint).default_value(Ok(NOTHING))

        @contextmanager
        def made(addon: Addon) -> Generator[tuple[set[AreaRef], Callable[[AreaRef, Hashable], None]]]:
            with addon.scheduler.deferred(partial(painted, addon), captured=lambda *_: None) as paint:
                yield set(), paint

        return Resource(made=made, prerequisites=(PREVIEWS,))

    def declarations(self, addon: Addon, /) -> Declarations:
        """Acquires the previews and what paints the picture again."""

        def stale() -> Outcome[None]:
            return PREVIEWS[addon].dropped(self.key, notify=partial(self.redraw, addon)).bind(lambda _: self.redraw(addon))

        return (self._regions, *triggered(addon, self.triggers, stale))

    def drawn(self, _addon: Addon, /) -> Outcome[Draw[BpyStruct]]:
        """Returns the draw of the last painted picture."""
        return Ok(self._shown)

    def redraw(self, addon: Addon, /) -> Outcome[None]:
        """Redraws the regions showing the picture."""
        shown, _ = self._regions[addon]
        for ref in tuple(shown):
            match ref.resolve():
                case Some(EditorArea(region=bpy.types.Region() as region)):
                    region.tag_redraw()
                case _:
                    shown.discard(ref)
        return Ok(None)

    def painted(self, addon: Addon, canvas: Canvas, /) -> Outcome[Option[NDArray[numpy.float32]]]:
        """Paints the current state at the canvas's sizes and colors, Nothing while there is none."""
        width, height = (max(1, round(side * canvas.metrics.unit)) for side in (self.width, self.height))
        surface = Offscreen(width=width, height=height)
        return self.read(addon, bpy.context).bind(lambda found: found.map(lambda state: surface.drawn(canvas, partial(self.draw, state)).map(Some)).default_value(Ok(NOTHING)))

    def _shown(self, layout: bpy.types.UILayout, context: bpy.types.Context, _data: BpyStruct, addon: Addon) -> None:
        metrics, previews = Metrics.read(context), PREVIEWS[addon]
        sizes = metrics.scale, metrics.pixel_size
        region = EditorArea.current(context).to_option().bind(lambda area: area.region_ref)
        current = previews.read(self.key, sizes)
        for preview in current.default_with(lambda: previews.get(self.key)).to_list():
            layout.template_icon(icon_value=preview.icon_id, scale=max(self.width, self.height))
        shown, paint = self._regions[addon]
        for ref in region.to_list():
            shown.add(ref)
            if current.is_none() and not bpy.app.background:
                paint(ref, sizes)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Picture"]
