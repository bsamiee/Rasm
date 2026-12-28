"""Damage of digital and analog video: JPEG blocks, corrupted buffers, tape, reception and the picture tube."""

from enum import auto
from itertools import product
from math import pi, tau
from typing import Annotated, Final, override

import bpy
from expression import Ok, Option, Some
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO

from rasm.compositing.color.transforms import associated_color, from_ycc, pointwise_color, reassociated, straight, ycc
from rasm.compositing.effects.declaration import CompositorEffect, CompositorRecord, EffectScale, Mix, Prepared, Stage, StagedEffect
from rasm.compositing.effects.graphs import GraphInputs
from rasm.compositing.operations.coordinates import Border, extended, FrameSpace
from rasm.compositing.operations.filters import blurred
from rasm.compositing.operations.motion import Clock, frame_number, random_offset, RandomPattern
from rasm.datablocks.rna.enums import DescribedEnum
from rasm.nodes.expressions import array_api
from rasm.nodes.expressions.conditions import menu_switch, switch, where
from rasm.nodes.expressions.textures import WhiteNoise
from rasm.nodes.expressions.values import combine_color, combine_xyz, Expr, Input, math, mix, set_alpha, vector_math
from rasm.nodes.interfaces.sockets import PanelToggle
from rasm.rasters.arithmetic import gaussian
from rasm.rasters.color.colorimetry import ycbcr_weights
from rasm.rasters.files.buffers import associated, checked, Depth, located, pixels, rescaled, resized, unassociated
from rasm.rasters.files.formats import generations, Subsampling
from rasm.rasters.sampling.noise import stream
from rasm.records.faults import Outcome
from rasm.records.fields import Count, NonNegative, Unit
from rasm.render.view_layers.passes import PassRequest

# --- [VALUES] ---------------------------------------------------------------------------

RED_WEIGHT, BLUE_WEIGHT = ycbcr_weights("BT.601")
LUMA: Final = (RED_WEIGHT, 1.0 - RED_WEIGHT - BLUE_WEIGHT, BLUE_WEIGHT)

# --- [TYPES] ----------------------------------------------------------------------------

# --- [DIGITAL]


class JPEGDamage(StagedEffect, frozen=True, kw_only=True):
    """Block edges and color smears of a picture saved again and again at low quality."""

    quality: Annotated[int, msgspec.Meta(ge=1, le=100, description="JPEG quality", extra={"usual": (5, 80)})] = 25
    generations: Annotated[Count, msgspec.Meta(description="Times the picture is saved", extra={"usual": (1, 20)})] = 1
    subsampling: Annotated[Subsampling, msgspec.Meta(description="Color resolution against lightness, 4:2:0 keeping a quarter")] = "4:2:0"
    coded_width: Annotated[
        int, msgspec.Meta(ge=0, description="Width in pixels the picture is saved at, which sets the size of the blocks. At 0 it is saved as rendered", extra={"usual": (320, 1920)})
    ] = 1280

    @override
    def prepare(self, stage: Stage, /) -> Outcome[Option[Prepared]]:
        """Codes straight display color, which runs on past the edge of a figure, and puts its coverage back. Pixels without any stay as they came."""
        source = stage.image

        def damaged(plane: NDArray[numpy.float32]) -> Outcome[Option[Prepared]]:
            alpha = plane[..., 3:]
            empty = alpha == 0.0
            whole = checked(OpenImageIO.ImageBufAlgo.fillholes_pushpull(OpenImageIO.ImageBuf(numpy.where(empty, 0.0, plane)))).bind(pixels) if empty.any() else Ok(plane)
            return (
                whole
                .bind(lambda filled: located(numpy.where(empty, filled, unassociated(plane))[..., :3], source))
                .bind(self.coded)
                .bind(pixels)
                .bind(lambda rgb: located(numpy.where(empty, plane, associated(numpy.concatenate((rgb, alpha), axis=-1))), source))
                .map(Some)
            )

        return pixels(source).bind(damaged)

    def coded(self, source: OpenImageIO.ImageBuf) -> Outcome[OpenImageIO.ImageBuf]:
        """Returns straight display color saved at the coded width and brought back to its own size."""
        spec = source.spec()

        def saved(image: OpenImageIO.ImageBuf) -> Outcome[OpenImageIO.ImageBuf]:
            return (
                pixels(image, Depth.UINT8)
                .bind(lambda codes: generations(numpy.ascontiguousarray(codes), quality=self.quality, subsampling=self.subsampling, count=self.generations))
                .bind(lambda values: located(values, image))
            )

        if not self.coded_width:
            return saved(source)
        return resized(source, rescaled(spec, self.coded_width), filtername="box").bind(saved).bind(lambda image: resized(image, spec, filtername="triangle"))


