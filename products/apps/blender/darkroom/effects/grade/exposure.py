"""Scene-linear exposure, lamp flicker, metered levels, and local contrast about middle gray."""

from collections.abc import Callable, Iterable
from typing import Final, override

import bpy
from expression import Error, Ok, option, Some
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
from rasm.image_data.color.views import EXPOSURE

from rasm.addons.lifecycle.identity import Identity
from rasm.compositing.effects.entries import Enabled
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.inputs import entered, entry_input, path_key
from rasm.compositing.effects.installation import CompositorEffect, precise
from rasm.compositing.effects.records import CompositorRecord, Mix
from rasm.compositing.operations.blending import BLEND, OPACITY
from rasm.compositing.operations.filters import bilateral
from rasm.compositing.operations.masks import luminance
from rasm.compositing.operations.motion import CLOCK, Clock, clocked, origin, SEED
from rasm.datablocks.animation.curves import Animation, Keyframes, numeric_value, sample
from rasm.datablocks.evaluation.depsgraph import evaluate_frames, SceneFrame
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.structs import BpyStruct, path_from_id
from rasm.nodes.expressions.choices import where
from rasm.nodes.expressions.terms import Expr, math, mixed, rgba, Term, xyz
from rasm.nodes.expressions.textures import Noise
from rasm.nodes.interfaces.declarations import Interface, InterfacePanel
from rasm.nodes.interfaces.keys import InterfaceKeys
from rasm.nodes.interfaces.ports import Socket
from rasm.rasters.analysis.metering import Samples
from rasm.rasters.color.processors import GRAY
from rasm.rasters.files.images import ImageFile
from rasm.rasters.sampling.noise import stream
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.render_sessions.editors.viewers import READ

# --- [VALUES] ---------------------------------------------------------------------------

LATER: Final = Socket(key="later_gain", kind=bpy.types.NodeSocketFloat, description="Product of later render-enabled exposure gains mixed by opacity", hide_in_modifier=True, default_value=1.0)
STOPS: Final = Socket(key="stops", kind=bpy.types.NodeSocketFloat, description="Gain in stops, each stop doubling light", min_value=EXPOSURE.hard_min, max_value=EXPOSURE.hard_max)
AMPLITUDE: Final = Socket(key="amplitude", kind=bpy.types.NodeSocketFloat, description="Largest signed variation in stops", min_value=-32.0, max_value=32.0, default_value=0.05)
LAMP_RATE: Final = Socket(key="rate", kind=bpy.types.NodeSocketFloat, description="Lamp evolution in noise cells per clock unit", min_value=0.0, default_value=2.5)
LAMP_CLOCK: Final = InterfacePanel.of(CLOCK.key, Clock(speed=24.0))
BLACK: Final = Socket(key="black", kind=bpy.types.NodeSocketFloat, description="Scene-linear value mapping to 0")
WHITE: Final = Socket(key="white", kind=bpy.types.NodeSocketFloat, description="Stops from black point to the value mapping to 1", min_value=EXPOSURE.hard_min, max_value=EXPOSURE.hard_max)
HIGHLIGHTS: Final = Socket(key="highlights", kind=bpy.types.NodeSocketFloatFactor, description="Base contrast above middle gray, 0 flat", default_value=1.0)
SHADOWS: Final = Socket(key="shadows", kind=bpy.types.NodeSocketFloatFactor, description="Base contrast below middle gray, 0 flat", default_value=1.0)
CLARITY: Final = Socket(key="clarity", kind=bpy.types.NodeSocketFloat, description="Detail scale about base", min_value=1.0, max_value=2.2, default_value=1.0)
SMOOTHING: Final = Socket(key="smoothing", kind=bpy.types.NodeSocketFloatFactor, description="Share of the wide blur in the base", default_value=0.6)
REACH: Final = Socket(key="reach", kind=bpy.types.NodeSocketFloatFactor, description="Wide blur radius over greater frame side", default_value=0.25)

# --- [TYPES] ----------------------------------------------------------------------------


class Exposure(CompositorRecord, frozen=True, kw_only=True):
    """Scales scene-linear light by a power of two, keeping alpha."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Scales stage input RGB by two to the stops."""
        return Ok(exposed(shell.color, shell.input(STOPS)))


class Flicker(CompositorRecord, frozen=True, kw_only=True):
    """Uniform scene-linear lamp exposure variation in stops."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Exposes the entry color by the signed noise wave scaled to the amplitude in stops."""
        phase = clocked(shell.input, LAMP_CLOCK) * shell.input(LAMP_RATE) + origin(shell.input(SEED), float(stream(Flicker)))["X"]
        wave = Noise(noise_dimensions="1D", scale=1.0).node((0.0, 0.0, 0.0), phase)
        return Ok(exposed(shell.color, math("MULTIPLY_ADD", wave, 2.0, -1.0) * shell.input(AMPLITUDE)))

    requested = staticmethod(precise)


