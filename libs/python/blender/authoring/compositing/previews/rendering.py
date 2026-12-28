"""Acquires render proxies and renders preview tiles for offered effects."""

from collections import defaultdict
from collections.abc import Hashable, Mapping
from contextlib import ExitStack, nullcontext
from functools import cached_property, partial
import itertools

import bpy
from cachetools import LRUCache
from expression import Error, NOTHING, Ok, Option, Some
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.drawing.overlays import RedrawSignal
from rasm.addons.icons import PreviewKey
from rasm.addons.lifecycle.resources import Resource
from rasm.compositing.effects.catalog import EffectCatalog, SceneEffects
from rasm.compositing.effects.declaration import CompositorEffect, EffectScale, Entry
from rasm.compositing.effects.entries import PlacedEffect
from rasm.compositing.previews.sources import EffectPreview, prepare_proxy, Proxy
from rasm.compositing.stacks.layers import LayerStack, RenderPass
from rasm.compositing.stacks.looks import Look
from rasm.compositing.stacks.recombination import Recombined
from rasm.compositing.stacks.store import SceneStacks
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.rna.values import Value
from rasm.image_data.color import display_view
from rasm.nodes.groups.graphs import Graph
from rasm.nodes.settings.contents import EditorSettings
from rasm.rasters.color.viewing import DisplayView
from rasm.rasters.frames import Rectangle
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.hashes import ContentHash
from rasm.render.compositor_effects import Enabled, move_effect
from rasm.render.previews.compositor import RoutedEntry, Staging
from rasm.render.previews.queue import PreviewPriority
from rasm.render.previews.readback import Readback
from rasm.render.previews.scene import PreviewScene
from rasm.render.previews.studio import PreviewLighting

# --- [TYPES] ----------------------------------------------------------------------------

type TileRequest = tuple[Tiled, int, EffectScale, Option[Rectangle]]


class TileEdit(msgspec.Struct, frozen=True, kw_only=True):
    """Native stack entry and input values to try in its preview copy."""

    name: str
    values: Mapping[Identifier, Value | EditorSettings]


type Tiled = Entry | LayerStack | Look[LayerStack] | TileEdit | str | tuple[Entry, ...]


