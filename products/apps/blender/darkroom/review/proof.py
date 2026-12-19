"""Darkroom proofs: every stock look rendered beside the pinned model, and the active effect's main property stepped across a parameter test strip, each compared as slices of the latest captured render."""

from collections.abc import Callable, Hashable
from functools import partial
import math
from typing import Annotated, Final

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec

from rasm.blender.commands.operators import Answer, Call, Done, Empty, Operator
from rasm.blender.data.lifecycle.identity import Identity, Key
from rasm.blender.data.rna.descriptors import Value
from rasm.blender.data.rna.paths import rooted
from rasm.blender.nodes.interface import InterfacePanel, Socket
from rasm.blender.render.compositor.effects import CompositorEffect, EffectScale
from rasm.blender.render.compositor.inputs import entered, entry_value, snapshot
from rasm.blender.render.outputs.results import active_render_slot
from rasm.blender.render.previews.tiles import Tiled, TileEdit
from rasm.blender.settings.attachments import Attachment
from rasm.blender.ui.drawing.handlers import Refresh
from rasm.blender.ui.images.slices import SlicePicture, SliceView
from rasm.blender.ui.resources.theme import Metrics
from rasm.blender.ui.screens.areas import AreaRef, Located, render_viewer_image
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.stores import content_hash, ContentHash

from ..catalog import effect_chain

# --- [CONSTANTS] ------------------------------------------------------------------------

MAX_STRIPS: Final = 9
MAX_SPREAD: Final = 1024.0

type Candidate[K] = tuple[K, str, Tiled, EffectScale, bool]
type Parameter = tuple[int, str, Key, Key, int | float]

# --- [MODELS] ---------------------------------------------------------------------------


class TestStrip(bpy.types.PropertyGroup):
    """Strip count and the share of the main property's usual range one strip spans across a parameter test strip."""

    count: Annotated[int, bpy.props.IntProperty(name="Strips", description="Candidates across the test strip", min=5, max=MAX_STRIPS, default=7)]
    spread: Annotated[float, bpy.props.FloatProperty(name="Spread", description="Share of the usual range the whole strip spans", min=1.0 / MAX_SPREAD, max=MAX_SPREAD, default=1.0)]


class Stepped(msgspec.Struct, frozen=True, kw_only=True):
    """Active entry with its effect, main socket, and current scalar value."""

    entry: bpy.types.SceneCompositorEffect
    effect: CompositorEffect
    socket: Socket
    current: int | float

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

    def candidates(self, count: int, spread: float, /) -> tuple[int | float, ...]:
        """Monotonic strip values centered on the current value and clamped as a window inside the socket domain."""
        low, high = self.domain
        total = min(self.span(spread), high - low)
        start = max(low, min(self.current - total * 0.5, high - total))
        step = total / (count - 1)
        values = tuple(start + index * step for index in range(count))
        return tuple(dict.fromkeys(map(round, values))) if isinstance(self.current, int) else values


# --- [OPERATIONS] -----------------------------------------------------------------------


def proof_revision(identity: Identity, context: bpy.types.Context) -> Option[ContentHash]:
    """Captured source of the render slot the context's Image Editor shows."""
    match context.scene, context.space_data:
        case bpy.types.Scene() as scene, bpy.types.SpaceImageEditor() as space if not space.is_render_viewer or (space.render_scene or scene) == scene:
            match active_render_slot(scene, space):
                case int(index), str(name):
                    return (
                        render_viewer_image(scene, space)
                        .filter(lambda image: image == scene.render_image)
                        .bind(lambda _: effect_chain.tiles.proxy_key(identity, scene, slot=index).map(lambda source: content_hash(bpy.types.SpaceImageEditor, scene.session_uid, index, name, source)))
                    )
                case _:
                    return NOTHING
        case _:
            return NOTHING


def pictured[K: Hashable](
    proof: Key, title: str, candidates: Callable[[Identity, bpy.types.Scene], Outcome[tuple[Candidate[K], ...]]], identity: Identity, context: bpy.types.Context
) -> Outcome[tuple[SlicePicture[tuple[K, ContentHash]], ...]]:
    """Samples every candidate over the captured render at the editor's slice size, returning empty until every candidate is ready."""
    match proof_revision(identity, context), context.scene, Located.current(context).to_option().bind(lambda at: at.ref), context.region:
        case Some(captured_key), bpy.types.Scene() as scene, Some(area), bpy.types.Region() as region:
            side = max(1, round(min(region.width, Metrics.read().preview * 3)))

            demands = (area, proof)

            def sampled(held: tuple[Candidate[K], ...]) -> tuple[SlicePicture[tuple[K, ContentHash]], ...]:
                effect_chain.tiles.release_where(identity, scene, lambda key: stale_demand(demands, len(held), key))
                pictures = tuple(
                    SlicePicture(key=(key, captured_key), label=label, pixels=preview.pixels, token=preview.key, pinned=pinned)
                    for index, (key, label, record, scale, pinned) in enumerate(held)
                    for preview in effect_chain.tiles.sample(identity, scene, (*demands, index), record, side=side, scale=scale).to_list()
                )
                return pictures if len(pictures) == len(held) else ()

            return candidates(identity, scene).map(sampled)
        case _:
            return Error(Fault.of(Reason.UNMET, title, member="latest captured Render Result in the Image Editor"))


def stale_demand(group: tuple[AreaRef, Key], size: int, candidate: Hashable, /) -> bool:
    match candidate:
        case (AreaRef() as area, str(proof), int(index)):
            return (area, proof) == group and index >= size
        case _:
            return False


