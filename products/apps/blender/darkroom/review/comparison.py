"""Slices of one render under other looks, or under a range of values for one control."""

from collections.abc import Callable, Hashable, Mapping
from functools import cached_property, partial
import math
from typing import Annotated, Final, override

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec
import numpy

from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions, Declaration
from rasm.addons.settings.attachments import Attachment
from rasm.compositing.effects.inputs import entered, entry_value, snapshot
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.records import EffectScale
from rasm.compositing.effects.registration import SceneEffects
from rasm.datablocks.rna.conditions import Condition
from rasm.datablocks.rna.structs import BpyStruct, context_member
from rasm.datablocks.rna.values import Scalar
from rasm.editors.drawing.overlays import RedrawTrigger
from rasm.editors.image_editor.viewers import image_rect
from rasm.editors.layout.buttons import OperatorButton
from rasm.editors.layout.rows import Layout
from rasm.editors.screens.areas import AreaRef, EditorArea
from rasm.nodes.interfaces.ports import Socket
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.hashes import content_hash, ContentHash
from rasm.render_sessions.capture.results import active_render_slot, displayed_slot
from rasm.render_sessions.tiles.previews import EffectTiles
from rasm.render_sessions.tiles.rendering import Tiled, TileEdit
from rasm.scene_editing.viewport.comparison import SliceView
from rasm.scene_editing.viewport.slices import SlicePicture

# --- [VALUES] ---------------------------------------------------------------------------

MOST_STRIPS: Final = 9
SLICE_MEMORY: Final = 512 * 2**20

# --- [TYPES] ----------------------------------------------------------------------------


class Candidate[K: Hashable](msgspec.Struct, frozen=True, kw_only=True):
    """One picture of a comparison: what choosing it does, its caption, and the change it renders."""

    key: K
    label: str
    record: Tiled
    scale: EffectScale = EffectScale.BROAD
    pinned: bool = False


class TestStrip(bpy.types.PropertyGroup):
    """Steps of a test strip and the range they cover."""

    count: Annotated[int, bpy.props.IntProperty(name="Strips", description="Steps across the test strip", min=5, max=MOST_STRIPS, default=7)]
    spread: Annotated[
        float,
        bpy.props.FloatProperty(name="Range", description="Range the strip covers around the current value, 1 for the control's usual range", min=0.001, soft_min=0.05, soft_max=2.0, default=1.0),
    ]


class Parameter(msgspec.Struct, frozen=True):
    """Compositor entry and input a test strip changes."""

    pointer: int
    name: str
    effect: Identifier
    socket: Identifier


class Stepped(msgspec.Struct, frozen=True, kw_only=True):
    """Active entry with the control its test strip steps and the value it holds."""

    entry: bpy.types.SceneCompositorEffect
    effect: CompositorEffect
    socket: Socket
    current: int | float

    @property
    def parameter(self) -> Parameter:
        """Identity of the stepped input."""
        return Parameter(self.entry.as_pointer(), self.entry.name, self.effect.kind, self.socket.key)

    @property
    def domain(self) -> tuple[float, float]:
        """Values the control accepts."""
        return option.of_optional(self.socket.min_value).default_value(-math.inf), option.of_optional(self.socket.max_value).default_value(math.inf)

    def span(self, spread: float) -> float:
        """Values a share of the usual range covers, of the accepted range where none is declared."""
        low, high = self.effect.usual or (option.of_optional(self.socket.min_value).default_value(0.0), option.of_optional(self.socket.max_value).default_value(1.0))
        return spread * max(high - low, 1e-6)

    def candidates(self, count: int, spread: float, /) -> tuple[int | float, ...]:
        """Evenly spaced values around the current one, moved as a whole to stay inside the accepted range."""
        low, high = self.domain
        total = min(self.span(spread), high - low)
        start = max(low, min(self.current - total * 0.5, high - total))
        values = tuple(start + index * total / (count - 1) for index in range(count))
        return tuple(dict.fromkeys(map(round, values))) if isinstance(self.current, int) else values


STRIP: Final = Attachment(key="test_strip", form=TestStrip, owner=bpy.types.Scene)


class Comparable(Condition, frozen=True, kw_only=True, eq=False):
    """Holds while the Image Editor shows the render the effect previews are made from."""

    tiles: EffectTiles
    identity: Identity

    @override
    def holds(self, context: bpy.types.Context, item: Option[BpyStruct] = NOTHING) -> bool:
        return captured(self.tiles, self.identity, context).is_some()

    @property
    @override
    def message(self) -> str:
        return "the latest render in this editor"