class TilePlan(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Routed, offered, and layer-stack preview entries for one tile render."""

    routed: tuple[RoutedEntry, ...]
    offered: tuple[Entry, ...]
    stack: LayerStack | None = None


class TileRequests:
    """What each tile asks for, by its rank and slot, with the token its picture is published under and the picture once there is one."""

    __slots__ = ("held",)

    def __init__(self) -> None:
        self.held: dict[tuple[PreviewPriority, Hashable], tuple[TileRequest, object, Option[EffectPreview | PreviewKey]]] = {}

    def wanting(self, slot: tuple[PreviewPriority, Hashable], request: TileRequest, /) -> tuple[bool, object, Option[EffectPreview | PreviewKey]]:
        """Asks for a tile and returns whether that is new, the token to publish under, and the picture it has."""
        match self.held.get(slot):
            case (prior, token, picture) if prior == request:
                return False, token, picture
            case _:
                self.held[slot] = request, (token := object()), NOTHING
                return True, token, NOTHING

    def published(self, slot: tuple[PreviewPriority, Hashable], token: object, picture: EffectPreview | PreviewKey, /) -> bool:
        """Gives a tile its picture, unless it asks for another by now."""
        match self.held.get(slot):
            case (request, prior, _) if prior is token:
                self.held[slot] = request, token, Some(picture)
                return True
            case _:
                return False


class TileState:
    """Render proxy, tile cache, and active requests per source scene."""

    __slots__ = ("cache", "proxy", "requests")

    def __init__(self) -> None:
        """Holds no proxy, empty bounded LRU cache, and no request."""
        self.proxy: Option[Proxy] = NOTHING
        capacity = bpy.app.render_preview_size**2 * 4 * numpy.dtype(numpy.float32).itemsize * 256
        self.cache: LRUCache[ContentHash, EffectPreview] = LRUCache(capacity, getsizeof=lambda preview: int(preview.pixels.nbytes))
        self.requests = TileRequests()

    def invalidated(self, *, source_changed: bool = False) -> None:
        """Retires stale completions, drops LRU cache on source change, and requeues active requests."""
        if source_changed:
            self.cache.clear()
        self.requests.held = {slot: (request, object(), NOTHING if source_changed else preview) for slot, (request, _, preview) in self.requests.held.items() if slot[0] is PreviewPriority.ACTIVE}


class TileRenderer(msgspec.Struct, frozen=True, kw_only=True, dict=True, eq=False):
    """Previews compositor effects over a captured frame, fitted or cropped at native resolution."""

    catalog: EffectCatalog
    isolated: bool = False
    preview: PreviewScene = PreviewScene()

    @cached_property
    def changed(self) -> RedrawSignal:
        """Picture previews are ready or the captured source has changed."""
        return RedrawSignal()

    @cached_property
    def states(self) -> Resource[defaultdict[IdReference[bpy.types.Scene], TileState]]:
        """Scene requests, bounded LRU tile caches, and proxies for this effect collection."""
        return Resource[defaultdict[IdReference[bpy.types.Scene], TileState]](made=lambda _addon: nullcontext(defaultdict(TileState)), renewed=lambda _held: defaultdict(TileState))

    # --- [PLANNING]

    def closes(self, addon: Addon, item: RoutedEntry) -> bool:
        """Whether the closing effect owns a routed entry."""
        return self.catalog.closing is not None and self.catalog.running(item.entry, addon.manifest.id) == self.catalog.closing

    def routed(self, addon: Addon, scene: bpy.types.Scene) -> tuple[RoutedEntry, ...]:
        """Returns preview-enabled entries, the closing effect's alone while isolated."""
        held = RoutedEntry.of(scene, Enabled.PREVIEW)
        return tuple(item for item in held if self.closes(addon, item)) if self.isolated else held

    def planned_tile(self, addon: Addon, scene: bpy.types.Scene, record: Tiled, routed: tuple[RoutedEntry, ...]) -> Outcome[TilePlan]:
        """Builds a tiled record's preview stack."""
        effects = SceneEffects(scene, self.catalog, addon.manifest.id)

        def opened(closing: CompositorEffect, entries: tuple[Entry, ...], kept: tuple[RoutedEntry, ...]) -> Outcome[tuple[Entry, ...]]:
            if any(self.closes(addon, item) for item in kept) or any(type(entry.record) is closing.record for entry in entries):
                return Ok(())
            match next((item.entry for item in routed if self.closes(addon, item)), None):
                case bpy.types.SceneCompositorEffect() as live:
                    return effects.find(live.name).bind(PlacedEffect.read).map(lambda held: (held,))
                case None:
                    return closing.seeded(scene).map(lambda seed: (Entry(seed),))

        def offered(entries: tuple[Entry, ...], kept: tuple[RoutedEntry, ...], stack: LayerStack | None = None) -> Outcome[TilePlan]:
            opening = Ok(()) if self.catalog.closing is None else opened(self.catalog.closing, entries, kept)
            return opening.map(lambda first: TilePlan(routed=kept, offered=(*first, *entries), stack=stack))

        match record:
            case TileEdit(name=name, values=values):

                def edited(held: PlacedEffect) -> Outcome[TilePlan]:
                    match next((item for item in routed if item.entry == held.owner), None):
                        case RoutedEntry() as target:
                            return offered((), tuple(msgspec.structs.replace(item, values=values) if item is target else item for item in routed))
                        case _:
                            changed = combined(held.structure(), held.values()).bind(lambda structure, current: held.effect.filled(structure, {**current, **values}))
                            return changed.bind(lambda entry: offered((entry,), routed))

                return effects.find(name).bind(edited)
            case str(name):
                match scene.compositor_effects.find(name):
                    case -1:
                        return Error(Fault.of(Reason.ABSENT, scene.compositor_effects, member=name))
                    case position:
                        through = frozenset(itertools.islice(scene.compositor_effects, position + 1))
                        return offered((), tuple(item for item in routed if item.entry in through))
            case Entry() as entry:

                def tried(chosen: CompositorEffect) -> Outcome[TilePlan]:
                    ranks = ((item, self.catalog.running(item.entry, addon.manifest.id)) for item in routed)
                    replaced = next(
                        (item for item, held in ranks if held is not None and (held == chosen or (self.catalog.exclusive(chosen) and self.catalog.rank(held) == self.catalog.rank(chosen)))), None
                    )
                    return offered((entry,), tuple(item for item in routed if item is not replaced))

                return self.catalog.find(type(entry.record)).bind(tried)
            case Look() as look:
                return look.converted().bind(lambda content: self.planned_tile(addon, scene, content, routed))
            case LayerStack() as stack:
                stacked = frozenset(held.owner for held in SceneStacks(effects).entries())
                return offered((), tuple(item for item in routed if item.entry not in stacked), stack)
            case entries:
                return offered(entries, ())

    # --- [RENDERING]

    def rendered(self, addon: Addon, record: Tiled, side: int, scene: bpy.types.Scene, *, scale: EffectScale = EffectScale.BROAD, crop: Option[Rectangle] = NOTHING) -> Outcome[NDArray[numpy.float32]]:
        """Renders a tiled record over the render proxy fitted (`BROAD`) or cropped 1:1 (`FINE`), or over the preview surface without a proxy."""
        lighting = PreviewLighting()
        config = PyOpenColorIO.GetCurrentConfig()
        view = display_view(scene)
        return combined(
            self.planned_tile(addon, scene, record, self.routed(addon, scene)),
            lighting.prepared(),
            prepare_proxy(config, self.states[addon][IdReference.of(scene)].proxy, side, scale=scale, crop=crop),
        ).bind(lambda plan, prepared, proxy: self.render_plan(addon, plan, side, scene, proxy, lighting, prepared[0]).bind(lambda read: self.displayed(config, view, read)))

    def render_plan(self, addon: Addon, plan: TilePlan, side: int, scene: bpy.types.Scene, plane: Option[Proxy], lighting: PreviewLighting, world: Graph) -> Outcome[Readback]:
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
        return self.preview.rendered(addon, staging)

    def displayed(self, config: PyOpenColorIO.Config, view: DisplayView, read: Readback) -> Outcome[NDArray[numpy.float32]]:
        """Forms readback into display space when no closing effect handles display formation."""
        return Ok(read.plane) if self.catalog.closing is not None else read.formed(view, config).map(lambda shown: shown.plane)

    def place_plan(self, plan: TilePlan, scope: ExitStack, addon: Addon, _source: bpy.types.Scene, target: bpy.types.Scene, *, has_input: bool) -> Outcome[None]:
        """Places effects and the optional layer stack in the caller's preview lifetime."""
        effects = SceneEffects(target, self.catalog, addon.manifest.id)

        def stacked(stack: LayerStack) -> Outcome[None]:
            missing = tuple(layer.name for layer in stack.layers if isinstance(layer.source, RenderPass | Recombined))
            if missing:
                return Error(Fault.of(Reason.ABSENT, target, member=f"preview render passes for {', '.join(missing)}"))
            added = SceneStacks(effects).add(stack, files=False, scope=scope)
            return added.bind(lambda held: move_effect(target, held.owner, int(has_input))).map(lambda _: None)

        def placed(_: None) -> Outcome[None]:
            return accumulated(effects.place(msgspec.structs.replace(entry, enables=frozenset(Enabled)), scope=scope) for entry in plan.offered).map(lambda _: None)

        return (Ok(None) if plan.stack is None else stacked(plan.stack)).bind(placed)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["TileEdit", "TilePlan", "TileRenderer", "TileState", "Tiled"]
