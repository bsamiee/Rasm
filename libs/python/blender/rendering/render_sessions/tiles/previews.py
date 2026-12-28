"""Request, invalidate and display compositor tile previews."""

from collections.abc import Callable, Hashable
from functools import partial

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
import msgspec
import PyOpenColorIO
from rasm.editors.resources.previews import PreviewKey, PREVIEWS
from rasm.editors.resources.theme import Metrics

from rasm.addons.lifecycle.callbacks import DepsgraphHandler, SceneHandler
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions
from rasm.compositing.effects.records import EffectScale
from rasm.datablocks.evaluation.depsgraph import SceneFrame
from rasm.datablocks.evaluation.updates import when_updated
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.rna.structs import BpyStruct
from rasm.editors.layout.rows import RowDraw
from rasm.rasters.color.viewing import captured_scene_source, converted_image
from rasm.rasters.files.images import ImageFile
from rasm.rasters.geometry.frames import Raster, Rectangle
from rasm.records.faults import combined, Faults, Outcome, Reason
from rasm.records.hashes import ContentHash
from rasm.render_outputs.framing.overscan import FrameSize
from rasm.render_sessions.capture.frames import CompletedRender, Consume
from rasm.render_sessions.capture.results import INTERMEDIATES, ResultRead
from rasm.render_sessions.previews.pending import PreviewJob, PreviewPriority
from rasm.render_sessions.previews.scheduling import PreviewFeed, PreviewQueue
from rasm.render_sessions.tiles.jobs import schedule_tiles
from rasm.render_sessions.tiles.rendering import Tiled, TileRenderer, TileState
from rasm.render_sessions.tiles.sources import EffectPreview, Proxy

# --- [TYPES] ----------------------------------------------------------------------------


