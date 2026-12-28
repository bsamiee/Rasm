"""Halftone printing: one ink or four process inks screened at a ruling in lines per inch, with dot shapes, dot gain and plate registration."""

from enum import auto
from functools import reduce
from math import pi, prod, radians, sqrt
from typing import Annotated, Final, override

import bpy
from expression import Ok
import msgspec

from rasm.compositing.color.transforms import with_alpha
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.installation import CompositorEffect, precise
from rasm.compositing.effects.records import CompositorRecord, EffectScale, Mix
from rasm.compositing.operations.coordinates import PixelGrid, shorter, uv_mapped
from rasm.compositing.operations.motion import origin
from rasm.datablocks.rna.enums import DescribedEnum
from rasm.nodes.expressions.choices import switched, where
from rasm.nodes.expressions.terms import clamped, Component, Expr, Input, math, mixed, rgba, rotated, Term, vector
from rasm.nodes.expressions.textures import Voronoi
from rasm.nodes.graphs.groups import grouped
from rasm.rasters.sampling.noise import Seed, stream
from rasm.records.faults import Outcome
from rasm.records.fields import Unit

from ..operations.filters import neighbor
from ..operations.masks import grayscale
from ..operations.motion import Clock
from ..operations.nodes import menu_switch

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


class Inks(DescribedEnum):
    """How many inks print."""

    MONO = auto(), "One ink for the lightness of the picture"
    PROCESS = auto(), "Cyan, magenta, yellow and black"


class Plate(DescribedEnum):
    """What is shown of the four process plates."""

    PROOF = auto(), "All inks printed on the paper"
    CYAN = auto(), "The cyan plate as black on white"
    MAGENTA = auto(), "The magenta plate as black on white"
    YELLOW = auto(), "The yellow plate as black on white"
    BLACK = auto(), "The black plate as black on white"


class Mono(msgspec.Struct, frozen=True, kw_only=True):
    """The one ink."""

    color: Annotated[Input[tuple[float, float, float, float]], bpy.types.NodeSocketColor, msgspec.Meta(description="Ink display color")] = (0.0, 0.0, 0.0, 1.0)
    dot_gain: Annotated[Input[float], msgspec.Meta(ge=-0.25, le=0.25, description="Growth of the dots on the paper at half tone")] = 0.0


class ProcessInk(msgspec.Struct, frozen=True, kw_only=True):
    """One process ink and its plate."""

    color: Annotated[Input[tuple[float, float, float, float]], bpy.types.NodeSocketColor, msgspec.Meta(description="Ink display color")] = (0.0, 0.0, 0.0, 1.0)
    angle: Annotated[Input[float], msgspec.Meta(description="Turn of this screen from the screen angle", extra={"unit": "rad"})] = 0.0
    dot_gain: Annotated[Input[float], msgspec.Meta(ge=-0.25, le=0.25, description="Growth of the dots on the paper at half tone")] = 0.0
    registration: Annotated[Input[tuple[float, float]], msgspec.Meta(description="Shift of the plate on the print in millimeters")] = (0.0, 0.0)
    phase: Annotated[Input[tuple[float, float]], msgspec.Meta(description="Shift of the dots within the plate, in dots")] = (0.0, 0.0)
    scale: Annotated[Input[float], msgspec.Meta(ge=1e-6, description="Dot spacing as a multiple of the ruling's")] = 1.0


class Process(msgspec.Struct, frozen=True, kw_only=True):
    """Separation into the four process inks."""

    plate: Input[Plate] = Plate.PROOF
    black_generation: Annotated[Input[Unit], msgspec.Meta(description="Share of gray printed in black in place of the three colors")] = 1.0
    total_ink: Annotated[Input[float], msgspec.Meta(ge=0.0, le=4.0, description="Most ink laid on one spot, 1 being one solid ink", extra={"usual": (2.4, 4.0)})] = 4.0
    cyan: ProcessInk = ProcessInk(color=(0.0, 1.0, 1.0, 1.0), angle=radians(-30.0), phase=(0.772, 0.208))
    magenta: ProcessInk = ProcessInk(color=(1.0, 0.0, 1.0, 1.0), angle=radians(30.0), phase=(0.208, 0.772))
    yellow: ProcessInk = ProcessInk(color=(1.0, 1.0, 0.0, 1.0), angle=radians(-45.0), phase=(0.0, 0.8))
    black: ProcessInk = ProcessInk(phase=(0.5656, 0.5656))


