"""Noise of a camera sensor."""

from typing import Annotated, Final, override

import bpy
import msgspec

from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.installation import CompositorEffect, precise
from rasm.compositing.effects.records import CompositorRecord, EffectScale, Mix
from rasm.compositing.operations.coordinates import PixelGrid
from rasm.compositing.operations.masks import luminance
from rasm.compositing.operations.motion import Clock, origin
from rasm.nodes.expressions import array_api
from rasm.nodes.expressions.conditions import compare, where
from rasm.nodes.expressions.textures import WhiteNoise
from rasm.nodes.expressions.values import combine_xyz, Expr, Input, math, positive, vector_math
from rasm.rasters.arithmetic import gaussian
from rasm.rasters.color.processors import GRAY
from rasm.rasters.sampling.noise import Seed, stream
from rasm.records.faults import Outcome
from rasm.records.fields import NonNegative, Unit

# --- [TYPES] ----------------------------------------------------------------------------


class SensorNoise(CompositorRecord, frozen=True, kw_only=True):
    """Adds the noise of a digital camera, strongest against dark areas."""

    shot: Annotated[Input[NonNegative], msgspec.Meta(description="Noise of the light itself, as its deviation at middle gray", extra={"usual": (0.0, 0.05)})] = 0.02
    read: Annotated[Input[NonNegative], msgspec.Meta(description="Noise of the electronics, the same at every brightness", extra={"usual": (0.0, 0.01)})] = 0.0
    color: Annotated[Input[Unit], msgspec.Meta(description="Noise of its own in each channel, none for brightness noise alone")] = 1.0
    seed: Input[Seed] = 0
    clock: Clock = Clock(speed=24.0)

    requested = staticmethod(precise)

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Adds normal draws per pixel, their variance rising with the light from the read noise."""
        source, grid = inputs.color, PixelGrid.of(inputs.color)
        own, shared = math("SQRT", self.color), math("SQRT", math("SUBTRACT", 1.0, self.color))
        site = vector_math("FLOOR", grid.base / grid.inverse) + origin(self.seed, float(stream(SensorNoise)), math("FLOOR", self.clock.time()))
        draws = tuple(WhiteNoise(noise_dimensions="4D").node(site, float(index)) for index in range(4))
        (common, red), (green, blue) = gaussian(draws[0], draws[1], array_api), gaussian(draws[2], draws[3], array_api)
        gain, floor = math("MULTIPLY", self.shot, self.shot) / GRAY, math("MULTIPLY", self.read, self.read)

        def noisy(level: Expr) -> Expr:
            channels = vector_math("POWER", vector_math("MULTIPLY_ADD", vector_math("MAXIMUM", source, (0.0, 0.0, 0.0)), gain, floor), (0.5, 0.5, 0.5))
            brightness = math("SQRT", math("MULTIPLY_ADD", positive(level), gain, floor))
            scatter = vector_math("SCALE", combine_xyz(red, green, blue), own) * channels + common * shared * brightness
            return where(compare("EQUAL", source["Alpha"], 0.0, data_type=bpy.types.NodeSocketFloat, epsilon=0.0), source, vector_math("ADD", source, scatter))

        return luminance(inputs.config, source).map(noisy)


# --- [COMPOSITION] ----------------------------------------------------------------------

sensor_noise: Final = CompositorEffect(SensorNoise, mix=Mix.STRAIGHT, scale=EffectScale.FINE, synonyms=("noise", "iso", "digital noise", "camera noise", "high iso", "grain"), main=(SensorNoise.shot,))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SensorNoise", "sensor_noise"]
