"""Compositor effect previews over the captured render and their tile cache."""

from collections import defaultdict, OrderedDict
from collections.abc import Callable, Hashable
from contextlib import ExitStack, nullcontext
from functools import cache, cached_property, partial, reduce
import itertools
from typing import Self

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO

from rasm.imaging.color.processors import captured_scene_source, converted_image, DisplayView
from rasm.imaging.files.images import ImageFile
from rasm.imaging.geometry.frames import Raster, Region
from rasm.records.faults import accumulated, Fault, Faults, joined, Outcome, Reason, typed
from rasm.records.stores import content_hash, ContentHash

from ...data.ids.ids import Handle, retained
from ...data.lifecycle.events import updated
from ...data.lifecycle.identity import Identity
from ...data.lifecycle.registration import Acquisitions, DepsgraphHandler, Resource, SceneHandler
from ...data.rna.paths import root_in, Struct
from ...data.rna.snapshots import Snapshot
from ...nodes.graph import Graph
from ...ui.drawing.handlers import Signal
from ...ui.layout.rows import ConditionalRow, RowDraw
from ...ui.resources.previews import PreviewKey, PREVIEWS
from ...ui.resources.theme import Metrics
from ..color.spaces import viewed
from ..compositor.catalog import OfferedEffects
from ..compositor.effects import CompositorEffect, CompositorRecord, EffectScale, Entry
from ..compositor.entries import Enabled
from ..compositor.inputs import captured, restored
from ..compositor.layers import LayerStack
from ..compositor.motion import rate
from ..compositor.recipes import Valued
from ..compositor.stacks import LayerStackService, stacked_by
from ..outputs.frames import CompletedRender, Consume
from ..outputs.framing import FrameSize
from ..outputs.results import INTERMEDIATES, ResultRead
from .capture import Readback
from .fingerprints import fingerprinted, REVISIONS
from .queue import Job, Latest, PreviewFeed, PreviewQueue, Rank
from .runtime import PreviewLighting, PreviewScene, PreviewStack, Restoring, RoutedEntry, Staging

# --- [TYPES] ----------------------------------------------------------------------------

type Tiled = Valued[Entry] | Valued[LayerStack] | str | tuple[Valued[Entry], ...]
type TileSlot = tuple[Handle[bpy.types.Scene], Rank, str]
type FrameContext = tuple[Snapshot, DisplayView, float | None, float, ContentHash | None]
type RequestedTile = tuple[TileSlot, int, EffectScale, Option[Region], object, TilePlan, FrameContext]

# --- [MODELS] ---------------------------------------------------------------------------


class TileKey(msgspec.Struct, frozen=True, kw_only=True):
    """Bounded LRU tile cache key: `(l1_revision, effect_digest, side, working_space, scale)`."""

    l1_revision: int
    effect_digest: bytes
    side: int
    working_space: str
    scale: EffectScale


