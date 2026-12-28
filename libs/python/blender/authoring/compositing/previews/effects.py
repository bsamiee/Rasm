"""Tiles that show an effect on the picture: asked for by the editors, drawn where the cache lacks one, and drawn anew as the scene changes."""

from collections.abc import Callable, Hashable
from functools import cache, partial
import itertools

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.callbacks import Handler
from rasm.addons.operators.operator import Draw
from rasm.addons.previews import PreviewKey, PREVIEWS
from rasm.addons.registration.declarations import Declarations
from rasm.addons.theme import Metrics
from rasm.compositing.effects.records import EffectScale
from rasm.compositing.operations.motion import rate
from rasm.compositing.previews.rendering import Tiled, TilePlan, TileRenderer, TileState
from rasm.compositing.previews.sources import effect_preview, EffectPreview, prepare_proxy, Proxy
from rasm.datablocks.evaluation.depsgraph import SceneFrame
from rasm.datablocks.evaluation.updates import when_updated
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.rna.structs import BpyStruct
from rasm.datablocks.snapshots.records import Snapshot
from rasm.image_data.color.management import display_view
from rasm.nodes.groups.graphs import Graph
from rasm.rasters.color.viewing import captured_scene_source, converted_image, DisplayView
from rasm.rasters.files.images import ImageFile
from rasm.rasters.frames import Raster, Rectangle
from rasm.records.faults import accumulated, combined, Faults, Outcome, Reason
from rasm.records.hashes import content_hash, ContentHash
from rasm.render.capture.frames import CompletedRender, Consume
from rasm.render.capture.results import INTERMEDIATES, ResultRead
from rasm.render.previews.compositor import RoutedEntry
from rasm.render.previews.fingerprints import content_fingerprint
from rasm.render.previews.pending import PreviewJob, PreviewPriority
from rasm.render.previews.queue import PreviewFeed, PreviewQueue
from rasm.render.previews.revisions import REVISIONS
from rasm.render.previews.studio import PreviewLighting
from rasm.render.resolution.overscan import render_rasters

# --- [TYPES] ----------------------------------------------------------------------------


