"""Tiles that show an effect or a look on the picture: asked for where they are drawn, over the last finished render, and made again as the scene changes."""

from collections.abc import Callable, Generator, Hashable, Mapping
from contextlib import contextmanager, ExitStack, nullcontext
from dataclasses import dataclass, field
from functools import cache, cached_property, partial
import itertools

import bpy
from cachetools import LRUCache
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.drawing.overlays import RedrawSignal
from rasm.addons.icons import PreviewKey, PREVIEWS
from rasm.addons.lifecycle.callbacks import Handler
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.operators.operator import Draw
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.addons.theme import Metrics
from rasm.compositing.effects.catalog import EffectCatalog, SceneEffects
from rasm.compositing.effects.declaration import CompositorEffect, EffectScale, Entry
from rasm.compositing.effects.entries import PlacedEffect
from rasm.compositing.operations.motion import rate
from rasm.compositing.stacks.blocks import PackedBlock
from rasm.compositing.stacks.layers import LayerStack, RenderPass
from rasm.compositing.stacks.looks import LastLook, Look, SceneLook
from rasm.compositing.stacks.recombination import Recombined
from rasm.compositing.stacks.store import SceneStacks
from rasm.datablocks.evaluation.depsgraph import SceneFrame
from rasm.datablocks.evaluation.updates import when_updated
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.rna.structs import BpyStruct
from rasm.datablocks.rna.values import Value
from rasm.datablocks.snapshots.records import Snapshot
from rasm.image_data.color import display_view
from rasm.image_data.packed import PackedImage
from rasm.nodes.settings.contents import EditorSettings
from rasm.rasters.color.viewing import converted_image, DisplayView
from rasm.rasters.files.images import ImageFile
from rasm.rasters.frames import Raster, Rectangle
from rasm.records.faults import accumulated, combined, Fault, Faults, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.hashes import content_hash, ContentHash
from rasm.render.capture.frames import CompletedRender
from rasm.render.capture.results import RENDERS, ResultRead
from rasm.render.compositor_effects import Enabled, move_effect
from rasm.render.dependencies import content_fingerprint
from rasm.render.execution.render import is_private_render
from rasm.render.previews.compositor import RoutedEntry, Staging
from rasm.render.previews.feeds import PictureFeed, PreviewPriority
from rasm.render.previews.revisions import REVISIONS
from rasm.render.previews.scene import PreviewScene
from rasm.render.previews.studio import PreviewLighting
from rasm.render.resolution.framing import render_rasters

# --- [TYPES] ----------------------------------------------------------------------------

type Tiled = Entry | LayerStack | SceneLook | Look[SceneLook] | TileEdit | str | tuple[Entry, ...]
type TilePlace = tuple[IdReference[bpy.types.Scene], PreviewPriority, Hashable]


class TileEdit(msgspec.Struct, frozen=True, kw_only=True):
    """Input values to try on an effect of the scene, by its name."""

    name: str
    values: Mapping[Identifier, Value | EditorSettings]


# --- [PICTURES]


