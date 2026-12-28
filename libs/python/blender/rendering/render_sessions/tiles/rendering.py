"""Acquires render proxies and renders preview tiles for offered effects."""

from collections import defaultdict
from collections.abc import Callable, Hashable
from contextlib import ExitStack, nullcontext
from functools import cached_property, partial
import itertools

import bpy
from cachetools import LRUCache
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
from rasm.image_data.color.views import viewed

from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.resources import Resource
from rasm.compositing.effects.catalog import EffectCatalog
from rasm.compositing.effects.entries import Enabled
from rasm.compositing.effects.inputs import captured, restored, snapshot, valued
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.recipes import Valued
from rasm.compositing.effects.records import EffectScale, Entry
from rasm.compositing.stacks.layers import LayerStack
from rasm.compositing.stacks.service import LayerStackService, stacked_by
from rasm.compositing.stacks.staging import preview_stack
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.snapshots.records import Snapshot
from rasm.editors.drawing.overlays import RedrawSignal
from rasm.editors.previews import PreviewKey
from rasm.nodes.graphs.topology import Graph
from rasm.rasters.color.viewing import DisplayView
from rasm.rasters.geometry.frames import Raster, Rectangle
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.hashes import ContentHash
from rasm.render_sessions.previews.cache import PreviewCache
from rasm.render_sessions.previews.capture import Readback
from rasm.render_sessions.previews.compositor import RoutedEntry, Staging
from rasm.render_sessions.previews.lighting import PreviewLighting
from rasm.render_sessions.previews.pending import PreviewPriority
from rasm.render_sessions.previews.runtime import PreviewScene
from rasm.render_sessions.tiles.sources import EffectPreview, prepare_proxy, Proxy

# --- [TYPES] ----------------------------------------------------------------------------


class TileEdit(msgspec.Struct, frozen=True, kw_only=True):
    """Native stack entry and input values to try in its preview copy."""

    name: str
    values: Snapshot


type Tiled = Valued[Entry] | Valued[LayerStack] | TileEdit | str | tuple[Valued[Entry], ...]


