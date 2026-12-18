"""Effect preview tiles over a render proxy: an offered effect, a layer stack's adjustment effects, the output an entry leaves, or a set of entries, each rendered in the preview scene through a closing effect or the scene view, demanded per slot at draw and fed into the preview queue."""

from collections import defaultdict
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
import PyOpenColorIO

from rasm.imaging.color.processors import captured_scene_source, converted_image, DisplayView
from rasm.imaging.files.images import ImageFile
from rasm.imaging.geometry.frames import Raster
from rasm.records import accumulated, content_hash, ContentHash, Fault, Faults, joined, Outcome, Reason, typed

from ...data.ids.ids import Handle, retained
from ...data.lifecycle.events import updated
from ...data.lifecycle.identity import Identity
from ...data.lifecycle.registration import Acquisitions, DepsgraphHandler, Resource, SceneHandler
from ...data.rna.paths import root_in, Struct
from ...data.rna.snapshots import Snapshot
from ...nodes._desired import Graph
from ...ui._drawing.handlers import Signal
from ...ui._layout.rows import ConditionalRow, RowDraw
from ...ui._resources.previews import PreviewKey, PREVIEWS
from ...ui._resources.theme import Metrics
from .._color.spaces import viewed
from .._compositor.effects import CompositorEffect, CompositorRecord, Entry
from .._compositor.entries import Enabled
from .._compositor.inputs import captured, restored
from .._compositor.layers import LayerStack
from .._compositor.motion import rate
from .._compositor.offered import OfferedEffects
from .._compositor.recipes import Valued
from .._compositor.stack_service import LayerStackService, stacked_by
from .._outputs.framing import FrameSize
from .._outputs.results import CompletedRender, Consume, INTERMEDIATES, ResultRead
from .fingerprints import fingerprinted
from .queue import Job, Latest, PreviewFeed, Rank
from .scenes import PreviewLighting, PreviewScene, PreviewStack, Readback, Restoring, RoutedEntry, Staging

# --- [TYPES] ----------------------------------------------------------------------------

type Tiled = Valued[Entry | LayerStack] | str | tuple[Valued[Entry], ...]
type _Slot = tuple[Handle[bpy.types.Scene], Rank, str]
type _Frame = tuple[Snapshot, DisplayView, float | None, float, ContentHash | None]
type _Requested = tuple[_Slot, int, object, _Plan, _Frame]

# --- [MODELS] ---------------------------------------------------------------------------


