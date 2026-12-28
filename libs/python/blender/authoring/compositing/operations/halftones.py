"""Halftone screens: dots that grow with tone, and separation into the four process inks."""

from enum import auto
from math import pi, sqrt
from typing import Annotated

import bpy

from rasm.compositing.operations.coordinates import PixelGrid
from rasm.datablocks.rna.enums import DescribedEnum
from rasm.nodes.expressions.conditions import switch, where
from rasm.nodes.expressions.textures import Voronoi
from rasm.nodes.expressions.values import clamp, combine_color, Expr, Input, math, mix, vector_math, vector_rotate
from rasm.nodes.groups.definitions import node_group

# --- [TYPES] ----------------------------------------------------------------------------


class Dot(DescribedEnum):
    """Shape a dot grows in."""

    ROUND = auto(), "Circles that touch near three quarters tone"
    ELLIPSE = auto(), "Ovals that join into chains at a third and close at two thirds, smoothest in skin and skies"
    DIAMOND = auto(), "Squares on a corner that meet at half tone"
    SQUARE = auto(), "Squares along the screen"
    LINE = auto(), "Lines that thicken with tone"

    @property
    def weights(self) -> tuple[float, float, float]:
        """Weight of the distance across and along the screen, and which outline takes them: 0 weighted, 1 round, 2 square."""
        return {Dot.ROUND: (1.0, 1.0, 1.0), Dot.ELLIPSE: (0.8, 1.2, 0.0), Dot.DIAMOND: (1.0, 1.0, 0.0), Dot.SQUARE: (1.0, 1.0, 2.0), Dot.LINE: (0.02, 1.98, 0.0)}[self]


# --- [OPERATIONS] -----------------------------------------------------------------------


def separated(image: Expr, black_generation: Input[float], total_ink: Input[float]) -> Expr:
    """Separates display color into the coverage of four process inks.

    Args:
        image: Display color on white paper.
        black_generation: Share of gray printed in black in place of the three colors.
        total_ink: Most ink laid on one spot, 1 being one solid ink. Black is kept whole under it.

    Returns:
        Cyan, magenta, yellow and black in the red, green, blue and alpha channels.
    """
    red, green, blue = (clamp(image[channel]) for channel in ("Red", "Green", "Blue"))
    black = math("MINIMUM", (1.0 - math("MAXIMUM", math("MAXIMUM", red, green), blue)) * black_generation, total_ink)
    cyan, magenta, yellow = (math("DIVIDE", 1.0 - light - black, 1.0 - black, clamp=True) for light in (red, green, blue))
    allowed = math("DIVIDE", math("SUBTRACT", total_ink, black), cyan + magenta + yellow, clamp=True)
    return combine_color(allowed * cyan, allowed * magenta, allowed * yellow, black)


@node_group(bpy.types.CompositorNodeTree)
def screen(
    position: Annotated[Expr, bpy.types.NodeSocketVector],
    phase: Annotated[Expr, bpy.types.NodeSocketVector],
    angle: Expr,
    pitch: Expr,
    resolution: Expr,
    irregularity: Input[float],
    weights: Annotated[Expr, bpy.types.NodeSocketVector],
    tone: Expr,
) -> Expr:
    """Coverage of a turned screen of dots, each covering its cell by the tone, with edges one pixel wide.

    Args:
        position: Point about the frame center.
        phase: Shift of the lattice in dots.
        angle: Turn of the screen.
        pitch: Distance between dots.
        resolution: Pixels per unit of position along the coarser axis.
        irregularity: Random shift of each dot within its cell.
        weights: `Dot.weights` of the shape.
        tone: Share of each cell to cover.

    Returns:
        Coverage from 0 to 1, each point ranked by the tone whose dot first reaches it. Where dots come closer than two pixels the plain tone shows.
    """
    lattice = vector_rotate(position, angle, inverted=True) / pitch + phase
    offset = lattice - Voronoi(voronoi_dimensions="2D", scale=1.0, randomness=irregularity).node(lattice, socket="Position")
    across, along, distance = abs(offset["X"]), abs(offset["Y"]), vector_math("LENGTH", offset)

    reach = math("MAXIMUM", distance, 0.5)
    segment = math("MULTIPLY_ADD", reach * reach, math("ARCCOSINE", 0.5 / reach), math("SQRT", reach * reach - 0.25) * -0.5)
    round_rank = where(distance < sqrt(0.5), distance * distance * pi - segment * 4.0, 1.0)
    square_rank = (math("MAXIMUM", across, along) * 2.0) ** 2.0
    a, b = weights["X"], weights["Y"]
    span = across * a + along * b
    weighted_rank = (span * span - math("MAXIMUM", span - a * 0.5, 0.0) ** 2.0 - math("MAXIMUM", span - b * 0.5, 0.0) ** 2.0) * 2.0 / (a * b)
    rank = switch(weights["Z"] > 0.5, weighted_rank, switch(weights["Z"] > 1.5, round_rank, square_rank))

    grid = PixelGrid.of(rank)
    edge = abs(grid.neighbor(rank, (1, 0)) - rank) + abs(grid.neighbor(rank, (0, 1)) - rank)
    inside = where(edge > 0.0, clamp(0.5 + (tone - rank) / edge), rank < tone)
    dots = (tone > 0.0) * where(tone < 1.0, inside, 1.0)
    return mix(clamp(pitch * resolution - 1.0), tone, dots)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Dot", "screen", "separated"]
