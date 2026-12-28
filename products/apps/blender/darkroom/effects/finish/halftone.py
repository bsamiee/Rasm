"""Halftone printing: one ink or four process inks screened at a ruling in lines per inch, with dot shapes, dot gain and plate registration."""

from enum import auto
from functools import reduce
from math import pi, prod, radians
from typing import Annotated, Final, override

import bpy
from expression import Ok
import msgspec

from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.installation import CompositorEffect, precise
from rasm.compositing.effects.records import CompositorRecord, EffectScale, Mix
from rasm.compositing.operations.coordinates import shorter, uv_mapped
from rasm.compositing.operations.halftones import Dot, screen, separated
from rasm.compositing.operations.masks import grayscale
from rasm.compositing.operations.motion import Clock, origin
from rasm.datablocks.rna.enums import DescribedEnum
from rasm.nodes.expressions.conditions import menu_switch
from rasm.nodes.expressions.values import clamp, Component, Expr, Input, math, mix, set_alpha, vector_math
from rasm.rasters.sampling.noise import Seed, stream
from rasm.records.faults import Outcome
from rasm.records.fields import Unit

# --- [TYPES] ----------------------------------------------------------------------------


class HalftoneInks(DescribedEnum):
    """How many inks print."""

    MONO = auto(), "One ink for the lightness of the picture"
    PROCESS = auto(), "Cyan, magenta, yellow and black"


class HalftonePlate(DescribedEnum):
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

    plate: Input[HalftonePlate] = HalftonePlate.PROOF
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
    inks: Input[HalftoneInks] = HalftoneInks.MONO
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

        def printed(tone: Expr, instance: int, gain: Input[float], *, phase: Input = (0.0, 0.0, 0.0), scale: Input[float] = 1.0, turn: Input[float] = 0.0) -> Expr:
            """Coverage of one plate."""
            shuffled = vector_math("FLOOR", origin(self.seed, stream(Halftone), math("FLOOR", self.redraw.time()), instance))
            return screen(
                centered,
                vector_math("ADD", shuffled, phase),
                math("ADD", self.angle, turn),
                math("MULTIPLY", pitch, scale),
                shorter(frame.scale),
                self.irregularity,
                weights,
                math("MULTIPLY_ADD", 4.0 * tone * (1.0 - tone), gain, tone, clamp=True),
            )

        inked = printed(1.0 - clamp(grayscale(source)), 0, self.mono.dot_gain)
        single = set_alpha(mix(inked, self.paper, mix(self.ink_lift, self.mono.color, self.paper)), inked)

        plates = separated(source, process.black_generation, process.total_ink)
        inks: tuple[tuple[Component, ProcessInk], ...] = (("Red", process.cyan), ("Green", process.magenta), ("Blue", process.yellow), ("Alpha", process.black))

        def registered(channel: Component, ink: ProcessInk) -> Expr:
            shift = vector_math("SCALE", ink.registration, math("DIVIDE", 1.0, self.print_width))
            return uv_mapped(plates, frame.sampled((frame.point - shift) / frame.extent), extension=("Extend", "Extend"))[channel]

        coverage = tuple(printed(registered(channel, ink), instance, ink.dot_gain, phase=ink.phase, scale=ink.scale, turn=ink.angle) for instance, (channel, ink) in enumerate(inks))
        overprint = reduce(lambda stock, layer: mix(layer[0], stock, layer[1].color, blend="MULTIPLY"), zip(coverage, (ink for _, ink in inks), strict=True), self.paper)
        proof = set_alpha(mix(self.ink_lift, overprint, self.paper), 1.0 - prod(1.0 - plate for plate in coverage))
        shown = menu_switch(process.plate, dict(zip(HalftonePlate, (proof, *(set_alpha(1.0 - plate, plate) for plate in coverage)), strict=True)))
        return Ok(menu_switch(self.inks, {HalftoneInks.MONO: single, HalftoneInks.PROCESS: shown}))

    requested = staticmethod(precise)


# --- [COMPOSITION] ----------------------------------------------------------------------

halftone: Final = CompositorEffect(
    Halftone,
    category="Creative",
    mix=Mix.STRAIGHT,
    scale=EffectScale.FINE,
    synonyms=("dots", "screen", "newsprint", "newspaper", "comic", "ben-day", "cmyk", "print", "riso", "offset", "lpi", "misregistration"),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Halftone", "HalftoneInks", "HalftonePlate", "Inks", "Plate", "halftone"]