def released(proof: Key, identity: Identity, scene: bpy.types.Scene, area: AreaRef) -> Outcome[None]:
    """Releases every candidate tile of one editor area."""
    effect_chain.tiles.release_where(identity, scene, partial(stale_demand, (area, proof), 0))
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


def look_candidates(_identity: Identity, scene: bpy.types.Scene) -> Outcome[tuple[Candidate[str | None], ...]]:
    """Pinned model of the current stack, then every stock look across all pages."""
    effects = scene.compositor_effects
    return Ok(((None, "Model", effects[-1].name if effects else (), EffectScale.BROAD, True), *((name, name, look, EffectScale.BROAD, False) for name, look in effect_chain.stacks.looks.items())))


def choose_look(identity: Identity, context: bpy.types.Context, key: tuple[str | None, ContentHash]) -> Outcome[None]:
    """Applies the chosen look at full strength in one undo step, the pinned model keeping the current stack."""
    stem, captured_key = key
    return current(identity, context, captured_key).bind(lambda _: Ok(None) if stem is None else effect_chain.stacks.applied_look(identity, context, stem, 100).map(lambda _: None))


# --- [STRIP]


def scalar_value(held: Value, /) -> Option[int | float]:
    """Reads a numeric input value, excluding booleans."""
    match held:
        case bool():
            return NOTHING
        case int() | float():
            return Some(held)
        case _:
            return NOTHING


def stepped(identity: Identity, scene: bpy.types.Scene) -> Outcome[Stepped]:
    """Reads the active entry, its effect's main socket, and the scalar value it holds there."""
    missing = Fault.of(Reason.ABSENT, scene.compositor_effects, member="active Darkroom entry")

    def selected(entry: bpy.types.SceneCompositorEffect, row: CompositorEffect) -> Outcome[Stepped]:
        socket = next((item[0] for key, item, _, _ in row.interface.walked() if key == row.main and not isinstance(item, InterfacePanel)), None)
        return (
            option
            .of_optional(socket)
            .to_result_with(lambda: Fault.of(Reason.ABSENT, row.title, member="main property"))
            .bind(
                lambda held: entry_value(identity, entry, held).bind(
                    lambda value: (
                        scalar_value(value)
                        .map(lambda number: Stepped(entry=entry, effect=row, socket=held, current=number))
                        .to_result_with(lambda: Fault.of(Reason.OUTSIDE, entry.name, member=held.key))
                    )
                )
            )
        )

    return option.of_optional(scene.compositor_effects.active).to_result(missing).bind(lambda entry: effect_chain.rows.row(identity, entry).to_result(missing).bind(partial(selected, entry)))


def strip_candidates(identity: Identity, scene: bpy.types.Scene) -> Outcome[tuple[Candidate[Parameter], ...]]:
    """Strip values of the active entry's main property at its native spatial scale (`BROAD` or 1:1 `FINE` crop)."""

    def candidates(held: Stepped, strip: TestStrip) -> tuple[Candidate[Parameter], ...]:
        pointer, name, effect, socket = held.entry.as_pointer(), held.entry.name, held.effect.kind, held.socket.key
        return tuple(
            (
                (pointer, name, effect, socket, value),
                f"{held.socket.title} {value:.4g}" + (" · Current" if math.isclose(value, held.current, rel_tol=1e-6, abs_tol=1e-6) else ""),
                TileEdit(name=name, values=snapshot({socket: value})),
                held.effect.scale,
                False,
            )
            for value in held.candidates(strip.count, strip.spread)
        )

    return stepped(identity, scene).bind(lambda held: STRIP.read(identity, scene).map(lambda strip: candidates(held, strip)))


def choose_value(identity: Identity, context: bpy.types.Context, key: tuple[Parameter, ContentHash]) -> Outcome[None]:
    """Applies a candidate while the captured render and active compositor entry still match."""
    (pointer, name, effect, socket, choice), captured_key = key

    def applied(held: Stepped) -> Outcome[None]:
        match (held.entry.as_pointer(), held.entry.name, held.effect.kind, held.socket.key) == (pointer, name, effect, socket):
            case True:
                return entered(identity, held.entry, {socket: choice}).map(lambda _: None)
            case _:
                return Error(Fault.of(Reason.UNMET, held.entry.name, member="active effect changed during comparison"))

    return current(identity, context, captured_key).bind(lambda _: rooted(bpy.types.Scene, context).bind(partial(stepped, identity)).bind(applied))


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


def comparison[K: Hashable](
    key: Key,
    title: str,
    candidates: Callable[[Identity, bpy.types.Scene], Outcome[tuple[Candidate[K], ...]]],
    choose: Callable[[Identity, bpy.types.Context, tuple[K, ContentHash]], Outcome[None]],
    refreshes: tuple[Refresh, ...] = (),
) -> SliceView[tuple[K, ContentHash]]:
    return SliceView(
        key=key,
        read=partial(pictured, key, title, candidates),
        choose=choose,
        release=Some(partial(released, key)),
        spaces=(bpy.types.SpaceImageEditor,),
        refreshes=(effect_chain.tiles.changed, *refreshes),
    )


proof: Final = comparison("compare_render_looks", "Compare Render Looks", look_candidates, choose_look)
strip_proof: Final = msgspec.structs.replace(comparison("parameter_test_strip", "Parameter Test Strip", strip_candidates, choose_value, ((STRIP, "spread"), (STRIP, "count"))), page_size=MAX_STRIPS)
rows: Final = (STRIP, proof, strip_proof, finer_strip, wider_strip)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["STRIP", "finer_strip", "proof", "proof_revision", "rows", "stepped", "strip_proof", "wider_strip"]