class DigitalGlitch(CompositorRecord, frozen=True, kw_only=True):
    """Blocks of a damaged video buffer, shifted and miscolored, with the color channels pulled apart."""

    coverage: Annotated[Input[Unit], msgspec.Meta(description="Share of blocks damaged at once")] = 0.2
    block: Annotated[Input[tuple[float, float]], msgspec.Meta(ge=1e-6, description="Block width and height over greater frame side")] = (0.03, 0.03)
    amplitude: Annotated[Input[NonNegative], msgspec.Meta(description="Farthest sideways shift of a block over greater frame side", extra={"usual": (0.0, 0.1)})] = 0.02
    dispersion: Annotated[Input[NonNegative], msgspec.Meta(description="Distance between red and blue across the whole picture, over greater frame side", extra={"usual": (0.0, 0.02)})] = 0.002
    miscolor: Annotated[Input[Unit], msgspec.Meta(description="Change of the colors in damaged blocks")] = 0.6
    pattern: RandomPattern = RandomPattern(hold=2)

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Draws which blocks are struck, where each one reads from and how strongly its color bends, anew with every pattern.

        Returns:
            The blocks with the coverage of the place they read from, where the colors part the mean of the three, as through a lens.
        """
        scan = Scan(frame=inputs.space, pattern=self.pattern)
        draws = scan.white(DigitalGlitch.block, vector_math("FLOOR", vector_math("DIVIDE", scan.frame.point, self.block)))
        struck, tone = draws < self.coverage, draws.at("Color", bpy.types.NodeSocketColor)
        width = scan.frame.extent["X"]
        source = scan.x + math("MULTIPLY_ADD", tone["Red"], 2.0, -1.0) * self.amplitude * struck / width

        red, green, blue = (scan.sampled(inputs.color, math("MULTIPLY_ADD", self.dispersion / width, direction, source), across=Border.PERIODIC) for direction in (-0.5, 0.0, 0.5))
        widest = math("MAXIMUM", math("MAXIMUM", red["Alpha"], green["Alpha"]), blue["Alpha"])
        bend = 2.0 ** math("MULTIPLY_ADD", tone["Green"], 4.0, -2.0)

        def bent(difference: Expr) -> Expr:
            return mix(struck * self.miscolor, difference, math("SIGN", difference) * (abs(difference) * 2.0) ** bend * 0.5)

        def miscolored(color: Expr) -> Outcome[Expr]:
            luma, blue_difference, red_difference = ycc(color, LUMA)
            return Ok(from_ycc(luma, bent(blue_difference), bent(red_difference), LUMA))

        parted = pointwise_color("miscolored", combine_color(red["Red"], green["Green"], blue["Blue"], widest), miscolored)
        return parted.map(lambda color: set_alpha(color, (red["Alpha"] + green["Alpha"] + blue["Alpha"]) / 3.0))

    requested = PassRequest(precise=True)


# --- [ANALOG]


class Scan(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """The frame as a video signal reads it: raster lines from the top, and noise drawn anew with every pattern."""

    frame: FrameSpace
    pattern: RandomPattern
    seconds: Input[float] = 0.0
    lines: Input[int] = 480

    @property
    def x(self) -> Expr:
        """Share of the frame's width."""
        return self.frame.fraction["X"]

    @property
    def y(self) -> Expr:
        """Share of the frame's height."""
        return self.frame.fraction["Y"]

    @property
    def line(self) -> Expr:
        """Raster line of each pixel."""
        return math("FLOOR", self.y * self.lines)

    @property
    def sample(self) -> Expr:
        """Cell of the signal along each line, as wide as the line is high."""
        return combine_xyz(math("FLOOR", self.x * math("ROUND", self.frame.extent["X"] / self.frame.extent["Y"] * self.lines)), self.line)

    def resolved(self, lines: Input[float]) -> Expr:
        """Blur radius that leaves a horizontal resolution in TV lines, as a share of the width."""
        return self.frame.extent["Y"] / self.frame.extent["X"] / lines

    def sampled(self, image: Expr, x: Input[float], y: Input[float] | None = None, *, across: Border = Border.CLAMP, up: Border = Border.CLAMP) -> Expr:
        """Reads an image at shares of the frame."""
        return extended(image, self.frame.sampled(combine_xyz(x, self.y if y is None else y)), (across, up), clipped=True)

    def screened(self, image: Expr, at: Expr, *, across: Border = Border.BLACK) -> Expr:
        """Reads an image at frame fractions, dark past its edges. Its alpha goes on from the edge, as a dark screen hides what lies behind it."""
        lit, held = (extended(image, self.frame.sampled(at), borders, clipped=True) for borders in ((across, Border.BLACK), Border.CLAMP))
        return set_alpha(lit, held["Alpha"])

    def smoothed(self, image: Expr, across: Input[float], up: Input[float] = 0.0) -> Expr:
        """Blurs an image by shares of the frame."""
        return blurred(image, self.frame.pixel_size(combine_xyz(across, up) * self.frame.extent))

    def white(self, part: object, cell: Expr, draw: int = 0) -> Expr:
        """Uniform noise of one part over cells, apart for each draw."""
        return WhiteNoise(noise_dimensions="4D").node(cell + random_offset(self.pattern.seed, stream(Scan, part, draw)), self.pattern.index)

    def normal(self, part: object, cell: Expr) -> tuple[Expr, Expr]:
        """Two independent normal draws of one part over cells of a plane."""
        first, second = (self.white(part, cell, draw) for draw in range(2))
        return gaussian(first, second, array_api)