class EffectTiles(TileRenderer, frozen=True, kw_only=True, eq=False):
    """Offer compositor tiles on demand and refresh them as scene content changes."""

    # --- [PROXIES]

    def has_proxy(self, addon: Addon, scene: bpy.types.Scene, /) -> bool:
        """Whether the scene has a captured source render for picture previews."""
        return self.proxy_key(addon, scene).is_some()

    def proxy_key(self, addon: Addon, scene: bpy.types.Scene, /, *, number: int | None = None) -> Option[ContentHash]:
        """Identity of the captured source and framing, Nothing where it came from another render than `number`."""
        return option.of_optional(self.states[addon].get(IdReference.of(scene))).bind(lambda state: state.proxy).filter(lambda held: number is None or held.number == number).map(lambda held: held.key)

    # --- [PREVIEWS]

    def sample(
        self, addon: Addon, scene: bpy.types.Scene, slot: Hashable, record: Tiled, /, *, side: int, scale: EffectScale = EffectScale.BROAD, crop: Option[Rectangle] = NOTHING
    ) -> Option[EffectPreview]:
        """Requests a picture preview (`BROAD` fit or `FINE` 1:1 crop) and returns it when ready; schedules event-driven queue if missing."""
        match side > 0 and self.has_proxy(addon, scene):
            case True:
                changed, _, found = self.states[addon][IdReference.of(scene)].requests.wanting((PreviewPriority.ACTIVE, slot), (record, side, scale, crop))
                if changed:
                    PreviewQueue.invalidate(addon, feed=self.jobs)
                match found:
                    case Some(EffectPreview() as value):
                        return Some(value)
                    case _:
                        return NOTHING
            case False:
                return NOTHING

    def released(self, addon: Addon, scene: bpy.types.Scene, slot: Hashable, /) -> None:
        """Releases a picture preview and cancels its queued work."""
        self.release_where(addon, scene, lambda candidate: candidate == slot)

    def release_where(self, addon: Addon, scene: bpy.types.Scene, predicate: Callable[[Hashable], bool], /) -> None:
        """Releases matching active picture demands in one queue update."""
        match self.states[addon].get(IdReference.of(scene)):
            case TileState() as state:
                dropped = tuple(place for place in state.requests.held if place[0] is PreviewPriority.ACTIVE and predicate(place[1]))
                seq.iter(state.requests.held.__delitem__)(dropped)
                if dropped:
                    PreviewQueue.invalidate(addon, feed=self.jobs)
            case None:
                pass

    def icon(self, addon: Addon, scene: bpy.types.Scene, slot: str, record: Tiled, /, side: Option[int] = NOTHING, *, scale: EffectScale = EffectScale.BROAD) -> Option[int]:
        """Records the slot's tile at its side in pixels and returns its published icon, waking the event-driven queue on miss."""
        source = IdReference.of(scene)
        changed, _, shown = self.states[addon][source].requests.wanting((PreviewPriority.SHOWN, slot), (record, side.default_with(lambda: bpy.app.render_preview_size), scale, NOTHING))
        if changed:
            PreviewQueue.invalidate(addon, feed=self.jobs)
        match shown:
            case Some(PreviewKey() as key):
                return PREVIEWS[addon].read((self.states, (source, slot)), key).bind(lambda found: found).map(lambda preview: preview.icon_id)
            case _:
                return NOTHING

    def drawn(self, addon: Addon, /) -> Outcome[Draw[BpyStruct]]:
        """Draw the selected entry preview at panel width up to the native icon size."""

        def shown(layout: bpy.types.UILayout, context: bpy.types.Context, holder: BpyStruct, _addon: Addon) -> None:
            match holder, context.region:
                case bpy.types.SceneCompositorEffect(id_data=bpy.types.Scene() as scene, name=name), bpy.types.Region(width=width):
                    metrics = Metrics.read()
                    side = max(1, round(min(width - 2.0 * metrics.margin, metrics.preview)))
                    seq.iter(lambda icon: layout.template_icon(icon_value=icon, scale=side / metrics.unit))(self.icon(addon, scene, f"entry {name}", name, Some(side)).to_list())
                case _:
                    pass

        return Ok(shown)

    def jobs(self, addon: Addon, _context: bpy.types.Context) -> Outcome[tuple[PreviewJob, ...]]:
        """Returns jobs for demanded picture and icon tiles."""
        return schedule_tiles(self, addon)

    # --- [REGISTRATION]

    def declarations(self, addon: Addon) -> Declarations:
        """Returns tile state, previews, event-driven feed, preview scene, and completed-render proxy capture."""

        def captured_cb(scene: bpy.types.Scene, config: PyOpenColorIO.Config) -> Outcome[Consume]:
            source = IdReference.of(scene)
            time = SceneFrame.of(scene)
            return render_rasters(scene, addon.manifest.id).map(lambda rasters: partial(consumed, source, rasters, time, config))

        def consumed(source: IdReference[bpy.types.Scene], rasters: tuple[Raster, Raster], time: SceneFrame, config: PyOpenColorIO.Config, completed: CompletedRender) -> Outcome[Option[str]]:
            def stored(proxy: Proxy) -> Outcome[Option[str]]:
                state = self.states[addon][source]
                prior = state.proxy.map(lambda held: held.key)
                state.proxy = Some(proxy)
                if changed := prior != Some(proxy.key):
                    state.invalidated(source_changed=True)
                    PreviewQueue.invalidate(addon, feed=self.jobs)
                return self.changed.fired(changed=changed).map(lambda _: NOTHING)

            def unrendered(faults: Faults) -> Outcome[Option[str]]:
                return Ok(NOTHING) if all(fault.reason is Reason.ABSENT for fault in faults) else Error(faults)

            def proxy(file: ImageFile) -> Outcome[Proxy]:
                return captured_scene_source(config, file.colorspace).map(
                    lambda processor: Proxy(file=file, encoding=processor, data=msgspec.structs.replace(rasters[0], shape=file.pixels.shape[:2]), camera=rasters[1], number=completed.number, time=time)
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
            seq.iter(lambda state: state.invalidated())(option.of_optional(self.states[addon].get(IdReference.of(scene))).filter(lambda _: scene.session_uid not in INTERMEDIATES[addon]).to_list())
            return Ok(None)

        return (
            self.states,
            PREVIEWS,
            INTERMEDIATES,
            self.preview,
            PreviewFeed(feed=self.jobs),
            ResultRead(capture=captured_cb),
            Handler(bpy.app.handlers.depsgraph_update_post, when_updated((bpy.types.ID,), invalidated)),
            Handler(bpy.app.handlers.frame_change_post, invalidated),
        )


type TileSlot = tuple[IdReference[bpy.types.Scene], PreviewPriority, Hashable]
type FrameContext = tuple[Snapshot, DisplayView, float | None, float, ContentHash | None, int]
type RequestedTile = tuple[TileSlot, int, EffectScale, Option[Rectangle], object, TilePlan, FrameContext]

# --- [OPERATIONS] -----------------------------------------------------------------------


def schedule_tiles(tiles: TileRenderer, addon: Addon, /) -> Outcome[tuple[PreviewJob, ...]]:
    """Returns jobs for current picture and icon requests that miss the preview cache."""
    sources, previews = tiles.states[addon], PREVIEWS[addon]
    live = IdReference.live(sources)
    seq.iter(sources.__delitem__)(sources.keys() - live.keys())

    def orphaned(slot: Hashable) -> bool:
        match slot:
            case (owner, (IdReference(kind=bpy.types.Scene) as source, str())) if owner is tiles.states and source not in live:
                return True
            case _:
                return False

    erased = accumulated(previews.dropped(slot) for slot in tuple(previews.held) if orphaned(slot))
    requested = tuple(
        ((source, rank, slot), record, side, scale, crop, token)
        for source, state in sources.items()
        for (rank, slot), ((record, side, scale, crop), token, _) in state.requests.held.items()
        if side > 0 and (rank is PreviewPriority.SHOWN or state.proxy.is_some())
    )
    match requested:
        case ():
            return erased.map(lambda _: ())
        case _:
            pass
    config = PyOpenColorIO.GetCurrentConfig()
    config_key = config.getCacheID(config.getCurrentContext())
    working_space = bpy.data.colorspace.working_space
    revisions = REVISIONS[addon]
    lighting = PreviewLighting()

    @cache
    def context(source: IdReference[bpy.types.Scene]) -> Outcome[FrameContext]:
        """Reads each live source and its immutable rendering inputs once per feed."""
        scene = live[source]
        proxy = sources[source].proxy
        time = None if proxy.is_some() else scene.frame_current_final
        return tiles.preview.engine(scene).map(lambda engine: (engine, display_view(scene), time, rate(scene), proxy.map(lambda held: held.key).to_optional(), revisions.revision(scene)))

    @cache
    def routes(source: IdReference[bpy.types.Scene]) -> tuple[RoutedEntry, ...]:
        """Reads a live source's candidate routes once per feed."""
        return tiles.routed(addon, live[source])

    @cache
    def input_at(source: IdReference[bpy.types.Scene], side: int, scale: EffectScale, crop: Option[Rectangle]) -> Outcome[Option[Proxy]]:
        return prepare_proxy(config, sources[source].proxy, side, scale=scale, crop=crop)

    def job(request: RequestedTile, demand: Hashable, world: Graph) -> tuple[PreviewJob, ...]:
        (source, rank, slot), side, scale, crop, token, plan, (_, view, *_remaining) = request
        state = sources[source]
        scene = live[source]
        native_slot = tiles.states, (source, slot)
        location = rank, slot
        shown = PreviewKey.read(demand, side)
        tile_key = Some(demand) if rank is PreviewPriority.ACTIVE and isinstance(demand, bytes) else NOTHING

        def published(plane: NDArray[numpy.float32], proxy: Option[Proxy]) -> Outcome[None]:
            def kept(result: EffectPreview) -> Outcome[None]:
                for key in tile_key.filter(lambda _: result.pixels.nbytes <= state.cache.maxsize).to_list():
                    state.cache[key] = result
                return tiles.changed.fired(changed=state.requests.published(location, token, result))

            match state.requests.held.get(location), rank:
                case (_, current, _), PreviewPriority.SHOWN if current is token:
                    return previews.written(native_slot, shown, Some(shown.checkered(plane))).map(lambda _: state.requests.published(location, token, shown)).map(lambda _: None)
                case (_, current, _), PreviewPriority.ACTIVE if current is token and isinstance(proxy, Some):
                    return effect_preview(demand, plane, proxy.value).bind(kept)
                case _:
                    return Ok(None)

        def run() -> Outcome[None]:
            return input_at(source, side, scale, crop).bind(
                lambda proxy: tiles.render_plan(addon, plan, side, scene, proxy, lighting, world).bind(lambda read: tiles.displayed(config, view, read)).bind(lambda plane: published(plane, proxy))
            )

        match tile_key.bind(lambda key: option.of_optional(state.cache.get(key))), state.requests.held[location][2]:
            case Some(cached), _:
                addon.log.faults(tiles.changed.fired(changed=state.requests.published(location, token, cached)))
                return ()
            case _, _ if rank is PreviewPriority.SHOWN and previews.read(native_slot, shown).is_some():
                state.requests.published(location, token, shown)
                return ()
            case _, Some(EffectPreview(key=key)) if key == demand:
                return ()
            case _:
                return (PreviewJob(place=(source, rank, slot), key=shown, rank=rank, run=run),)

    def keyed(plans: tuple[RequestedTile, ...], entries: tuple[bpy.types.SceneCompositorEffect, ...], world: Graph, read: tuple[Option[ContentHash], ...]) -> tuple[PreviewJob, ...]:
        hashes = dict(zip(entries, read[: len(entries)], strict=True))
        images = read[len(entries) :]

        def requested(plan_request: RequestedTile) -> tuple[PreviewJob, ...]:
            _, side, scale, crop, token, plan, (engine, view, *fields) = plan_request
            routes = tuple((key, item.values) for item in plan.routed for key in hashes[item.entry].to_list())
            environment = tuple(key for image in images for key in image.to_list())
            demand = (
                content_hash(
                    type(tiles), tuple(entry for _, entry in plan.offered), plan.stack, engine, view.content_key, fields, side, scale, crop, config_key, working_space, lighting, environment, routes
                )
                if len(routes) == len(plan.routed) and len(environment) == len(images)
                else token
            )
            return job(plan_request, demand, world)

        return tuple(itertools.chain.from_iterable(map(requested, plans)))

    def scheduled(plans: tuple[RequestedTile, ...], prepared: tuple[Graph, tuple[bpy.types.Image, ...]]) -> Outcome[tuple[PreviewJob, ...]]:
        entries = tuple(dict.fromkeys(item.entry for _slot, _side, _scale, _crop, _token, plan, _context in plans for item in plan.routed))
        return content_fingerprint((*entries, *prepared[1])).map(partial(keyed, plans, entries, prepared[0]))

    def planned(slot: TileSlot, record: Tiled, side: int, scale: EffectScale, crop: Option[Rectangle], token: object) -> tuple[Outcome[RequestedTile], tuple[PreviewJob, ...]]:
        result = context(slot[0]).bind(lambda captured_ctx: tiles.planned_tile(addon, live[slot[0]], record, routes(slot[0])).map(lambda plan: (slot, side, scale, crop, token, plan, captured_ctx)))
        return result, (PreviewJob(place=slot, key=token, rank=slot[1], run=lambda: result.map(lambda _: None)),) if result.is_error() else ()

    results = tuple(itertools.starmap(planned, requested))
    plans = tuple(plan for result, _ in results for plan in result.to_option().to_list())
    failed = tuple(job_item for _, jobs in results for job_item in jobs)
    return (combined(erased, lighting.prepared()).bind(lambda _erased, staged: scheduled(plans, staged)) if plans else erased.map(lambda _: ())).map(lambda jobs: (*jobs, *failed))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["EffectTiles"]
