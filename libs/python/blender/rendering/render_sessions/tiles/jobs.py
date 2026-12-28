"""Queues missing compositor preview tiles and publishes previews for current requests."""

from collections.abc import Hashable
from functools import cache, partial
import itertools

import bpy
from expression import NOTHING, Ok, Option, option, Some
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
from rasm.editors.resources.previews import PreviewKey, PREVIEWS
from rasm.image_data.color.views import viewed

from rasm.addons.lifecycle.identity import Identity
from rasm.compositing.effects.records import EffectScale
from rasm.compositing.operations.motion import rate
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.snapshots.records import Snapshot
from rasm.nodes.graphs.topology import Graph
from rasm.rasters.color.viewing import DisplayView
from rasm.rasters.geometry.frames import Rectangle
from rasm.records.faults import accumulated, combined, Outcome
from rasm.records.hashes import content_hash, ContentHash
from rasm.render_sessions.previews.compositor import RoutedEntry
from rasm.render_sessions.previews.fingerprints import content_fingerprint
from rasm.render_sessions.previews.lighting import PreviewLighting
from rasm.render_sessions.previews.pending import PreviewJob, PreviewPriority
from rasm.render_sessions.previews.revisions import REVISIONS
from rasm.render_sessions.tiles.rendering import Tiled, TilePlan, TileRenderer
from rasm.render_sessions.tiles.sources import effect_preview, EffectPreview, prepare_proxy, Proxy

# --- [TYPES] ----------------------------------------------------------------------------

type TileSlot = tuple[IdReference[bpy.types.Scene], PreviewPriority, Hashable]
type FrameContext = tuple[Snapshot, DisplayView, float | None, float, ContentHash | None, int]
type RequestedTile = tuple[TileSlot, int, EffectScale, Option[Rectangle], object, TilePlan, FrameContext]

# --- [OPERATIONS] -----------------------------------------------------------------------


def schedule_tiles(tiles: TileRenderer, identity: Identity, /) -> Outcome[tuple[PreviewJob, ...]]:
    """Returns jobs for current picture and icon requests that miss the preview cache."""
    sources, previews = tiles.states[identity], PREVIEWS[identity]
    live = IdReference.live(sources, bpy.data.scenes)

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
    revisions = REVISIONS[identity]
    lighting = PreviewLighting()

    @cache
    def context(source: IdReference[bpy.types.Scene]) -> Outcome[FrameContext]:
        """Reads each live source and its immutable rendering inputs once per feed."""
        scene = live[source]
        proxy = sources[source].proxy
        time = None if proxy.is_some() else scene.frame_current_final
        return tiles.preview.engine(scene).map(lambda engine: (engine, viewed(scene), time, rate(scene), proxy.map(lambda held: held.key).to_optional(), revisions.revision(scene)))

    @cache
    def routes(source: IdReference[bpy.types.Scene]) -> tuple[RoutedEntry, ...]:
        """Reads a live source's candidate routes once per feed."""
        return tiles.routed(identity, live[source])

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
                lambda proxy: tiles.render_plan(identity, plan, side, scene, proxy, lighting, world).bind(lambda read: tiles.displayed(config, view, read)).bind(lambda plane: published(plane, proxy))
            )

        match tile_key.bind(lambda key: option.of_optional(state.cache.get(key))), state.requests.held[location][2]:
            case Some(cached), _:
                identity.telemetry.faulted(tiles.changed.fired(changed=state.requests.published(location, token, cached)))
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
        result = context(slot[0]).bind(lambda captured_ctx: tiles.planned_tile(identity, live[slot[0]], record, routes(slot[0])).map(lambda plan: (slot, side, scale, crop, token, plan, captured_ctx)))
        return result, (PreviewJob(place=slot, key=token, rank=slot[1], run=lambda: result.map(lambda _: None)),) if result.is_error() else ()

    results = tuple(itertools.starmap(planned, requested))
    plans = tuple(plan for result, _ in results for plan in result.to_option().to_list())
    failed = tuple(job_item for _, jobs in results for job_item in jobs)
    return (combined(erased, lighting.prepared()).bind(lambda _erased, staged: scheduled(plans, staged)) if plans else erased.map(lambda _: ())).map(lambda jobs: (*jobs, *failed))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
