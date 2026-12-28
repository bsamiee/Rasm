"""Noise of a camera sensor."""

from typing import Annotated, Final, override

import msgspec

from rasm.compositing.effects.declaration import CompositorEffect, CompositorRecord, EffectScale, Mix
from rasm.compositing.effects.graphs import GraphInputs
from rasm.compositing.operations.coordinates import PixelGrid
from rasm.compositing.operations.masks import luminance
from rasm.compositing.operations.motion import RandomPattern
from rasm.nodes.expressions import array_api
from rasm.nodes.expressions.textures import WhiteNoise
from rasm.nodes.expressions.values import combine_xyz, Expr, Input, math, positive, vector_math
from rasm.rasters.arithmetic import gaussian
from rasm.rasters.color.processors import GRAY
from rasm.rasters.sampling.noise import stream
from rasm.records.faults import Outcome
from rasm.records.fields import NonNegative, Unit
from rasm.render.view_layers.passes import PassRequest

# --- [TYPES] ----------------------------------------------------------------------------


class SensorNoise(CompositorRecord, frozen=True, kw_only=True):
    """Adds the noise of a digital camera, strongest against dark areas."""

    shot: Annotated[Input[NonNegative], msgspec.Meta(description="Noise of the light itself, as the deviation of one photosite at middle gray", extra={"usual": (0.0, 0.15)})] = 0.06
    read: Annotated[Input[NonNegative], msgspec.Meta(description="Noise of the electronics, as the deviation of one photosite at every brightness", extra={"usual": (0.0, 0.03)})] = 0.0
    photosites: Annotated[
        Input[int], msgspec.Meta(ge=1, description="Photosites along the greater side of the sensor, several of which a smaller picture averages in each pixel", extra={"usual": (2000, 12000)})
    ] = 6000
    color: Annotated[Input[Unit], msgspec.Meta(description="Noise of its own in each channel, none for brightness noise alone")] = 1.0
    pattern: RandomPattern = RandomPattern()

    requested = PassRequest(precise=True)

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Adds normal draws per pixel, their variance rising with the light from the read noise and falling with the photosites each pixel averages."""
        source, grid = inputs.color, PixelGrid.of(inputs.color)
        own, shared = math("SQRT", self.color), math("SQRT", math("SUBTRACT", 1.0, self.color))
        site = vector_math("FLOOR", grid.base / grid.inverse) + self.pattern.offset(stream(SensorNoise))
        draws = tuple(WhiteNoise(noise_dimensions="4D").node(site, float(index)) for index in range(4))
        (common, red), (green, blue) = gaussian(draws[0], draws[1], array_api), gaussian(draws[2], draws[3], array_api)
        share = math("MINIMUM", inputs.space.greater / self.photosites, 1.0)
        shot, read = share * self.shot, share * self.read
        gain, floor = shot * shot / GRAY, read * read

        def noisy(level: Expr) -> Expr:
            channels = vector_math("POWER", vector_math("MULTIPLY_ADD", vector_math("MAXIMUM", source, (0.0, 0.0, 0.0)), gain, floor), (0.5, 0.5, 0.5))
            brightness = math("SQRT", math("MULTIPLY_ADD", positive(level), gain, floor))
            scatter = vector_math("SCALE", combine_xyz(red, green, blue), own) * channels + common * shared * brightness
            return vector_math("ADD", source, scatter)

        return luminance(inputs.context.config, source).map(noisy)


# --- [COMPOSITION] ----------------------------------------------------------------------

sensor_noise: Final = CompositorEffect(SensorNoise, mix=Mix.STRAIGHT, scale=EffectScale.FINE, synonyms=("noise", "iso", "digital noise", "camera noise", "high iso", "grain"), main=(SensorNoise.shot,))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SensorNoise", "sensor_noise"]