class Levels(CompositorRecord, frozen=True, kw_only=True):
    """Maps a scene-linear black point to 0 and a white point stops above it to 1."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Subtracts the coverage-weighted black point and lowers by the white span in stops."""
        color = shell.color
        return Ok(exposed(color - shell.input(BLACK) * color["Alpha"], -shell.input(WHITE)))


class LocalExposure(CompositorRecord, frozen=True, kw_only=True):
    """Compresses broad tones toward middle gray and scales detail about their base, the base a bilateral grid of log luminance mixed with a wide blur."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Scales the straight stage input by its local gain about the base, detail scaled by clarity, alpha unchanged."""
        highlights, shadows, clarity, smoothing, reach = map(shell.input, (HIGHLIGHTS, SHADOWS, CLARITY, SMOOTHING, REACH))
        source, frame, gray = shell.color, shell.space, float(numpy.log2(GRAY))
        alpha = source["Alpha"]

        def built(level: Expr) -> Expr:
            log = math("LOGARITHM", math("MAXIMUM", level, Samples.floor), 2.0)
            spread = Expr(
                kind=bpy.types.CompositorNodeBlur,
                inputs=(("Image", rgba(alpha * log, alpha, 0.0)), ("Size", frame.pixel_size(xyz(reach, reach))), ("Type", "Fast Gaussian")),
                socket="Image",
                socket_type=bpy.types.NodeSocketColor,
            )
            smooth = spread["Red"] / spread["Green"]
            base = mixed(smoothing, bilateral(log, log, alpha, frame, smooth, bounds=(-8.0, 4.0), pairs=16, radius=0.1), smooth)
            return exposed(source, math("MULTIPLY_ADD", base - gray, where(base > gray, highlights, shadows) - 1.0, (log - base) * (clarity - 1.0)))

        return luminance(shell.config, source).map(built)


# --- [OPERATIONS] -----------------------------------------------------------------------


def exposed(color: Term, stops: Term) -> Expr:
    """Scales RGB by two to the stops through the Exposure node, alpha unchanged."""
    return Expr(kind=bpy.types.CompositorNodeExposure, inputs=(("Image", color), ("Exposure", stops)), socket="Image", socket_type=bpy.types.NodeSocketColor)


def _products(
    identity: Identity, entries: Iterable[bpy.types.SceneCompositorEffect], count: int, enabled: Enabled, read: Callable[[BpyStruct, RnaPath], Outcome[tuple[float, ...]]], /
) -> Outcome[NDArray[numpy.float64]]:
    keys = (STOPS.key, path_key(BLEND, OPACITY))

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


def auto_levels(identity: Identity, _scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, file: ImageFile) -> Outcome[bool]:
    """Measure levels from the stage input."""
    return Samples.of(PyOpenColorIO.GetCurrentConfig(), file.rgba(), working=file.colorspace).bind(
        lambda samples: (
            samples
            .extent()
            .filter(lambda extent: extent.white > extent.low)
            .map(lambda extent: entered(identity, entry, {BLACK.key: extent.low, WHITE.key: float(numpy.log2(extent.white - extent.low))}))
            .default_value(Ok(False))
        )
    )


# --- [COMPOSITION] ----------------------------------------------------------------------

exposure: Final = CompositorEffect(
    Exposure,
    interface=Interface(inputs=(STOPS,)),
    pointwise=True,
    synonyms=("exposure", "stops", "ev", "brightness", "brighten", "darken", "gain", "exposure compensation"),
    main=path_key(STOPS),
    usual=(-2.0, 2.0),
)
flicker: Final = CompositorEffect(
    Flicker,
    interface=Interface(inputs=(SEED, AMPLITUDE, LAMP_RATE), panels=(LAMP_CLOCK,)),
    pointwise=True,
    synonyms=("flicker", "lamp flicker", "strobe", "pulse", "unstable light", "light variation", "candle"),
    main=path_key(AMPLITUDE),
    usual=(0.02, 0.3),
)
levels: Final = CompositorEffect(
    Levels,
    interface=Interface(inputs=(BLACK, WHITE)),
    pointwise=True,
    registers=(READ.measuring(auto_levels, icon=Some("SEQ_HISTOGRAM")),),
    synonyms=("levels", "auto levels", "black point", "white point", "input levels", "stretch", "range"),
    main=path_key(WHITE),
    usual=(-1.0, 3.0),
)
local_exposure: Final = CompositorEffect(
    LocalExposure,
    mix=Mix.STRAIGHT,
    interface=Interface(inputs=(HIGHLIGHTS, SHADOWS, CLARITY, SMOOTHING, REACH)),
    synonyms=("local exposure", "tone mapping", "local contrast", "shadows highlights", "dynamic range", "hdr", "clarity", "compress highlights"),
    main=path_key(HIGHLIGHTS),
    usual=(0.4, 1.0),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LATER", "STOPS", "exposed", "exposure", "flicker", "gain", "later", "levels", "local_exposure"]
