"""Schedules and displays cached scopes for selected native image sources."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, nullcontext
from enum import auto, Enum
from functools import cached_property, partial
from itertools import chain

import bpy
from expression import NOTHING, Ok, Option, snd, Some
from expression.collections import seq
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
from rasm.image_data.color.views import viewed

from rasm.addons.lifecycle.callbacks import Subscription
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions
from rasm.addons.registration.resources import Resource
from rasm.datablocks.rna.conditions import Condition
from rasm.editors.drawing.overlays import Overlay, RedrawSignal
from rasm.editors.drawing.plots import Plot
from rasm.editors.image_editor.viewers import image_editors, RENDER_SHOWN
from rasm.editors.screens.areas import AreaQuery, AreaRef, EditorArea
from rasm.editors.theme import Metrics
from rasm.records.faults import accumulated, Outcome
from rasm.render_sessions.capture.results import active_render_slot
from rasm.render_sessions.previews.cache import PreviewCache
from rasm.render_sessions.previews.pending import PreviewJob
from rasm.render_sessions.previews.revisions import PreviewState, REVISIONS
from rasm.render_sessions.previews.scheduling import PreviewFeed, PreviewQueue
from rasm.render_sessions.scopes.charts import chromaticity_scope, stop_histogram_scope, vectorscope_scope
from rasm.render_sessions.scopes.jobs import scheduled, visible_editors

# --- [TYPES] ----------------------------------------------------------------------------

type ScopeSample = tuple[NDArray[numpy.float32], Option[NDArray[numpy.float32]], str]


class ScopeKind(Enum):
    """Cached off-draw scope family."""

    STOP_HISTOGRAM = auto()
    VECTORSCOPE = auto()
    CHROMATICITY = auto()


class ScopeRequest(msgspec.Struct, frozen=True, kw_only=True):
    """Off-draw scope request keyed on L1 scene `PreviewState` and display width."""

    fingerprint: PreviewState
    view: tuple[int, str | None, str, str, int | None]
    width: int


class ScopeOverlay(msgspec.Struct, frozen=True, kw_only=True, dict=True, eq=False):
    """Displays a cached scope for the currently selected native image source."""

    kind: ScopeKind
    source: Callable[[Identity, bpy.types.Scene], Outcome[Option[ScopeSample]]]
    enabled: Callable[[Identity, bpy.types.Screen], Outcome[bool]] = lambda _identity, _screen: Ok(True)
    shown: Condition = msgspec.field(default_factory=lambda: RENDER_SHOWN)
    units: int = 10
    anchor: float = 0.0

    @cached_property
    def _charts(self) -> Resource[PreviewCache[AreaRef, ScopeRequest, Plot]]:
        """Holds published charts for the visible editors of this scope."""
        return Resource(made=lambda _identity: nullcontext(PreviewCache()))

    def chart(self, identity: Identity, metrics: Metrics) -> Outcome[Option[Plot]]:
        """Reads the chart for the slot and source selected in the drawing editor."""
        context = bpy.context
        match context.window, context.area, context.scene, context.space_data:
            case bpy.types.Window() as window, bpy.types.Area() as area, bpy.types.Scene() as scene, bpy.types.SpaceImageEditor() as editor:
                effective, _, view = displayed(scene, editor)
                revision, width = REVISIONS[identity].revision(effective), self.units * metrics.unit
                return self.enabled(identity, window.screen).map(
                    lambda on: (
                        AreaRef
                        .of(window, area)
                        .filter(lambda _: on)
                        .bind(self._charts[identity].shown)
                        .filter(lambda row: (row[0].fingerprint.revision, row[0].width, row[0].view) == (revision, width, view))
                        .map(snd)
                    )
                )
            case _:
                return Ok(NOTHING)

    def fed(self, signal: RedrawSignal, editors: AreaQuery, identity: Identity, context: bpy.types.Context) -> Outcome[tuple[PreviewJob, ...]]:
        """Queues missing charts for each visible editor and exact native source."""
        latest, metrics = self._charts[identity], Metrics.read()
        width = self.units * metrics.unit

        def queued(ref: AreaRef, scene: bpy.types.Scene, editor: bpy.types.SpaceImageEditor) -> Outcome[tuple[PreviewJob, ...]]:
            effective, slot, view = displayed(scene, editor)
            request = ScopeRequest(fingerprint=REVISIONS[identity].fingerprint(effective, slot=slot), view=view, width=width)
            return scheduled(latest, signal, ref, request, partial(self._evaluated, signal, identity, ref, metrics, request))

        def prepared(visible: tuple[EditorArea, ...]) -> Outcome[tuple[PreviewJob, ...]]:
            wanted = {ref: (at.window.scene, space) for at in visible for space in (at.area.spaces.active,) if isinstance(space, bpy.types.SpaceImageEditor) for ref in at.ref.to_list()}
            seq.iter(latest.held.__delitem__)(latest.held.keys() - wanted.keys())
            return accumulated(queued(ref, *source) for ref, source in wanted.items()).map(lambda batches: tuple(chain.from_iterable(batches)))

        return visible_editors(context, editors, partial(self.enabled, identity)).bind(prepared)

    def _evaluated(self, signal: RedrawSignal, identity: Identity, ref: AreaRef, metrics: Metrics, request: ScopeRequest, token: object) -> Outcome[None]:
        """Samples inside the editor that requested the chart."""

        def built(scene: bpy.types.Scene, sample: ScopeSample) -> Outcome[Plot]:
            ungraded, graded, working = sample
            config = PyOpenColorIO.GetCurrentConfig()
            pixels = graded.default_value(ungraded)
            match self.kind:
                case ScopeKind.STOP_HISTOGRAM:
                    return stop_histogram_scope(config, metrics, ungraded, working=working, graded=graded, anchor=self.anchor)
                case ScopeKind.VECTORSCOPE:
                    return vectorscope_scope(config, metrics, pixels, working=working, anchor=self.anchor)
                case ScopeKind.CHROMATICITY:
                    return chromaticity_scope(config, metrics, pixels, viewed(scene), working=working, anchor=self.anchor)

        def in_region(scene: bpy.types.Scene, at: EditorArea) -> Outcome[None]:
            def publish(sample: ScopeSample) -> Outcome[None]:
                return built(scene, sample).bind(lambda chart: signal.fired(changed=self._charts[identity].published(ref, token, chart)))

            with at.override:
                return self.source(identity, scene).bind(lambda found: found.map(publish).default_value(Ok(None)))

        match ref.resolve():
            case Some(EditorArea(area=bpy.types.Area(spaces=spaces)) as at) if isinstance(editor := spaces.active, bpy.types.SpaceImageEditor):
                scene, _, view = displayed(at.window.scene, editor)
                return at.within().bind(partial(in_region, scene)) if view == request.view else Ok(None)
            case _:
                return Ok(None)

    @contextmanager
    def acquisitions(self, identity: Identity) -> Generator[Outcome[Acquisitions]]:
        """Holds scope cache, event-driven feed, and cached `POST_PIXEL` chart overlay."""
        signal = RedrawSignal()
        overlay = Overlay(area=image_editors(self.shown), read=partial(self.chart, identity), draw=Plot.drawn, triggers=(signal,))
        feed = partial(self.fed, signal, overlay.area)

        def changed() -> Outcome[None]:
            PreviewQueue.invalidate(identity, feed=feed)
            return signal.fired()

        with PreviewCache.invalidating(identity, self._charts, lambda req, scene: req.fingerprint.scene_uid == scene.session_uid, signal.fired) as lifecycle:
            editor = bpy.types.SpaceImageEditor
            yield Ok((*lifecycle, PreviewFeed(feed=feed), overlay, *Subscription.on(editor, "image", "render_slot", "render_stage", "render_display_compositor", body=changed)))


# --- [OPERATIONS] -----------------------------------------------------------------------


def displayed(scene: bpy.types.Scene, editor: bpy.types.SpaceImageEditor) -> tuple[bpy.types.Scene, int | None, tuple[int, str | None, str, str, int | None]]:
    """Reads the native scene, slot, and display selection made in an editor."""
    effective = (editor.render_scene or scene) if editor.is_render_viewer else scene
    slot, name = active_render_slot(effective, editor).default_value((None, None))
    image = editor.image
    return effective, slot, (effective.session_uid, name, editor.render_stage, editor.render_display_compositor, image.session_uid if image is not None else None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ScopeKind", "ScopeOverlay", "ScopeSample"]
