"""Compare stock looks and effect settings using slices of a captured render."""

from collections.abc import Callable, Hashable
from functools import partial
import math
from typing import Annotated, Final

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec
from rasm.editors.drawing.handlers import Refresh
from rasm.editors.resources.theme import Metrics

from rasm.addons.commands.calls import Call
from rasm.addons.commands.operators import Empty, Operator
from rasm.addons.commands.results import Answer, Done
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.settings.attachments import Attachment
from rasm.compositing.effects.inputs import entered, entry_value, snapshot
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.records import EffectScale
from rasm.datablocks.rna.structs import context_member
from rasm.editors.screens.areas import AreaRef, Located
from rasm.nodes.interfaces.ports import Socket
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.hashes import content_hash, ContentHash
from rasm.render_sessions.tiles.rendering import Tiled, TileEdit
from rasm.scene_editing.viewport.comparison import SliceView
from rasm.scene_editing.viewport.slices import SlicePicture

from ..catalog import effect_chain
from .viewer import displayed_slot

# --- [VALUES] ---------------------------------------------------------------------------

MAX_STRIPS: Final = 9
MAX_SPREAD: Final = 1024.0

# --- [TYPES] ----------------------------------------------------------------------------

type Candidate[K] = tuple[K, str, Tiled, EffectScale, bool]


class TestStrip(bpy.types.PropertyGroup):
    """Strip count and the share of the main property's usual range one strip spans across a parameter test strip."""

    count: Annotated[int, bpy.props.IntProperty(name="Strips", description="Candidates across the test strip", min=5, max=MAX_STRIPS, default=7)]
    spread: Annotated[float, bpy.props.FloatProperty(name="Spread", description="Share of the usual range the whole strip spans", min=1.0 / MAX_SPREAD, max=MAX_SPREAD, default=1.0)]


class Parameter(msgspec.Struct, frozen=True):
    """Address of the exact compositor entry and input a candidate edits."""

    pointer: int
    name: str
    effect: Identifier
    socket: Identifier


class Stepped(msgspec.Struct, frozen=True, kw_only=True):
    """Active entry with its effect, main socket, and current scalar value."""

    entry: bpy.types.SceneCompositorEffect
    effect: CompositorEffect
    socket: Socket
    current: int | float

    @property
    def parameter(self) -> Parameter:
        """Identity of the input selected by the active entry and its interface."""
        return Parameter(self.entry.as_pointer(), self.entry.name, self.effect.kind, self.socket.key)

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

# --- [CAPTURES]


def proof_capture(identity: Identity, context: bpy.types.Context) -> Option[tuple[bpy.types.Scene, ContentHash]]:
    """Returns the source and editable scene of the render slot shown by the Image Editor."""
    active, space = context.scene, context.space_data
    if not isinstance(space, bpy.types.SpaceImageEditor):
        return NOTHING
    return next(
        (
            Some((scene, content_hash(bpy.types.SpaceImageEditor, image.session_uid, index, name, source)))
            for scene, index, name in displayed_slot(active, space).to_list()
            if scene == active and (image := scene.render_image) is not None
            for source in effect_chain.tiles.proxy_key(identity, scene, slot=index).to_list()
        ),
        NOTHING,
    )


def pictured[K: Hashable](
    proof: Identifier, title: str, candidates: Callable[[Identity, bpy.types.Scene], Outcome[tuple[Candidate[K], ...]]], identity: Identity, context: bpy.types.Context
) -> Outcome[tuple[SlicePicture[tuple[K, ContentHash]], ...]]:
    """Samples every candidate over the captured render at the editor's slice size, returning empty until every candidate is ready."""
    match proof_capture(identity, context), Located.current(context).to_option().bind(lambda at: at.ref), context.region:
        case Some((scene, captured_key)), Some(area), bpy.types.Region() as region:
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


def stale_demand(group: tuple[AreaRef, Identifier], size: int, candidate: Hashable, /) -> bool:
    match candidate:
        case (AreaRef() as area, str(proof), int(index)):
            return (area, proof) == group and index >= size
        case _:
            return False


def released(proof: Identifier, identity: Identity, scene: bpy.types.Scene, area: AreaRef) -> Outcome[None]:
    """Releases every candidate tile of one editor area."""
    effect_chain.tiles.release_where(identity, scene, partial(stale_demand, (area, proof), 0))
    return Ok(None)


def current(identity: Identity, context: bpy.types.Context, captured_key: ContentHash) -> Outcome[bpy.types.Scene]:
    """Resolves the scene of a choice while its captured render still matches."""
    return (
        proof_capture(identity, context)
        .filter(lambda capture: capture[1] == captured_key)
        .map(lambda capture: capture[0])
        .to_result_with(lambda: Fault.of(Reason.UNMET, "Proof", member="render changed during comparison"))
    )