class EffectTiles(TileRenderer, frozen=True, kw_only=True, eq=False):
    """Offer compositor tiles on demand and refresh them as scene content changes."""

    # --- [PROXIES]

    def has_proxy(self, identity: Identity, scene: bpy.types.Scene, /) -> bool:
        """Whether the scene has a captured source render for picture previews."""
        return self.proxy_key(identity, scene).is_some()

    def proxy_key(self, identity: Identity, scene: bpy.types.Scene, /, *, slot: int | None = None) -> Option[ContentHash]:
        """Identity of the captured source and framing, optionally restricted to its native render slot."""
        return option.of_optional(self.states[identity].get(IdReference.of(scene))).bind(lambda state: state.proxy).filter(lambda held: slot is None or held.slot == slot).map(lambda held: held.key)

    # --- [PREVIEWS]

    def sample(
        self, identity: Identity, scene: bpy.types.Scene, slot: Hashable, record: Tiled, /, *, side: int, scale: EffectScale = EffectScale.BROAD, crop: Option[Rectangle] = NOTHING
    ) -> Option[EffectPreview]:
        """Requests a picture preview (`BROAD` fit or `FINE` 1:1 crop) and returns it when ready; schedules event-driven queue if missing."""
        match side > 0 and self.has_proxy(identity, scene):
            case True:
                changed, _, found = self.states[identity][IdReference.of(scene)].requests.wanting((PreviewPriority.ACTIVE, slot), (record, side, scale, crop))
                if changed:
                    PreviewQueue.invalidate(identity, feed=self.jobs)
                match found:
                    case Some(EffectPreview() as value):
                        return Some(value)
                    case _:
                        return NOTHING
            case False:
                return NOTHING

    def released(self, identity: Identity, scene: bpy.types.Scene, slot: Hashable, /) -> None:
        """Releases a picture preview and cancels its queued work."""
        self.release_where(identity, scene, lambda candidate: candidate == slot)

    def release_where(self, identity: Identity, scene: bpy.types.Scene, predicate: Callable[[Hashable], bool], /) -> None:
        """Releases matching active picture demands in one queue update."""
        match self.states[identity].get(IdReference.of(scene)):
            case TileState() as state:
                dropped = tuple(place for place in state.requests.held if place[0] is PreviewPriority.ACTIVE and predicate(place[1]))
                seq.iter(state.requests.held.__delitem__)(dropped)
                if dropped:
                    PreviewQueue.invalidate(identity, feed=self.jobs)
            case None:
                pass

    def icon(self, identity: Identity, scene: bpy.types.Scene, slot: str, record: Tiled, /, side: Option[int] = NOTHING, *, scale: EffectScale = EffectScale.BROAD) -> Option[int]:
        """Records the slot's tile at its side in pixels and returns its published icon, waking the event-driven queue on miss."""
        source = IdReference.of(scene)
        changed, _, shown = self.states[identity][source].requests.wanting((PreviewPriority.SHOWN, slot), (record, side.default_with(lambda: bpy.app.render_preview_size), scale, NOTHING))
        if changed:
            PreviewQueue.invalidate(identity, feed=self.jobs)
        match shown:
            case Some(PreviewKey() as key):
                return PREVIEWS[identity].read((self.states, (source, slot)), key).bind(lambda found: found).map(lambda preview: preview.icon_id)
            case _:
                return NOTHING

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Draw the selected entry preview at panel width up to the native icon size."""

        def shown(layout: bpy.types.UILayout, holder: BpyStruct, context: bpy.types.Context) -> None:
            match holder, context.region:
                case bpy.types.SceneCompositorEffect(id_data=bpy.types.Scene() as scene, name=name), bpy.types.Region(width=width):
                    metrics = Metrics.read()
                    side = max(1, round(min(width - 2.0 * metrics.margin, metrics.preview)))
                    seq.iter(lambda icon: layout.template_icon(icon_value=icon, scale=side / metrics.unit))(self.icon(identity, scene, f"entry {name}", name, Some(side)).to_list())
                case _:
                    pass

        return Ok(shown)

    def jobs(self, identity: Identity, _context: bpy.types.Context) -> Outcome[tuple[PreviewJob, ...]]:
        """Returns jobs for demanded picture and icon tiles."""
        return schedule_tiles(self, identity)

    # --- [REGISTRATION]

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Returns tile state, previews, event-driven feed, preview scene, and completed-render proxy capture."""

        def captured_cb(scene: bpy.types.Scene, config: PyOpenColorIO.Config) -> Outcome[Consume]:
            source = IdReference.of(scene)
            time = SceneFrame.of(scene)
            return FrameSize().bound(identity).bind(lambda frame: frame.rasters(scene)).map(lambda rasters: partial(consumed, source, rasters, time, config))

        def consumed(source: IdReference[bpy.types.Scene], rasters: tuple[Raster, Raster], time: SceneFrame, config: PyOpenColorIO.Config, completed: CompletedRender) -> Outcome[Option[str]]:
            def stored(proxy: Proxy) -> Outcome[Option[str]]:
                state = self.states[identity][source]
                prior = state.proxy.map(lambda held: held.key)
                state.proxy = Some(proxy)
                if changed := prior != Some(proxy.key):
                    state.invalidated(source_changed=True)
                    PreviewQueue.invalidate(identity, feed=self.jobs)
                return self.changed.fired(changed=changed).map(lambda _: NOTHING)

            def unrendered(faults: Faults) -> Outcome[Option[str]]:
                def clear_state(state: TileState) -> Outcome[None]:
                    state.proxy = NOTHING
                    state.invalidated(source_changed=True)
                    PreviewQueue.invalidate(identity, feed=self.jobs)
                    return self.changed.fired()

                cleared = (
                    option
                    .of_optional(self.states[identity].get(source))
                    .filter(lambda state: state.proxy.filter(lambda proxy: proxy.slot == completed.slot).is_some())
                    .map(clear_state)
                    .default_value(Ok(None))
                )
                outcome = Ok(NOTHING) if all(fault.reason is Reason.ABSENT for fault in faults) else Error(faults)
                return combined(cleared, outcome).bind(lambda _cleared, answer: Ok(answer))

            def proxy(file: ImageFile) -> Outcome[Proxy]:
                return captured_scene_source(config, file.colorspace).map(
                    lambda processor: Proxy(file=file, encoding=processor, data=msgspec.structs.replace(rasters[0], shape=file.pixels.shape[:2]), camera=rasters[1], slot=completed.slot, time=time)
                )

            return (
                completed
                .source()
                .bind(lambda file: completed.source_encoding.bind(lambda encoding: converted_image(config, PyOpenColorIO.ROLE_SCENE_LINEAR, file, source=encoding)))
                .bind(proxy)
                .bind(stored)
                .or_else_with(unrendered)
            )

        def invalidated(scene: bpy.types.Scene, *_: object) -> Outcome[None]:
            seq.iter(lambda state: state.invalidated())(
                option.of_optional(self.states[identity].get(IdReference.of(scene))).filter(lambda _: scene.session_uid not in INTERMEDIATES[identity]).to_list()
            )
            return Ok(None)

        return (
            self.states,
            PREVIEWS,
            INTERMEDIATES,
            FrameSize.attachment,
            self.preview,
            PreviewFeed(feed=self.jobs),
            ResultRead(capture=captured_cb),
            DepsgraphHandler(handlers=bpy.app.handlers.depsgraph_update_post, body=when_updated((bpy.types.ID,), invalidated)),
            SceneHandler(handlers=bpy.app.handlers.frame_change_post, body=invalidated),
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["EffectTiles"]
