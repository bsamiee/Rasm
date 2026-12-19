"""Bounded LRU effect tile cache (with 1:1 EffectScale.FINE crop mode), effect tiles, and Geometry Nodes preview thumbnails."""

from collections import Counter, defaultdict, OrderedDict
from collections.abc import Callable, Hashable, Mapping
from contextlib import ExitStack, nullcontext
from functools import cache, cached_property, partial, reduce
import itertools
from itertools import groupby
import math
import os
from pathlib import Path
from typing import Annotated, ClassVar, Final, Self

from bl_ui.space_node import NODE_MT_context_menu
import bpy
from expression import Error, NOTHING, Ok, Option, option, Some, try_downcast
from expression.collections import seq
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO

from rasm.imaging.color.processors import captured_scene_source, converted_image, DisplayView
from rasm.imaging.files.buffers import Depth
from rasm.imaging.files.images import Format, ImageFile, read_file, Storage
from rasm.imaging.geometry.frames import Raster, Region
from rasm.records import accumulated, combined, content_hash, ContentHash, Fault, Faults, joined, Outcome, Reason, removed, Retention, typed

from ...commands.invocations import Save
from ...commands.keymaps import Chord, Keymap
from ...commands.operators import Answer, Call, Done, Empty, Operator, Placement, tallied, Unchanged
from ...data.ids.ids import Handle, retained
from ...data.ids.images import loaded, Tag
from ...data.lifecycle.events import updated
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import Acquisitions, DepsgraphHandler, Resource, SceneHandler, UnitHandler
from ...data.rna.conditions import Present, Setting
from ...data.rna.descriptors import Descriptor, written
from ...data.rna.paths import root_in, rooted, Struct
from ...data.rna.snapshots import Snapshot
from ...nodes.graph import Graph
from ...ui.drawing.canvas import Align, Canvas, DrawType, FontStyle, Rect
from ...ui.drawing.handlers import Drawing, Overlay, Signal
from ...ui.elements.menus import Append
from ...ui.layout.members import Member
from ...ui.layout.rows import ConditionalRow, Layout, OperatorButton, Property, Row, RowDraw
from ...ui.layout.sections import Section
from ...ui.layout.values import Store
from ...ui.resources.previews import PreviewKey, PREVIEWS, Textures
from ...ui.resources.theme import display_color, Metrics, Spacing
from ...ui.screens.areas import AreaQuery, areas, Located, view_scale
from ..color.spaces import viewed
from ..compositor.catalog import OfferedEffects
from ..compositor.effects import captured, CompositorEffect, CompositorRecord, EffectScale, Enabled, Entry, restored
from ..compositor.optics import rate
from ..compositor.recipes import Valued
from ..compositor.stacks import LayerStack, LayerStackService, stacked_by
from ..outputs.framing import FrameSize
from ..outputs.results import CompletedRender, Consume, INTERMEDIATES, ResultRead
from .fingerprints import CLAY, Editor, enclosing, fingerprinted, hot_fingerprint, HotFingerprint, Position, PreviewTarget, RenderKind, SETTING, SWATCH, targets
from .queue import Demands, Job, Latest, PreviewFeed, PreviewQueue, Rank
from .runtime import lighting_for, NODE_PREVIEWS, NodePreviews, PreviewLighting, PreviewScene, PreviewStack, Readback, rendered, Restoring, RoutedEntry, Staging

# --- [TYPES] ----------------------------------------------------------------------------

type Tiled = Valued[Entry | LayerStack] | str | tuple[Valued[Entry], ...]
type TileSlot = tuple[Handle[bpy.types.Scene], Rank, str]
type FrameContext = tuple[Snapshot, DisplayView, float | None, float, ContentHash | None]
type TileRequest = tuple[Tiled, int, EffectScale, Option[Region]]
type RequestedTile = tuple[TileSlot, int, EffectScale, Option[Region], object, TilePlan, FrameContext, HotFingerprint]

# --- [CONSTANTS] ------------------------------------------------------------------------

THUMBNAIL_SUFFIX: Final = ".exr"
THUMBNAIL_SUFFIXES: Final[tuple[str, *tuple[str, ...]]] = (THUMBNAIL_SUFFIX, *(suffix for row in Format.writable() for suffix in row.suffixes))
ACTIVE_NODE: Final = Member(root=bpy.types.SpaceNodeEditor, path=("edit_tree", "nodes", "active"))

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

    __slots__ = ("capacity", "entries")

    def __init__(self, *, capacity: int = 256) -> None:
        """Initializes an empty bounded LRU cache."""
        self.capacity = max(1, capacity)
        self.entries: OrderedDict[TileKey, EffectPreview] = OrderedDict()

    def get(self, key: TileKey) -> Option[EffectPreview]:
        """Returns cached preview on hit, promoting it to most-recently-used."""
        found = self.entries.get(key)
        if found is None:
            return NOTHING
        self.entries.move_to_end(key)
        return Some(found)

    def put(self, key: TileKey, preview: EffectPreview) -> EffectPreview:
        """Inserts preview and evicts least-recently-used entries beyond capacity."""
        self.entries[key] = preview
        self.entries.move_to_end(key)
        if len(self.entries) > self.capacity:
            overflow = len(self.entries) - self.capacity

            def evict(_: int) -> None:
                self.entries.popitem(last=False)

            seq.iter(evict)(range(overflow))
        return preview

    def clear(self) -> None:
        """Clears all cached tile entries."""
        self.entries.clear()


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