# --- [LOOKS]


def look_candidates(_identity: Identity, scene: bpy.types.Scene) -> Outcome[tuple[Candidate[str | None], ...]]:
    """Pinned model of the current stack, then every stock look across all pages."""
    effects = scene.compositor_effects
    return Ok((
        (None, "Model", effects[-1].name if effects else (), EffectScale.BROAD, True),
        *((name, name, look, EffectScale.BROAD, False) for name, look in effect_chain.stack_editor.looks.items()),
    ))


def choose_look(identity: Identity, context: bpy.types.Context, key: tuple[str | None, ContentHash]) -> Outcome[None]:
    """Applies the chosen look at full strength in one undo step, the pinned model keeping the current stack."""
    stem, captured_key = key
    return current(identity, context, captured_key).bind(lambda _: Ok(None) if stem is None else effect_chain.stack_editor.applied_look(identity, context, stem, 100).map(lambda _: None))


# --- [STRIP]


def stepped(identity: Identity, scene: bpy.types.Scene) -> Outcome[Stepped]:
    """Reads the active entry, its effect's main socket, and the scalar value it holds there."""
    entry = scene.compositor_effects.active
    if entry is None:
        return Error(Fault.of(Reason.ABSENT, scene.compositor_effects, member="active Darkroom entry"))

    def read(effect: CompositorEffect) -> Outcome[Stepped]:
        socket = next((item for item in effect.interface.socket_items("INPUT") if item.key == effect.main), None)
        if socket is None:
            return Error(Fault.of(Reason.ABSENT, effect.title, member="main property"))
        value = entry_value(identity, entry, socket)
        match value:
            case Ok((int() | float()) as number) if not isinstance(number, bool):
                return Ok(Stepped(entry=entry, effect=effect, socket=socket, current=number))
            case Error(faults):
                return Error(faults)
            case _:
                return Error(Fault.of(Reason.OUTSIDE, entry.name, member=socket.key))

    return effect_chain.rows.row(identity, entry).to_result_with(partial(Fault.of, Reason.ABSENT, scene.compositor_effects, member="active Darkroom entry")).bind(read)


def strip_candidates(identity: Identity, scene: bpy.types.Scene) -> Outcome[tuple[Candidate[tuple[Parameter, int | float]], ...]]:
    """Strip values of the active entry's main property at its native spatial scale (`BROAD` or 1:1 `FINE` crop)."""

    def candidates(held: Stepped, strip: TestStrip) -> tuple[Candidate[tuple[Parameter, int | float]], ...]:
        parameter = held.parameter
        return tuple(
            (
                (parameter, value),
                f"{held.socket.title} {value:.4g}" + (" · Current" if math.isclose(value, held.current, rel_tol=1e-6, abs_tol=1e-6) else ""),
                TileEdit(name=parameter.name, values=snapshot({parameter.socket: value})),
                held.effect.scale,
                False,
            )
            for value in held.candidates(strip.count, strip.spread)
        )

    return stepped(identity, scene).bind(lambda held: STRIP.read(identity, scene).map(lambda strip: candidates(held, strip)))


def choose_value(identity: Identity, context: bpy.types.Context, key: tuple[tuple[Parameter, int | float], ContentHash]) -> Outcome[None]:
    """Applies a candidate while the captured render and active compositor entry still match."""
    (parameter, choice), captured_key = key

    def applied(held: Stepped) -> Outcome[None]:
        return (
            entered(identity, held.entry, {held.socket.key: choice}).map(lambda _: None)
            if held.parameter == parameter
            else Error(Fault.of(Reason.UNMET, held.entry.name, member="active effect changed during comparison"))
        )

    return current(identity, context, captured_key).bind(partial(stepped, identity)).bind(applied)


def respread(call: Call[Empty], factor: float, refusal: str) -> Outcome[Answer]:
    """Halves or doubles the test strip spread, refusing at the spread floor or the main socket's hard domain."""

    def scaled(held: Stepped, strip: TestStrip) -> Outcome[Answer]:
        spread = strip.spread * factor
        if not (1.0 / MAX_SPREAD <= spread <= MAX_SPREAD and held.within_domain(spread)):
            return Error(Fault.of(Reason.OUTSIDE, held.socket.title, member=refusal))
        strip.spread = spread
        return Ok(Done(notes=(("INFO", f"{held.socket.title} strip spans {spread:.4g} of its usual range"),)))

    return context_member(call.context, bpy.types.Scene).bind(lambda scene: combined(stepped(call.identity, scene), STRIP.read(call.identity, scene)).bind(scaled))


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
    key: Identifier,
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

__all__ = ["STRIP", "finer_strip", "proof", "proof_capture", "rows", "stepped", "strip_proof", "wider_strip"]
