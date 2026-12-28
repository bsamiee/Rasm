"""Conversion between colorspaces of the OCIO configuration."""

from typing import Annotated, Final, override

import PyOpenColorIO

from rasm.compositing.color.transforms import converted_color
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.records import CompositorRecord, Mix
from rasm.image_data.color.management import ColorspaceName
from rasm.nodes.expressions.values import Expr
from rasm.nodes.interfaces.sockets import Fixed
from rasm.records.faults import Outcome

# --- [TYPES] ----------------------------------------------------------------------------


class ConvertColorspace(CompositorRecord, frozen=True, kw_only=True):
    """Converts a picture from one colorspace to another, or corrects one read in the wrong colorspace."""

    source: Annotated[ColorspaceName, Fixed] = PyOpenColorIO.ROLE_SCENE_LINEAR
    target: Annotated[ColorspaceName, Fixed] = PyOpenColorIO.ROLE_SCENE_LINEAR

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        return converted_color("conversion", inputs.config, self.source, self.target, inputs.color)


# --- [COMPOSITION] ----------------------------------------------------------------------

convert_colorspace: Final = CompositorEffect(ConvertColorspace, mix=Mix.STRAIGHT, pointwise=True, synonyms=("colorspace", "color space", "convert", "ocio", "interop", "gamut", "transform"))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ConvertColorspace", "convert_colorspace"]
