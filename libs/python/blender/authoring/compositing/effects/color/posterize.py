"""Fewer colors: levels with ordered dither, and luminance mapped through a color ramp."""

from enum import auto
from typing import Annotated, Final, override

import bpy
from expression import Ok
import msgspec
import PyOpenColorIO

from rasm.compositing.color.curves import ramp
from rasm.compositing.color.transforms import hsy
from rasm.compositing.color.working_space import Unmanaged
from rasm.compositing.effects.declaration import CompositorEffect, CompositorRecord, EffectScale, Mix
from rasm.compositing.effects.graphs import GraphInputs
from rasm.compositing.operations.coordinates import PixelGrid
from rasm.compositing.operations.masks import grayscale
from rasm.datablocks.rna.enums import DescribedEnum
from rasm.nodes.expressions.conditions import menu_switch, switch
from rasm.nodes.expressions.values import combine_color, Expr, Input, math, mix, vector_math
from rasm.nodes.interfaces.items import MenuItem
from rasm.nodes.interfaces.sockets import PanelToggle
from rasm.nodes.settings.curves import ColorRamp
from rasm.records.faults import combined, Outcome
from rasm.records.fields import NonNegative, Unit

# --- [TYPES] ----------------------------------------------------------------------------


class PosterizedChannels(DescribedEnum):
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
    channels: Input[PosterizedChannels] = PosterizedChannels.RGB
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
        chosen = menu_switch(self.channels, {PosterizedChannels.RGB: source, PosterizedChannels.LUMINANCE: grayscale(source)})

        side = vector_math("MAXIMUM", inputs.space.pixel_size(self.dither.cell), (1.0, 1.0, 0.0))
        cell = vector_math("FLOOR", vector_math("DIVIDE", PixelGrid.of(source).point, side))
        columns, rows = (vector_math("SNAP", cell[axis], spans) for axis in ("X", "Y"))
        bits = vector_math("MULTIPLY_ADD", vector_math("MODULO", columns + rows, periods), 2.0, vector_math("MODULO", rows, periods))
        rank = vector_math("DOT_PRODUCT", bits, tuple(4.0 ** (len(spans) - 1 - bit) / (span * ranks) for bit, span in enumerate(spans)))
        offset = switch(self.dither.use, 0.0, (rank + (0.5 / ranks - 0.5)) * self.dither.strength)

        steps = math("SUBTRACT", self.levels, 1.0)
        rounded = vector_math("FLOOR", vector_math("ADD", vector_math("MULTIPLY_ADD", chosen, steps, offset), 0.5)) / steps
        shown = vector_math("MINIMUM", vector_math("MAXIMUM", rounded, 0.0), 1.0)

        forward, inverse = PyOpenColorIO.TRANSFORM_DIR_FORWARD, PyOpenColorIO.TRANSFORM_DIR_INVERSE
        held = combined(hsy(inputs.context.config, forward, source), hsy(inputs.context.config, forward, shown)).bind(
            lambda entering, leaving: hsy(inputs.context.config, inverse, combine_color(entering["Red"], leaving["Green"], leaving["Blue"]))
        )
        return held.map(lambda kept: mix(math("MULTIPLY", self.keep_hue, chosen.at(MenuItem.of(PosterizedChannels.RGB).name)), shown, kept))


class GradientMap(CompositorRecord, frozen=True, kw_only=True):
    """Replaces every color by the one its lightness finds on a color ramp."""

    gradient: Annotated[Input[ColorRamp], bpy.types.NodeSocketClosure, Unmanaged, msgspec.Meta(description="Colors from black to white")] = ColorRamp()

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Reads the ramp at the luma of straight display color."""
        return Ok(ramp(self.gradient, grayscale(inputs.color)))


# --- [COMPOSITION] ----------------------------------------------------------------------

posterize: Final = CompositorEffect(
    Posterize, category="Creative", mix=Mix.STRAIGHT, scale=EffectScale.FINE, synonyms=("posterization", "quantize", "levels", "bayer", "ordered dither", "color reduction", "retro", "8-bit")
)

gradient_map: Final = CompositorEffect(GradientMap, category="Creative", mix=Mix.STRAIGHT, synonyms=("duotone", "tritone", "color ramp", "tint", "palette", "false color"))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["GradientMap", "OrderedDither", "Posterize", "PosterizedChannels", "gradient_map", "posterize"]
