"""Saturation and vibrance."""

from typing import Annotated, Final, override

import msgspec
from rasm.nodes.expressions.conditions import switch
from rasm.nodes.expressions.values import Expr, Input, math, vector_math

from rasm.compositing.color.transforms import AXES
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.records import CompositorRecord, Mix
from rasm.compositing.operations.masks import luminance
from rasm.records.faults import Outcome
from rasm.records.fields import NonNegative

# --- [TYPES] ----------------------------------------------------------------------------


class Saturation(CompositorRecord, frozen=True, kw_only=True):
    """Strengthens or weakens colors without changing their brightness."""

    saturation: Annotated[Input[NonNegative], msgspec.Meta(description="Intensity of every color, gray at 0 and unchanged at 1", extra={"usual": (0.0, 2.0)})] = 1.0
    vibrance: Annotated[Input[float], msgspec.Meta(ge=-1.0, le=1.0, description="More color where there is little of it, or less where there is much")] = 0.0

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Moves each color along its line to the gray of the same luminance."""
        color = inputs.color
        red, green, blue = (color[axis] for axis in AXES)
        muted = math("MAXIMUM", math("MINIMUM", math("MINIMUM", red, green), blue), 0.0) / math("MAXIMUM", math("MAXIMUM", red, green), blue)
        vivid = 1.0 - muted
        weight = switch(math("GREATER_THAN", self.vibrance, 0.0), vivid * vivid * 0.5, muted * muted)
        factor = math("MULTIPLY_ADD", self.vibrance, weight, 1.0) * self.saturation
        return luminance(inputs.config, color).map(lambda level: vector_math("MULTIPLY_ADD", vector_math("SUBTRACT", color, level), factor, level))


# --- [COMPOSITION] ----------------------------------------------------------------------

saturation: Final = CompositorEffect(
    Saturation, mix=Mix.STRAIGHT, pointwise=True, synonyms=("saturation", "vibrance", "chroma", "desaturate", "monochrome", "black and white", "vivid", "muted"), main=(Saturation.saturation,)
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Saturation", "saturation"]
