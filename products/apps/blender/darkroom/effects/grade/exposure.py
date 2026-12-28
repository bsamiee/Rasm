"""Exposure of scene light in stops, its flicker, and levels."""

from collections.abc import Callable, Iterable
from functools import partial
from typing import Annotated, Final, override

import bpy
from expression import Error, Ok, option, Some
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
from rasm.image_data.color.views import EXPOSURE

from rasm.addons.lifecycle.identity import Identity
from rasm.compositing.effects.entries import Enabled
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.inputs import entry_input, path_key
from rasm.compositing.effects.installation import CompositorEffect, precise
from rasm.compositing.effects.records import CompositorRecord
from rasm.compositing.operations.blending import BLEND, OPACITY
from rasm.compositing.operations.motion import CLOCK, Clock, clocked, origin
from rasm.datablocks.animation.curves import Animation, Keyframes, numeric_value, sample
from rasm.datablocks.evaluation.depsgraph import evaluate_frames, SceneFrame
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.structs import BpyStruct, path_from_id
from rasm.nodes.expressions.terms import Expr, Input, math, Term
from rasm.nodes.expressions.textures import Noise
from rasm.nodes.interfaces.keys import InterfaceKeys
from rasm.nodes.interfaces.ports import Socket
from rasm.nodes.interfaces.records import item_key
from rasm.rasters.analysis.metering import Samples
from rasm.rasters.files.images import ImageFile
from rasm.rasters.sampling.noise import Seed, stream
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import NonNegative
from rasm.render_outputs.view_layers.passes import PassRequest
from rasm.render_sessions.editors.viewers import READ

# --- [VALUES] ---------------------------------------------------------------------------

LATER: Final = Socket(key="later_gain", kind=bpy.types.NodeSocketFloat, description="Product of later render-enabled exposure gains mixed by opacity", hide_in_modifier=True, default_value=1.0)

# --- [TYPES] ----------------------------------------------------------------------------

type Stops = Annotated[float, msgspec.Meta(ge=EXPOSURE.hard_min, le=EXPOSURE.hard_max)]


class Exposure(CompositorRecord, frozen=True, kw_only=True):
    """Brightens or darkens scene light in stops, as a camera does."""

    stops: Annotated[Input[Stops], msgspec.Meta(description="Each stop doubles the light", extra={"usual": (-2.0, 2.0)})] = 0.0

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        return Ok(exposed(inputs.color, self.stops))


class Flicker(CompositorRecord, frozen=True, kw_only=True):
    """Unsteady light over the whole picture, as from a lamp or old film."""

    amplitude: Annotated[Input[NonNegative], msgspec.Meta(description="Largest change in stops, brighter or darker", extra={"usual": (0.02, 0.3)})] = 0.05
    rate: Annotated[Input[NonNegative], msgspec.Meta(description="Changes of the light per clock unit")] = 2.5
    seed: Input[Seed] = 0
    clock: Clock = Clock(speed=24.0)

    @property
    @override
    def requested(self) -> Callable[[str], Outcome[PassRequest]]:
        return precise

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Exposes by a noise wave along the clock."""
        phase = clocked(inputs.input, CLOCK) * self.rate + origin(self.seed, float(stream(Flicker)))["X"]
        wave = Noise(noise_dimensions="1D", scale=1.0).node((0.0, 0.0, 0.0), phase)
        return Ok(exposed(inputs.color, math("MULTIPLY_ADD", wave, 2.0, -1.0) * self.amplitude))


class Levels(CompositorRecord, frozen=True, kw_only=True):
    """Stretches scene light so that a dark value turns black and a bright one turns white."""

    black: Annotated[Input[float], msgspec.Meta(description="Scene light that turns to 0")] = 0.0
    white: Annotated[Input[Stops], msgspec.Meta(description="Stops above the black point that turn to 1", extra={"usual": (-1.0, 3.0)})] = 0.0

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Takes the black point off covered light, then exposes by the white point."""
        return Ok(exposed(inputs.color - inputs.color["Alpha"] * self.black, math("MULTIPLY", self.white, -1.0)))


# --- [OPERATIONS] -----------------------------------------------------------------------


def exposed(color: Term, stops: Term) -> Expr:
    """Scales RGB by two to the stops through the Exposure node, alpha unchanged."""
    return Expr(kind=bpy.types.CompositorNodeExposure, inputs=(("Image", color), ("Exposure", stops)), socket="Image", socket_type=bpy.types.NodeSocketColor)


