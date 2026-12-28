"""White balance between the light in the picture and the light it should show."""

from functools import partial
from typing import Annotated, Final, override

import bpy
from expression import Ok
import msgspec
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.compositing.color.transforms import color_balance
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.records import CompositorRecord, Mix
from rasm.compositing.panels.viewers import READ
from rasm.nodes.expressions.terms import Expr, Input
from rasm.nodes.interfaces.stock import StockInput
from rasm.rasters.analysis.metering import Samples
from rasm.rasters.color.colorimetry import WhitePoint
from rasm.rasters.files.images import ImageFile
from rasm.records.faults import Fault, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------


class White(msgspec.Struct, frozen=True, kw_only=True):
    """Color of a white light."""

    temperature: Annotated[
        Input[float],
        StockInput(node=bpy.types.CompositorNodeColorBalance, input="Input Temperature"),
        msgspec.Meta(description="Candles near 2000, daylight near 6500, open shade above 8000", extra={"unit": "K", "usual": (3000.0, 9000.0)}),
    ] = 6500.0
    tint: Annotated[Input[float], StockInput(node=bpy.types.CompositorNodeColorBalance, input="Input Tint"), msgspec.Meta(description="Greener above 10, more magenta below, daylight at 10")] = 10.0


class WhiteBalance(CompositorRecord, frozen=True, kw_only=True):
    """Turns the light a picture was lit by into another, so that white looks white."""

    source: Annotated[White, msgspec.Meta(description="Light in the picture. A higher temperature warms the result")] = White()
    target: Annotated[White, msgspec.Meta(description="Light the result shows")] = White()

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Adapts one white to the other through the Bradford cone response."""
        whites = {"Input Temperature": self.source.temperature, "Input Tint": self.source.tint, "Output Temperature": self.target.temperature, "Output Tint": self.target.tint}
        return Ok(color_balance(inputs.color, "White Point", inputs=whites))


# --- [OPERATIONS] -----------------------------------------------------------------------


def sample_white(addon: Addon, scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, file: ImageFile) -> Outcome[bool]:
    """Take the light in the picture from an area that should be white or gray."""
    return (
        Samples
        .of(PyOpenColorIO.GetCurrentConfig(), file.rgba(), working=file.colorspace)
        .bind(
            lambda samples: (
                samples
                .mean()
                .bind(lambda mean: WhitePoint.of(samples.basis @ mean))
                .to_result_with(partial(Fault.of, Reason.OUTSIDE, white_balance.title, entry.name, member="an area lit by a white light"))
            )
        )
        .bind(lambda white: white_balance.revised(addon, scene, entry, lambda held: Ok(msgspec.structs.replace(held, source=White(temperature=white.temperature, tint=white.tint)))))
    )


# --- [COMPOSITION] ----------------------------------------------------------------------

white_balance: Final = CompositorEffect(
    WhiteBalance,
    mix=Mix.STRAIGHT,
    pointwise=True,
    synonyms=("white balance", "kelvin", "temperature", "tint", "warmth", "cool", "chromatic adaptation", "bradford"),
    main=(WhiteBalance.source, White.temperature),
    registers=(READ.measuring(sample_white, icon="EYEDROPPER"),),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["White", "WhiteBalance", "sample_white", "white_balance"]
