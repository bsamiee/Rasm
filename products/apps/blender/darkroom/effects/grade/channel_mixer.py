"""Channel mixing."""

from typing import Annotated, Final, override

from expression import Ok
import msgspec

from rasm.compositing.color.transforms import matrixed
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.records import CompositorRecord, Mix
from rasm.nodes.expressions.values import Expr, Input
from rasm.records.faults import Outcome

# --- [TYPES] ----------------------------------------------------------------------------


class ChannelMixer(CompositorRecord, frozen=True, kw_only=True):
    """Builds each channel from shares of red, green and blue, negative shares included."""

    red: Annotated[Input[tuple[float, float, float]], msgspec.Meta(description="Shares of red, green and blue in the red channel")] = (1.0, 0.0, 0.0)
    green: Annotated[Input[tuple[float, float, float]], msgspec.Meta(description="Shares of red, green and blue in the green channel")] = (0.0, 1.0, 0.0)
    blue: Annotated[Input[tuple[float, float, float]], msgspec.Meta(description="Shares of red, green and blue in the blue channel")] = (0.0, 0.0, 1.0)
    offset: Annotated[Input[tuple[float, float, float]], msgspec.Meta(description="Light added to the red, green and blue channels")] = (0.0, 0.0, 0.0)

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        return Ok(matrixed(inputs.color, (self.red, self.green, self.blue), self.offset))


# --- [COMPOSITION] ----------------------------------------------------------------------

channel_mixer: Final = CompositorEffect(ChannelMixer, mix=Mix.STRAIGHT, pointwise=True, synonyms=("channel mixer", "matrix", "rgb mixer", "infrared", "calibration", "primaries"))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ChannelMixer", "channel_mixer"]
