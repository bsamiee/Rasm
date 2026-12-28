"""Grades of five tonal ranges, and contrast that rolls off at both ends."""

from typing import Annotated, Final, override

import msgspec
import PyOpenColorIO

from rasm.compositing.color.grading import tone, Zone
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.records import CompositorRecord, Mix
from rasm.nodes.expressions.values import Expr, Input
from rasm.records.faults import Outcome

# --- [VALUES] ---------------------------------------------------------------------------

NEUTRAL: Final = PyOpenColorIO.GradingTone(PyOpenColorIO.GRADING_LIN)

# --- [TYPES] ----------------------------------------------------------------------------


class TonalZones(CompositorRecord, frozen=True, kw_only=True):
    """Brightens, darkens and tints blacks, shadows, midtones, highlights and whites apart from each other."""

    contrast: Annotated[Input[float], msgspec.Meta(ge=0.01, le=1.99, description="Contrast about middle gray that rolls off toward black and white, unchanged at 1", extra={"usual": (0.5, 1.5)})] = 1.0
    blacks: Zone = Zone(start=NEUTRAL.blacks.start, width=NEUTRAL.blacks.width)
    shadows: Zone = Zone(start=NEUTRAL.shadows.start, width=NEUTRAL.shadows.start - NEUTRAL.shadows.width)
    midtones: Zone = Zone(start=NEUTRAL.midtones.start, width=NEUTRAL.midtones.width)
    highlights: Zone = Zone(start=NEUTRAL.highlights.start, width=NEUTRAL.highlights.width - NEUTRAL.highlights.start)
    whites: Zone = Zone(start=NEUTRAL.whites.start, width=NEUTRAL.whites.width)

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        return tone(inputs.color, blacks=self.blacks, shadows=self.shadows, midtones=self.midtones, highlights=self.highlights, whites=self.whites, contrast=self.contrast)


# --- [COMPOSITION] ----------------------------------------------------------------------

tonal_zones: Final = CompositorEffect(
    TonalZones,
    mix=Mix.STRAIGHT,
    pointwise=True,
    synonyms=("zones", "blacks", "shadows", "midtones", "highlights", "whites", "contrast", "s-curve", "tonal", "hdr wheels", "grading tone"),
    main=(TonalZones.contrast,),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["TonalZones", "tonal_zones"]