class EffectPreview(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """A rendered preview's identity, associated display pixels in top-first rows, and matched framing."""

    key: Hashable
    pixels: NDArray[numpy.float32]
    data: Raster
    camera: Raster


class Proxy(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """Last finished render's encoded pixels, native fitted windows, and captured data and camera grids."""

    file: ImageFile
    encoding: Option[PyOpenColorIO.Processor]
    data: Raster
    camera: Raster
    number: int | None
    time: SceneFrame

    @cached_property
    def key(self) -> ContentHash:
        """Content identity of the stored plane and framing."""
        return content_hash(
            Proxy, self.data, self.camera, self.number, self.time, self.file.colorspace, self.encoding.map(lambda source: source.getCacheID()).to_optional(), arrays=(self.file.pixels,)
        )

    def prepared(self, config: PyOpenColorIO.Config, ask: "TileAsk", /) -> Outcome["Proxy"]:
        """Converts to scene-linear light and fits the picture, retaining the camera grid. Fine detail uses a full-size crop centered on the requested region."""
        linear = converted_image(config, PyOpenColorIO.ROLE_SCENE_LINEAR, self.file, source=self.encoding)
        if ask.scale is EffectScale.FINE:
            return linear.map(lambda file: self._cropped(file, ask.side, ask.crop or Rectangle()))
        fitted = linear.bind(lambda file: file.fitted((ask.side, ask.side)))
        return fitted.map(lambda file: msgspec.structs.replace(self, file=file, data=msgspec.structs.replace(self.data, shape=file.pixels.shape[:2])))

    def _cropped(self, file: ImageFile, side: int, about: Rectangle, /) -> "Proxy":
        (height, width), bounds = file.pixels.shape[:2], self.data.bounds
        wide, high = min(side, width), min(side, height)
        left = max(0, min(width - wide, round((about.left + about.right) * 0.5 * width - wide * 0.5)))
        top = max(0, min(height - high, round((1.0 - (about.bottom + about.top) * 0.5) * height - high * 0.5)))
        across, down = map(float, self.data.step)
        header = OpenImageIO.ImageSpec(file.header)
        header.width = header.full_width = wide
        header.height = header.full_height = high
        file = msgspec.structs.replace(file, pixels=numpy.ascontiguousarray(file.pixels[top : top + high, left : left + wide]), header=header)
        cut = Rectangle(left=bounds.left + left * across, right=bounds.left + (left + wide) * across, top=bounds.top - top * down, bottom=bounds.top - (top + high) * down)
        return msgspec.structs.replace(self, file=file, data=Raster(bounds=cut, shape=(high, wide)))


# --- [REQUESTS]


class TilePlan(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Routed, offered, and layer-stack preview entries for one tile render, with the pictures, masks and clips the stack brings along."""

    routed: tuple[RoutedEntry, ...] = ()
    offered: tuple[Entry, ...] = ()
    stack: LayerStack | None = None
    blocks: tuple[PackedImage | PackedBlock, ...] = ()


class TileAsk(msgspec.Struct, frozen=True, kw_only=True):
    """What a place shows: a record tried on the picture at a side in pixels, fitted or cropped at full size."""

    record: Tiled
    side: int
    scale: EffectScale = EffectScale.BROAD
    crop: Rectangle | None = None


@dataclass(frozen=True, slots=True, kw_only=True)
class TileRequest:
    """A tile to render, the same as every other with its key. `icon` names it among Blender's icons, `None` for one that shows pixels."""

    key: Hashable
    ask: TileAsk = field(compare=False)
    plan: Outcome[tuple[TilePlan, DisplayView]] = field(compare=False)
    icon: PreviewKey | None = field(default=None, compare=False)


@dataclass(slots=True, eq=False)
class TileState:
    """Captured render of each scene, what every place asks for, and the last picture of each that shows pixels.

    A place holds a token beside its question, which stands for content no hash covers and is another one after each change of the scene.
    """

    proxies: dict[IdReference[bpy.types.Scene], Proxy] = field(default_factory=dict)
    asked: dict[TilePlace, tuple[TileAsk, object]] = field(default_factory=dict)
    last: dict[TilePlace, tuple[TileAsk, EffectPreview]] = field(default_factory=dict)
    fitted: LRUCache[Hashable, Proxy] = field(default_factory=lambda: LRUCache(8))

    def release(self, places: tuple[TilePlace, ...], /) -> None:
        """Drops requests and any pictures left on display at the same places."""
        seq.iter(self.asked.__delitem__)(places)
        seq.iter(self.last.__delitem__)(self.last.keys() & places)

    def fitted_picture(self, source: IdReference[bpy.types.Scene], ask: TileAsk, /) -> Outcome[Proxy | None]:
        """Returns the captured render of a scene at the size of a tile, `None` before the first one."""
        proxy, config = self.proxies.get(source), PyOpenColorIO.GetCurrentConfig()
        if proxy is None:
            return Ok(None)
        key = proxy.key, config.getCacheID(config.getCurrentContext()), ask.side, ask.scale, ask.crop
        return option.of_optional(self.fitted.get(key)).map(Ok).default_with(lambda: proxy.prepared(config, ask).map(partial(self.fitted.setdefault, key)))


# --- [TILES]


class EffectTiles(msgspec.Struct, frozen=True, kw_only=True, dict=True, eq=False):
    """Tiles of effects over the last finished render, asked for where they are drawn and made again as the scene changes.

    A tile shows the picture fitted into it, or a crop of it at full size for fine detail.
    """

    catalog: EffectCatalog
    isolated: bool = False
    preview: PreviewScene = PreviewScene()

    @cached_property
    def changed(self) -> RedrawSignal:
        """Picture previews are ready or the captured source has changed."""
        return RedrawSignal()

    @cached_property
    def states(self) -> Resource[TileState]:
        """Captured renders, and what the editors ask for."""
        return Resource[TileState](made=lambda _addon: nullcontext(TileState()), renewed=lambda _held: TileState())

    @cached_property
    def pictures(self) -> PictureFeed[TilePlace, TileRequest, EffectPreview | PreviewKey]:
        """Pictures by place, those out of sight kept up to 256 of the size Blender renders icons at."""
        return PictureFeed(
            wanted=self.wanted,
            make=self._made,
            limit=bpy.app.render_preview_size**2 * 4 * numpy.dtype(numpy.float32).itemsize * 256,
            size=lambda made: made.pixels.nbytes if isinstance(made, EffectPreview) else 0,
            rank=lambda place: place[1],
        )

    # --- [PLANNING]

    def closes(self, addon: Addon, item: RoutedEntry) -> bool:
        """Whether this routed entry forms the picture for a display."""
        return self.catalog.closes(self.catalog.running(item.entry, addon.manifest.id))

    def routed(self, addon: Addon, scene: bpy.types.Scene) -> tuple[RoutedEntry, ...]:
        """Returns preview-enabled entries, the closing effect's alone while isolated."""
        held = RoutedEntry.of(scene, Enabled.PREVIEW)
        return tuple(item for item in held if self.closes(addon, item)) if self.isolated else held

    def planned_tile(self, addon: Addon, scene: bpy.types.Scene, record: Tiled, routed: tuple[RoutedEntry, ...]) -> Outcome[TilePlan]:
        """Builds a tiled record's preview stack."""
        effects = SceneEffects(scene, self.catalog, addon.manifest.id)

        def offered(entries: tuple[Entry, ...], kept: tuple[RoutedEntry, ...], stack: LayerStack | None = None) -> Outcome[TilePlan]:
            closing = self.catalog.closing
            if closing is None or any(self.closes(addon, item) for item in kept) or self.catalog.forms(entries):
                return Ok(TilePlan(routed=kept, offered=entries, stack=stack))
            live = next((item.entry for item in routed if self.closes(addon, item)), None)
            first = closing.seeded(scene).map(Entry) if live is None else effects.find(live.name).bind(PlacedEffect.read)
            return first.map(lambda entry: TilePlan(routed=kept, offered=(entry, *entries), stack=stack))

        def unstacked(held: tuple[RoutedEntry, ...]) -> tuple[RoutedEntry, ...]:
            stacked = frozenset(stack.owner for stack in SceneStacks(effects).entries())
            return tuple(item for item in held if item.entry not in stacked)

        match record:
            case TileEdit(name=name, values=values):

                def edited(held: PlacedEffect) -> Outcome[TilePlan]:
                    if (target := next((item for item in routed if item.entry == held.owner), None)) is not None:
                        return offered((), tuple(msgspec.structs.replace(item, values=values) if item is target else item for item in routed))
                    changed = held.structure().bind(lambda structure: held.values(structure).bind(lambda current: held.effect.filled(structure, {**current, **values})))
                    return changed.bind(lambda entry: offered((entry,), routed))

                return effects.find(name).bind(edited)
            case str(name):
                if (position := scene.compositor_effects.find(name)) == -1:
                    return Error(Fault.of(Reason.ABSENT, scene.compositor_effects, member=name))
                through = frozenset(itertools.islice(scene.compositor_effects, position + 1))
                return offered((), tuple(item for item in routed if item.entry in through))
            case Entry() as entry:

                def tried(chosen: CompositorEffect) -> Outcome[TilePlan]:
                    rank = self.catalog.keyed[chosen.kind].rank
                    running = ((item, self.catalog.running(item.entry, addon.manifest.id)) for item in routed)
                    replaced = next((item for item, effect in running if effect is not None and self.catalog.keyed[effect.kind].rank == rank), None)
                    return offered((entry,), tuple(item for item in routed if item is not replaced))

                return self.catalog.find(entry).bind(tried)
            case Look() as look:
                return look.converted().bind(lambda content: self.planned_tile(addon, scene, content, routed)).map(lambda plan: msgspec.structs.replace(plan, blocks=look.blocks))
            case SceneLook(stack=stack) as finish:

                def joined(last: LastLook, wanted: SceneLook) -> Outcome[TilePlan]:
                    shown = tuple(entry for entry in wanted.effects.values() if entry.enabled(Enabled.PREVIEW))
                    back = frozenset(name for name, flags in last.aside.items() if Enabled.PREVIEW in flags and name not in wanted.last.aside)
                    kept = routed if self.isolated or not back else RoutedEntry.of(scene, Enabled.PREVIEW, also=back)
                    replaced = {*last.brought, *wanted.last.aside}
                    return offered(shown, tuple(item for item in unstacked(kept) if item.entry.name not in replaced), stack)

                return finish.joining(effects).bind(lambda pair: joined(*pair))
            case LayerStack() as stack:
                return offered((), unstacked(routed), stack)
            case entries:
                return offered(entries, ())

    # --- [RENDERING]

    def render_plan(self, addon: Addon, plan: TilePlan, side: int, scene: bpy.types.Scene, picture: Proxy | None, view: DisplayView) -> Outcome[NDArray[numpy.float32]]:
        """Renders a `TilePlan` through `self.preview`, formed by the view where no closing effect forms it."""
        staging = Staging(
            source=scene,
            input=(side, side) if picture is None else picture.file.pixels,
            entries=plan.routed,
            place=partial(self.place_plan, plan, has_input=picture is not None),
            rasters=None if picture is None else (picture.data, picture.camera),
            time=None if picture is None else picture.time,
        )
        read = self.preview.rendered(addon, staging)
        return (read if self.catalog.closing is not None else read.bind(lambda held: held.formed(view, PyOpenColorIO.GetCurrentConfig()))).map(lambda held: held.plane)

    def place_plan(self, plan: TilePlan, scope: ExitStack, addon: Addon, _source: bpy.types.Scene, target: bpy.types.Scene, *, has_input: bool) -> Outcome[None]:
        """Places effects and the optional layer stack in the caller's preview lifetime."""
        effects = SceneEffects(target, self.catalog, addon.manifest.id)

        def stacked(stack: LayerStack) -> Outcome[None]:
            missing = tuple(layer.name for layer in stack.walked() if isinstance(layer.source, RenderPass | Recombined))
            if missing:
                return Error(Fault.of(Reason.ABSENT, target, member=f"preview render passes for {', '.join(missing)}"))
            opened = msgspec.structs.replace(Look.of(stack), blocks=plan.blocks).opened(scope=scope)
            added = opened.bind(lambda held: SceneStacks(effects).add(held, files=False, scope=scope))
            return added.bind(lambda held: move_effect(target, held.owner, int(has_input))).map(lambda _: None)

        placed = (effects.place(msgspec.structs.replace(entry, enables=frozenset(Enabled)), scope=scope) for entry in plan.offered)
        return (Ok(None) if plan.stack is None else stacked(plan.stack)).bind(lambda _: accumulated(placed)).map(lambda _: None)

    # --- [REQUESTS]

    def wanted(self, addon: Addon, _context: bpy.types.Context, /) -> Outcome[Mapping[TilePlace, TileRequest]]:
        """Plans the tile of every place, keyed by all it depends on, once each scene is read. A place whose plan fails keeps its fault to itself."""
        state, previews = self.states[addon], PREVIEWS[addon]
        live = IdReference.live({*state.proxies, *(place[0] for place in state.asked)})
        lost = tuple(place for place in state.asked if place[0] not in live)
        state.release(lost)
        seq.iter(state.proxies.__delitem__)(state.proxies.keys() - live.keys())
        erased = accumulated(previews.dropped((self.states, place)) for place in lost)
        asked = {place: held for place, held in state.asked.items() if place[1] is PreviewPriority.SHOWN or place[0] in state.proxies}
        if not asked:
            return erased.map(lambda _: {})
        config, lighting = PyOpenColorIO.GetCurrentConfig(), PreviewLighting()
        colors = config.getCacheID(config.getCurrentContext()), bpy.data.colorspace.working_space

        @cache
        def context(source: IdReference[bpy.types.Scene]) -> Outcome[tuple[Snapshot, DisplayView, tuple[object, ...]]]:
            scene, proxy = live[source], state.proxies.get(source)
            fields = scene.frame_current_final if proxy is None else None, rate(scene), None if proxy is None else proxy.key, REVISIONS[addon].revision(scene)
            return self.preview.engine(scene).map(lambda engine: (engine, display_view(scene), fields))

        @cache
        def routes(source: IdReference[bpy.types.Scene]) -> tuple[RoutedEntry, ...]:
            return self.routed(addon, live[source])

        plans = {place: combined(context(place[0]), self.planned_tile(addon, live[place[0]], ask.record, routes(place[0]))).outcome for place, (ask, _) in asked.items()}
        entries = tuple(dict.fromkeys(item.entry for found in plans.values() for _, plan in found.to_option().to_list() for item in plan.routed))

        def keyed(read: tuple[Option[ContentHash], ...]) -> dict[TilePlace, TileRequest]:
            hashes, images = dict(zip(entries, read[: len(entries)], strict=True)), read[len(entries) :]

            def request(place: TilePlace, ask: TileAsk, token: object) -> TileRequest:
                match plans[place]:
                    case Ok(((engine, view, fields), plan)):
                        content = (*(hashes[item.entry] for item in plan.routed), *images)
                        routed = tuple(item.values for item in plan.routed)
                        environment = engine, view.content_key, fields, ask.side, ask.scale, ask.crop, colors, lighting
                        known = tuple(key for held in content for key in held.to_list())
                        key = (
                            content_hash(EffectTiles, plan.offered, plan.stack, tuple(held.identity for held in plan.blocks), environment, routed, known)
                            if len(known) == len(content) and all(isinstance(block, PackedImage) or block.content is not None for block in plan.blocks)
                            else token
                        )
                        icon = PreviewKey.read(key, ask.side) if place[1] is PreviewPriority.SHOWN else None
                        return TileRequest(key=key if icon is None else (place, icon), ask=ask, plan=Ok((plan, view)), icon=icon)
                    case Error(faults):
                        return TileRequest(key=token, ask=ask, plan=Error(faults))

            return {place: request(place, *held) for place, held in asked.items()}

        light = lighting.image().map(lambda image: option.of_optional(image).to_list())
        return combined(erased, light.bind(lambda images: content_fingerprint((*entries, *images)))).map(lambda _, read: keyed(read))

    def _made(self, addon: Addon, place: TilePlace, request: TileRequest, /) -> Outcome[EffectPreview | PreviewKey]:
        state, previews, slot = self.states[addon], PREVIEWS[addon], (self.states, place)
        ask, icon = request.ask, request.icon
        if icon is not None and previews.read(slot, icon).is_some():
            return Ok(icon)

        def finished(picture: Proxy | None, plane: NDArray[numpy.float32]) -> Outcome[EffectPreview | PreviewKey]:
            if icon is not None:
                return previews.written(slot, icon, Some(icon.checkered(plane))).map(lambda _: icon)
            if picture is None or plane.shape != (*picture.data.shape, 4):
                return Error(Fault.of(Reason.OUTSIDE, EffectPreview, plane.shape, member="RGBA pixels of the picture they are made from"))
            plane.setflags(write=False)
            return Ok(EffectPreview(key=request.key, pixels=plane, data=picture.data, camera=picture.camera))

        return combined(place[0].resolve(), request.plan, state.fitted_picture(place[0], ask)).bind(
            lambda scene, ready, picture: self.render_plan(addon, ready[0], ask.side, scene, picture, ready[1]).bind(partial(finished, picture))
        )

    # --- [READS]

    def proxy_key(self, addon: Addon, scene: bpy.types.Scene, /, *, number: int | None = None) -> Option[ContentHash]:
        """Identity of the captured source and framing, Nothing where it came from another render than `number`."""
        held = option.of_optional(self.states[addon].proxies.get(IdReference.of(scene)))
        return held.filter(lambda proxy: number is None or proxy.number == number).map(lambda proxy: proxy.key)

    def _asked(self, addon: Addon, place: TilePlace, ask: TileAsk, /) -> Option[Outcome[EffectPreview | PreviewKey]]:
        """Asks for a tile, and returns what it was made into, Nothing while it is being made."""
        asked = self.states[addon].asked
        if place not in asked or asked[place][0] != ask:
            asked[place] = ask, object()
            self.pictures.refresh(addon)
        return self.pictures.asked(addon, place).filter(lambda request: request.ask == ask).bind(partial(self.pictures.result, addon))

    def sample(
        self, addon: Addon, scene: bpy.types.Scene, slot: Hashable, record: Tiled, /, *, side: int, scale: EffectScale = EffectScale.BROAD, crop: Rectangle | None = None
    ) -> Option[EffectPreview]:
        """Asks for a picture and returns it once there is one. As the scene changes the last one stays until the next is ready."""
        state, place, ask = self.states[addon], (IdReference.of(scene), PreviewPriority.ACTIVE, slot), TileAsk(record=record, side=side, scale=scale, crop=crop)
        if side <= 0 or place[0] not in state.proxies:
            return NOTHING
        match self._asked(addon, place, ask):
            case Some(Ok(EffectPreview() as made)):
                state.last[place] = ask, made
            case Some(_):
                state.last.pop(place, None)
            case _:
                pass
        return option.of_optional(state.last.get(place)).filter(lambda held: held[0] == ask).map(lambda held: held[1])

    def release_where(self, addon: Addon, scene: bpy.types.Scene, predicate: Callable[[Hashable], bool], /) -> None:
        """Gives up the pictures of a scene whose slot a condition holds for."""
        state, source = self.states[addon], IdReference.of(scene)
        dropped = tuple(place for place in state.asked if place[0] == source and place[1] is PreviewPriority.ACTIVE and predicate(place[2]))
        state.release(dropped)
        if dropped:
            self.pictures.refresh(addon)

    def icon(self, addon: Addon, scene: bpy.types.Scene, slot: str, record: Tiled, /, side: int | None = None, *, scale: EffectScale = EffectScale.BROAD) -> Option[int]:
        """Asks for the tile of a slot at a side in pixels, that of Blender's icons while `None`, and returns its icon. As the scene changes the last one stays until the next is ready."""
        place = IdReference.of(scene), PreviewPriority.SHOWN, slot
        made = self._asked(addon, place, TileAsk(record=record, side=bpy.app.render_preview_size if side is None else side, scale=scale))
        shown = PREVIEWS[addon].get((self.states, place)).map(lambda preview: preview.icon_id)
        return shown.filter(lambda _: made.map(lambda held: held.is_ok()).default_value(value=True))

    def drawn(self, addon: Addon, /) -> Outcome[Draw[BpyStruct]]:
        """Draw the selected entry preview at panel width up to the native icon size."""

        def shown(layout: bpy.types.UILayout, context: bpy.types.Context, holder: BpyStruct, _addon: Addon) -> None:
            match holder, context.region:
                case bpy.types.SceneCompositorEffect(id_data=bpy.types.Scene() as scene, name=name), bpy.types.Region(width=width):
                    metrics = Metrics.read()
                    side = max(1, round(min(width - 2.0 * metrics.margin, metrics.preview)))
                    seq.iter(lambda icon: layout.template_icon(icon_value=icon, scale=side / metrics.unit))(self.icon(addon, scene, f"entry {name}", name, side).to_list())
                case _:
                    pass

        return Ok(shown)

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """What a tile is read from and rendered in."""
        return self.states, PREVIEWS, RENDERS, self.preview, self.pictures

    @contextmanager
    def declarations(self, addon: Addon) -> Generator[Declarations]:
        """Yields the capture of each finished render, and what has the tiles made again as a scene changes."""

        def captured(scene: bpy.types.Scene, _config: PyOpenColorIO.Config) -> Outcome[Callable[[CompletedRender], Outcome[None]]]:
            source, time = IdReference.of(scene), SceneFrame.of(scene)
            return render_rasters(scene, addon.manifest.id).map(lambda rasters: partial(consumed, source, rasters, time))

        def consumed(source: IdReference[bpy.types.Scene], rasters: tuple[Raster, Raster], time: SceneFrame, completed: CompletedRender) -> Outcome[None]:
            def stored(proxy: Proxy) -> Outcome[None]:
                state = self.states[addon]
                prior = state.proxies.get(source)
                state.proxies[source] = proxy
                if changed := prior is None or prior.key != proxy.key:
                    seq.iter(state.last.__delitem__)(tuple(place for place in state.last if place[0] == source))
                    self.pictures.refresh(addon)
                return self.changed.fired(changed=changed)

            def unrendered(faults: Faults) -> Outcome[None]:
                return Ok(None) if all(fault.reason is Reason.ABSENT for fault in faults) else Error(faults)

            def proxy(file: ImageFile) -> Outcome[Proxy]:
                return completed.source_encoding.map(
                    lambda processor: Proxy(file=file, encoding=processor, data=msgspec.structs.replace(rasters[0], shape=file.pixels.shape[:2]), camera=rasters[1], number=completed.number, time=time)
                )

            return completed.source().bind(proxy).bind(stored).or_else_with(unrendered)

        def outdated(scene: bpy.types.Scene, *_: object) -> Outcome[None]:
            """Has the icons still on screen ask again, so that no other is made anew."""
            state, source = self.states[addon], IdReference.of(scene)
            if not is_private_render(scene):
                state.asked = {place: held if place[0] != source else (held[0], object()) for place, held in state.asked.items() if place[0] != source or place[1] is PreviewPriority.ACTIVE}
            return Ok(None)

        with self.pictures.changed(addon).followed(self.changed.fired):
            yield (ResultRead(capture=captured), Handler(bpy.app.handlers.depsgraph_update_post, when_updated((bpy.types.ID,), outdated)), Handler(bpy.app.handlers.frame_change_post, outdated))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["EffectTiles", "TileEdit", "Tiled"]
