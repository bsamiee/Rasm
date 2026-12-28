"""Red glow around bright parts of film, from light that passes through it and returns from its base."""

from enum import Enum
from typing import Annotated, Final, override

import bpy
from expression import Ok
import msgspec
from rasm.nodes.expressions.conditions import menu_switch
from rasm.nodes.expressions.values import Expr, Input, math, mix, vector_math

from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.records import CompositorRecord
from rasm.compositing.operations.filters import blurred, highlight
from rasm.records.faults import Outcome
from rasm.records.fields import NonNegative, Unit

from ..operations.filters import Highlights

# --- [TYPES] ----------------------------------------------------------------------------


class Gauge(Enum):
    """Film sizes by the width of the exposed frame in millimeters."""

    SUPER_8 = 5.79
    SUPER_16 = 12.52
    SUPER_35 = 24.89
    FULL_FRAME = 36.0
    FIVE_PERF_65 = 52.48
    MEDIUM_FORMAT = 56.0
    IMAX = 70.41
    LARGE_FORMAT = 120.0


class Halation(CompositorRecord, frozen=True, kw_only=True):
    """Red glow of light that passes through the film and returns from its base, measured on the film."""

    strength: Annotated[Input[NonNegative], msgspec.Meta(description="Light returned as a multiple of the highlights", extra={"usual": (0.0, 2.0)})] = 1.0
    gauge: Annotated[Input[Gauge], msgspec.Meta(description="Film whose width the frame's greater side covers. Smaller film glows wider")] = Gauge.SUPER_35
    radius: Annotated[Input[NonNegative], msgspec.Meta(description="Blur radius of the returned light in millimeters of film", extra={"usual": (0.05, 0.5)})] = 0.167
    second_bounce: Annotated[Input[Unit], msgspec.Meta(description="Share of that light returning a second time, twice as far out")] = 0.25
    color: Annotated[Input[tuple[float, float, float, float]], bpy.types.NodeSocketColor, msgspec.Meta(description="Scene-linear exposure of each layer, red deepest in the film")] = (
        1.0,
        0.1,
        0.0,
        1.0,
    )
    highlights: Highlights = Highlights(threshold=2.0, smoothness=1.0)

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Adds the highlights blurred at the radius and at twice the radius, each layer exposed by its color."""
        light = highlight(inputs.color, self.highlights.threshold, self.highlights.smoothness)
        size = inputs.space.pixel_size(math("DIVIDE", self.radius, menu_switch(self.gauge, {gauge: gauge.value for gauge in Gauge})))
        halo = vector_math("MULTIPLY_ADD", blurred(light, size * 2.0), self.second_bounce, blurred(light, size))
        return Ok(mix(1.0, inputs.color, vector_math("SCALE", vector_math("MULTIPLY", halo, self.color), self.strength), blend="ADD"))


# --- [COMPOSITION] ----------------------------------------------------------------------

halation: Final = CompositorEffect(Halation, synonyms=("film glow", "red fringe", "cinestill", "red halo"))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Halation", "halation"]
