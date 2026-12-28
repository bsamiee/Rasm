"""Streaks drawn out of a range of tones, as when the pixels of each row are sorted."""

from enum import auto
from typing import Annotated, Final, override

import bpy
from expression import Ok
import msgspec

from rasm.compositing.color.transforms import straight
from rasm.compositing.effects.declaration import CompositorEffect, CompositorRecord, EffectScale, Mix
from rasm.compositing.effects.graphs import GraphInputs
from rasm.compositing.operations.filters import block_mean, blurred
from rasm.compositing.operations.masks import grayscale
from rasm.compositing.operations.motion import RandomPattern
from rasm.datablocks.rna.enums import DescribedEnum
from rasm.nodes.expressions.conditions import menu_switch
from rasm.nodes.expressions.textures import MapRange, Noise, WhiteNoise
from rasm.nodes.expressions.values import Expr, Input, math, mix, vector_math
from rasm.nodes.interfaces.sockets import NodeInput
from rasm.rasters.sampling.noise import stream
from rasm.records.faults import Outcome
from rasm.records.fields import NonNegative, Unit
from rasm.render.view_layers.passes import PassRequest

# --- [TYPES] ----------------------------------------------------------------------------


class StreakDirection(DescribedEnum):
    """Way the streaks run."""

    LEFT = auto(), "Leftward"
    RIGHT = auto(), "Rightward"
    UP = auto(), "Upward"
    DOWN = auto(), "Downward"


class PixelSort(CompositorRecord, frozen=True, kw_only=True):
    """Draws a range of tones out into streaks along one direction."""

    amplitude: Annotated[Input[Unit], msgspec.Meta(description="Longest streak over greater frame side", extra={"usual": (0.05, 0.6)})] = 0.3
    direction: Input[StreakDirection] = StreakDirection.RIGHT
    low: Annotated[Input[Unit], msgspec.Meta(description="Darkest tone that streaks. Above the brightest, the tones outside the range streak instead")] = 0.0
    high: Annotated[Input[Unit], msgspec.Meta(description="Brightest tone that streaks")] = 0.3
    blur: Annotated[Input[NonNegative], msgspec.Meta(description="Blur along the streaks before tones are chosen, over greater frame side")] = 0.01
    falloff: Annotated[Input[NonNegative], msgspec.Meta(description="Distance the streaks fade in and out over, over greater frame side")] = 0.04
    scatter: Annotated[Input[Unit], msgspec.Meta(description="Raggedness of the streaks' ends")] = 0.2
    clump: Annotated[Input[float], NodeInput(node=Noise.kind, input="Roughness")] = 0.5
    chunk: Annotated[Input[NonNegative], msgspec.Meta(description="Width of the smallest streak over greater frame side", extra={"usual": (0.0005, 0.01)})] = 1 / 1920
    edge_fade: Annotated[Input[Unit], msgspec.Meta(description="Fade of the streaks toward the ends of the frame")] = 0.0
    pattern: RandomPattern = RandomPattern(hold=0)

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Shifts each pixel along the direction by how strongly its chunk is chosen.

        Returns:
            The streaked picture, its coverage drawn out with its color. It is the same at every size, as the random draws belong to chunks measured over the frame.
        """
        source, frame, tone = inputs.color, inputs.space, grayscale(straight(inputs.color))
        heading = menu_switch(
            self.direction, {StreakDirection.LEFT: (-1.0, 0.0, 0.0), StreakDirection.RIGHT: (1.0, 0.0, 0.0), StreakDirection.UP: (0.0, 1.0, 0.0), StreakDirection.DOWN: (0.0, -1.0, 0.0)}
        )
        axis = abs(heading)

        def along(image: Expr, reach: Input[float]) -> Expr:
            return blurred(image, frame.pixel_size(vector_math("SCALE", axis, reach)), socket_type=bpy.types.NodeSocketFloat)

        soft = along(tone, self.blur)
        above, below = 1.0 - (soft < self.low), 1.0 - (soft > self.high)
        chosen = mix(math("GREATER_THAN", self.low, self.high), above * below, math("MAXIMUM", above, below))

        chunk = math("MAXIMUM", self.chunk, 1.0 / 1920.0)
        ragged, streaked = (self.pattern.offset(stream(PixelSort), part) for part in range(2))
        ends = 1.0 - WhiteNoise(noise_dimensions="2D").node(vector_math("FLOOR", frame.point / chunk) + vector_math("FLOOR", ragged)) * self.scatter
        across = vector_math("DOT_PRODUCT", frame.fraction, (1.0, 1.0, 0.0) - axis)
        strands = Noise(noise_dimensions="1D", roughness=self.clump).node(None, across + math("MULTIPLY_ADD", tone, 2.0, -1.0) + streaked["X"])

        position = vector_math("DOT_PRODUCT", frame.fraction, axis)
        fade = MapRange(from_min=self.edge_fade, from_max=0.0, to_min=1.0, to_max=0.0).node(math("MINIMUM", position, 1.0 - position))
        weight = math("MULTIPLY", block_mean(frame, along(chosen, self.falloff) * ends * strands, chunk), fade)
        shift = frame.pixel_size(vector_math("SCALE", vector_math("SCALE", heading, self.amplitude), weight))
        drawn = Expr(
            kind=bpy.types.CompositorNodeDisplace,
            inputs=(("Image", source), ("Displacement", shift), ("Extension X", "Extend"), ("Extension Y", "Extend")),
            socket="Image",
            socket_type=bpy.types.NodeSocketColor,
        )
        return Ok(mix(weight, source, drawn))

    requested = PassRequest(precise=True)


# --- [COMPOSITION] ----------------------------------------------------------------------

pixel_sort: Final = CompositorEffect(PixelSort, category="Creative", mix=Mix.RESULT, scale=EffectScale.FINE, synonyms=("sorting", "glitch", "streaks", "smear", "drip", "melt"))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PixelSort", "StreakDirection", "pixel_sort"]
