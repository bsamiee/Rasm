"""Pictures built of cells, each of one color or one character."""

from enum import auto
from typing import Annotated, Final, override

import bpy
from expression import Ok
import msgspec

from rasm.compositing.color.transforms import reassociated, straight
from rasm.compositing.color.working_space import DisplayColor
from rasm.compositing.effects.declaration import CompositorEffect, CompositorRecord, EffectScale, Mix
from rasm.compositing.effects.graphs import GraphInputs
from rasm.compositing.operations.coordinates import dimensions, shorter, uv_mapped
from rasm.compositing.operations.filters import block_mean
from rasm.compositing.operations.masks import grayscale
from rasm.compositing.operations.motion import RandomPattern
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import DescribedEnum
from rasm.nodes.expressions.conditions import menu_switch
from rasm.nodes.expressions.textures import Voronoi, WhiteNoise
from rasm.nodes.expressions.values import combine_xyz, Expr, Input, math, mix, vector_math
from rasm.nodes.interfaces.sockets import Fixed, NodeInput
from rasm.rasters.sampling.noise import stream
from rasm.records.faults import Outcome
from rasm.records.fields import Unit
from rasm.render.view_layers.passes import PassRequest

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

    width: Annotated[Input[float], msgspec.Meta(ge=1e-6, description="Width of a block or cell over greater frame side", extra={"usual": (0.002, 0.05)})] = 0.01
    structure: Input[PixelStructure] = PixelStructure.BLOCKS
    cells: Cells = Cells()
    pattern: RandomPattern = RandomPattern(hold=0)

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Averages each block, and samples each cell at its site."""
        frame, middle = inputs.space, inputs.space.extent * 0.5
        shuffled = vector_math("FLOOR", self.pattern.offset(stream(Pixelate)))
        texture = Voronoi(voronoi_dimensions="2D", distance=self.cells.metric, scale=1.0, randomness=self.cells.irregularity, exponent=self.cells.exponent)
        site = texture.node((frame.point - middle) / self.width + shuffled, socket="Position")
        at = vector_math("MULTIPLY_ADD", site - shuffled, self.width, middle) / frame.extent
        cells = uv_mapped(inputs.color, frame.sampled(at), extension=("Extend", "Extend"))
        return Ok(menu_switch(self.structure, {PixelStructure.BLOCKS: block_mean(frame, inputs.color, self.width), PixelStructure.CELLS: cells}))

    requested = PassRequest(precise=True)


class CharacterColoring(DescribedEnum):
    """Where each character takes its color."""

    PICTURE = auto(), "The picture beneath it"
    INK = auto(), "One color for all"
    RANDOM = auto(), "A random hue"


class ASCIIArt(CompositorRecord, frozen=True, kw_only=True):
    """Sets the picture in characters, as a text terminal shows it."""

    rows: Annotated[Input[int], msgspec.Meta(ge=1, description="Rows of characters across the shorter frame side", extra={"usual": (16, 120)})] = 48
    coloring: Input[CharacterColoring] = CharacterColoring.PICTURE
    ink: Annotated[Input[DisplayColor], msgspec.Meta(description="Display color of the characters set in one color")] = (1.0, 1.0, 1.0, 1.0)
    saturation: Annotated[Input[Unit], msgspec.Meta(description="Strength of the random hues")] = 1.0
    paper: Annotated[Input[DisplayColor], msgspec.Meta(description="Display color behind the characters")] = (0.0, 0.0, 0.0, 1.0)
    irregularity: Annotated[Input[Unit], msgspec.Meta(description="Random change of each cell's lightness before its character is chosen")] = 0.0
    pattern: RandomPattern = RandomPattern(hold=0)
    characters: Annotated[str, Fixed, msgspec.Meta(min_length=1, description="Characters from the least to the most covering")] = " .:-=+*#%@"

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Chooses a character by the lightness at the middle of each cell and draws it from one strip holding them all.

        Returns:
            Whole characters on their paper, each cell as covered as the picture is at its middle.
        """
        frame, count = inputs.space, len(self.characters)
        height = shorter(frame.extent) / self.rows
        strip = Expr(kind=bpy.types.CompositorNodeStringToImage, inputs=(("String", "\n".join(self.characters)), ("Size", height * frame.greater), ("Wrap", False)), socket="Image")
        sides = dimensions(strip)
        cell = combine_xyz(height * (sides["X"] / sides["Y"] * count), height, 1.0)
        index, within = vector_math("FLOOR", frame.point / cell), vector_math("FRACTION", frame.point / cell)
        middle = straight(uv_mapped(inputs.color, frame.sampled(vector_math("ADD", index, (0.5, 0.5, 0.0)) * cell / frame.extent), extension=("Extend", "Extend")))

        shuffled = vector_math("FLOOR", self.pattern.offset(stream(ASCIIArt)))
        draw = WhiteNoise().node(index + shuffled)
        tone = math("MULTIPLY_ADD", draw - 0.5, self.irregularity, grayscale(middle), clamp=True)
        place = (count - 1) - math("MINIMUM", math("FLOOR", tone * count), count - 1)
        covered = uv_mapped(strip, combine_xyz(within["X"], (place + within["Y"]) / count, 1.0), extension=("Extend", "Extend"))["Red"]
        hue = Expr(
            kind=bpy.types.CompositorNodeCombineColor,
            inputs=(("Red", draw.at("Color", bpy.types.NodeSocketColor)["Red"]), ("Green", self.saturation), ("Blue", 1.0), ("Alpha", 1.0)),
            members={"mode": "HSV"},
            socket="Image",
            socket_type=bpy.types.NodeSocketColor,
        )
        color = menu_switch(self.coloring, {CharacterColoring.PICTURE: middle, CharacterColoring.INK: self.ink, CharacterColoring.RANDOM: hue})
        return Ok(reassociated("cells", mix(covered, self.paper, color), middle))

    requested = PassRequest(precise=True)


# --- [COMPOSITION] ----------------------------------------------------------------------

pixelate: Final = CompositorEffect(
    Pixelate, category="Creative", mix=Mix.RESULT, scale=EffectScale.FINE, synonyms=("mosaic", "pixelation", "blocks", "censor", "8-bit", "retro", "crystallize", "voronoi", "stained glass")
)

ascii_art: Final = CompositorEffect(ASCIIArt, category="Creative", mix=Mix.RESULT, scale=EffectScale.FINE, synonyms=("text art", "characters", "glyphs", "terminal", "matrix", "typewriter", "letters"))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ASCIIArt", "CharacterColoring", "PixelStructure", "Pixelate", "ascii_art", "pixelate"]