class Tape(msgspec.Struct, frozen=True, kw_only=True):
    """Playback from a worn cassette."""

    use: PanelToggle = False
    jitter: Annotated[Input[NonNegative], msgspec.Meta(description="Typical sideways shake of the lines as a share of the frame")] = 0.002
    jitter_lines: Annotated[Input[float], msgspec.Meta(ge=1.0, description="Raster lines over which the shake changes")] = 8.0
    bounce: Annotated[Input[NonNegative], msgspec.Meta(description="Farthest vertical jump of the picture as a share of the frame")] = 0.0
    head_switching: Annotated[Input[NonNegative], msgspec.Meta(description="Height of the torn band at the bottom as a share of the frame")] = 0.0176
    skew: Annotated[Input[float], msgspec.Meta(description="Farthest sideways pull in that band as a share of the frame")] = 0.05
    tracking_height: Annotated[Input[float], msgspec.Meta(ge=1e-6, description="Height of the band that loses tracking as a share of the frame")] = 0.15
    tracking_shift: Annotated[Input[float], msgspec.Meta(description="Sideways pull at its middle as a share of the frame")] = 0.0
    tracking_noise: Annotated[Input[Unit], msgspec.Meta(description="Snow in that band")] = 0.0
    tracking_rate: Annotated[Input[NonNegative], msgspec.Meta(description="Frame heights the band climbs per second")] = 0.0
    dropouts: Annotated[Input[Unit], msgspec.Meta(description="Share of the tape that has lost its coating, read as white dashes")] = 0.02
    dropout_length: Annotated[Input[float], msgspec.Meta(ge=1e-6, description="Length of a dash as a share of the frame")] = 0.04

    def played(self, image: Expr, scan: Scan) -> Expr:
        """Shifts each line by the errors of the drive, then adds the snow and dropouts.

        Returns:
            The picture as the tape plays it. Two draws of the shake, weighed by a cosine and a sine, keep the same spread everywhere between them.
        """
        place = scan.line / self.jitter_lines
        step, turn = math("FLOOR", place), math("FRACT", place) * (pi / 2.0)
        near, far = (scan.normal(Tape.jitter, combine_xyz(step + offset))[0] for offset in (0.0, 1.0))
        shake = (near * math("COSINE", turn) + far * math("SINE", turn)) * self.jitter

        head = scan.y / self.head_switching
        torn = math("MINIMUM", head / 0.9, math("MULTIPLY_ADD", head, -10.0, 10.0)) * ((1.0 - (scan.y < 0.0)) * (scan.y < self.head_switching)) * self.skew
        climb = math("FRACT", math("MULTIPLY", scan.seconds, self.tracking_rate))
        lost = math("MULTIPLY_ADD", abs(math("WRAP", scan.y - climb, 0.5, -0.5)) / self.tracking_height, -2.0, 1.0, clamp=True)
        jump = math("MULTIPLY_ADD", scan.white(Tape.bounce, combine_xyz()), 2.0, -1.0) * self.bounce

        picture = straight(scan.screened(image, combine_xyz(scan.x + shake + torn + lost * self.tracking_shift, scan.y + jump), across=Border.CLAMP))
        luma, blue, red = ycc(picture, LUMA)
        snowed = from_ycc(mix(lost * self.tracking_noise, luma, scan.white(Tape.tracking_noise, scan.sample)), blue, red, LUMA)
        dash = scan.x / self.dropout_length
        struck = scan.white(Tape.dropouts, combine_xyz(math("FLOOR", dash), scan.line)) < self.dropouts
        return reassociated("tape", mix((1.0 - math("FRACT", dash)) * struck, snowed, (1.0, 1.0, 1.0)), picture)


