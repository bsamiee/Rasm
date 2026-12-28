"""The picture in blocks or irregular cells of one color each."""

from enum import auto
from typing import Annotated, Final, override

import bpy
from expression import Ok
import msgspec

from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.installation import CompositorEffect, precise
from rasm.compositing.effects.records import CompositorRecord, EffectScale, Mix
from rasm.compositing.operations.coordinates import uv_mapped
from rasm.compositing.operations.filters import block_mean
from rasm.compositing.operations.motion import origin
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import DescribedEnum
from rasm.nodes.expressions.terms import Expr, Input, math, vector
from rasm.nodes.expressions.textures import Voronoi
from rasm.nodes.interfaces.ports import Fixed
from rasm.nodes.interfaces.stock import StockInput
from rasm.rasters.sampling.noise import Seed, stream
from rasm.records.faults import Outcome

from ..operations.motion import Clock
from ..operations.nodes import menu_switch

# --- [TYPES] ----------------------------------------------------------------------------


class Structure(DescribedEnum):
    """What the picture is divided into."""

    BLOCKS = auto(), "Squares holding the average of what they cover"
    CELLS = auto(), "Irregular cells holding the color at their middle, like stained glass"


class Cells(msgspec.Struct, frozen=True, kw_only=True):
    """Shape of the irregular cells."""

    irregularity: Annotated[Input[float], StockInput(node=Voronoi.kind, input="Randomness")] = 1.0
    exponent: Annotated[Input[float], StockInput(node=Voronoi.kind, input="Exponent")] = 0.5
    metric: Annotated[
        str, Fixed, Descriptor(root=bpy.types.ShaderNodeTexVoronoi, prop=bpy.types.ShaderNodeTexVoronoi.bl_rna.properties["distance"]), msgspec.Meta(description="Distance shaping the cell borders")
    ] = Voronoi().distance


class Pixelate(CompositorRecord, frozen=True, kw_only=True):
    """Reduces the picture to blocks or cells of one color, measured over the frame."""

    size: Annotated[Input[float], msgspec.Meta(ge=1e-6, description="Width of a block or cell over greater frame side", extra={"usual": (0.002, 0.05)})] = 0.01
    structure: Input[Structure] = Structure.BLOCKS
    cells: Cells = Cells()
    seed: Input[Seed] = 0
    redraw: Clock = Clock(speed=0.0)

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Averages each block, and samples each cell at its site."""
        frame, middle = inputs.space, inputs.space.extent * 0.5
        shuffled = vector("FLOOR", origin(self.seed, stream(Pixelate), math("FLOOR", self.redraw.time())))
        texture = Voronoi(voronoi_dimensions="2D", distance=self.cells.metric, scale=1.0, randomness=self.cells.irregularity, exponent=self.cells.exponent)
        site = texture.node((frame.point - middle) / self.size + shuffled, socket="Position")
        at = vector("MULTIPLY_ADD", site - shuffled, self.size, middle) / frame.extent
        cells = uv_mapped(inputs.color, frame.sampled(at), extension=("Extend", "Extend"))
        return Ok(menu_switch(self.structure, {Structure.BLOCKS: block_mean(frame, inputs.color, self.size), Structure.CELLS: cells}))

    requested = staticmethod(precise)


# --- [COMPOSITION] ----------------------------------------------------------------------

pixelate: Final = CompositorEffect(Pixelate, mix=Mix.RESULT, scale=EffectScale.FINE, synonyms=("mosaic", "pixelation", "blocks", "censor", "8-bit", "retro", "crystallize", "voronoi", "stained glass"))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Cells", "Pixelate", "Structure", "pixelate"]