class EffectPreview(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """A rendered preview's identity, associated display pixels in top-first rows, and matched framing."""

    key: Hashable
    pixels: NDArray[numpy.float32]
    data: Raster
    camera: Raster


class _Plan(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    routed: tuple[RoutedEntry, ...]
    offered: tuple[tuple[CompositorEffect, Valued[Entry]], ...]
    stack: Valued[LayerStack] | None = None


class _Proxy(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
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
        return content_hash(_Proxy, self.data, self.camera, self.slot, self.time, self.file.colorspace, self.encoding.map(lambda source: source.getCacheID()).to_optional(), arrays=(self.file.pixels,))

    def fitted(self, side: int) -> Outcome[Self]:
        """Fits stored pixels inside `side`, retaining native windows and the original camera grid."""
        return self.file.fitted((side, side)).map(lambda file: msgspec.structs.replace(self, file=file, data=msgspec.structs.replace(self.data, shape=(file.header.height, file.header.width))))


# --- [SERVICES] -------------------------------------------------------------------------


class _TileState:
    """Render proxy per source scene, the tile each source slot requests, and its held demand."""

    __slots__ = ("proxy", "requests")

    def __init__(self) -> None:
        """Holds no proxy or request."""
        self.proxy: Option[_Proxy] = NOTHING
        self.requests: Latest[tuple[Rank, str], tuple[Tiled, int], EffectPreview] = Latest()

    def invalidated(self, *, source_changed: bool = False) -> None:
        """Retires stale completions and requeues the existing requests."""
        self.requests.held = {slot: (request, object(), NOTHING if source_changed else preview) for slot, (request, _, preview) in self.requests.held.items() if slot[0] is Rank.ACTIVE}


class EffectTiles(msgspec.Struct, frozen=True, kw_only=True, dict=True, eq=False):
    """Preview tiles of offered effects over the render proxy, each stack closing through `closing`, else through the scene view.

    `isolated` keeps the closing effect's entries alone ahead of the tiled record.
    `icon` records a slot's tile at draw and returns its published icon, and the preview queue renders each tile its slot holds no current icon of.
    Slots name tiles within the collection.
    """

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
    def states(self) -> Resource[defaultdict[Handle[bpy.types.Scene], _TileState]]:
        """Scene requests and proxies for this effect collection."""
        return Resource[defaultdict[Handle[bpy.types.Scene], _TileState]](made=lambda _identity: nullcontext(defaultdict(_TileState)), renewed=Some(lambda _held: defaultdict(_TileState)))

    # --- [STACKS]

    def closes(self, identity: Identity, item: RoutedEntry) -> bool:
        """Whether the closing effect owns a routed entry."""
        return self.closing.map(lambda closing: self.rows.row(identity, item.entry).filter(lambda row: row == closing).is_some()).default_value(value=False)

    def routed(self, identity: Identity, scene: bpy.types.Scene) -> tuple[RoutedEntry, ...]:
        """Returns preview-enabled entries, the closing effect's alone while isolated."""
        held = RoutedEntry.of(scene, Enabled.PREVIEW)
        return tuple(item for item in held if self.closes(identity, item)) if self.isolated else held

    def _planned(self, identity: Identity, scene: bpy.types.Scene, record: Tiled, routed: tuple[RoutedEntry, ...]) -> Outcome[_Plan]:
        """Builds a tiled record's preview stack: an effect replacing its own or a rival's entry, adjustment effects the layer stacks, a recipe every entry, an entry output keeping entries through it, a seeded closing entry where none stands."""

        def offered(entries: tuple[Valued[Entry], ...], kept: tuple[RoutedEntry, ...], stack: Valued[LayerStack] | None = None) -> Outcome[_Plan]:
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
                lambda found: _Plan(routed=kept, offered=found, stack=stack)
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

    def rendered(self, identity: Identity, record: Tiled, side: int, scene: bpy.types.Scene) -> Outcome[NDArray[numpy.float32]]:
        """Renders a tiled record over the render proxy fitted to `side`, over the preview surface without a proxy, the source's updates during the render marked as its own."""
        lighting = PreviewLighting()
        config = PyOpenColorIO.GetCurrentConfig()
        return joined(
            lambda plan, prepared, proxy: self._rendered(identity, plan, side, scene, proxy, lighting, prepared[0]).bind(lambda read: self._displayed(config, scene, read)),
            self._planned(identity, scene, record, self.routed(identity, scene)),
            lighting.prepared(),
            self._input(config, self.states[identity][Handle.of(scene)].proxy, side),
        )

    def _rendered(self, identity: Identity, plan: _Plan, side: int, scene: bpy.types.Scene, plane: Option[_Proxy], lighting: PreviewLighting, world: Graph) -> Outcome[Readback]:
        staging = Staging(
            source=scene,
            input=plane.map(lambda held: held.file.pixels).default_value((side, side)),
            world=world,
            sun=lighting.sun,
            stack=PreviewStack(routed=plan.routed, placing=partial(self._placed, plan, has_input=plane.is_some())),
            surface=NOTHING if plane.is_some() else Some(lighting.surface),
            rasters=plane.map(lambda held: (held.data, held.camera)),
            time=plane.map(lambda held: held.time).to_optional(),
        )
        return self.preview.rendered(identity, staging)

    @staticmethod
    def _input(config: PyOpenColorIO.Config, proxy: Option[_Proxy], side: int) -> Outcome[Option[_Proxy]]:
        def converted(held: _Proxy) -> Outcome[_Proxy]:
            return converted_image(config, PyOpenColorIO.ROLE_SCENE_LINEAR, held.file, source=held.encoding).bind(lambda linear: msgspec.structs.replace(held, file=linear).fitted(side))

        return proxy.map(lambda held: converted(held).map(Some)).default_value(Ok(NOTHING))

    def _displayed(self, config: PyOpenColorIO.Config, scene: bpy.types.Scene, read: Readback) -> Outcome[NDArray[numpy.float32]]:
        return Ok(read.plane) if self.closing.is_some() else read.formed(viewed(scene), config).map(lambda shown: shown.plane)

    def _placed(self, plan: _Plan, identity: Identity, source: bpy.types.Scene, target: bpy.types.Scene, rasters: Option[tuple[Raster, Raster]], *, has_input: bool) -> Outcome[Restoring]:
        def placed(scope: ExitStack) -> Outcome[None]:
            return _placed(self.rows, scope, plan.offered, identity, target, rasters)

        with ExitStack() as scope:
            stack = (
                Ok(None)
                if plan.stack is None
                else self.stacks
                .to_result_with(lambda: Fault.of(Reason.ABSENT, self, member="layer stack service"))
                .bind(lambda bind: bind(identity))
                .bind(lambda service: service.previewed(scope, source, target, plan.stack, rasters, lead=has_input))
            )
            return stack.bind(lambda _: placed(scope)).map(lambda _: _restoring(scope.pop_all()))

    # --- [DEMAND]

    def has_proxy(self, identity: Identity, scene: bpy.types.Scene, /) -> bool:
        """Whether the scene has a captured source render for picture previews."""
        return option.of_optional(self.states[identity].get(Handle.of(scene))).bind(lambda state: state.proxy).is_some()

    def proxy_key(self, identity: Identity, scene: bpy.types.Scene, /, *, slot: int | None = None) -> Option[ContentHash]:
        """Identity of the captured source and framing, optionally restricted to its native render slot."""
        return option.of_optional(self.states[identity].get(Handle.of(scene))).bind(lambda state: state.proxy).filter(lambda held: slot is None or held.slot == slot).map(lambda held: held.key)

    def sample(self, identity: Identity, scene: bpy.types.Scene, slot: str, record: Tiled, /, *, side: int) -> Option[EffectPreview]:
        """Requests a picture preview and returns it when the current request is ready. No rendering runs in this call."""
        return self.states[identity][Handle.of(scene)].requests.wanting((Rank.ACTIVE, slot), (record, side))[2] if self.has_proxy(identity, scene) and side > 0 else NOTHING

    def released(self, identity: Identity, scene: bpy.types.Scene, slot: str, /) -> None:
        """Releases a picture preview and cancels its queued work."""
        self.states[identity][Handle.of(scene)].requests.held.pop((Rank.ACTIVE, slot), None)

    def icon(self, identity: Identity, scene: bpy.types.Scene, slot: str, record: Tiled, /, side: Option[int] = NOTHING) -> Option[int]:
        """Records the slot's tile at its side in pixels, Blender's preview render size by default, and returns the slot's published icon."""
        source = Handle.of(scene)
        self.states[identity][source].requests.wanting((Rank.SHOWN, slot), (record, side.default_with(lambda: bpy.app.render_preview_size)))
        return PREVIEWS[identity].get((self.states, (source, slot))).map(lambda preview: preview.icon_id)

    def jobs(self, identity: Identity, _context: bpy.types.Context) -> Outcome[tuple[Job, ...]]:
        """Returns jobs for current picture and icon requests, sharing source reads across the step."""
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
            ((source, rank, slot), record, side, token)
            for source, state in sources.items()
            for (rank, slot), ((record, side), token, _) in state.requests.held.items()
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
        def context(source: Handle[bpy.types.Scene]) -> Outcome[_Frame]:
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
        def input_at(source: Handle[bpy.types.Scene], side: int) -> Outcome[Option[_Proxy]]:
            return self._input(config, sources[source].proxy, side)

        def job(request: _Requested, demand: Hashable, world: Graph) -> tuple[Job, ...]:
            (source, rank, slot), side, token, plan, _ = request
            state = sources[source]
            scene = live[source]
            native_slot = self.states, (source, slot)
            location = rank, slot
            shown = PreviewKey.read(demand, side)

            def published(plane: NDArray[numpy.float32], proxy: Option[_Proxy]) -> Outcome[None]:
                match state.requests.held.get(location), rank:
                    case (_, current, _), Rank.SHOWN if current is token:
                        return previews.written(native_slot, shown, Some(shown.checkered(plane))).map(lambda _: None)
                    case (_, current, _), Rank.ACTIVE if current is token and isinstance(proxy, Some):
                        return _effect_preview(demand, plane, proxy.value).bind(lambda result: self.changed.fired(changed=state.requests.published(location, token, result)))
                    case _:
                        return Ok(None)

            def run() -> Outcome[None]:
                return input_at(source, side).bind(
                    lambda proxy: (
                        self._rendered(identity, plan, side, scene, proxy, lighting, world).bind(lambda read: self._displayed(config, scene, read)).bind(lambda plane: published(plane, proxy))
                    )
                )

            ready = previews.read(native_slot, shown).is_some() if rank is Rank.SHOWN else state.requests.shown(location).filter(lambda held: held[1].key == demand).is_some()
            return () if ready else (Job(place=(source, rank, slot), key=shown, rank=rank, run=run),)

        def keyed(plans: tuple[_Requested, ...], entries: tuple[bpy.types.SceneCompositorEffect, ...], world: Graph, read: tuple[Option[ContentHash], ...]) -> tuple[Job, ...]:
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
                            environment.map(lambda light: content_hash(EffectTiles, tuple(entry for _row, entry in plan.offered), plan.stack, captured, side, config_key, light)),
                        ).default_value(token),
                        world,
                    )
                    for request in plans
                    for _slot, side, token, plan, captured in (request,)
                )
            )

        def scheduled(plans: tuple[_Requested, ...], prepared: tuple[Graph, tuple[bpy.types.Image, ...]]) -> Outcome[tuple[Job, ...]]:
            entries = tuple(dict.fromkeys(item.entry for _slot, _side, _token, plan, _context in plans for item in plan.routed))
            return fingerprinted((*entries, *prepared[1])).map(partial(keyed, plans, entries, prepared[0]))

        def planned(slot: _Slot, record: Tiled, side: int, token: object) -> tuple[Outcome[_Requested], tuple[Job, ...]]:
            result = context(slot[0]).bind(lambda captured: self._planned(identity, live[slot[0]], record, routes(slot[0])).map(lambda plan: (slot, side, token, plan, captured)))
            return result, (Job(place=slot, key=token, rank=slot[1], run=lambda: result.map(lambda _: None)),) if result.is_error() else ()

        results = tuple(itertools.starmap(planned, requested))
        plans = tuple(plan for result, _ in results for plan in result.to_option().to_list())
        failed = tuple(job for _, jobs in results for job in jobs)
        return (joined(lambda _erased, staged: scheduled(plans, staged), erased, lighting.prepared()) if plans else erased.map(lambda _: ())).map(lambda jobs: (*jobs, *failed))

    # --- [REGISTRATION]

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Returns tile state, previews, the queue feed, the preview scene, and the reader retaining each render's captured source Combined pass as its scene's proxy.

        External changes and new proxies retire prior publications. A missing captured source retires an older proxy from that slot.
        """

        def captured(scene: bpy.types.Scene, config: PyOpenColorIO.Config) -> Outcome[Consume]:
            source = Handle.of(scene)
            time = scene.frame_current, scene.frame_subframe
            return FrameSize().bound(identity).bind(lambda frame: frame.rasters(scene)).map(lambda rasters: partial(consumed, source, rasters, time, config))

        def consumed(source: Handle[bpy.types.Scene], rasters: tuple[Raster, Raster], time: tuple[int, float], config: PyOpenColorIO.Config, completed: CompletedRender) -> Outcome[Option[str]]:
            widest = root_in(bpy.types.WindowManager, bpy.context).bind(
                lambda manager: option.of_optional(max((area.width for window in manager.windows for area in window.screen.areas), default=None))
            )

            def stored(proxy: _Proxy) -> Outcome[Option[str]]:
                state = self.states[identity][source]
                prior = state.proxy.map(lambda held: held.key)
                state.proxy = Some(proxy)
                if changed := prior != Some(proxy.key):
                    state.invalidated(source_changed=True)
                return self.changed.fired(changed=changed).map(lambda _: NOTHING)

            def unrendered(faults: Faults) -> Outcome[Option[str]]:
                def invalidated(state: _TileState) -> Outcome[None]:
                    state.proxy = NOTHING
                    state.invalidated(source_changed=True)
                    return self.changed.fired()

                cleared = (
                    option
                    .of_optional(self.states[identity].get(source))
                    .filter(lambda state: state.proxy.filter(lambda proxy: proxy.slot == completed.slot).is_some())
                    .map(invalidated)
                    .default_value(Ok(None))
                )
                outcome = Ok(NOTHING) if all(fault.reason is Reason.ABSENT for fault in faults) else Error(faults)
                return joined(lambda _cleared, answer: Ok(answer), cleared, outcome)

            def downscaled(file: ImageFile) -> Outcome[Option[str]]:
                def linear(encoding: Option[PyOpenColorIO.Processor]) -> Outcome[_Proxy]:
                    return converted_image(config, PyOpenColorIO.ROLE_SCENE_LINEAR, file, source=encoding).bind(
                        lambda held: captured_scene_source(config, held.colorspace).map(
                            lambda processor: _Proxy(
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
            ResultRead(capture=captured),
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


def _placed(
    rows: OfferedEffects, scope: ExitStack, offered: tuple[tuple[CompositorEffect, Valued[Entry]], ...], identity: Identity, target: bpy.types.Scene, rasters: Option[tuple[Raster, Raster]]
) -> Outcome[None]:
    """Places offered entries and scopes each new entry before restoring its input values."""

    def valued(row: CompositorEffect, entry: Valued[Entry]) -> Outcome[None]:
        def scoped(held: bpy.types.SceneCompositorEffect) -> Outcome[None]:
            scope.callback(lambda name: identity.telemetry.faulted(rows.removed(identity, target, name)), held.name)
            return entry.rebased("").map(lambda values: restored(identity, held, values).map(lambda _: None)).default_value(Ok(None))

        return rows.placed(identity, target, row, entry.structure, rasters=rasters).bind(scoped)

    return accumulated(itertools.starmap(valued, offered)).map(lambda _: None)


def _restoring(scope: ExitStack) -> Restoring:
    def restored() -> Outcome[None]:
        scope.close()
        return Ok(None)

    return restored


def _effect_preview(key: Hashable, pixels: NDArray[numpy.float32], proxy: _Proxy) -> Outcome[EffectPreview]:
    if pixels.shape != (*proxy.data.shape, 4):
        return Error(Fault.of(Reason.OUTSIDE, EffectPreview, pixels.shape, member=f"RGBA preview with source extent {proxy.data.shape}"))
    pixels.setflags(write=False)
    return Ok(EffectPreview(key=key, pixels=pixels, data=proxy.data, camera=proxy.camera))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["EffectPreview", "EffectTiles", "EntryTile", "Tiled"]