class EffectPreview(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """A rendered preview's identity, associated display pixels in top-first rows, and matched framing."""

    key: Hashable
    pixels: NDArray[numpy.float32]
    data: Raster
    camera: Raster


class TileCache:
    """Bounded LRU cache for effect preview tiles holding pure numpy arrays (zero Blender datablocks)."""

    __slots__ = ("_capacity", "_entries")

    def __init__(self, *, capacity: int = 256) -> None:
        """Initializes an empty bounded LRU cache."""
        self._capacity = max(1, capacity)
        self._entries: OrderedDict[TileKey, EffectPreview] = OrderedDict()

    def get(self, key: TileKey) -> Option[EffectPreview]:
        """Returns cached preview on hit, promoting it to most-recently-used."""
        match self._entries.get(key):
            case None:
                return NOTHING
            case found:
                self._entries.move_to_end(key)
                return Some(found)

    def put(self, key: TileKey, preview: EffectPreview) -> EffectPreview:
        """Inserts preview and evicts least-recently-used entries beyond capacity."""
        self._entries[key] = preview
        self._entries.move_to_end(key)
        match len(self._entries) > self._capacity:
            case True:
                self._entries.popitem(last=False)
            case False:
                pass
        return preview

    def clear(self) -> None:
        """Clears all cached tile entries."""
        self._entries.clear()


class TilePlan(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Routed, offered, and layer-stack preview entries for one tile render."""

    routed: tuple[RoutedEntry, ...]
    offered: tuple[tuple[CompositorEffect, Valued[Entry]], ...]
    stack: Valued[LayerStack] | None = None


class Proxy(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """Last finished render's encoded pixels, native fitted windows, and captured data and camera grids."""

    file: ImageFile
    encoding: Option[PyOpenColorIO.Processor]
    data: Raster
    camera: Raster
    slot: int | None
    time: tuple[int, float]

    @cached_property
    def key(self) -> ContentHash:
        """Content identity of the stored plane and framing."""
        return content_hash(Proxy, self.data, self.camera, self.slot, self.time, self.file.colorspace, self.encoding.map(lambda source: source.getCacheID()).to_optional(), arrays=(self.file.pixels,))

    def fitted(self, side: int) -> Outcome[Self]:
        """Fits stored pixels inside `side` (`EffectScale.BROAD`), retaining native windows and original camera grid."""
        return self.file.fitted((side, side)).map(lambda file: msgspec.structs.replace(self, file=file, data=msgspec.structs.replace(self.data, shape=(file.header.height, file.header.width))))

    def cropped(self, side: int, *, crop: Option[Region] = NOTHING) -> Outcome[Self]:
        """Extracts a 1:1 native-resolution pixel crop (`EffectScale.FINE`) centered on `crop` without downscaling."""
        height, width = self.file.pixels.shape[:2]
        crop_w = max(1, min(side, width))
        crop_h = max(1, min(side, height))
        cx = crop.map(lambda region: (region.left + region.right) * 0.5).default_value(0.5)
        cy = crop.map(lambda region: (region.bottom + region.top) * 0.5).default_value(0.5)
        x0 = max(0, min(width - crop_w, round(cx * width - crop_w * 0.5)))
        y0 = max(0, min(height - crop_h, round((1.0 - cy) * height - crop_h * 0.5)))
        sub = numpy.ascontiguousarray(self.file.pixels[y0 : y0 + crop_h, x0 : x0 + crop_w], dtype=numpy.float32)
        bounds = self.data.bounds
        span_x = bounds.right - bounds.left
        span_y = bounds.top - bounds.bottom
        sub_bounds = Region(
            left=bounds.left + (x0 / width) * span_x,
            right=bounds.left + ((x0 + crop_w) / width) * span_x,
            top=bounds.top - (y0 / height) * span_y,
            bottom=bounds.top - ((y0 + crop_h) / height) * span_y,
        )
        cropped_header = OpenImageIO.ImageSpec(self.file.header)
        cropped_header.width = crop_w
        cropped_header.height = crop_h
        cropped_header.full_width = crop_w
        cropped_header.full_height = crop_h
        sub_file = ImageFile(pixels=sub, colorspace=self.file.colorspace, header=cropped_header)
        return Ok(msgspec.structs.replace(self, file=sub_file, data=Raster(bounds=sub_bounds, shape=(crop_h, crop_w))))


# --- [SERVICES] -------------------------------------------------------------------------


class TileState:
    """Render proxy, tile cache, and active requests per source scene."""

    __slots__ = ("cache", "proxy", "requests")

    def __init__(self) -> None:
        """Holds no proxy, empty bounded LRU cache, and no request."""
        self.proxy: Option[Proxy] = NOTHING
        self.cache: TileCache = TileCache()
        self.requests: Latest[tuple[Rank, str], tuple[Tiled, int, EffectScale, Option[Region]], EffectPreview] = Latest()

    def invalidated(self, *, source_changed: bool = False) -> None:
        """Retires stale completions, drops LRU cache on source change, and requeues active requests."""
        if source_changed:
            self.cache.clear()
        self.requests.held = {slot: (request, object(), NOTHING if source_changed else preview) for slot, (request, _, preview) in self.requests.held.items() if slot[0] is Rank.ACTIVE}


class EffectTiles(msgspec.Struct, frozen=True, kw_only=True, dict=True, eq=False):
    """Preview tiles of offered effects over the render proxy with bounded LRU caching and `EffectScale.FINE` 1:1 crop support."""

    # --- [STATE]

    rows: OfferedEffects
    closing: Option[CompositorEffect] = NOTHING
    isolated: bool = False
    preview: PreviewScene = PreviewScene()
    stacks: Option[Callable[[Identity], Outcome[LayerStackService]]] = NOTHING

    @cached_property
    def changed(self) -> Signal:
        """Picture previews are ready or the captured source has changed."""
        return Signal()

    @cached_property
    def states(self) -> Resource[defaultdict[Handle[bpy.types.Scene], TileState]]:
        """Scene requests, bounded LRU tile caches, and proxies for this effect collection."""
        return Resource[defaultdict[Handle[bpy.types.Scene], TileState]](made=lambda _identity: nullcontext(defaultdict(TileState)), renewed=Some(lambda _held: defaultdict(TileState)))

    # --- [STACKS]

    def closes(self, identity: Identity, item: RoutedEntry) -> bool:
        """Whether the closing effect owns a routed entry."""
        return self.closing.map(lambda closing: self.rows.row(identity, item.entry).filter(lambda row: row == closing).is_some()).default_value(value=False)

    def routed(self, identity: Identity, scene: bpy.types.Scene) -> tuple[RoutedEntry, ...]:
        """Returns preview-enabled entries, the closing effect's alone while isolated."""
        held = RoutedEntry.of(scene, Enabled.PREVIEW)
        return tuple(item for item in held if self.closes(identity, item)) if self.isolated else held

    def planned_tile(self, identity: Identity, scene: bpy.types.Scene, record: Tiled, routed: tuple[RoutedEntry, ...]) -> Outcome[TilePlan]:
        """Builds a tiled record's preview stack."""

        def offered(entries: tuple[Valued[Entry], ...], kept: tuple[RoutedEntry, ...], stack: Valued[LayerStack] | None = None) -> Outcome[TilePlan]:
            def opened(closing: CompositorEffect) -> Outcome[tuple[Valued[Entry], ...]]:
                closed = any(self.closes(identity, item) for item in kept) or any(type(entry.structure.record) is closing.record for entry in entries)
                if closed:
                    return Ok(())
                match next((item.entry for item in routed if self.closes(identity, item)), None):
                    case bpy.types.SceneCompositorEffect() as live:
                        return joined(lambda structure, values: Ok((Valued(structure, values=values),)), closing.read(identity, live), captured(identity, live))
                    case None:
                        return closing.seeded(scene).map(lambda seed: (Valued(Entry(seed)),))

            opening: Outcome[tuple[Valued[Entry], ...]] = self.closing.map(opened).default_value(Ok(()))
            return opening.bind(lambda first: accumulated(self.rows.offering(type(entry.structure.record)).map(lambda row: (row, entry)) for entry in (*first, *entries))).map(
                lambda found: TilePlan(routed=kept, offered=found, stack=stack)
            )

        def rival(effect: CompositorRecord, item: RoutedEntry) -> bool:
            chosen = self.rows.offering(type(effect)).to_option()
            return self.rows.row(identity, item.entry).filter(lambda row: chosen.filter(lambda own: row == own or self.rows.rivals(own, row)).is_some()).is_some()

        match record:
            case str(name):
                match scene.compositor_effects.find(name):
                    case -1:
                        return Error(Fault.of(Reason.ABSENT, scene.compositor_effects, member=name))
                    case position:
                        through = frozenset(itertools.islice(scene.compositor_effects, position + 1))
                        return offered((), tuple(item for item in routed if item.entry in through))
            case Valued():
                match record.structure:
                    case Entry() as entry:
                        replaced = next((item for item in routed if rival(entry.record, item)), None)
                        kept = tuple(item for item in routed if item is not replaced)
                        return offered((Valued(entry, values=record.values, prefix=record.prefix, enables=record.enables),), kept)
                    case structure:
                        return typed(LayerStack, record, structure).bind(
                            lambda stack: offered(
                                (),
                                tuple(item for item in routed if stacked_by(identity, item.entry.node_group).is_none()),
                                Valued(stack, values=record.values, prefix=record.prefix, enables=record.enables),
                            )
                        )
            case entries:
                return offered(entries, ())

    def rendered(
        self, identity: Identity, record: Tiled, side: int, scene: bpy.types.Scene, *, scale: EffectScale = EffectScale.BROAD, crop: Option[Region] = NOTHING
    ) -> Outcome[NDArray[numpy.float32]]:
        """Renders a tiled record over the render proxy fitted (`BROAD`) or cropped 1:1 (`FINE`), or over the preview surface without a proxy."""
        lighting = PreviewLighting()
        config = PyOpenColorIO.GetCurrentConfig()
        return joined(
            lambda plan, prepared, proxy: self.render_plan(identity, plan, side, scene, proxy, lighting, prepared[0]).bind(lambda read: self.displayed(config, scene, read)),
            self.planned_tile(identity, scene, record, self.routed(identity, scene)),
            lighting.prepared(),
            self.prepare_input(config, self.states[identity][Handle.of(scene)].proxy, side, scale=scale, crop=crop),
        )

    def render_plan(self, identity: Identity, plan: TilePlan, side: int, scene: bpy.types.Scene, plane: Option[Proxy], lighting: PreviewLighting, world: Graph) -> Outcome[Readback]:
        """Stages and renders a `TilePlan` through `self.preview`."""
        staging = Staging(
            source=scene,
            input=plane.map(lambda held: held.file.pixels).default_value((side, side)),
            world=world,
            sun=lighting.sun,
            stack=PreviewStack(routed=plan.routed, placing=partial(self.place_plan, plan, has_input=plane.is_some())),
            surface=NOTHING if plane.is_some() else Some(lighting.surface),
            rasters=plane.map(lambda held: (held.data, held.camera)),
            time=plane.map(lambda held: held.time).to_optional(),
        )
        return self.preview.rendered(identity, staging)

    @staticmethod
    def prepare_input(config: PyOpenColorIO.Config, proxy: Option[Proxy], side: int, *, scale: EffectScale = EffectScale.BROAD, crop: Option[Region] = NOTHING) -> Outcome[Option[Proxy]]:
        """Converts proxy to scene-linear and fits (`BROAD`) or crops 1:1 (`FINE`) to `side`."""

        def converted(held: Proxy) -> Outcome[Proxy]:
            return converted_image(config, PyOpenColorIO.ROLE_SCENE_LINEAR, held.file, source=held.encoding).bind(
                lambda linear: msgspec.structs.replace(held, file=linear).cropped(side, crop=crop) if scale is EffectScale.FINE else msgspec.structs.replace(held, file=linear).fitted(side)
            )

        return proxy.map(lambda held: converted(held).map(Some)).default_value(Ok(NOTHING))

    def displayed(self, config: PyOpenColorIO.Config, scene: bpy.types.Scene, read: Readback) -> Outcome[NDArray[numpy.float32]]:
        """Forms readback into display space when no closing effect handles display formation."""
        return Ok(read.plane) if self.closing.is_some() else read.formed(viewed(scene), config).map(lambda shown: shown.plane)

    def place_plan(self, plan: TilePlan, identity: Identity, source: bpy.types.Scene, target: bpy.types.Scene, rasters: Option[tuple[Raster, Raster]], *, has_input: bool) -> Outcome[Restoring]:
        """Places offered effects and optional layer stack onto `target` with rollback restoration."""

        def placed_entries(scope: ExitStack) -> Outcome[None]:
            return place_offered(self.rows, scope, plan.offered, identity, target, rasters)

        with ExitStack() as scope:
            stack = (
                Ok(None)
                if plan.stack is None
                else self.stacks
                .to_result_with(lambda: Fault.of(Reason.ABSENT, self, member="layer stack service"))
                .bind(lambda bind: bind(identity))
                .bind(lambda service: service.previewed(scope, source, target, plan.stack, rasters, lead=has_input))
            )
            return stack.bind(lambda _: placed_entries(scope)).map(lambda _: restoring_scope(scope.pop_all()))

    # --- [DEMAND]

    def has_proxy(self, identity: Identity, scene: bpy.types.Scene, /) -> bool:
        """Whether the scene has a captured source render for picture previews."""
        return option.of_optional(self.states[identity].get(Handle.of(scene))).bind(lambda state: state.proxy).is_some()

    def proxy_key(self, identity: Identity, scene: bpy.types.Scene, /, *, slot: int | None = None) -> Option[ContentHash]:
        """Identity of the captured source and framing, optionally restricted to its native render slot."""
        return option.of_optional(self.states[identity].get(Handle.of(scene))).bind(lambda state: state.proxy).filter(lambda held: slot is None or held.slot == slot).map(lambda held: held.key)

    def sample(
        self, identity: Identity, scene: bpy.types.Scene, slot: str, record: Tiled, /, *, side: int, scale: EffectScale = EffectScale.BROAD, crop: Option[Region] = NOTHING
    ) -> Option[EffectPreview]:
        """Requests a picture preview (`BROAD` fit or `FINE` 1:1 crop) and returns it when ready; schedules event-driven queue if missing."""
        match side > 0 and self.has_proxy(identity, scene):
            case True:
                changed, _, found = self.states[identity][Handle.of(scene)].requests.wanting((Rank.ACTIVE, slot), (record, side, scale, crop))
                return self.requested(identity, found, changed=changed)
            case False:
                return NOTHING

    def released(self, identity: Identity, scene: bpy.types.Scene, slot: str, /) -> None:
        """Releases a picture preview and cancels its queued work."""
        self.states[identity][Handle.of(scene)].requests.held.pop((Rank.ACTIVE, slot), None)

    def icon(self, identity: Identity, scene: bpy.types.Scene, slot: str, record: Tiled, /, side: Option[int] = NOTHING, *, scale: EffectScale = EffectScale.BROAD) -> Option[int]:
        """Records the slot's tile at its side in pixels and returns its published icon, waking the event-driven queue on miss."""
        source = Handle.of(scene)
        changed, _token, _ = self.states[identity][source].requests.wanting((Rank.SHOWN, slot), (record, side.default_with(lambda: bpy.app.render_preview_size), scale, NOTHING))
        found = PREVIEWS[identity].get((self.states, (source, slot))).map(lambda preview: preview.icon_id)
        return self.requested(identity, found, changed=changed)

    def requested[T](self, identity: Identity, found: Option[T], /, *, changed: bool) -> Option[T]:
        """Schedules a changed or missing tile and returns any published value."""
        match changed, found:
            case True, _:
                PreviewQueue.invalidate(identity, feed=self.jobs)
            case False, Some():
                pass
            case False, _:
                PreviewQueue.wake(identity, feed=self.jobs)
        return found

    def jobs(self, identity: Identity, _context: bpy.types.Context) -> Outcome[tuple[Job, ...]]:
        """Returns jobs for current picture and icon requests that miss the preview cache."""
        sources, previews = self.states[identity], PREVIEWS[identity]
        live = retained(sources, bpy.data.scenes)

        def orphaned(slot: Hashable) -> bool:
            match slot:
                case (owner, (Handle(kind=bpy.types.Scene) as source, str())) if owner is self.states and source not in live:
                    return True
                case _:
                    return False

        erased = accumulated(previews.dropped(slot) for slot in tuple(previews.held) if orphaned(slot))
        requested = tuple(
            ((source, rank, slot), record, side, scale, crop, token)
            for source, state in sources.items()
            for (rank, slot), ((record, side, scale, crop), token, _) in state.requests.held.items()
            if side > 0 and (rank is Rank.SHOWN or state.proxy.is_some())
        )
        match requested:
            case ():
                return erased.map(lambda _: ())
            case _:
                pass
        config = PyOpenColorIO.GetCurrentConfig()
        config_key = config.getCacheID()
        working_space = bpy.data.colorspace.working_space
        revisions = REVISIONS[identity]
        lighting = PreviewLighting()

        @cache
        def context(source: Handle[bpy.types.Scene]) -> Outcome[FrameContext]:
            """Reads each live source and its immutable rendering inputs once per feed."""
            scene = live[source]
            proxy = sources[source].proxy
            time = None if proxy.is_some() else scene.frame_current_final
            return self.preview.engine(scene).map(lambda engine: (engine, viewed(scene), time, rate(scene), proxy.map(lambda held: held.key).to_optional()))

        @cache
        def routes(source: Handle[bpy.types.Scene]) -> tuple[RoutedEntry, ...]:
            """Reads a live source's candidate routes once per feed."""
            return self.routed(identity, live[source])

        @cache
        def input_at(source: Handle[bpy.types.Scene], side: int, scale: EffectScale, crop: Option[Region]) -> Outcome[Option[Proxy]]:
            return self.prepare_input(config, sources[source].proxy, side, scale=scale, crop=crop)

        def job(request: RequestedTile, demand: Hashable, world: Graph) -> tuple[Job, ...]:
            (source, rank, slot), side, scale, crop, token, plan, _ = request
            state = sources[source]
            scene = live[source]
            native_slot = self.states, (source, slot)
            location = rank, slot
            shown = PreviewKey.read(demand, side)
            tile_key = (
                Some(TileKey(l1_revision=revisions.revision(scene), effect_digest=demand, side=side, working_space=working_space, scale=scale))
                if rank is Rank.ACTIVE and isinstance(demand, bytes)
                else NOTHING
            )

            def published(plane: NDArray[numpy.float32], proxy: Option[Proxy]) -> Outcome[None]:
                match state.requests.held.get(location), rank:
                    case (_, current, _), Rank.SHOWN if current is token:
                        return previews.written(native_slot, shown, Some(shown.checkered(plane))).map(lambda _: None)
                    case (_, current, _), Rank.ACTIVE if current is token and isinstance(proxy, Some):
                        return effect_preview(demand, plane, proxy.value).bind(
                            lambda result: self.changed.fired(changed=state.requests.published(location, token, tile_key.map(lambda key: state.cache.put(key, result)).default_value(result)))
                        )
                    case _:
                        return Ok(None)

            def run() -> Outcome[None]:
                return input_at(source, side, scale, crop).bind(
                    lambda proxy: (
                        self.render_plan(identity, plan, side, scene, proxy, lighting, world).bind(lambda read: self.displayed(config, scene, read)).bind(lambda plane: published(plane, proxy))
                    )
                )

            match tile_key.bind(state.cache.get):
                case Some(cached):
                    identity.telemetry.faulted(self.changed.fired(changed=state.requests.published(location, token, cached)))
                    return ()
                case _:
                    ready = previews.read(native_slot, shown).is_some() if rank is Rank.SHOWN else state.requests.shown(location).filter(lambda held: held[1].key == demand).is_some()
                    return () if ready else (Job(place=(source, rank, slot), key=shown, rank=rank, run=run),)

        def keyed(plans: tuple[RequestedTile, ...], entries: tuple[bpy.types.SceneCompositorEffect, ...], world: Graph, read: tuple[Option[ContentHash], ...]) -> tuple[Job, ...]:
            hashes = dict(zip(entries, read[: len(entries)]))
            environment = reduce(
                lambda own, key: own.map2(lambda previous, digest: content_hash(PreviewLighting, previous, digest), key), read[len(entries) :], Some(content_hash(PreviewLighting, lighting))
            )
            return tuple(
                itertools.chain.from_iterable(
                    job(
                        request,
                        reduce(
                            lambda own, item: own.map2(lambda previous, digest: content_hash(EffectTiles, previous, digest), hashes[item.entry]),
                            plan.routed,
                            environment.map(lambda light: content_hash(EffectTiles, tuple(entry for _row, entry in plan.offered), plan.stack, captured_ctx, side, scale, crop, config_key, light)),
                        ).default_value(token),
                        world,
                    )
                    for request in plans
                    for _slot, side, scale, crop, token, plan, captured_ctx in (request,)
                )
            )

        def scheduled(plans: tuple[RequestedTile, ...], prepared: tuple[Graph, tuple[bpy.types.Image, ...]]) -> Outcome[tuple[Job, ...]]:
            entries = tuple(dict.fromkeys(item.entry for _slot, _side, _scale, _crop, _token, plan, _context in plans for item in plan.routed))
            return fingerprinted((*entries, *prepared[1])).map(partial(keyed, plans, entries, prepared[0]))

        def planned(slot: TileSlot, record: Tiled, side: int, scale: EffectScale, crop: Option[Region], token: object) -> tuple[Outcome[RequestedTile], tuple[Job, ...]]:
            result = context(slot[0]).bind(
                lambda captured_ctx: self.planned_tile(identity, live[slot[0]], record, routes(slot[0])).map(lambda plan: (slot, side, scale, crop, token, plan, captured_ctx))
            )
            return result, (Job(place=slot, key=token, rank=slot[1], run=lambda: result.map(lambda _: None)),) if result.is_error() else ()

        results = tuple(itertools.starmap(planned, requested))
        plans = tuple(plan for result, _ in results for plan in result.to_option().to_list())
        failed = tuple(job_item for _, jobs in results for job_item in jobs)
        return (joined(lambda _erased, staged: scheduled(plans, staged), erased, lighting.prepared()) if plans else erased.map(lambda _: ())).map(lambda jobs: (*jobs, *failed))

    # --- [REGISTRATION]

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Returns tile state, previews, event-driven feed, preview scene, and completed-render proxy capture."""

        def captured_cb(scene: bpy.types.Scene, config: PyOpenColorIO.Config) -> Outcome[Consume]:
            source = Handle.of(scene)
            time = scene.frame_current, scene.frame_subframe
            return FrameSize().bound(identity).bind(lambda frame: frame.rasters(scene)).map(lambda rasters: partial(consumed, source, rasters, time, config))

        def consumed(source: Handle[bpy.types.Scene], rasters: tuple[Raster, Raster], time: tuple[int, float], config: PyOpenColorIO.Config, completed: CompletedRender) -> Outcome[Option[str]]:
            widest = root_in(bpy.types.WindowManager, bpy.context).bind(
                lambda manager: option.of_optional(max((area.width for window in manager.windows for area in window.screen.areas), default=None))
            )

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
                return joined(lambda _cleared, answer: Ok(answer), cleared, outcome)

            def downscaled(file: ImageFile) -> Outcome[Option[str]]:
                def linear(encoding: Option[PyOpenColorIO.Processor]) -> Outcome[Proxy]:
                    return converted_image(config, PyOpenColorIO.ROLE_SCENE_LINEAR, file, source=encoding).bind(
                        lambda held: captured_scene_source(config, held.colorspace).map(
                            lambda processor: Proxy(
                                file=held,
                                encoding=processor,
                                data=msgspec.structs.replace(rasters[0], shape=(held.pixels.shape[0], held.pixels.shape[1])),
                                camera=rasters[1],
                                slot=completed.slot,
                                time=time,
                            )
                        )
                    )

                return completed.source_encoding.bind(linear).bind(lambda proxy: widest.map(proxy.fitted).default_value(Ok(proxy))).bind(stored)

            return completed.source().bind(downscaled).or_else_with(unrendered)

        def invalidated(scene: bpy.types.Scene, *_: object) -> Outcome[None]:
            seq.iter(lambda state: state.invalidated())(option.of_optional(self.states[identity].get(Handle.of(scene))).filter(lambda _: scene.session_uid not in INTERMEDIATES[identity]).to_list())
            return Ok(None)

        return (
            self.states,
            PREVIEWS,
            INTERMEDIATES,
            FrameSize.attachment,
            self.preview,
            PreviewFeed(feed=self.jobs),
            ResultRead(capture=captured_cb),
            DepsgraphHandler(handlers=bpy.app.handlers.depsgraph_update_post, body=partial(updated, (bpy.types.ID,), invalidated)),
            SceneHandler(handlers=bpy.app.handlers.frame_change_post, body=invalidated),
        )


class EntryTile(ConditionalRow, frozen=True, kw_only=True):
    """Tile of the output a compositor entry holder leaves, as wide as a panel in its region up to the height Blender opens a preview at."""

    tiles: EffectTiles

    def acquisitions(self, _identity: Identity, /) -> Acquisitions:
        """Returns the tiles rendering the output."""
        return (self.tiles,)

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Returns the draw recording the entry output's tile at panel width, bounded by the preview height, and drawing its published icon."""

        def shown(layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
            match holder, context.region:
                case bpy.types.SceneCompositorEffect(id_data=bpy.types.Scene() as scene, name=name), bpy.types.Region(width=width):
                    metrics = Metrics.read()
                    side = min(width - 2.0 * metrics.margin, metrics.preview)
                    seq.iter(lambda icon: layout.template_icon(icon_value=icon, scale=side / metrics.unit))(self.tiles.icon(identity, scene, f"entry {name}", name, Some(round(side))).to_list())
                case _:
                    pass

        return Ok(shown)


# --- [OPERATIONS] -----------------------------------------------------------------------


def place_offered(
    rows: OfferedEffects, scope: ExitStack, offered: tuple[tuple[CompositorEffect, Valued[Entry]], ...], identity: Identity, target: bpy.types.Scene, rasters: Option[tuple[Raster, Raster]]
) -> Outcome[None]:
    """Places offered entries and scopes each new entry before restoring its input values."""

    def valued(row: CompositorEffect, entry: Valued[Entry]) -> Outcome[None]:
        def scoped(held: bpy.types.SceneCompositorEffect) -> Outcome[None]:
            scope.callback(lambda name: identity.telemetry.faulted(rows.removed(identity, target, name)), held.name)
            return entry.rebased("").map(lambda values: restored(identity, held, values).map(lambda _: None)).default_value(Ok(None))

        return rows.placed(identity, target, row, entry.structure, rasters=rasters).bind(scoped)

    return accumulated(itertools.starmap(valued, offered)).map(lambda _: None)


def restoring_scope(scope: ExitStack) -> Restoring:
    """Wraps an `ExitStack` close into a `Restoring` callback."""

    def close_scope() -> Outcome[None]:
        scope.close()
        return Ok(None)

    return close_scope


def effect_preview(key: Hashable, pixels: NDArray[numpy.float32], proxy: Proxy) -> Outcome[EffectPreview]:
    """Validates preview RGBA shape against `proxy.data.shape` and freezes the pixel array."""
    if pixels.shape != (*proxy.data.shape, 4):
        return Error(Fault.of(Reason.OUTSIDE, EffectPreview, pixels.shape, member=f"RGBA preview with source extent {proxy.data.shape}"))
    pixels.setflags(write=False)
    return Ok(EffectPreview(key=key, pixels=pixels, data=proxy.data, camera=proxy.camera))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["EffectPreview", "EffectTiles", "EntryTile", "TileCache", "TileKey", "Tiled"]
