"""Exposure of a picture: in stops, by levels, evened out across it, and flickering with time."""

from collections.abc import Callable, Iterable
from functools import partial
from typing import Annotated, Final, override

import bpy
from expression import Error, Ok, option
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.inputs import entry_input, path_key
from rasm.compositing.effects.installation import CompositorEffect, precise
from rasm.compositing.effects.records import CompositorRecord, Mix
from rasm.compositing.operations.blending import BLEND, OPACITY
from rasm.compositing.operations.filters import bilateral
from rasm.compositing.operations.masks import luminance
from rasm.compositing.operations.motion import Clock, origin
from rasm.compositing.panels.viewers import READ
from rasm.datablocks.animation.curves import Animation, Keyframes, numeric_value, sample
from rasm.datablocks.evaluation.depsgraph import evaluate_frames, SceneFrame
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import BpyStruct, path_from_id
from rasm.nodes.expressions.conditions import where
from rasm.nodes.expressions.textures import Noise
from rasm.nodes.expressions.values import combine_color, combine_xyz, Expr, Input, math, mix
from rasm.nodes.interfaces.controls import item_key
from rasm.nodes.interfaces.sockets import Socket
from rasm.nodes.trees.keys import KeyedTree
from rasm.rasters.analysis.metering import Samples
from rasm.rasters.color.processors import GRAY, Stops
from rasm.rasters.files.images import ImageFile
from rasm.rasters.sampling.noise import Seed, stream
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import NonNegative, Unit
from rasm.render.compositor_effects import Enabled

# --- [VALUES] ---------------------------------------------------------------------------

EXPOSURE: Final = Descriptor.of(bpy.types.ColorManagedViewSettings, "exposure", bpy.types.FloatProperty).prop
LATER: Final = Socket(key="later_gain", kind=bpy.types.NodeSocketFloat, description="Product of later render-enabled exposure gains mixed by opacity", hide_in_modifier=True, default_value=1.0)

# --- [TYPES] ----------------------------------------------------------------------------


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

    requested = staticmethod(precise)

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Exposes by a noise wave along the clock."""
        phase = self.clock.time() * self.rate + origin(self.seed, float(stream(Flicker)))["X"]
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


class LocalExposure(CompositorRecord, frozen=True, kw_only=True):
    """Brings bright and dark areas closer to middle gray while their detail keeps its contrast."""

    highlights: Annotated[Input[Unit], msgspec.Meta(description="Contrast left in areas above middle gray, flat at 0", extra={"usual": (0.4, 1.0)})] = 1.0
    shadows: Annotated[Input[Unit], msgspec.Meta(description="Contrast left in areas below middle gray, flat at 0", extra={"usual": (0.4, 1.0)})] = 1.0
    clarity: Annotated[Input[float], msgspec.Meta(ge=1.0, le=2.2, description="Contrast of detail within each area, unchanged at 1")] = 1.0
    smoothing: Annotated[Input[Unit], msgspec.Meta(description="Share of a plain blur in the areas, which softens halos along edges")] = 0.6
    reach: Annotated[Input[Unit], msgspec.Meta(description="Radius of that blur over greater frame side")] = 0.25

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Exposes each pixel by what its area and its detail lose or gain in stops, areas read from a bilateral grid of log luminance."""
        source, frame, gray = inputs.color, inputs.space, float(numpy.log2(GRAY))
        alpha = source["Alpha"]

        def built(level: Expr) -> Expr:
            log = math("LOGARITHM", math("MAXIMUM", level, Samples.floor), 2.0)
            spread = Expr(
                kind=bpy.types.CompositorNodeBlur,
                inputs=(("Image", combine_color(alpha * log, alpha, 0.0)), ("Size", frame.pixel_size(combine_xyz(self.reach, self.reach))), ("Type", "Fast Gaussian")),
                socket="Image",
                socket_type=bpy.types.NodeSocketColor,
            )
            smooth = spread["Red"] / spread["Green"]
            base = mix(self.smoothing, bilateral(log, log, alpha, frame, smooth, bounds=(-8.0, 4.0), pairs=16, radius=0.1), smooth)
            detail = (log - base) * math("SUBTRACT", self.clarity, 1.0)
            return exposed(source, math("MULTIPLY_ADD", base - gray, where(base > gray, self.highlights, self.shadows) - 1.0, detail))

        return luminance(inputs.config, source).map(built)


# --- [OPERATIONS] -----------------------------------------------------------------------


def exposed(color: Input, stops: Input) -> Expr:
    """Scales RGB by two to the stops through the Exposure node, alpha unchanged."""
    return Expr(kind=bpy.types.CompositorNodeExposure, inputs=(("Image", color), ("Exposure", stops)), socket="Image", socket_type=bpy.types.NodeSocketColor)