class Halftone(CompositorRecord, frozen=True, kw_only=True):
    """Prints the picture in dots, as a press or a comic does."""

    ruling: Annotated[Input[float], msgspec.Meta(ge=1.0, description="Dots per inch of print: 45 to 65 in comics, 85 in newspapers, 133 and more in magazines", extra={"usual": (30.0, 175.0)})] = 45.0
    print_width: Annotated[Input[float], msgspec.Meta(ge=1.0, description="Greater side of the print in millimeters", extra={"usual": (50.0, 1000.0)})] = 100.0
    angle: Annotated[Input[float], msgspec.Meta(description="Turn of the screen", extra={"unit": "rad"})] = pi / 4.0
    dot: Input[Dot] = Dot.ROUND
    inks: Input[Inks] = Inks.MONO
    paper: Annotated[Input[tuple[float, float, float, float]], bpy.types.NodeSocketColor, msgspec.Meta(description="Paper display color")] = (1.0, 1.0, 1.0, 1.0)
    ink_lift: Annotated[Input[Unit], msgspec.Meta(description="Share of the paper's color that shows through solid ink")] = 0.0
    irregularity: Annotated[Input[Unit], msgspec.Meta(description="Random shift of each dot from its place")] = 0.0
    seed: Input[Seed] = 0
    mono: Mono = Mono()
    process: Process = Process()
    redraw: Clock = Clock(speed=0.0)

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Screens the lightness, or each separated plate, and lays the inks on the paper."""
        source, frame, process = inputs.color, inputs.space, self.process
        pitch = math("DIVIDE", 25.4, math("MULTIPLY", self.ruling, self.print_width))
        centered, weights = frame.point - frame.extent * 0.5, menu_switch(self.dot, {dot: dot.weights for dot in Dot})

        def printed(tone: Expr, instance: int, gain: Input[float], *, phase: Term = (0.0, 0.0, 0.0), scale: Input[float] = 1.0, turn: Input[float] = 0.0) -> Expr:
            """Coverage of one plate."""
            shuffled = vector("FLOOR", origin(self.seed, stream(Halftone), math("FLOOR", self.redraw.time()), instance))
            return screen(
                centered,
                vector("ADD", shuffled, phase),
                math("ADD", self.angle, turn),
                math("MULTIPLY", pitch, scale),
                shorter(frame.scale),
                self.irregularity,
                weights,
                math("MULTIPLY_ADD", 4.0 * tone * (1.0 - tone), gain, tone, clamp=True),
            )

        inked = printed(1.0 - clamped(grayscale(source)), 0, self.mono.dot_gain)
        single = with_alpha(mixed(inked, self.paper, mixed(self.ink_lift, self.mono.color, self.paper)), inked)

        plates = separated(source, process.black_generation, process.total_ink)
        inks: tuple[tuple[Component, ProcessInk], ...] = (("Red", process.cyan), ("Green", process.magenta), ("Blue", process.yellow), ("Alpha", process.black))

        def registered(channel: Component, ink: ProcessInk) -> Expr:
            shift = vector("SCALE", ink.registration, math("DIVIDE", 1.0, self.print_width))
            return uv_mapped(plates, frame.sampled((frame.point - shift) / frame.extent), extension=("Extend", "Extend"))[channel]

        coverage = tuple(printed(registered(channel, ink), instance, ink.dot_gain, phase=ink.phase, scale=ink.scale, turn=ink.angle) for instance, (channel, ink) in enumerate(inks))
        overprint = reduce(lambda stock, layer: mixed(layer[0], stock, layer[1].color, blend="MULTIPLY"), zip(coverage, (ink for _, ink in inks), strict=True), self.paper)
        proof = with_alpha(mixed(self.ink_lift, overprint, self.paper), 1.0 - prod(1.0 - plate for plate in coverage))
        shown = menu_switch(process.plate, dict(zip(Plate, (proof, *(with_alpha(1.0 - plate, plate) for plate in coverage)), strict=True)))
        return Ok(menu_switch(self.inks, {Inks.MONO: single, Inks.PROCESS: shown}))

    requested = staticmethod(precise)


# --- [OPERATIONS] -----------------------------------------------------------------------


def separated(image: Expr, black_generation: Input[float], total_ink: Input[float]) -> Expr:
    """Separates display color into cyan, magenta, yellow and black coverage held in the four channels, black kept whole under the ink limit."""
    red, green, blue = (clamped(image[channel]) for channel in ("Red", "Green", "Blue"))
    black = math("MINIMUM", (1.0 - math("MAXIMUM", math("MAXIMUM", red, green), blue)) * black_generation, total_ink)
    cyan, magenta, yellow = (math("DIVIDE", 1.0 - light - black, 1.0 - black, clamp=True) for light in (red, green, blue))
    allowed = math("DIVIDE", math("SUBTRACT", total_ink, black), cyan + magenta + yellow, clamp=True)
    return rgba(allowed * cyan, allowed * magenta, allowed * yellow, black)


@grouped(kind=bpy.types.CompositorNodeTree)
def screen(
    position: Annotated[Expr, bpy.types.NodeSocketVector],
    phase: Annotated[Expr, bpy.types.NodeSocketVector],
    angle: Expr,
    pitch: Expr,
    resolution: Expr,
    irregularity: Expr,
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
    lattice = rotated(position, angle, inverted=True) / pitch + phase
    offset = lattice - Voronoi(voronoi_dimensions="2D", scale=1.0, randomness=irregularity).node(lattice, socket="Position")
    across, along, distance = abs(offset["X"]), abs(offset["Y"]), vector("LENGTH", offset)

    reach = math("MAXIMUM", distance, 0.5)
    segment = math("MULTIPLY_ADD", reach * reach, math("ARCCOSINE", 0.5 / reach), math("SQRT", reach * reach - 0.25) * -0.5)
    round_rank = where(distance < sqrt(0.5), distance * distance * pi - segment * 4.0, 1.0)
    square_rank = (math("MAXIMUM", across, along) * 2.0) ** 2.0
    a, b = weights["X"], weights["Y"]
    span = across * a + along * b
    weighted_rank = (span * span - math("MAXIMUM", span - a * 0.5, 0.0) ** 2.0 - math("MAXIMUM", span - b * 0.5, 0.0) ** 2.0) * 2.0 / (a * b)
    rank = switched(weights["Z"] > 0.5, weighted_rank, switched(weights["Z"] > 1.5, round_rank, square_rank))

    grid = PixelGrid.of(rank)
    edge = abs(neighbor(grid, rank, (1, 0)) - rank) + abs(neighbor(grid, rank, (0, 1)) - rank)
    inside = where(edge > 0.0, clamped(0.5 + (tone - rank) / edge), rank < tone)
    dots = (tone > 0.0) * where(tone < 1.0, inside, 1.0)
    return mixed(clamped(pitch * resolution - 1.0), tone, dots)


# --- [COMPOSITION] ----------------------------------------------------------------------

halftone: Final = CompositorEffect(
    Halftone, mix=Mix.STRAIGHT, scale=EffectScale.FINE, synonyms=("dots", "screen", "newsprint", "newspaper", "comic", "ben-day", "cmyk", "print", "riso", "offset", "lpi", "misregistration")
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Dot", "Halftone", "Inks", "Mono", "Plate", "Process", "ProcessInk", "halftone"]
