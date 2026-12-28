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
from rasm.compositing.operations.motion import Clock, origin
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import DescribedEnum
from rasm.nodes.expressions.conditions import menu_switch
from rasm.nodes.expressions.textures import Voronoi
from rasm.nodes.expressions.values import Expr, Input, math, vector_math
from rasm.nodes.interfaces.sockets import Fixed, NodeInput
from rasm.rasters.sampling.noise import Seed, stream
from rasm.records.faults import Outcome

# --- [TYPES] ----------------------------------------------------------------------------


class PixelStructure(DescribedEnum):
    """What the picture is divided into."""

    BLOCKS = auto(), "Squares holding the average of what they cover"
    CELLS = auto(), "Irregular cells holding the color at their middle, like stained glass"


class Cells(msgspec.Struct, frozen=True, kw_only=True):
    """Shape of the irregular cells."""

    irregularity: Annotated[Input[float], NodeInput(node=Voronoi.kind, input="Randomness")] = 1.0
    exponent: Annotated[Input[float], NodeInput(node=Voronoi.kind, input="Exponent")] = 0.5
    metric: Annotated[
        str, Fixed, Descriptor(root=bpy.types.ShaderNodeTexVoronoi, prop=bpy.types.ShaderNodeTexVoronoi.bl_rna.properties["distance"]), msgspec.Meta(description="Distance shaping the cell borders")
    ] = Voronoi().distance


class Pixelate(CompositorRecord, frozen=True, kw_only=True):
    """Reduces the picture to blocks or cells of one color, measured over the frame."""

    size: Annotated[Input[float], msgspec.Meta(ge=1e-6, description="Width of a block or cell over greater frame side", extra={"usual": (0.002, 0.05)})] = 0.01
    structure: Input[PixelStructure] = PixelStructure.BLOCKS
    cells: Cells = Cells()
    seed: Input[Seed] = 0
    redraw: Clock = Clock(speed=0.0)

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Averages each block, and samples each cell at its site."""
        frame, middle = inputs.space, inputs.space.extent * 0.5
        shuffled = vector_math("FLOOR", origin(self.seed, stream(Pixelate), math("FLOOR", self.redraw.time())))
        texture = Voronoi(voronoi_dimensions="2D", distance=self.cells.metric, scale=1.0, randomness=self.cells.irregularity, exponent=self.cells.exponent)
        site = texture.node((frame.point - middle) / self.size + shuffled, socket="Position")
        at = vector_math("MULTIPLY_ADD", site - shuffled, self.size, middle) / frame.extent
        cells = uv_mapped(inputs.color, frame.sampled(at), extension=("Extend", "Extend"))
        return Ok(menu_switch(self.structure, {PixelStructure.BLOCKS: block_mean(frame, inputs.color, self.size), PixelStructure.CELLS: cells}))

    requested = staticmethod(precise)


# --- [COMPOSITION] ----------------------------------------------------------------------

pixelate: Final = CompositorEffect(
    Pixelate, category="Creative", mix=Mix.RESULT, scale=EffectScale.FINE, synonyms=("mosaic", "pixelation", "blocks", "censor", "8-bit", "retro", "crystallize", "voronoi", "stained glass")
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PixelStructure", "Pixelate", "Structure", "pixelate"]