def _products(
    addon: Addon, entries: Iterable[bpy.types.SceneCompositorEffect], count: int, enabled: Enabled, read: Callable[[BpyStruct, str], Outcome[NDArray[numpy.float64]]], /
) -> Outcome[NDArray[numpy.float64]]:
    keys = (item_key(Exposure.stops), path_key(BLEND, OPACITY))

    def samples(entry: bpy.types.SceneCompositorEffect) -> Outcome[tuple[NDArray[numpy.float64], ...]]:
        return KeyedTree.used_by(entry, addon.manifest.id).bind(
            lambda interface: accumulated((*(interface.bound(entry, key).bind(lambda owner: read(owner, "value")) for key in keys), read(entry, enabled.value)))
        )

    def product(found: tuple[tuple[NDArray[numpy.float64], ...], ...]) -> NDArray[numpy.float64]:
        values, weights, flags = numpy.asarray(found, dtype=numpy.float64).reshape(len(found), 3, count).transpose(1, 0, 2)
        return numpy.asarray(numpy.prod(1.0 + weights * flags * numpy.expm1(values * numpy.log(2.0)), axis=0), dtype=numpy.float64)

    return accumulated(map(samples, entries)).map(product)


def later(addon: Addon, scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect) -> Outcome[tuple[Animation, ...]]:
    """Keys the entry's later gain input to the product of the Exposure entries after it over the scene frame range."""
    frames = tuple(map(float, range(scene.frame_start, scene.frame_end + 1)))
    ordered = tuple(scene.compositor_effects)
    following = frozenset(held.name for held in ordered[ordered.index(entry) + 1 :])
    return combined(
        entry_input(addon, entry, LATER).bind(lambda held: path_from_id(held).to_result_with(lambda: Fault.of(Reason.ABSENT, held, member="value"))),
        _products(addon, (held for held in exposure.entries(addon, scene) if held.name in following), len(frames), Enabled.RENDER, lambda owner, path: sample(owner, path, frames)),
    ).map(lambda path, source: (Animation(path=f"{path}.value", source=Keyframes(frames=frames, values=source)),))


def gain(addon: Addon, scene: bpy.types.Scene, *, enabled: Enabled = Enabled.RENDER) -> Outcome[float]:
    """Returns opacity-weighted Exposure gain in stops at the evaluated scene position."""
    names = tuple(entry.name for entry in exposure.entries(addon, scene))
    if not names:
        return Ok(0.0)

    def read(graph: bpy.types.Depsgraph, /) -> Outcome[float]:
        if (evaluated := graph.scene_eval) is None:
            return Error(Fault.of(Reason.ABSENT, graph, member=bpy.types.Scene))
        entries = evaluated.compositor_effects
        return accumulated(option.of_optional(entries.get(name)).to_result_with(lambda: Fault.of(Reason.ABSENT, scene, member=name)) for name in names).bind(
            lambda found: _products(addon, found, 1, enabled, lambda owner, path: numeric_value(owner, path).map(lambda value: numpy.asarray((value,)))).map(
                lambda result: float(numpy.log2(result[0]))
            )
        )

    with bpy.context.temp_override(scene=scene):
        layer = bpy.context.view_layer
        return (
            option
            .of_optional(layer)
            .to_result_with(lambda: Fault.of(Reason.ABSENT, scene, member=bpy.types.ViewLayer))
            .bind(lambda selected: evaluate_frames(selected, (SceneFrame.of(scene),), read).map(lambda values: values[0]))
        )


def auto_levels(addon: Addon, scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, file: ImageFile) -> Outcome[bool]:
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
        .bind(lambda extent: levels.revised(addon, scene, entry, lambda _: Ok(Levels(black=extent.low, white=float(numpy.log2(extent.white - extent.low))))))
    )


# --- [COMPOSITION] ----------------------------------------------------------------------

exposure: Final = CompositorEffect(Exposure, pointwise=True, synonyms=("exposure", "stops", "ev", "brightness", "brighten", "darken", "gain", "exposure compensation"), main=(Exposure.stops,))
flicker: Final = CompositorEffect(Flicker, pointwise=True, synonyms=("flicker", "lamp flicker", "strobe", "pulse", "unstable light", "light variation", "candle"), main=(Flicker.amplitude,))
levels: Final = CompositorEffect(
    Levels,
    pointwise=True,
    registers=(READ.measuring(auto_levels, icon="SEQ_HISTOGRAM"),),
    synonyms=("levels", "auto levels", "black point", "white point", "input levels", "stretch", "range"),
    main=(Levels.white,),
)

local_exposure: Final = CompositorEffect(
    LocalExposure,
    mix=Mix.STRAIGHT,
    synonyms=("local exposure", "tone mapping", "local contrast", "shadows highlights", "dynamic range", "hdr", "clarity", "compress highlights"),
    main=(LocalExposure.highlights,),
)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LATER", "Exposure", "Flicker", "Levels", "LocalExposure", "exposed", "exposure", "flicker", "gain", "later", "levels", "local_exposure"]