class TilePlan(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Routed, offered, and layer-stack preview entries for one tile render."""

    routed: tuple[RoutedEntry, ...]
    offered: tuple[tuple[CompositorEffect, Valued[Entry]], ...]
    stack: Valued[LayerStack] | None = None


class TileState:
    """Render proxy, tile cache, and active requests per source scene."""

    __slots__ = ("cache", "proxy", "requests")

    def __init__(self) -> None:
        """Holds no proxy, empty bounded LRU cache, and no request."""
        self.proxy: Option[Proxy] = NOTHING
        capacity = bpy.app.render_preview_size**2 * 4 * numpy.dtype(numpy.float32).itemsize * 256
        self.cache: LRUCache[ContentHash, EffectPreview] = LRUCache(capacity, getsizeof=lambda preview: int(preview.pixels.nbytes))
        self.requests: PreviewCache[tuple[PreviewPriority, Hashable], tuple[Tiled, int, EffectScale, Option[Rectangle]], EffectPreview | PreviewKey] = PreviewCache()

    def invalidated(self, *, source_changed: bool = False) -> None:
        """Retires stale completions, drops LRU cache on source change, and requeues active requests."""
        if source_changed:
            self.cache.clear()
        self.requests.held = {slot: (request, object(), NOTHING if source_changed else preview) for slot, (request, _, preview) in self.requests.held.items() if slot[0] is PreviewPriority.ACTIVE}


class TileRenderer(msgspec.Struct, frozen=True, kw_only=True, dict=True, eq=False):
    """Previews compositor effects over a captured frame, fitted or cropped at native resolution."""

    rows: EffectCatalog
    closing: Option[CompositorEffect] = NOTHING
    isolated: bool = False
    preview: PreviewScene = PreviewScene()
    stacks: Option[Callable[[Identity], Outcome[LayerStackService]]] = NOTHING

    @cached_property
    def changed(self) -> RedrawSignal:
        """Picture previews are ready or the captured source has changed."""
        return RedrawSignal()

    @cached_property
    def states(self) -> Resource[defaultdict[IdReference[bpy.types.Scene], TileState]]:
        """Scene requests, bounded LRU tile caches, and proxies for this effect collection."""
        return Resource[defaultdict[IdReference[bpy.types.Scene], TileState]](made=lambda _identity: nullcontext(defaultdict(TileState)), renewed=Some(lambda _held: defaultdict(TileState)))

    # --- [PLANNING]

    def closes(self, identity: Identity, item: RoutedEntry) -> bool:
        """Whether the closing effect owns a routed entry."""
        return self.closing.map(lambda closing: self.rows.row(identity, item.entry).filter(lambda row: row == closing).is_some()).default_value(value=False)

    def routed(self, identity: Identity, scene: bpy.types.Scene) -> tuple[RoutedEntry, ...]:
        """Returns preview-enabled entries, the closing effect's alone while isolated."""
        held = RoutedEntry.of(scene, Enabled.PREVIEW)
        return tuple(item for item in held if self.closes(identity, item)) if self.isolated else held

    def planned_tile(self, identity: Identity, scene: bpy.types.Scene, record: Tiled, routed: tuple[RoutedEntry, ...]) -> Outcome[TilePlan]:
        """Builds a tiled record's preview stack."""

        def opened(closing: CompositorEffect, entries: tuple[Valued[Entry], ...], kept: tuple[RoutedEntry, ...]) -> Outcome[tuple[Valued[Entry], ...]]:
            if any(self.closes(identity, item) for item in kept) or any(type(entry.structure.record) is closing.record for entry in entries):
                return Ok(())
            match next((item.entry for item in routed if self.closes(identity, item)), None):
                case bpy.types.SceneCompositorEffect() as live:
                    return combined(closing.read(identity, live), captured(identity, live)).bind(lambda structure, values: Ok((Valued(structure, values=values),)))
                case None:
                    return closing.seeded(scene).map(lambda seed: (Valued(Entry(seed)),))

        def offered(entries: tuple[Valued[Entry], ...], kept: tuple[RoutedEntry, ...], stack: Valued[LayerStack] | None = None) -> Outcome[TilePlan]:
            opening = self.closing.map(partial(opened, entries=entries, kept=kept)).default_value(Ok(()))
            return opening.bind(lambda first: accumulated(self.rows.offering(type(entry.structure.record)).map(lambda row: (row, entry)) for entry in (*first, *entries))).map(
                lambda found: TilePlan(routed=kept, offered=found, stack=stack)
            )

        match record:
            case TileEdit(name=name, values=values):

                def edited(held: bpy.types.SceneCompositorEffect, row: CompositorEffect) -> Outcome[TilePlan]:
                    match next((item for item in routed if item.entry == held), None):
                        case RoutedEntry() as target:
                            return offered((), tuple(msgspec.structs.replace(item, values=values) if item is target else item for item in routed))
                        case _:
                            return combined(row.read(identity, held), captured(identity, held)).bind(
                                lambda entry, current: offered((Valued(entry, values=snapshot({**valued(current), **valued(values)})),), routed)
                            )

                return self.rows.found(identity, scene, name).bind(lambda held: edited(held.entry, held.row))
            case str(name):
                match scene.compositor_effects.find(name):
                    case -1:
                        return Error(Fault.of(Reason.ABSENT, scene.compositor_effects, member=name))
                    case position:
                        through = frozenset(itertools.islice(scene.compositor_effects, position + 1))
                        return offered((), tuple(item for item in routed if item.entry in through))
            case Valued(structure=Entry() as entry):
                chosen = self.rows.offering(type(entry.record)).to_option()
                replaced = next((item for own in chosen.to_list() for item in routed for row in self.rows.row(identity, item.entry).to_list() if row == own or self.rows.rivals(own, row)), None)
                return offered((Valued(entry, record.values, record.prefix, record.enables),), tuple(item for item in routed if item is not replaced))
            case Valued(structure=LayerStack() as stack):
                return offered((), tuple(item for item in routed if stacked_by(identity, item.entry.node_group).is_none()), Valued(stack, record.values, record.prefix, record.enables))
            case Valued(structure=structure):
                return Error(Fault.of(Reason.OUTSIDE, record, type(structure), member=LayerStack))
            case entries:
                return offered(entries, ())

    # --- [RENDERING]

    def rendered(
        self, identity: Identity, record: Tiled, side: int, scene: bpy.types.Scene, *, scale: EffectScale = EffectScale.BROAD, crop: Option[Rectangle] = NOTHING
    ) -> Outcome[NDArray[numpy.float32]]:
        """Renders a tiled record over the render proxy fitted (`BROAD`) or cropped 1:1 (`FINE`), or over the preview surface without a proxy."""
        lighting = PreviewLighting()
        config = PyOpenColorIO.GetCurrentConfig()
        view = viewed(scene)
        return combined(
            self.planned_tile(identity, scene, record, self.routed(identity, scene)),
            lighting.prepared(),
            prepare_proxy(config, self.states[identity][IdReference.of(scene)].proxy, side, scale=scale, crop=crop),
        ).bind(lambda plan, prepared, proxy: self.render_plan(identity, plan, side, scene, proxy, lighting, prepared[0]).bind(lambda read: self.displayed(config, view, read)))

    def render_plan(self, identity: Identity, plan: TilePlan, side: int, scene: bpy.types.Scene, plane: Option[Proxy], lighting: PreviewLighting, world: Graph) -> Outcome[Readback]:
        """Stages and renders a `TilePlan` through `self.preview`."""
        staging = Staging(
            source=scene,
            input=plane.map(lambda held: held.file.pixels).default_value((side, side)),
            world=world,
            sun=lighting.sun,
            entries=plan.routed,
            place=partial(self.place_plan, plan, has_input=plane.is_some()),
            surface=NOTHING if plane.is_some() else Some(lighting.surface),
            rasters=plane.map(lambda held: (held.data, held.camera)),
            time=plane.map(lambda held: held.time).to_optional(),
        )
        return self.preview.rendered(identity, staging)

    def displayed(self, config: PyOpenColorIO.Config, view: DisplayView, read: Readback) -> Outcome[NDArray[numpy.float32]]:
        """Forms readback into display space when no closing effect handles display formation."""
        return Ok(read.plane) if self.closing.is_some() else read.formed(view, config).map(lambda shown: shown.plane)

    def place_plan(
        self, plan: TilePlan, scope: ExitStack, identity: Identity, source: bpy.types.Scene, target: bpy.types.Scene, rasters: Option[tuple[Raster, Raster]], *, has_input: bool
    ) -> Outcome[None]:
        """Places effects and the optional layer stack in the caller's preview lifetime."""

        def placed(held: bpy.types.SceneCompositorEffect, entry: Valued[Entry]) -> Outcome[None]:
            scope.callback(lambda name: identity.telemetry.faulted(self.rows.removed(identity, target, name)), held.name)
            return Enabled.applied(held, frozenset(Enabled)).bind(lambda _: entry.rebased("").map(lambda values: restored(identity, held, values).map(lambda _: None)).default_value(Ok(None)))

        def stacked(stack: Valued[LayerStack]) -> Outcome[None]:
            return (
                self.stacks
                .to_result_with(lambda: Fault.of(Reason.ABSENT, self, member="layer stack service"))
                .bind(lambda bind: bind(identity))
                .bind(lambda service: preview_stack(service, scope, source, target, stack, rasters, lead=has_input))
            )

        return (
            option
            .of_optional(plan.stack)
            .map(stacked)
            .default_value(Ok(None))
            .bind(
                lambda _: accumulated(self.rows.placed(identity, target, row, entry.structure, rasters=rasters).bind(partial(placed, entry=entry)) for row, entry in plan.offered).map(lambda _: None)
            )
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["TileEdit", "TilePlan", "TileRenderer", "TileState", "Tiled"]