class Cell(msgspec.Struct, frozen=True, kw_only=True):
    """Node thumbnail cell."""

    node: str
    key: Hashable
    label: str
    value: Option[float] = NOTHING


class ThumbnailSettings(msgspec.Struct, frozen=True, kw_only=True):
    """Settings a thumbnail's content hash covers."""

    kind: RenderKind
    socket: str
    engine: Snapshot
    size: int
    lighting: PreviewLighting
    view: DisplayView
    frame: tuple[float, ...]
    host: tuple[tuple[int, ...], bytes]
    config: str


class ThumbnailExport(bpy.types.PropertyGroup):
    """Exported thumbnail size and image load after write."""

    size: Annotated[int, bpy.props.IntProperty(name="Size", description="Image side in pixels", subtype="PIXEL", min=256, max=2048, default=512)]
    opened: Annotated[bool, bpy.props.BoolProperty(name="Open Image", description="Load written image", default=True)]


# --- [SERVICES] -------------------------------------------------------------------------


class TileState:
    """Render proxy per source scene, bounded LRU tile cache, last L1 fingerprint, and active tile requests."""

    __slots__ = ("cache", "last_l1", "proxy", "requests")

    def __init__(self) -> None:
        """Holds no proxy, empty bounded LRU cache, and no request."""
        self.proxy: Option[Proxy] = NOTHING
        self.cache: TileCache = TileCache()
        self.last_l1: Option[HotFingerprint] = NOTHING
        self.requests: Latest[tuple[Rank, str], TileRequest, EffectPreview] = Latest()

    def invalidated(self, *, source_changed: bool = False) -> None:
        """Retires stale completions, drops LRU cache on source change, and requeues active requests."""
        self.last_l1 = NOTHING
        if source_changed:
            self.cache.clear()
        self.requests.held = {slot: (request, object(), NOTHING if source_changed else preview) for slot, (request, _, preview) in self.requests.held.items() if slot[0] is Rank.ACTIVE}


class NodeState:
    """Per-package target demands and editor cells."""

    __slots__ = ("cells", "demands")

    def __init__(self) -> None:
        """Holds no demand or cell."""
        self.demands: Demands[PreviewTarget] = Demands()
        self.cells: dict[Editor, tuple[Cell, ...]] = {}


