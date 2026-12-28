"""Local exposure, the contrast of broad tones apart from the contrast of detail."""

from typing import Annotated, Final, override

import bpy
import msgspec
import numpy

from rasm.compositing.effects.color.exposure import exposed
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.records import CompositorRecord, Mix
from rasm.compositing.operations.filters import bilateral
from rasm.compositing.operations.masks import luminance
from rasm.nodes.expressions.conditions import where
from rasm.nodes.expressions.values import combine_color, combine_xyz, Expr, Input, math, mix
from rasm.rasters.analysis.metering import Samples
from rasm.rasters.color.processors import GRAY
from rasm.records.faults import Outcome
from rasm.records.fields import Unit

# --- [TYPES] ----------------------------------------------------------------------------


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


# --- [COMPOSITION] ----------------------------------------------------------------------

local_exposure: Final = CompositorEffect(
    LocalExposure,
    mix=Mix.STRAIGHT,
    synonyms=("local exposure", "tone mapping", "local contrast", "shadows highlights", "dynamic range", "hdr", "clarity", "compress highlights"),
    main=(LocalExposure.highlights,),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LocalExposure", "local_exposure"]