class EffectComparison(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """Compares a finished render under each of `looks` and under steps of the active effect's main control."""

    rows: SceneEffects
    tiles: EffectTiles
    looks: Mapping[str, Tiled]
    apply: Callable[[Identity, bpy.types.Context, str], Outcome[None]]

    @cached_property
    def by_look(self) -> SliceView[tuple[str | None, ContentHash]]:
        """Every look beside the current effects, the one chosen applied at full strength."""
        return self._compared("compare_looks", self._looks, lambda identity, context, look: Ok(None) if look is None else self.apply(identity, context, look))

    @cached_property
    def by_value(self) -> SliceView[tuple[tuple[Parameter, int | float], ContentHash]]:
        """The active effect at even steps of its main control, the one chosen written into it."""
        view = self._compared("test_strip", self._steps, self._written, ((STRIP, "spread"), (STRIP, "count")))
        return msgspec.structs.replace(view, page_size=MOST_STRIPS)

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Registers the strip settings and the effect previews."""
        return (STRIP, self.tiles)

    def acquisitions(self, _identity: Identity) -> Acquisitions:
        """Returns both comparisons."""
        return (self.by_look, self.by_value)

    def button(self, view: SliceView[tuple[str | None, ContentHash]] | SliceView[tuple[tuple[Parameter, int | float], ContentHash]], **keywords: Scalar) -> Layout:
        """Opens a comparison, dimmed with the reason while the editor shows no render to compare."""
        return Layout(
            builder=Some(lambda identity: Ok((OperatorButton(target=view.opening, condition=Some(Comparable(tiles=self.tiles, identity=identity)), keywords=keywords),))), prerequisites=(view,)
        )

    # --- [CANDIDATES]

    def _looks(self, _identity: Identity, scene: bpy.types.Scene) -> Outcome[tuple[Candidate[str | None], ...]]:
        effects = scene.compositor_effects
        return Ok((Candidate(key=None, label="Current", record=effects[-1].name if effects else (), pinned=True), *(Candidate(key=name, label=name, record=look) for name, look in self.looks.items())))

    def stepped(self, identity: Identity, scene: bpy.types.Scene) -> Outcome[Stepped]:
        """Reads the active entry and the number its main control holds."""
        entry = scene.compositor_effects.active
        if entry is None:
            return Error(Fault.of(Reason.ABSENT, scene.compositor_effects, member="active effect"))

        def read(effect: CompositorEffect) -> Outcome[Stepped]:
            socket = next((item for item in effect.interface.socket_items("INPUT") if item.key == effect.main), None)
            if socket is None:
                return Error(Fault.of(Reason.ABSENT, effect.title, member="main control"))
            match entry_value(identity, entry, socket):
                case Ok((int() | float()) as number) if not isinstance(number, bool):
                    return Ok(Stepped(entry=entry, effect=effect, socket=socket, current=number))
                case Error(faults):
                    return Error(faults)
                case _:
                    return Error(Fault.of(Reason.OUTSIDE, entry.name, member=socket.key))

        return self.rows.row(identity, entry).to_result_with(partial(Fault.of, Reason.ABSENT, scene.compositor_effects, member="active effect")).bind(read)

    def _steps(self, identity: Identity, scene: bpy.types.Scene) -> Outcome[tuple[Candidate[tuple[Parameter, int | float]], ...]]:
        def candidates(held: Stepped, strip: TestStrip) -> tuple[Candidate[tuple[Parameter, int | float]], ...]:
            parameter = held.parameter
            return tuple(
                Candidate(
                    key=(parameter, value),
                    label=f"{held.socket.title} {value:.4g}" + (" · Current" if math.isclose(value, held.current, rel_tol=1e-6, abs_tol=1e-6) else ""),
                    record=TileEdit(name=parameter.name, values=snapshot({parameter.socket: value})),
                    scale=held.effect.scale,
                )
                for value in held.candidates(strip.count, strip.spread)
            )

        return combined(self.stepped(identity, scene), STRIP.read(identity, scene)).map(candidates)

    def _written(self, identity: Identity, context: bpy.types.Context, choice: tuple[Parameter, int | float]) -> Outcome[None]:
        parameter, value = choice

        def applied(held: Stepped) -> Outcome[None]:
            return (
                entered(identity, held.entry, {held.socket.key: value}).map(lambda _: None)
                if held.parameter == parameter
                else Error(Fault.of(Reason.UNMET, held.entry.name, member="the effect that was compared"))
            )

        return context_member(context, bpy.types.Scene).bind(partial(self.stepped, identity)).bind(applied)

    # --- [VIEWS]

    def _compared[K: Hashable](
        self,
        key: Identifier,
        candidates: Callable[[Identity, bpy.types.Scene], Outcome[tuple[Candidate[K], ...]]],
        chosen: Callable[[Identity, bpy.types.Context, K], Outcome[None]],
        refreshes: tuple[RedrawTrigger, ...] = (),
    ) -> SliceView[tuple[K, ContentHash]]:
        def choose(identity: Identity, context: bpy.types.Context, choice: tuple[K, ContentHash]) -> Outcome[None]:
            picked, compared = choice
            return (
                captured(self.tiles, identity, context)
                .filter(lambda shown: shown[1] == compared)
                .to_result_with(lambda: Fault.of(Reason.UNMET, "Comparison", member="the render that was compared"))
                .bind(lambda _: chosen(identity, context, picked))
            )

        def released(identity: Identity, scene: bpy.types.Scene, area: AreaRef) -> Outcome[None]:
            self.tiles.release_where(identity, scene, partial(outdated, (area, key), 0))
            return Ok(None)

        return SliceView(
            key=key, read=partial(self._pictures, key, candidates), choose=choose, release=Some(released), spaces=(bpy.types.SpaceImageEditor,), refreshes=(self.tiles.changed, *refreshes)
        )

    def _pictures[K: Hashable](
        self, key: Identifier, candidates: Callable[[Identity, bpy.types.Scene], Outcome[tuple[Candidate[K], ...]]], identity: Identity, context: bpy.types.Context
    ) -> Outcome[tuple[SlicePicture[tuple[K, ContentHash]], ...]]:
        match captured(self.tiles, identity, context), EditorArea.current(context).to_option().bind(lambda at: at.ref), context.region:
            case Some((scene, source)), Some(area), bpy.types.Region() as region:

                def sampled(held: tuple[Candidate[K], ...]) -> tuple[SlicePicture[tuple[K, ContentHash]], ...]:
                    self.tiles.release_where(identity, scene, partial(outdated, (area, key), len(held)))
                    side = slice_side(region, len(held))
                    pictures = tuple(
                        SlicePicture(key=(item.key, source), label=item.label, pixels=preview.pixels, token=preview.key, pinned=item.pinned)
                        for index, item in enumerate(held)
                        for preview in self.tiles.sample(identity, scene, (area, key, index), item.record, side=side, scale=item.scale).to_list()
                    )
                    return pictures if len(pictures) == len(held) else ()

                return candidates(identity, scene).map(sampled)
            case _:
                return Error(Fault.of(Reason.UNMET, "Comparison", member="the latest render in this editor"))


# --- [OPERATIONS] -----------------------------------------------------------------------


def captured(tiles: EffectTiles, identity: Identity, context: bpy.types.Context) -> Option[tuple[bpy.types.Scene, ContentHash]]:
    """Returns the scene of the render an Image Editor shows, with the identity of its pixels, while effect previews hold them."""
    active, space = context.scene, context.space_data
    if not isinstance(space, bpy.types.SpaceImageEditor):
        return NOTHING

    def held(scene: bpy.types.Scene, slot: bpy.types.RenderSlot) -> Option[tuple[bpy.types.Scene, ContentHash]]:
        source = active_render_slot(scene, space).bind(lambda place: tiles.proxy_key(identity, scene, slot=place[0]))
        return source.map(lambda pixels: (scene, content_hash(bpy.types.SpaceImageEditor, slot.as_pointer(), pixels)))

    return displayed_slot(active, space).filter(lambda shown: shown[0] == active).bind(lambda shown: held(*shown))


def slice_side(region: bpy.types.Region, count: int, /) -> int:
    """Returns the longer side in pixels each picture renders at: its size on screen, up to an equal share of the memory a comparison takes."""
    frame = image_rect(region)
    shown = max(min(frame.width, region.width), min(frame.height, region.height))
    return max(1, round(min(shown, math.sqrt(SLICE_MEMORY / (4 * numpy.dtype(numpy.float32).itemsize * max(1, count))))))


def outdated(group: tuple[AreaRef, Identifier], size: int, candidate: Hashable, /) -> bool:
    """Tests whether a preview belongs to one editor's comparison past its first `size` pictures."""
    match candidate:
        case (AreaRef() as area, str(key), int(index)):
            return (area, key) == group and index >= size
        case _:
            return False