class Echo(msgspec.Struct, frozen=True, kw_only=True):
    """Second, late copy of the picture, as when a signal also arrives off a building."""

    use: PanelToggle = False
    strength: Annotated[Input[Unit], msgspec.Meta(description="Strength of the copy")] = 0.1
    delay: Annotated[Input[float], msgspec.Meta(description="Shift of the copy to the right as a share of the frame")] = 0.05


class Reception(msgspec.Struct, frozen=True, kw_only=True):
    """The narrow, noisy signal of analog color television."""

    use: PanelToggle = True
    luma_resolution: Annotated[Input[float], msgspec.Meta(ge=1.0, description="Sharpness of the lightness in TV lines: 330 broadcast, 240 VHS, 425 LaserDisc", extra={"usual": (200.0, 500.0)})] = 330.0
    chroma_resolution: Annotated[Input[float], msgspec.Meta(ge=1.0, description="Sharpness of the color in TV lines: 100 broadcast, 40 VHS", extra={"usual": (30.0, 150.0)})] = 100.0
    chroma_lines: Annotated[Input[NonNegative], msgspec.Meta(description="Raster lines the color is averaged over")] = 0.0
    chroma_delay: Annotated[Input[float], msgspec.Meta(description="Shift of the color to the right as a share of the frame")] = 0.0
    saturation: Annotated[Input[NonNegative], msgspec.Meta(description="Strength of the color")] = 1.0
    ringing: Annotated[Input[Unit], msgspec.Meta(description="Bright and dark outlines beside hard edges")] = 0.1
    cross_color: Annotated[Input[Unit], msgspec.Meta(description="Rainbows in fine stripes, which the set mistakes for color")] = 0.0
    noise: Annotated[Input[NonNegative], msgspec.Meta(description="Typical strength of the snow")] = 0.02
    chroma_noise: Annotated[Input[NonNegative], msgspec.Meta(description="Typical strength of the color noise")] = 0.03
    hum: Annotated[Input[Unit], msgspec.Meta(description="Darkness of a wide bar climbing the picture, from mains current")] = 0.0
    echo: Echo = Echo()

    def received(self, image: Expr, scan: Scan) -> Expr:
        """Narrows lightness and color to their own bandwidths, with the noise and faults of the path.

        Returns:
            The picture under the coverage it had. Every blur and copy weighs pixels by their coverage, so nothing beside a figure darkens its edge, and pixels without any pass as they came.
        """
        (luma, blue, red), alpha = ycc(straight(image), LUMA), image["Alpha"]
        snow, (blue_noise, red_noise) = scan.normal(Reception.noise, scan.sample)[0], scan.normal(Reception.chroma_noise, scan.sample)
        width = scan.resolved(self.luma_resolution)

        def covered(*signal: Input[float]) -> Expr:
            """Lightness, and blue and red differences, associated with the coverage of the picture."""
            return set_alpha(combine_color(*signal), alpha, mask=True)

        fine = (luma - straight(scan.smoothed(covered(luma, 0.0, 0.0), 1.0 / 377.0))["Red"]) * self.cross_color
        carrier = math("MULTIPLY_ADD", scan.x, 227.5 * 0.8277, (scan.line + frame_number()) * 0.5) * tau
        colored = (
            math("MULTIPLY_ADD", noise, self.chroma_noise, math("MULTIPLY_ADD", fine, wave, difference))
            for difference, wave, noise in ((blue, math("COSINE", carrier), blue_noise), (red, math("SINE", carrier), red_noise))
        )
        color = scan.smoothed(covered(0.0, *colored), scan.resolved(self.chroma_resolution), math("DIVIDE", self.chroma_lines, scan.lines))
        delayed = scan.sampled(color, scan.x - self.chroma_delay)
        chroma = straight(where(delayed["Alpha"] > 0.0, delayed, color))

        level = scan.smoothed(covered(math("MULTIPLY_ADD", snow, self.noise, luma), 0.0, 0.0), width)
        tone = straight(level)["Red"]
        beside = (scan.sampled(level, math("MULTIPLY_ADD", width / 3.0, direction, scan.x)) for direction in (-1.0, 1.0))
        overshoot = math("ADD", *(tone * side["Alpha"] - side["Red"] for side in beside))
        signal = combine_color(math("MULTIPLY_ADD", overshoot, self.ringing, tone), chroma["Green"] * self.saturation, chroma["Blue"] * self.saturation)

        late = scan.sampled(set_alpha(signal, alpha, mask=True), scan.x - self.echo.delay)
        strength = late["Alpha"] * self.echo.strength
        echoed = switch(self.echo.use, signal, mix(strength / (strength + 1.0), signal, straight(late)))
        bar = 1.0 - math("MULTIPLY_ADD", math("SINE", math("MULTIPLY_ADD", scan.seconds, -0.048, scan.y) * tau), 0.5, 0.5) * self.hum
        return associated_color("signal", from_ycc(echoed["Red"] * bar, echoed["Green"], echoed["Blue"], LUMA), alpha, image)