def _products(
    identity: Identity, entries: Iterable[bpy.types.SceneCompositorEffect], count: int, enabled: Enabled, read: Callable[[BpyStruct, RnaPath], Outcome[tuple[float, ...]]], /
) -> Outcome[NDArray[numpy.float64]]:
    keys = (item_key(Exposure.stops), path_key(BLEND, OPACITY))

    def samples(entry: bpy.types.SceneCompositorEffect) -> Outcome[tuple[tuple[float, ...], ...]]:
        return InterfaceKeys.of_owner(entry, identity.manifest.id).bind(
            lambda interface: accumulated((*(interface.bound(entry, key).bind(lambda owner: read(owner, ("value",))) for key in keys), read(entry, (enabled.value,))))
        )

    def product(found: tuple[tuple[tuple[float, ...], ...], ...]) -> NDArray[numpy.float64]:
        values, weights, flags = numpy.asarray(found, dtype=numpy.float64).reshape(len(found), 3, count).transpose(1, 0, 2)
        return numpy.asarray(numpy.prod(1.0 + weights * flags * numpy.expm1(values * numpy.log(2.0)), axis=0), dtype=numpy.float64)

    return accumulated(map(samples, entries)).map(product)


def later(identity: Identity, scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect) -> Outcome[tuple[Animation[Keyframes], ...]]:
    """Keys the entry's later gain input to the product of the Exposure entries after it over the scene frame range."""
    frames = tuple(map(float, range(scene.frame_start, scene.frame_end + 1)))
    ordered = tuple(scene.compositor_effects)
    following = frozenset(held.name for held in ordered[ordered.index(entry) + 1 :])
    return combined(
        entry_input(identity, entry, LATER).bind(lambda held: path_from_id(held).to_result_with(lambda: Fault.of(Reason.ABSENT, held, member="value"))),
        _products(identity, (held for held in exposure.entries(identity, scene) if held.name in following), len(frames), Enabled.RENDER, lambda owner, path: sample(owner, path, frames)),
    ).map(lambda path, source: (Animation(path=(*path, "value"), source=Keyframes(points=tuple(zip(frames, map(float, source), strict=True)))),))


def gain(identity: Identity, scene: bpy.types.Scene, *, enabled: Enabled = Enabled.RENDER) -> Outcome[float]:
    """Returns opacity-weighted Exposure gain in stops at the evaluated scene position."""
    names = tuple(entry.name for entry in exposure.entries(identity, scene))
    if not names:
        return Ok(0.0)

    def read(graph: bpy.types.Depsgraph, /) -> Outcome[float]:
        if (evaluated := graph.scene_eval) is None:
            return Error(Fault.of(Reason.ABSENT, graph, member=bpy.types.Scene))
        entries = evaluated.compositor_effects
        return accumulated(option.of_optional(entries.get(name)).to_result_with(lambda: Fault.of(Reason.ABSENT, scene, member=name)) for name in names).bind(
            lambda found: _products(identity, found, 1, enabled, lambda owner, path: numeric_value(owner, path).map(lambda value: (value,))).map(lambda result: float(numpy.log2(result[0])))
        )

    with bpy.context.temp_override(scene=scene):
        layer = bpy.context.view_layer
        return (
            option
            .of_optional(layer)
            .to_result_with(lambda: Fault.of(Reason.ABSENT, scene, member=bpy.types.ViewLayer))
            .bind(lambda selected: evaluate_frames(selected, (SceneFrame.of(scene),), read).map(lambda values: values[0]))
        )


def auto_levels(identity: Identity, scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, file: ImageFile) -> Outcome[bool]:
    """Set the levels to the darkest and brightest light in the picture."""
    return (
        Samples
        .of(PyOpenColorIO.GetCurrentConfig(), file.rgba(), working=file.colorspace)
        .bind(
            lambda samples: (
                samples
                .extent()
                .filter(lambda extent: extent.white > extent.low)
                .to_result_with(partial(Fault.of, Reason.OUTSIDE, "Levels", entry.name, member="a picture with both darker and brighter light"))
            )
        )
        .bind(lambda extent: levels.revised(identity, scene, entry, lambda _: Ok(Levels(black=extent.low, white=float(numpy.log2(extent.white - extent.low))))))
    )


# --- [COMPOSITION] ----------------------------------------------------------------------

exposure: Final = CompositorEffect(Exposure, pointwise=True, synonyms=("exposure", "stops", "ev", "brightness", "brighten", "darken", "gain", "exposure compensation"), main=(Exposure.stops,))
flicker: Final = CompositorEffect(Flicker, pointwise=True, synonyms=("flicker", "lamp flicker", "strobe", "pulse", "unstable light", "light variation", "candle"), main=(Flicker.amplitude,))
levels: Final = CompositorEffect(
    Levels,
    pointwise=True,
    registers=(READ.measuring(auto_levels, icon=Some("SEQ_HISTOGRAM")),),
    synonyms=("levels", "auto levels", "black point", "white point", "input levels", "stretch", "range"),
    main=(Levels.white,),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LATER", "Exposure", "Flicker", "Levels", "Stops", "auto_levels", "exposed", "exposure", "flicker", "gain", "later", "levels"]
