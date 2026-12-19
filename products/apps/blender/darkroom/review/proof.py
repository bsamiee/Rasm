"""Darkroom proofs: every stock look rendered beside the pinned model, and the active effect's main property stepped across a parameter test strip, each compared as slices of the latest captured render."""

from collections.abc import Callable, Hashable, Mapping
from functools import partial
import math
from typing import Annotated, Final

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
import msgspec

from rasm.blender.commands.operators import Answer, Call, Done, Empty, Operator
from rasm.blender.data.lifecycle.identity import Identity, Key
from rasm.blender.data.rna.descriptors import Value
from rasm.blender.data.rna.paths import rooted
from rasm.blender.nodes.interface import InterfacePanel, Socket
from rasm.blender.render.compositor.effects import CompositorEffect, EffectScale, Entry
from rasm.blender.render.compositor.inputs import captured, entered, snapshot, valued
from rasm.blender.render.compositor.recipes import Valued
from rasm.blender.render.outputs.results import active_render_slot
from rasm.blender.render.previews.tiles import Tiled
from rasm.blender.settings.attachments import Attachment
from rasm.blender.ui.images.slices import SlicePicture, SliceView
from rasm.blender.ui.resources.theme import Metrics
from rasm.blender.ui.screens.areas import AreaRef, Located
from rasm.records.faults import Fault, joined, Outcome, Reason
from rasm.records.stores import ContentHash

from ..catalog import effect_chain

# --- [CONSTANTS] ------------------------------------------------------------------------

MAX_STRIPS: Final = 9
MAX_SPREAD: Final = 1024.0

# --- [MODELS] ---------------------------------------------------------------------------


class TestStrip(bpy.types.PropertyGroup):
    """Strip count and the share of the main property's usual range one strip spans across a parameter test strip."""

    count: Annotated[int, bpy.props.IntProperty(name="Strips", description="Candidates across the test strip", min=5, max=MAX_STRIPS, default=7)]
    spread: Annotated[float, bpy.props.FloatProperty(name="Spread", description="Share of the usual range the whole strip spans", min=1.0 / MAX_SPREAD, max=MAX_SPREAD, default=1.0)]


class Stepped(msgspec.Struct, frozen=True, kw_only=True):
    """Active entry with its effect, record, captured values, main socket, and the value the entry holds there."""

    entry: bpy.types.SceneCompositorEffect
    effect: CompositorEffect
    record: Entry
    values: Mapping[Key, Value]
    socket: Socket
    current: float

    @property
    def usual(self) -> tuple[float, float]:
        """Everyday range of the main property, its domain while undeclared."""
        return self.effect.usual or (option.of_optional(self.socket.min_value).default_value(0.0), option.of_optional(self.socket.max_value).default_value(1.0))

    @property
    def domain(self) -> tuple[float, float]:
        """Hard range of the main socket."""
        return option.of_optional(self.socket.min_value).default_value(-math.inf), option.of_optional(self.socket.max_value).default_value(math.inf)

    def span(self, spread: float) -> float:
        """Total parameter span for one spread share of the usual range."""
        low, high = self.usual
        return spread * max(high - low, 1e-6)

    def within_domain(self, spread: float) -> bool:
        """Whether the requested span fits inside the main socket's hard domain."""
        low, high = self.domain
        return self.span(spread) <= (high - low) + 1e-9

    def candidates(self, count: int, spread: float, /) -> tuple[float, ...]:
        """Monotonic strip values centered on the current value and clamped as a window inside the socket domain."""
        low, high = self.domain
        total = min(self.span(spread), high - low)
        start = max(low, min(self.current - total * 0.5, high - total))
        step = total / (count - 1)
        return tuple(start + index * step for index in range(count))

    def tiled(self, value: float) -> Tiled:
        """Entry record with its main input replaced by `value`."""
        return Valued(self.record, values=snapshot({**self.values, self.socket.key: value}))


# --- [OPERATIONS] -----------------------------------------------------------------------


def proof_revision(identity: Identity, context: bpy.types.Context) -> Option[ContentHash]:
    """Captured source of the render slot the context's Image Editor shows."""
    match context.scene, context.space_data:
        case bpy.types.Scene() as scene, bpy.types.SpaceImageEditor(image=bpy.types.Image(type="RENDER_RESULT")) as space:
            index, _ = active_render_slot(scene, space)
            return effect_chain.tiles.proxy_key(identity, scene, slot=index)
        case _:
            return NOTHING


def slot(area: AreaRef, stem: str) -> str:
    """Tile slot of one candidate in one editor area."""
    return f"proof {area.screen_uid} {area.index} {stem}"