NODE_STATES: Final = Resource[NodeState](made=lambda _identity: nullcontext(NodeState()), renewed=Some(lambda _held: NodeState()))
NODE_TEXTURES: Final = Resource[Textures[Option[float]]](made=lambda _identity: nullcontext(Textures()))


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
                        return joined(lambda structure, values: Ok((Valued(structure=structure, values=values),)), closing.read(identity, live), captured(identity, live))
                    case None:
                        return closing.seeded(scene).map(lambda seed: (Valued(structure=Entry(record=seed)),))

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
                        return offered((Valued(structure=entry, values=record.values, prefix=record.prefix, enables=record.enables),), kept)
                    case structure:
                        return typed(LayerStack, record, structure).bind(
                            lambda stack: offered(
                                (),
                                tuple(item for item in routed if stacked_by(identity, item.entry.node_group).is_none()),
                                Valued(structure=stack, values=record.values, prefix=record.prefix, enables=record.enables),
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
        if not self.has_proxy(identity, scene) or side <= 0:
            return NOTHING
        changed, _token, found = self.states[identity][Handle.of(scene)].requests.wanting((Rank.ACTIVE, slot), (record, side, scale, crop))
        if changed:
            PreviewQueue.invalidate(identity, feed=self.jobs)
        elif found.is_none():
            PreviewQueue.wake(identity, feed=self.jobs)
        return found

    def released(self, identity: Identity, scene: bpy.types.Scene, slot: str, /) -> None:
        """Releases a picture preview and cancels its queued work."""
        self.states[identity][Handle.of(scene)].requests.held.pop((Rank.ACTIVE, slot), None)

    def icon(self, identity: Identity, scene: bpy.types.Scene, slot: str, record: Tiled, /, side: Option[int] = NOTHING, *, scale: EffectScale = EffectScale.BROAD) -> Option[int]:
        """Records the slot's tile at its side in pixels and returns its published icon, waking the event-driven queue on miss."""
        source = Handle.of(scene)
        changed, _token, _ = self.states[identity][source].requests.wanting((Rank.SHOWN, slot), (record, side.default_with(lambda: bpy.app.render_preview_size), scale, NOTHING))
        found = PREVIEWS[identity].get((self.states, (source, slot))).map(lambda preview: preview.icon_id)
        if changed:
            PreviewQueue.invalidate(identity, feed=self.jobs)
        elif found.is_none():
            PreviewQueue.wake(identity, feed=self.jobs)
        return found

    def jobs(self, identity: Identity, _context: bpy.types.Context) -> Outcome[tuple[Job, ...]]:
        """Returns jobs for current picture and icon requests, using L1 hot fingerprints before L2 hashing and bounded LRU caching."""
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
        lighting = PreviewLighting()

        @cache
        def hot_for(source: Handle[bpy.types.Scene]) -> HotFingerprint:
            return hot_fingerprint(live[source])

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
            (source, rank, slot), side, scale, crop, token, plan, _, hot = request
            state = sources[source]
            scene = live[source]
            native_slot = self.states, (source, slot)
            location = rank, slot
            shown = PreviewKey.read(demand, side)
            tile_key = Some(TileKey(l1_revision=hot.revision, effect_digest=demand, side=side, working_space=hot.working_space, scale=scale)) if isinstance(demand, bytes) else NOTHING

            if rank is Rank.ACTIVE:
                match tile_key.bind(state.cache.get):
                    case Some(cached_preview):
                        if state.requests.published(location, token, cached_preview):
                            identity.telemetry.faulted(self.changed.fired())
                        return ()
                    case _:
                        pass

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
                    for _slot, side, scale, crop, token, plan, captured_ctx, _hot in (request,)
                )
            )

        def scheduled(plans: tuple[RequestedTile, ...], prepared: tuple[Graph, tuple[bpy.types.Image, ...]]) -> Outcome[tuple[Job, ...]]:
            entries = tuple(dict.fromkeys(item.entry for _slot, _side, _scale, _crop, _token, plan, _context, _hot in plans for item in plan.routed))
            return fingerprinted((*entries, *prepared[1])).map(partial(keyed, plans, entries, prepared[0]))

        def planned(slot: TileSlot, record: Tiled, side: int, scale: EffectScale, crop: Option[Region], token: object) -> tuple[Outcome[RequestedTile], tuple[Job, ...]]:
            hot = hot_for(slot[0])
            sources[slot[0]].last_l1 = Some(hot)
            result = context(slot[0]).bind(
                lambda captured_ctx: self.planned_tile(identity, live[slot[0]], record, routes(slot[0])).map(lambda plan: (slot, side, scale, crop, token, plan, captured_ctx, hot))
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


class NodeThumbnails(msgspec.Struct, frozen=True, kw_only=True):
    """Drawn part placing cells beside nodes."""

    draw_type: ClassVar[DrawType] = "POST_VIEW"
    identity: Identity

    def read(self, _metrics: Metrics, /) -> Outcome[Option[tuple[NodePreviews, tuple[Cell, ...]]]]:
        """Reads the node preview preference and editor cells while previews show."""
        match bpy.context.space_data, bpy.context.scene:
            case bpy.types.SpaceNodeEditor() as space, bpy.types.Scene() as scene:
                return NODE_PREVIEWS.read(self.identity).bind(
                    lambda settings: (
                        Editor.of(space, scene).map(lambda editor: editor.map(lambda found: (settings, NODE_STATES[self.identity].cells.get(found, ())))) if settings.enabled else Ok(NOTHING)
                    )
                )
            case _:
                return Ok(NOTHING)

    def drawn(self, state: tuple[NodePreviews, tuple[Cell, ...]], canvas: Canvas) -> None:
        """Draws cells beside nodes, active node grid last."""
        (settings, shown), metrics = state, canvas.metrics
        theme, style = metrics.preferences.themes[0], metrics.preferences.ui_styles[0].widget
        cache_tex, points, pad, gap, checker = NODE_TEXTURES[self.identity], metrics.font(style), metrics.spaced(Spacing.BUTTON_Y), metrics.spaced(Spacing.TEMPLATE), metrics.checker()
        position = Position[settings.position]

        def cell(item: Cell, rect: Rect, *, labeled: bool, view: bpy.types.View2D) -> None:
            inner = Rect(x=rect.x + pad, y=rect.y + pad, width=rect.width - 2 * pad, height=rect.height - 2 * pad)
            center = (rect.x + rect.width / 2, rect.y + rect.height / 2)
            canvas.frame(rect, fill=display_color(theme.node_editor.node_backdrop), edge=display_color(theme.node_editor.wire), radius=0.0)
            match settings.checker:
                case True:
                    canvas.checkered(inner, checker)
                case False:
                    pass
            seq.iter(lambda held: canvas.picture(held[0], inner, blend="ALPHA_PREMULT"))(cache_tex.shown(item.key).to_list())
            seq.iter(lambda text: canvas.label(text, at=center, color=canvas.theme.text_hi, style=FontStyle(size=style, align=Align.CENTER)))(
                item.value.filter(lambda _: settings.show_values).map(lambda value: f"{value:.4g}").filter(lambda text: canvas.measured(text, FontStyle(size=points))[0] <= inner.width).to_list()
            )
            match labeled:
                case True:
                    canvas.clipped(rect, lambda: canvas.label(item.label, at=(inner.x, inner.y), color=canvas.theme.text, style=FontStyle(size=points)), view=Some(view))
                case False:
                    pass

        def grid(node: bpy.types.Node, cells: tuple[Cell, ...], grown: float, view: bpy.types.View2D) -> None:
            columns, scale = 2 if len(cells) > 1 else 1, metrics.scale
            left, top = node.location_absolute[0] * scale, node.location_absolute[1] * scale
            side = node.width * scale * settings.scale * grown / columns
            width, height = side * columns, side * math.ceil(len(cells) / columns)
            match position:
                case Position.ABOVE:
                    x, y = left, top + gap
                case Position.BELOW:
                    x, y = left, top - node.dimensions[1] - gap - height
                case Position.LEFT:
                    x, y = left - gap - width, top - height
                case Position.RIGHT:
                    x, y = left + node.dimensions[0] + gap, top - height
            seq.iter(lambda pair: cell(pair[0], pair[1], labeled=columns > 1, view=view))(
                (item, Rect(x=x + (index % columns) * side, y=y + height - (index // columns + 1) * side, width=side, height=side)) for index, item in enumerate(cells)
            )

        match canvas.space, bpy.context.region:
            case bpy.types.SpaceNodeEditor(edit_tree=bpy.types.NodeTree() as tree), bpy.types.Region() as region:
                pass
            case _:
                return

        def name(item: Cell) -> str:
            return item.node

        cells = {node: tuple(items) for node, items in groupby(sorted(shown, key=name), key=name)}
        active = tuple(option.of_optional(tree.nodes.active).filter(lambda _: settings.use_enlarge).to_list())
        seq.iter(lambda node: grid(node, cells[node.name], settings.enlarge if node in active else 1.0, region.view2d))(
            node for node in (*tuple(node for node in tree.nodes if node not in active), *active) if node.name in cells and node.width * metrics.scale >= metrics.unit / 2
        )


class NodePreview(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Per-node preview controls and drawing for Geometry Nodes editors."""

    # --- [STATE]

    retention: Option[Callable[[Identity], Outcome[Retention]]] = NOTHING
    preview: PreviewScene = PreviewScene()
    signal: Signal = msgspec.field(default_factory=Signal)
    key: ClassVar[Key] = NODE_PREVIEWS.key
    condition: ClassVar[Setting] = Setting(descriptor=Descriptor.of(bpy.types.SpaceNodeEditor, ("tree_type",), bpy.types.EnumProperty), accepted=(bpy.types.GeometryNodeTree.__name__,))

    # --- [COMMANDS]

    @cached_property
    def toggle(self) -> Operator[Empty]:
        """Command toggling node editor thumbnails."""
        return Operator(form=Empty, options=frozenset(), condition=Some(self.condition), run=self.toggle_node_previews)

    @cached_property
    def enlarge(self) -> Operator[Empty]:
        """Command toggling the larger active node thumbnail."""
        return Operator(form=Empty, options=frozenset(), condition=Some(self.condition), run=self.enlarge_node_preview)

    @cached_property
    def refresh(self) -> Operator[Empty]:
        """Command rendering every thumbnail again."""
        return Operator(form=Empty, options=frozenset(), condition=Some(self.condition), run=self.refresh_node_previews)

    @cached_property
    def clear(self) -> Operator[Empty]:
        """Command removing cached and stored thumbnails."""
        return Operator(form=Empty, options=frozenset(), condition=Some(self.condition), run=self.clear_node_previews)

    @cached_property
    def export(self) -> Operator[ThumbnailExport]:
        """Command writing the active node thumbnail to an image file."""
        active = Present(descriptor=Descriptor.of(ACTIVE_NODE.root, ACTIVE_NODE.path, bpy.types.PointerProperty))
        return Operator(form=ThumbnailExport, options=frozenset(), condition=Some(self.condition & active), invoke=Some(Save(extensions=lambda _: THUMBNAIL_SUFFIXES)), run=self.export_node_preview)

    def flipped(self, call: Call[Empty], change: Callable[[NodePreviews], Outcome[object]]) -> Outcome[Answer]:
        """Writes the change into the preference and refreshes thumbnails."""
        return NODE_PREVIEWS.read(call.identity).bind(change).bind(lambda _: self.signal.fired()).map(lambda _: PreviewQueue.invalidate(call.identity, feed=self.jobs)).map(lambda _: Done())

    def toggle_node_previews(self, call: Call[Empty]) -> Outcome[Answer]:
        """Toggle node editor thumbnails."""
        return self.flipped(call, lambda held: written(held, ("enabled",), not held.enabled))

    def enlarge_node_preview(self, call: Call[Empty]) -> Outcome[Answer]:
        """Toggle the larger active node thumbnail on top."""
        return self.flipped(call, lambda held: written(held, ("use_enlarge",), not held.use_enlarge))

    def refresh_node_previews(self, call: Call[Empty]) -> Outcome[Answer]:
        """Render every thumbnail again."""
        return self.rerendered(call.identity).map(lambda _: Done())

    def clear_node_previews(self, call: Call[Empty]) -> Outcome[Answer]:
        """Empty texture cache, held values, and previews folder, then render every thumbnail again."""
        return thumbnail_paths(call.identity).bind(lambda files: self.rerendered(call.identity, Some(files)).map(lambda _: Done(notes=(("INFO", f"Removed {len(files)} stored thumbnails"),))))

    def export_node_preview(self, call: Call[ThumbnailExport]) -> Outcome[Answer]:
        """Write the active node thumbnail to an image file in the scene display space."""
        shown = joined(
            lambda space_node_editor, scene: Editor.of(space_node_editor, scene).bind(
                lambda editor: editor.bind(
                    lambda held: option.of_optional(space_node_editor.edit_tree).bind(lambda tree: option.of_optional(tree.nodes.active).map(lambda node: (held, tree, node)))
                ).to_result_with(partial(Fault.of, Reason.ABSENT, "SpaceNodeEditor.edit_tree.nodes", member="active"))
            ),
            rooted(bpy.types.SpaceNodeEditor, call.context),
            rooted(bpy.types.Scene, call.context),
        )

        def chosen(editor: Editor, tree: bpy.types.NodeTree, node: bpy.types.Node, settings: NodePreviews) -> Outcome[PreviewTarget]:
            return targets(call.identity, editor, tree, settings).bind(
                lambda found: option.of_optional(next((target for source, _socket, target in found if source == node), None)).to_result_with(
                    partial(Fault.of, Reason.ABSENT, tree.nodes, member=node.name)
                )
            )

        def wrote(target: PreviewTarget, settings: NodePreviews) -> Outcome[Path]:
            path = call.paths[0]
            lighting = lighting_for(target.kind, settings.lighting)
            return joined(
                lambda staged, depth: rendered(call.identity, self.preview, target, call.properties.size, lighting, staged[0]).bind(
                    lambda readback: ImageFile(pixels=readback.plane, colorspace=readback.colorspace).written(path, Storage(depth=depth.depths[-1]), {}, PyOpenColorIO.GetCurrentConfig())
                ),
                lighting.prepared(),
                Format.of(path),
            )

        return (
            joined(lambda shown_parts, node_previews: chosen(*shown_parts, node_previews).bind(lambda target: wrote(target, node_previews)), shown, NODE_PREVIEWS.read(call.identity))
            .bind(lambda name: loaded(str(name), Tag()).map(lambda _: name) if call.properties.opened else Ok(name))
            .map(lambda name: Done.wrote((name,)))
        )

    # --- [THUMBNAILS]

    def thumbnailed(self, identity: Identity, target: PreviewTarget, demand: Hashable, size: int, kept: frozenset[Hashable], limit: int, lighting: PreviewLighting, world: Graph) -> Outcome[None]:
        """Renders a target into texture cache and previews folder, its uniform value held and stored as a typed header attribute."""
        state, config = NODE_STATES[identity], PyOpenColorIO.GetCurrentConfig()

        def pruned() -> Outcome[None]:
            return (
                thumbnail_paths(identity)
                .bind(
                    lambda paths: catch(lambda: sorted(paths, key=lambda path: path.stat().st_mtime), exception=OSError)().map_error(partial(Fault.of, Reason.UNREADABLE, thumbnail_folder(identity)))
                )
                .bind(lambda found: accumulated(removed(path) for path in found[:-limit]))
                .map(lambda _: None)
            )

        def stored(readback: Readback, name: str) -> Outcome[None]:
            number = readback.uniform

            def written_file(digest: ContentHash) -> Outcome[None]:
                header = OpenImageIO.ImageSpec()
                seq.iter(lambda held: header.attribute(name, held))(number.to_list())
                return (
                    ImageFile(pixels=readback.plane, colorspace=readback.colorspace, header=header)
                    .written(thumbnail_file(identity, digest), Storage(depth=Depth.HALF), {}, config)
                    .bind(lambda _: pruned())
                )

            return (
                NODE_TEXTURES[identity]
                .stored(demand, readback.plane, limit, kept, metadata=number)
                .bind(lambda _: written_file(demand) if isinstance(demand, bytes) else Ok(None))
                .bind(lambda _: self.signal.fired())
                if state.demands.holds(target, demand)
                else Ok(None)
            )

        return rendered(identity, self.preview, target, size, lighting, world).bind(lambda readback: stored(readback, identity.identifier(PreviewScene.value)))

    # --- [FEED]

    def jobs(self, identity: Identity, context: bpy.types.Context) -> Outcome[tuple[Job, ...]]:
        """Writes editor cells and returns a job per target key neither cache nor folder holds."""
        state, metrics = NODE_STATES[identity], Metrics.read()
        inventory = cache(lambda: thumbnail_paths(identity).map(frozenset[Path]))
        views: dict[Editor, tuple[bpy.types.Scene, bpy.types.SpaceNodeEditor, bpy.types.NodeTree, list[Located]]] = {}

        def located(found: Located) -> Outcome[None]:
            match found.area.spaces.active:
                case bpy.types.SpaceNodeEditor(edit_tree=bpy.types.NodeTree() as tree) as space if self.condition.holds(context, Some(space)):

                    def kept(editors: Option[Editor]) -> None:
                        seq.iter(lambda at: seq.iter(lambda editor: views.setdefault(editor, (found.window.scene, space, tree, []))[3].append(at))(editors.to_list()))(
                            found.within().to_option().to_list()
                        )

                    return Editor.of(space, found.window.scene).map(kept)
                case _:
                    return Ok(None)

        @cache
        def source(item: Handle[bpy.types.Object], modifier: str) -> Outcome[Option[ContentHash]]:
            """Reads each source's upstream content once in this feed."""
            return item.resolve().bind(lambda held: fingerprinted(held, before_modifier=Some(modifier)))

        def keyed(
            node: bpy.types.Node,
            target: PreviewTarget,
            basis: ThumbnailSettings,
            nested_nodes: tuple[bpy.types.Node, ...],
            images: tuple[bpy.types.Image, ...],
            hashes: Mapping[bpy.types.Node | bpy.types.Image, Option[ContentHash]],
        ) -> Outcome[Option[ContentHash]]:
            return source(target.editor.item, target.editor.modifier).map(
                lambda upstream: reduce(
                    lambda own, key: own.map2(lambda held, current: content_hash(PreviewTarget, held, current), key),
                    (*tuple(hashes[parent] for parent in nested_nodes), *tuple(hashes[image] for image in images), upstream),
                    hashes[node].map(lambda own: content_hash(PreviewTarget, basis, own)),
                )
            )

        def restored_file(key: ContentHash, path: Path, config: PyOpenColorIO.Config, name: str, limit: int, kept: frozenset[Hashable]) -> Outcome[None]:
            def cached(image: ImageFile) -> Outcome[None]:
                number = option.of_optional(try_downcast(float, image.header.getattribute(name)))
                return (
                    NODE_TEXTURES[identity]
                    .stored(key, image.pixels, limit, kept, metadata=number)
                    .bind(lambda _: catch(os.utime, exception=OSError)(path).map_error(partial(Fault.of, Reason.UNWRITABLE, path)))
                    .map(lambda _: None)
                )

            return read_file(path, config).bind(cached)

        def planned(settings: NodePreviews, config: PyOpenColorIO.Config, name: str) -> Outcome[tuple[Job, ...]]:
            host, cache_id = (bpy.app.version, bpy.app.build_hash), config.getCacheID()
            scale = settings.scale

            @cache
            def prepared(kind: RenderKind) -> Outcome[tuple[PreviewLighting, Graph, tuple[bpy.types.Image, ...]]]:
                lighting = lighting_for(kind, settings.lighting)
                return lighting.prepared().map(lambda found: (lighting, *found))

            @cache
            def scene_values(scene: bpy.types.Scene) -> Outcome[tuple[Snapshot, DisplayView, tuple[float, ...]]]:
                """Reads the native rendering basis once per source scene."""
                return self.preview.engine(scene).map(lambda engine: (engine, viewed(scene), (scene.frame_current_final, rate(scene)) if settings.frames else ()))

            def demanded(
                node: bpy.types.Node,
                target: PreviewTarget,
                size: int,
                nested_nodes: tuple[bpy.types.Node, ...],
                scene: bpy.types.Scene,
                lighting: tuple[PreviewLighting, Graph, tuple[bpy.types.Image, ...]],
                hashes: Mapping[bpy.types.Node | bpy.types.Image, Option[ContentHash]],
            ) -> Outcome[Hashable]:
                return (
                    scene_values(scene)
                    .bind(
                        lambda values: keyed(
                            node,
                            target,
                            ThumbnailSettings(kind=target.kind, socket=target.socket, engine=values[0], size=size, lighting=lighting[0], view=values[1], frame=values[2], host=host, config=cache_id),
                            nested_nodes,
                            lighting[2],
                            hashes,
                        )
                    )
                    .map(partial(state.demands.demanded, target))
                )

            def viewed_in(
                editor: Editor, scene: bpy.types.Scene, space: bpy.types.SpaceNodeEditor, tree: bpy.types.NodeTree, locations: list[Located]
            ) -> Outcome[tuple[tuple[bpy.types.Node, bpy.types.NodeSocket, PreviewTarget, int, tuple[bpy.types.Node, ...], bpy.types.Scene, Rank], ...]]:
                def rows(
                    nested_nodes: tuple[bpy.types.Node, ...], found: tuple[tuple[bpy.types.Node, bpy.types.NodeSocket, PreviewTarget], ...]
                ) -> tuple[tuple[bpy.types.Node, bpy.types.NodeSocket, PreviewTarget, int, tuple[bpy.types.Node, ...], bpy.types.Scene, Rank], ...]:
                    counts, active = Counter(target.node for _node, _socket, target in found), tree.nodes.active

                    def each(
                        node: bpy.types.Node, socket: bpy.types.NodeSocket, target: PreviewTarget
                    ) -> tuple[bpy.types.Node, bpy.types.NodeSocket, PreviewTarget, int, tuple[bpy.types.Node, ...], bpy.types.Scene, Rank]:
                        size = round(node.width * metrics.scale * scale / (2 if counts[target.node] > 1 else 1))
                        location = node.location_absolute
                        rank = (
                            Rank.ACTIVE
                            if node.select or node == active
                            else Rank.SHOWN
                            if any(
                                0 <= column < region.width and 0 <= row < region.height
                                for at in locations
                                for region in at.region.to_list()
                                for factor in (view_scale(at.area),)
                                for column, row in (map(int, region.view2d.view_to_region(location.x * factor, location.y * factor, clip=False)),)
                            )
                            else Rank.REST
                        )
                        return node, socket, target, size, nested_nodes, scene, rank

                    return tuple(itertools.starmap(each, found))

                return combined(rows, enclosing(space), targets(identity, editor, tree, settings))

            def hashed(candidates: tuple[tuple[bpy.types.Node, bpy.types.NodeSocket, PreviewTarget, int, tuple[bpy.types.Node, ...], bpy.types.Scene, Rank], ...]) -> Outcome[tuple[Job, ...]]:
                roots = tuple(dict.fromkeys(root for node, _socket, _target, _size, nested_nodes, _scene, _rank in candidates for root in (node, *nested_nodes)))

                def ready(
                    lighting: Mapping[RenderKind, tuple[PreviewLighting, Graph, tuple[bpy.types.Image, ...]]], hashes: Mapping[bpy.types.Node | bpy.types.Image, Option[ContentHash]]
                ) -> Outcome[tuple[Job, ...]]:
                    return accumulated(
                        demanded(node, target, size, nested_nodes, scene, lighting[target.kind], hashes).map(lambda demand: (socket, target, size, demand, rank))
                        for node, socket, target, size, nested_nodes, scene, rank in candidates
                    ).bind(partial(scheduled, lighting))

                def read(lighting: Mapping[RenderKind, tuple[PreviewLighting, Graph, tuple[bpy.types.Image, ...]]]) -> Outcome[tuple[Job, ...]]:
                    subjects: tuple[bpy.types.Node | bpy.types.Image, ...] = (*roots, *tuple(dict.fromkeys(image for _lighting, _world, images in lighting.values() for image in images)))
                    return fingerprinted(subjects).bind(lambda digests: ready(lighting, dict(zip(subjects, digests))))

                return accumulated(prepared(kind).map(lambda found: (kind, found)) for kind in dict.fromkeys(target.kind for _node, _socket, target, _size, _nested, _scene, _rank in candidates)).bind(
                    lambda lighting: read(dict(lighting))
                )

            def scheduled(
                lighting: Mapping[RenderKind, tuple[PreviewLighting, Graph, tuple[bpy.types.Image, ...]]], plans: tuple[tuple[bpy.types.NodeSocket, PreviewTarget, int, Hashable, Rank], ...]
            ) -> Outcome[tuple[Job, ...]]:
                state.demands.held = {target: demand for _socket, target, _size, demand, _rank in plans}
                kept = frozenset(demand for *_, demand, held in plans if held is not Rank.REST)

                def shown(ready: frozenset[Hashable]) -> Outcome[tuple[Job, ...]]:
                    cells = {
                        editor: tuple(
                            Cell(node=target.node, key=demand, label=socket.name, value=option.of_optional(NODE_TEXTURES[identity].held.get(demand)).bind(lambda held: held[1]))
                            for socket, target, _size, demand, _rank in group
                        )
                        for editor, group in itertools.groupby(plans, key=lambda plan: plan[1].editor)
                    }
                    changed, state.cells = cells != state.cells, cells
                    return self.signal.fired(changed=changed).map(
                        lambda _: tuple(
                            Job(place=target, key=demand, rank=rank, run=partial(self.thumbnailed, identity, target, demand, size, kept, settings.limit, light, world), playback=settings.frames)
                            for _socket, target, size, demand, rank in plans
                            if demand not in ready
                            for light, world, _images in (lighting[target.kind],)
                        )
                    )

                return (
                    accumulated(
                        Ok(Some(key))
                        if key in NODE_TEXTURES[identity].held
                        else (
                            inventory().bind(
                                lambda files: restored_file(key, path, config, name, settings.limit, kept).map(lambda _: Some(key)) if (path := thumbnail_file(identity, key)) in files else Ok(NOTHING)
                            )
                            if isinstance(key, bytes)
                            else Ok(NOTHING)
                        )
                        for key in dict.fromkeys(demand for *_, demand, _rank in plans)
                    )
                    .map(lambda parts: frozenset(key for part in parts for key in part.to_list()))
                    .bind(shown)
                )

            return accumulated(viewed_in(editor, *sources) for editor, sources in views.items()).map(lambda parts: tuple(itertools.chain.from_iterable(parts))).bind(hashed)

        return NODE_PREVIEWS.read(identity).bind(
            lambda settings: (
                rooted(bpy.types.WindowManager, context).bind(lambda manager: accumulated(map(located, areas(manager.windows)))).map(lambda _: None) if settings.enabled else Ok(None)
            ).bind(lambda _: planned(settings, PyOpenColorIO.GetCurrentConfig(), identity.identifier(PreviewScene.value)))
        )

    # --- [SECTIONS]

    def section(self, header: tuple[Row, ...] = ()) -> Section:
        """Returns node previews section: the commands and the active node settings."""

        def enabled(identity: Identity) -> Outcome[tuple[Property, ...]]:
            member = Member(root=NodePreviews, path=("enabled",), reach=Some(lambda _context: NODE_PREVIEWS.read(identity).to_option()))
            return Ok((Property(target=member),))

        return Section(
            key=self.key,
            header=header,
            opened=True,
            rows=(
                Layout(builder=Some(enabled)),
                *(OperatorButton(target=row) for row in (self.refresh, self.clear, self.export)),
                Section(
                    key=f"{self.key}_active",
                    title=Some("Active Node"),
                    holder=Some(ACTIVE_NODE),
                    store=Some(
                        Store(attachment=SETTING, retention=self.retention, fields={"output": lambda member: Property(target=member, search=Some(Member(root=bpy.types.Node, path=("outputs",))))})
                    ),
                ),
            ),
        )

    # --- [REGISTRATION]

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Returns preview declarations, state, resources, overlay, and event-driven handlers."""

        def forgotten(switch: Callable[[NodePreviews], bool]) -> Outcome[None]:
            def cleared(settings: NodePreviews) -> None:
                if switch(settings):
                    NODE_STATES[identity].demands.forgotten()
                    PreviewQueue.invalidate(identity, feed=self.jobs)

            return NODE_PREVIEWS.read(identity).map(cleared)

        def dropped(scene: bpy.types.Scene, _updates: tuple[bpy.types.DepsgraphUpdate, ...]) -> Outcome[None]:
            return Ok(None) if scene.session_uid in INTERMEDIATES[identity] else forgotten(lambda settings: settings.automatic)

        area = AreaQuery(space=bpy.types.SpaceNodeEditor, shows=Some(self.condition))
        overlay = Overlay(drawing=Drawing(area=area, part=NodeThumbnails(identity=identity), refreshes=(self.signal,)))
        keymap = Keymap(
            keymap="Node Editor",
            bindings=((Chord(type="P", ctrl=1, alt=1), Placement(self.toggle)), (Chord(type="Z", ctrl=1, alt=1), Placement(self.enlarge)), (Chord(type="R", ctrl=1, alt=1), Placement(self.refresh))),
        )
        return (
            self.preview,
            INTERMEDIATES,
            SETTING,
            NODE_STATES,
            NODE_PREVIEWS,
            keymap,
            CLAY,
            SWATCH,
            NODE_TEXTURES,
            PreviewFeed(feed=self.jobs),
            self.toggle,
            self.enlarge,
            self.refresh,
            self.clear,
            mark_node_previews,
            self.export,
            Append(
                target=NODE_MT_context_menu, rows=(OperatorButton(target=mark_node_previews), OperatorButton(target=self.export), OperatorButton(target=self.refresh)), condition=Some(self.condition)
            ),
            overlay,
            DepsgraphHandler(handlers=bpy.app.handlers.depsgraph_update_post, body=partial(updated, (bpy.types.ID,), dropped)),
            UnitHandler(handlers=bpy.app.handlers.frame_change_post, body=lambda: forgotten(lambda settings: settings.frames)),
        )

    def rerendered(self, identity: Identity, paths: Option[tuple[Path, ...]] = NOTHING) -> Outcome[None]:
        """Removes held textures, failures, and demand files, or supplied files, for a fresh render."""
        dropped = NODE_STATES[identity].demands.forgotten()
        PreviewQueue.forced(identity, dropped)
        NODE_TEXTURES[identity].cleared()
        files = paths.default_with(lambda: tuple(thumbnail_file(identity, key) for key in dict.fromkeys(dropped.values()) if isinstance(key, bytes)))
        return accumulated(removed(path) for path in files).bind(lambda _: self.signal.fired())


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


def thumbnail_folder(identity: Identity) -> Path:
    """Folder holding an extension's stored thumbnails."""
    return identity.folder / NodePreview.key


def thumbnail_paths(identity: Identity) -> Outcome[tuple[Path, ...]]:
    """Stored thumbnail files of an extension."""
    folder = thumbnail_folder(identity)
    return catch(lambda: tuple(path for path in folder.iterdir() if path.suffix == THUMBNAIL_SUFFIX), exception=OSError)().or_else_with(
        lambda error: Ok(()) if isinstance(error, FileNotFoundError) else Error(Fault.of(Reason.UNREADABLE, folder, error))
    )


def thumbnail_file(identity: Identity, key: ContentHash) -> Path:
    """File storing the thumbnail of a content hash."""
    return thumbnail_folder(identity) / f"{key.hex()}{THUMBNAIL_SUFFIX}"


# --- [COMPOSITION] ----------------------------------------------------------------------


@Operator.of(Empty, condition=Some(NodePreview.condition & Setting(descriptor=Descriptor.of(bpy.types.SpaceNodeEditor, ("edit_tree", "is_editable"), bpy.types.BoolProperty))))
def mark_node_previews(call: Call[Empty]) -> Outcome[Answer]:
    """Toggle the node preview each selected node shows under the Marked scope."""
    match tuple(call.context.selected_nodes):
        case ():
            return Ok(Unchanged(reason="No node selected"))
        case nodes:
            edits = tuple(written(node, ("show_preview",), not node.show_preview) for node in nodes)
            return tallied(edits, (("INFO", f"Toggled {sum(edit.is_ok() for edit in edits)} node marks"),))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "NODE_STATES",
    "NODE_TEXTURES",
    "Cell",
    "EffectPreview",
    "EffectTiles",
    "EntryTile",
    "NodePreview",
    "NodeThumbnails",
    "ThumbnailExport",
    "ThumbnailSettings",
    "TileCache",
    "TileKey",
    "Tiled",
    "mark_node_previews",
]
