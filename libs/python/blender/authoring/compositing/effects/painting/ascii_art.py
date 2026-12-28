"""The picture set in characters, denser ones where it is brighter."""

from enum import auto
from typing import Annotated, Final, override

import bpy
from expression import Ok
import msgspec

from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.installation import CompositorEffect, precise
from rasm.compositing.effects.records import CompositorRecord, EffectScale, Mix
from rasm.compositing.operations.coordinates import dimensions, shorter, uv_mapped
from rasm.compositing.operations.masks import grayscale
from rasm.compositing.operations.motion import Clock, origin
from rasm.datablocks.rna.enums import DescribedEnum
from rasm.nodes.expressions.conditions import menu_switch
from rasm.nodes.expressions.textures import WhiteNoise
from rasm.nodes.expressions.values import combine_xyz, Expr, Input, math, mix, set_alpha, vector_math
from rasm.nodes.interfaces.sockets import Fixed
from rasm.rasters.sampling.noise import Seed, stream
from rasm.records.faults import Outcome
from rasm.records.fields import Unit

# --- [TYPES] ----------------------------------------------------------------------------


class CharacterColoring(DescribedEnum):
    """Where each character takes its color."""

    PICTURE = auto(), "The picture beneath it"
    INK = auto(), "One color for all"
    RANDOM = auto(), "A random hue"


class ASCIIArt(CompositorRecord, frozen=True, kw_only=True):
    """Sets the picture in characters, as a text terminal shows it."""

    rows: Annotated[Input[int], msgspec.Meta(ge=1, description="Rows of characters across the shorter frame side", extra={"usual": (16, 120)})] = 48
    coloring: Input[CharacterColoring] = CharacterColoring.PICTURE
    ink: Annotated[Input[tuple[float, float, float, float]], bpy.types.NodeSocketColor, msgspec.Meta(description="Display color of the characters set in one color")] = (1.0, 1.0, 1.0, 1.0)
    saturation: Annotated[Input[Unit], msgspec.Meta(description="Strength of the random hues")] = 1.0
    paper: Annotated[Input[tuple[float, float, float, float]], bpy.types.NodeSocketColor, msgspec.Meta(description="Display color behind the characters")] = (0.0, 0.0, 0.0, 1.0)
    irregularity: Annotated[Input[Unit], msgspec.Meta(description="Random change of each cell's lightness before its character is chosen")] = 0.0
    seed: Input[Seed] = 0
    redraw: Clock = Clock(speed=0.0)
    characters: Annotated[str, Fixed, msgspec.Meta(min_length=1, description="Characters from the least to the most covering")] = " .:-=+*#%@"

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Chooses a character by the lightness at the middle of each cell and draws it from one strip holding them all."""
        source, frame, count = inputs.color, inputs.space, len(self.characters)
        height = shorter(frame.extent) / self.rows
        strip = Expr(kind=bpy.types.CompositorNodeStringToImage, inputs=(("String", "\n".join(self.characters)), ("Size", height * frame.greater), ("Wrap", False)), socket="Image")
        sides = dimensions(strip)
        cell = combine_xyz(height * (sides["X"] / sides["Y"] * count), height, 1.0)
        index, within = vector_math("FLOOR", frame.point / cell), vector_math("FRACTION", frame.point / cell)
        middle = uv_mapped(source, frame.sampled(vector_math("ADD", index, (0.5, 0.5, 0.0)) * cell / frame.extent), extension=("Extend", "Extend"))

        shuffled = vector_math("FLOOR", origin(self.seed, stream(ASCIIArt), math("FLOOR", self.redraw.time())))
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
        return Ok(set_alpha(mix(covered, self.paper, color), covered))

    requested = staticmethod(precise)


# --- [COMPOSITION] ----------------------------------------------------------------------

ascii_art: Final = CompositorEffect(
    ASCIIArt, category="Creative", mix=Mix.STRAIGHT, scale=EffectScale.FINE, synonyms=("text art", "characters", "glyphs", "terminal", "matrix", "typewriter", "letters")
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ASCIIArt", "CharacterColoring", "ascii_art"]