def pictured[K: Hashable](
    identity: Identity, context: bpy.types.Context, candidates: Callable[[bpy.types.Scene], Outcome[tuple[tuple[K, str, str, Tiled, EffectScale, bool], ...]]], refusal: str
) -> Outcome[tuple[SlicePicture[tuple[K, ContentHash]], ...]]:
    """Samples every candidate over the captured render at the editor's slice size, returning empty until every candidate is ready."""
    match proof_revision(identity, context), context.scene, Located.current(context).to_option().bind(lambda at: at.ref), context.region:
        case Some(captured_key), bpy.types.Scene() as scene, Some(area), bpy.types.Region() as region:
            side = max(1, round(min(region.width, Metrics.read().preview * 3)))

            def sampled(held: tuple[tuple[K, str, str, Tiled, EffectScale, bool], ...]) -> tuple[SlicePicture[tuple[K, ContentHash]], ...]:
                pictures = tuple(
                    SlicePicture(key=(key, captured_key), label=label, pixels=preview.pixels, pinned=pinned)
                    for key, tile_key, label, record, scale, pinned in held
                    for preview in effect_chain.tiles.sample(identity, scene, slot(area, tile_key), record, side=side, scale=scale).to_list()
                )
                return pictures if len(pictures) == len(held) else ()

            return candidates(scene).map(sampled)
        case _:
            return Error(Fault.of(Reason.UNMET, refusal, member="latest captured Render Result in the Image Editor"))


def released(identity: Identity, scene: bpy.types.Scene, area: AreaRef, keys: tuple[str, ...]) -> Outcome[None]:
    """Releases every candidate tile of one editor area."""
    seq.iter(lambda key: effect_chain.tiles.released(identity, scene, slot(area, key)))(keys)
    return Ok(None)


def current(identity: Identity, context: bpy.types.Context, captured_key: ContentHash) -> Outcome[None]:
    """Refuses a choice made after the captured render changed."""
    return (
        proof_revision(identity, context)
        .filter(lambda held: held == captured_key)
        .to_result_with(lambda: Fault.of(Reason.UNMET, "Proof", member="render changed during comparison"))
        .map(lambda _: None)
    )


# --- [LOOKS]


def look_candidates(scene: bpy.types.Scene) -> Outcome[tuple[tuple[str | None, str, str, Tiled, EffectScale, bool], ...]]:
    """Pinned model of the current stack, then every stock look across all pages."""
    effects = scene.compositor_effects
    return Ok((
        (None, "Model", "Model", effects[-1].name if effects else (), EffectScale.BROAD, True),
        *((name, name, name, look, EffectScale.BROAD, False) for name, look in effect_chain.stacks.looks.items()),
    ))


def choose_look(identity: Identity, context: bpy.types.Context, key: tuple[str | None, ContentHash]) -> Outcome[None]:
    """Applies the chosen look at full strength in one undo step, the pinned model keeping the current stack."""
    stem, captured_key = key
    return current(identity, context, captured_key).bind(lambda _: Ok(None) if stem is None else effect_chain.stacks.applied_look(identity, context, stem, 100).map(lambda _: None))


# --- [STRIP]


def scalar_value(held: Value, /) -> Option[float]:
    """Reads a numeric input value, excluding booleans."""
    match held:
        case bool():
            return NOTHING
        case int() | float():
            return Some(float(held))
        case _:
            return NOTHING


def stepped(identity: Identity, scene: bpy.types.Scene) -> Outcome[Stepped]:
    """Reads the active entry, its effect's main socket, and the scalar value it holds there."""
    missing = Fault.of(Reason.ABSENT, scene.compositor_effects, member="active Darkroom entry")

    def selected(entry: bpy.types.SceneCompositorEffect, row: CompositorEffect) -> Outcome[Stepped]:
        def measured(socket: Socket, record: Entry, values: Mapping[Key, Value]) -> Outcome[Stepped]:
            return (
                option
                .of_optional(values.get(socket.key))
                .bind(scalar_value)
                .map(lambda number: Stepped(entry=entry, effect=row, record=record, values=values, socket=socket, current=number))
                .to_result_with(lambda: Fault.of(Reason.ABSENT, entry.name, member=socket.key))
            )

        socket = next((item[0] for key, item, _, _ in row.interface.walked() if key == row.main and not isinstance(item, InterfacePanel)), None)
        return (
            option
            .of_optional(socket)
            .to_result_with(lambda: Fault.of(Reason.ABSENT, row.title, member="main property"))
            .bind(lambda held: joined(partial(measured, held), row.read(identity, entry), captured(identity, entry).map(valued)))
        )

    return option.of_optional(scene.compositor_effects.active).to_result(missing).bind(lambda entry: effect_chain.rows.row(identity, entry).to_result(missing).bind(partial(selected, entry)))