class Phosphors(DescribedEnum):
    """Arrangement of the glowing dots on the glass."""

    APERTURE_GRILLE = auto(), "Unbroken vertical stripes, as on a Trinitron"
    SLOT_MASK = auto(), "Short stripes in staggered columns, as on most televisions"
    SHADOW_MASK = auto(), "Dots in a triangle, as on monitors"

    @property
    def layout(self) -> tuple[float, float, float]:
        """Dark share between rows, and the stagger of columns and rows."""
        return {Phosphors.APERTURE_GRILLE: (0.0, 0.0, 0.0), Phosphors.SLOT_MASK: (1.0 / 3.0, 0.5, 0.0), Phosphors.SHADOW_MASK: (1.0 / 3.0, 0.0, 0.5)}[self]


class ShadowMask(msgspec.Struct, frozen=True, kw_only=True):
    """Red, green and blue phosphors, averaged over each pixel so fine ones leave no moire."""

    use: PanelToggle = False
    strength: Annotated[Input[Unit], msgspec.Meta(description="How strongly the phosphors part the colors")] = 0.7
    phosphors: Input[Phosphors] = Phosphors.APERTURE_GRILLE
    triads: Annotated[Input[int], msgspec.Meta(ge=1, description="Groups of red, green and blue across the width", extra={"usual": (240, 900)})] = 640

    def gain(self, scan: Scan, half: tuple[Expr, Expr]) -> Expr:
        """Light of each channel through the mask, whose mean over the screen is one."""
        layout = menu_switch(self.phosphors, {kind: kind.layout for kind in Phosphors})
        lit, rows = 1.0 - layout["X"], math("DIVIDE", self.triads, scan.frame.extent["X"] / scan.frame.extent["Y"])
        across, down = (scan.x * self.triads, half[0] * self.triads, layout["Z"]), (scan.y * rows, half[1] * rows, layout["Y"])

        def covered(axis: tuple[Expr, Expr, Expr], parity: int, start: Input, span: Input[float]) -> Expr:
            """Length of the repeating strip inside the pixel, from the difference of its running length."""
            center, reach, stagger = axis
            shifted = math("MULTIPLY_ADD", stagger, parity, center)

            def running(sign: float) -> Expr:
                at = math("MULTIPLY_ADD", reach, sign, shifted)
                whole = math("FLOOR", at / 2.0)
                phase = vector_math("SUBTRACT", math("MULTIPLY_ADD", whole, -2.0, at), start)
                return vector_math("MULTIPLY_ADD", whole, span, vector_math("MINIMUM", vector_math("MAXIMUM", phase, 0.0), span))

            return running(1.0) - running(-1.0)

        thirds = tuple(index / 3.0 for index in range(3))
        first, *rest = (covered(across, row, tuple(column + third for third in thirds), 1.0 / 3.0) * covered(down, column, float(row), lit) for row, column in product(range(2), repeat=2))
        area = across[1] * 2.0 * (down[1] * 2.0)
        return vector_math("MULTIPLY_ADD", sum(rest, first) / area / lit * 3.0, self.strength, math("SUBTRACT", 1.0, self.strength))


