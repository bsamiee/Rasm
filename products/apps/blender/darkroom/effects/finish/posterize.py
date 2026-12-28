"""Fewer colors: levels with ordered dither, and luminance mapped through a color ramp."""

from enum import auto
from typing import Annotated, Final, override

from expression import Ok
import msgspec
import PyOpenColorIO

from rasm.compositing.color.transforms import hsy
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.records import CompositorRecord, EffectScale, Mix
from rasm.compositing.operations.coordinates import PixelGrid
from rasm.datablocks.rna.enums import DescribedEnum
from rasm.nodes.controls.ramps import Ramp
from rasm.nodes.expressions.choices import switched
from rasm.nodes.expressions.terms import Expr, Input, math, mixed, rgba, vector
from rasm.nodes.interfaces.menus import MenuItem
from rasm.records.faults import combined, Outcome
from rasm.records.fields import NonNegative, Unit

from ..operations.masks import grayscale
from ..operations.nodes import color_ramp, menu_switch, PanelToggle

# --- [TYPES] ----------------------------------------------------------------------------


class Channels(DescribedEnum):
    """What is rounded to levels."""

    RGB = auto(), "Red, green and blue apart"
    LUMINANCE = auto(), "Lightness alone, as gray"


class OrderedDither(msgspec.Struct, frozen=True, kw_only=True):
    """Crosshatch of an 8 by 8 Bayer matrix between neighboring levels."""

    use: PanelToggle = False
    strength: Annotated[Input[Unit], msgspec.Meta(description="Reach of the dither, 1 covering the whole distance between levels")] = 1.0
    cell: Annotated[Input[NonNegative], msgspec.Meta(description="Width of one matrix cell over greater frame side, never under a pixel", extra={"usual": (0.0, 0.005)})] = 1 / 960


class Posterize(CompositorRecord, frozen=True, kw_only=True):
    """Rounds colors to a few even levels."""

    levels: Annotated[Input[int], msgspec.Meta(ge=2, description="Levels of each channel from black to white", extra={"usual": (3, 15)})] = 6
    channels: Input[Channels] = Channels.RGB
    keep_hue: Annotated[Input[Unit], msgspec.Meta(description="Hold each color's own hue, which rounding the channels apart would shift")] = 0.0
    dither: OrderedDither = OrderedDither()

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Rounds straight display color against the threshold of its matrix cell.

        Returns:
            The picture on its levels. The matrix interleaves the bits of the cell's column and row, three from each.
        """
        source, spans = inputs.color, (1.0, 2.0, 4.0)
        ranks, periods = 4 ** len(spans), tuple(2.0 * span for span in spans)
        chosen = menu_switch(self.channels, {Channels.RGB: source, Channels.LUMINANCE: grayscale(source)})

        side = vector("MAXIMUM", inputs.space.pixel_size(self.dither.cell), (1.0, 1.0, 0.0))
        cell = vector("FLOOR", vector("DIVIDE", PixelGrid.of(source).point, side))
        columns, rows = (vector("SNAP", cell[axis], spans) for axis in ("X", "Y"))
        bits = vector("MULTIPLY_ADD", vector("MODULO", columns + rows, periods), 2.0, vector("MODULO", rows, periods))
        rank = vector("DOT_PRODUCT", bits, tuple(4.0 ** (len(spans) - 1 - bit) / (span * ranks) for bit, span in enumerate(spans)))
        offset = switched(self.dither.use, 0.0, (rank + (0.5 / ranks - 0.5)) * self.dither.strength)

        steps = math("SUBTRACT", self.levels, 1.0)
        rounded = vector("FLOOR", vector("ADD", vector("MULTIPLY_ADD", chosen, steps, offset), 0.5)) / steps
        shown = vector("MINIMUM", vector("MAXIMUM", rounded, 0.0), 1.0)

        forward, inverse = PyOpenColorIO.TRANSFORM_DIR_FORWARD, PyOpenColorIO.TRANSFORM_DIR_INVERSE
        held = combined(hsy(inputs.config, forward, source), hsy(inputs.config, forward, shown)).bind(
            lambda entering, leaving: hsy(inputs.config, inverse, rgba(entering["Red"], leaving["Green"], leaving["Blue"]))
        )
        return held.map(lambda kept: mixed(math("MULTIPLY", self.keep_hue, chosen.at(MenuItem.of(Channels.RGB).name)), shown, kept))


class GradientMap(CompositorRecord, frozen=True, kw_only=True):
    """Replaces every color by the one its lightness finds on a color ramp."""

    gradient: Annotated[Ramp, msgspec.Meta(description="Colors from black to white")] = Ramp()

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Reads the ramp at the luma of straight display color."""
        return Ok(color_ramp(self.gradient, grayscale(inputs.color)))


# --- [COMPOSITION] ----------------------------------------------------------------------

posterize: Final = CompositorEffect(
    Posterize, mix=Mix.STRAIGHT, scale=EffectScale.FINE, synonyms=("posterization", "quantize", "levels", "bayer", "ordered dither", "color reduction", "retro", "8-bit")
)
gradient_map: Final = CompositorEffect(GradientMap, mix=Mix.STRAIGHT, synonyms=("duotone", "tritone", "color ramp", "tint", "palette", "false color"))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Channels", "GradientMap", "OrderedDither", "Posterize", "gradient_map", "posterize"]