def strip_candidates(identity: Identity, scene: bpy.types.Scene) -> Outcome[tuple[tuple[float, str, str, Tiled, EffectScale, bool], ...]]:
    """Strip values of the active entry's main property at its native spatial scale (`BROAD` or 1:1 `FINE` crop)."""

    def candidates(held: Stepped, strip: TestStrip) -> tuple[tuple[float, str, str, Tiled, EffectScale, bool], ...]:
        return tuple(
            (
                value,
                f"strip-{index}",
                f"{held.socket.title} {value:.4g}" + (" · Current" if abs(value - held.current) <= 1e-6 * max(1.0, abs(held.current)) else ""),
                held.tiled(value),
                held.effect.scale,
                False,
            )
            for index, value in enumerate(held.candidates(strip.count, strip.spread))
        )

    return stepped(identity, scene).bind(lambda held: STRIP.read(identity, scene).map(lambda strip: candidates(held, strip)))


def choose_value(identity: Identity, context: bpy.types.Context, key: tuple[float, ContentHash]) -> Outcome[None]:
    """Writes the chosen strip value into the active entry's main property."""
    value, captured_key = key
    return current(identity, context, captured_key).bind(
        lambda _: rooted(bpy.types.Scene, context).bind(lambda scene: stepped(identity, scene)).bind(lambda held: entered(identity, held.entry, {held.socket.key: value})).map(lambda _: None)
    )


def respread(call: Call[Empty], factor: float, refusal: str) -> Outcome[Answer]:
    """Halves or doubles the test strip spread, refusing at the spread floor or the main socket's hard domain."""

    def scaled(held: Stepped, strip: TestStrip) -> Outcome[Answer]:
        spread = strip.spread * factor
        match 1.0 / MAX_SPREAD <= spread <= MAX_SPREAD and held.within_domain(spread):
            case True:
                strip.spread = spread
                return Ok(Done(notes=(("INFO", f"{held.socket.title} strip spans {spread:.4g} of its usual range"),)))
            case False:
                return Error(Fault.of(Reason.OUTSIDE, held.socket.title, member=refusal))

    return rooted(bpy.types.Scene, call.context).bind(lambda scene: stepped(call.identity, scene).bind(lambda held: STRIP.read(call.identity, scene).bind(lambda strip: scaled(held, strip))))


@Operator.of(Empty, icon=Some("ZOOM_IN"), options=frozenset())
def finer_strip(call: Call[Empty]) -> Outcome[Answer]:
    """Halve the test strip's spread around the active effect's current value."""
    return respread(call, 0.5, "finest spread")


@Operator.of(Empty, icon=Some("ZOOM_OUT"), options=frozenset())
def wider_strip(call: Call[Empty]) -> Outcome[Answer]:
    """Double the test strip's spread around the active effect's current value, refusing past its domain."""
    return respread(call, 2.0, "Already the whole range")


# --- [COMPOSITION] ----------------------------------------------------------------------

STRIP: Final = Attachment(key="test_strip", form=TestStrip, owner=bpy.types.Scene)
proof: Final = SliceView(
    key="compare_render_looks",
    read=lambda identity, context: pictured(identity, context, look_candidates, "Compare Render Looks"),
    choose=choose_look,
    release=Some(lambda identity, scene, area: released(identity, scene, area, ("Model", *effect_chain.stacks.looks))),
    refreshes=(effect_chain.tiles.changed,),
    spaces="IMAGE_EDITOR",
)
strip_proof: Final = SliceView(
    key="parameter_test_strip",
    read=lambda identity, context: pictured(identity, context, lambda scene: strip_candidates(identity, scene), "Parameter Test Strip"),
    choose=choose_value,
    release=Some(lambda identity, scene, area: released(identity, scene, area, tuple(f"strip-{index}" for index in range(MAX_STRIPS)))),
    refreshes=(effect_chain.tiles.changed, (STRIP, "spread"), (STRIP, "count")),
    spaces="IMAGE_EDITOR",
    page_size=MAX_STRIPS,
)
rows: Final = (STRIP, proof, strip_proof, finer_strip, wider_strip)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["STRIP", "Stepped", "TestStrip", "finer_strip", "proof", "proof_revision", "rows", "stepped", "strip_proof", "wider_strip"]