class Scanlines(msgspec.Struct, frozen=True, kw_only=True):
    """Raster lines the beam draws, averaged over each pixel."""

    use: PanelToggle = True
    strength: Annotated[Input[Unit], msgspec.Meta(description="Darkness between lines", extra={"usual": (0.1, 0.8)})] = 0.4
    interlaced: Annotated[Input[bool], msgspec.Meta(description="Light every other line in turn")] = False

    def light(self, scan: Scan, height: Expr, half: Expr) -> Expr:
        """Light of the lines within each pixel, whose mean is one."""
        field = math("PINGPONG", frame_number(), 1.0)

        def row(sign: float) -> Expr:
            raster = ((math("MULTIPLY_ADD", half, sign, scan.y) - 0.5) / height + 0.5) * scan.lines
            return switch(self.interlaced, raster, (raster + field) * 0.5)

        low, high = row(-1.0), row(1.0)
        dark = ((math("SINE", high * tau) - math("SINE", low * tau)) / ((high - low) * (2.0 * tau)) + 0.5) * self.strength
        return (1.0 - dark) / math("MULTIPLY_ADD", self.strength, -0.5, 1.0)


class ScreenGlow(msgspec.Struct, frozen=True, kw_only=True):
    """Light spreading inside the glass."""

    use: PanelToggle = False
    radius: Annotated[Input[NonNegative], msgspec.Meta(description="Blur radius over greater frame side")] = 0.01


