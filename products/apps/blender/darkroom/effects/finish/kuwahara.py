"""Kuwahara smoothing, which flattens texture into strokes or even regions and keeps edges."""

from typing import Annotated, Final, override

import bpy
from expression import Ok
import msgspec

from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.records import CompositorRecord, Mix
from rasm.nodes.expressions.terms import Expr, Input, math
from rasm.nodes.interfaces.stock import StockInput
from rasm.records.faults import Outcome
from rasm.records.fields import NonNegative

# --- [TYPES] ----------------------------------------------------------------------------


class Anisotropic(msgspec.Struct, frozen=True, kw_only=True):
    """Strokes following the direction of the picture."""

    uniformity: Annotated[Input[NonNegative], msgspec.Meta(description="Radius smoothing stroke direction, over greater frame side")] = 1 / 480
    sharpness: Annotated[Input[float], StockInput(node=bpy.types.CompositorNodeKuwahara, input="Sharpness")] = 1.0
    eccentricity: Annotated[Input[float], StockInput(node=bpy.types.CompositorNodeKuwahara, input="Eccentricity")] = 1.0


class Classic(msgspec.Struct, frozen=True, kw_only=True):
    """Square regions of even color."""

    high_precision: Annotated[Input[bool], StockInput(node=bpy.types.CompositorNodeKuwahara, input="High Precision")] = False


class Kuwahara(CompositorRecord, frozen=True, kw_only=True):
    """Painterly smoothing measured over the frame, so strokes keep their size at every resolution."""

    type: Annotated[Input[str], StockInput(node=bpy.types.CompositorNodeKuwahara, input="Type")] = "Anisotropic"
    size: Annotated[Input[NonNegative], msgspec.Meta(description="Stroke radius over greater frame side", extra={"usual": (0.001, 0.02)})] = 1 / 320
    anisotropic: Anisotropic = Anisotropic()
    classic: Classic = Classic()

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Places the Kuwahara node with its lengths converted to pixels."""
        controls = (
            ("Type", self.type),
            ("Size", inputs.space.pixels(self.size)),
            ("Uniformity", math("ROUND", inputs.space.pixels(self.anisotropic.uniformity))),
            ("Sharpness", self.anisotropic.sharpness),
            ("Eccentricity", self.anisotropic.eccentricity),
            ("High Precision", self.classic.high_precision),
        )
        return Ok(Expr(kind=bpy.types.CompositorNodeKuwahara, inputs=(("Image", inputs.color), *controls), socket="Image", socket_type=bpy.types.NodeSocketColor))


# --- [COMPOSITION] ----------------------------------------------------------------------

kuwahara: Final = CompositorEffect(Kuwahara, main=(Kuwahara.size,), mix=Mix.RESULT, synonyms=("paint", "painterly", "oil paint", "watercolor", "brush", "smooth", "simplify", "illustration"))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Anisotropic", "Classic", "Kuwahara", "kuwahara"]