class Tube(msgspec.Struct, frozen=True, kw_only=True):
    """Picture tube the signal is watched on."""

    use: PanelToggle = True
    curvature: Annotated[Input[NonNegative], msgspec.Meta(description="Bulge of the glass", extra={"usual": (0.0, 0.15)})] = 0.03
    roll: Annotated[Input[float], msgspec.Meta(description="Frame heights the picture rolls per second once vertical hold is lost")] = 0.0
    collapse: Annotated[Input[Unit], msgspec.Meta(description="Switching off, down to a line and then a dot")] = 0.0
    scanlines: Scanlines = Scanlines()
    mask: ShadowMask = ShadowMask()
    glow: ScreenGlow = ScreenGlow()

    def shown(self, image: Expr, scan: Scan) -> Expr:
        """Draws the signal on the phosphors and looks at it through the glass, which is dark past its rim."""
        frame, stored = scan.frame, scan.frame.extent * scan.frame.scale
        half = (0.5 / stored["X"], 0.5 / stored["Y"])
        rolled = scan.sampled(image, scan.x, math("MULTIPLY_ADD", self.roll, scan.seconds, scan.y), up=Border.PERIODIC)

        least, falling = math("DIVIDE", 1.0, scan.lines), math("MULTIPLY_ADD", self.collapse, -2.0, 1.0)
        height, width = math("MAXIMUM", falling, least), math("MINIMUM", math("MAXIMUM", falling + 1.0, least), 1.0)
        beam = scan.screened(rolled, vector_math("ADD", (frame.fraction - (0.5, 0.5, 0.0)) / combine_xyz(width, height, 1.0), (0.5, 0.5, 0.0))) / (width * height)

        radius = frame.pixel_size(self.glow.radius)
        near = blurred(beam, radius)
        glowing = switch(self.glow.use, beam, mix(0.89, blurred(near, radius * (4.0, 1.0, 0.0)), near))
        lined = switch(self.scanlines.use, glowing, vector_math("SCALE", glowing, self.scanlines.light(scan, height, half[1])))
        lit = switch(self.mask.use, lined, vector_math("MULTIPLY", lined, self.mask.gain(scan, half)))

        offset = frame.point * (2.0, 2.0, 0.0) - frame.extent
        bulged = vector_math("SCALE", offset, math("DIVIDE", math("SQRT", self.curvature) * 2.0, math("ADD", self.curvature, 1.0)))
        depth = vector_math("LENGTH", vector_math("ADD", bulged, (0.0, 0.0, 1.0))) + 1.0
        scale = where(vector_math("LENGTH", bulged) > 1.0, 4.0, 1.0 / (math("ADD", self.curvature, 1.0) * depth))
        return scan.screened(set_alpha(lit, glowing["Alpha"]), vector_math("MULTIPLY_ADD", offset / frame.extent, scale, (0.5, 0.5, 0.0)))


class AnalogDamage(CompositorRecord, frozen=True, kw_only=True):
    """Analog video from cassette to screen: tape wear, a narrow noisy signal and the picture tube."""

    lines: Annotated[Input[int], msgspec.Meta(ge=1, description="Raster lines over the frame's height, 480 for NTSC and 576 for PAL", extra={"usual": (240, 1080)})] = 480
    tape: Tape = Tape()
    reception: Reception = Reception()
    tube: Tube = Tube()
    pattern: RandomPattern = RandomPattern()
    clock: Clock = Clock()

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Runs the picture through the parts in use, in the order a signal meets them, its coverage moving with it."""
        scan = Scan(frame=inputs.space, pattern=self.pattern, seconds=self.clock.time(), lines=self.lines)
        played = switch(self.tape.use, inputs.color, self.tape.played(inputs.color, scan))
        received = switch(self.reception.use, played, self.reception.received(played, scan))
        return Ok(switch(self.tube.use, received, self.tube.shown(received, scan)))

    requested = PassRequest(precise=True)


# --- [COMPOSITION] ----------------------------------------------------------------------

jpeg_damage: Final = CompositorEffect(
    JPEGDamage, category="Creative", mix=Mix.RESULT, scale=EffectScale.FINE, synonyms=("compression", "jpeg", "artifacts", "blocks", "deep fried", "low quality", "4:2:0")
)
digital_glitch: Final = CompositorEffect(DigitalGlitch, category="Creative", mix=Mix.RESULT, scale=EffectScale.FINE, synonyms=("glitch", "corruption", "rgb split", "buffer", "blocks", "broken"))
analog_damage: Final = CompositorEffect(
    AnalogDamage,
    category="Creative",
    mix=Mix.RESULT,
    scale=EffectScale.FINE,
    main=(AnalogDamage.reception, Reception.luma_resolution),
    synonyms=("crt", "vhs", "tape", "cassette", "analog", "video", "television", "tv", "scanlines", "phosphor", "retro", "ntsc", "pal", "composite", "broadcast", "tube"),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["AnalogDamage", "DigitalGlitch", "JPEGDamage", "Phosphors", "analog_damage", "digital_glitch", "jpeg_damage"]
