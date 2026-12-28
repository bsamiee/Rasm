"""Display structures: mosaic blocks and Voronoi cells resampling the frame, palette posterization with HSY hue retention under an ordered Bayer threshold and a luminance gradient map, then halftone screens, tone-ranked glyphs, and pixel sort streaks replacing it."""

from collections.abc import Mapping
from functools import partial, reduce
from math import prod, radians
from types import MappingProxyType
from typing import Annotated, Final, override

import bpy
from expression import Ok, Some
import msgspec
import numpy
import PyOpenColorIO

from rasm.compositing.color.transforms import hsy, with_alpha
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.inputs import path_key
from rasm.compositing.effects.installation import CompositorEffect, precise
from rasm.compositing.effects.records import CompositorRecord, EffectScale, Mix
from rasm.compositing.operations.coordinates import dimensions, PixelGrid, shorter, uv_mapped
from rasm.compositing.operations.filters import block_mean, blurred
from rasm.compositing.operations.motion import CLOCK, Clock, clocked, origin, SEED
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.nodes.controls.ramps import Ramp
from rasm.nodes.expressions.choices import switched, where
from rasm.nodes.expressions.terms import clamped, Expr, math, mixed, rgba, rotated, Scalar, vector, xyz
from rasm.nodes.expressions.textures import MapRange, Noise, Voronoi, WhiteNoise
from rasm.nodes.graphs.groups import grouped
from rasm.nodes.interfaces.declarations import Interface, InterfacePanel
from rasm.nodes.interfaces.menus import MenuItem
from rasm.nodes.interfaces.ports import Socket
from rasm.nodes.interfaces.stock import StockInput
from rasm.rasters.sampling.noise import stream
from rasm.records.faults import combined, Outcome
from rasm.records.fields import Identifier

# --- [VALUES] ---------------------------------------------------------------------------

REDRAW: Final = InterfacePanel.of(CLOCK.key, Clock(speed=0.0))
BLOCK: Final = Socket(key="size", kind=bpy.types.NodeSocketFloat, description="Block side over greater frame side", min_value=1e-6, default_value=0.005)
MOSAIC: Final = InterfacePanel.of("mosaic", Interface(inputs=(BLOCK,)), description="Replaces frame with square blocks")
SPACING: Final = Socket(key="size", kind=bpy.types.NodeSocketFloat, description="Mean cell site spacing over greater frame side", min_value=1e-6, default_value=0.0225)
SITE_JITTER: Final = Socket(key="jitter", kind=StockInput(node=Voronoi.kind, input="Randomness"))
EXPONENT: Final = Socket(key="exponent", kind=StockInput(node=Voronoi.kind, input="Exponent"))
CELLS: Final = InterfacePanel.of("cells", Interface(inputs=(SPACING, SITE_JITTER, EXPONENT)), description="Fills each Voronoi cell with image color at its site")
SAMPLING: Final = Socket(key="structure", kind=bpy.types.NodeSocketMenu, description="Sampling blocks or cells", default_value=MOSAIC.title, items=(MOSAIC.item, CELLS.item))
PITCH: Final = Socket(key="pitch", kind=bpy.types.NodeSocketFloat, description="Screen lattice spacing over greater frame side", min_value=1e-6, default_value=1 / 16)
ANGLE: Final = Socket(key="angle", kind=bpy.types.NodeSocketFloatAngle, description="Screen turn about frame center", default_value=numpy.pi / 4)
DOT_JITTER: Final = Socket(key="jitter", kind=StockInput(node=Voronoi.kind, input="Randomness"), default_value=0.0)
PAPER: Final = Socket(key="paper", kind=bpy.types.NodeSocketColor, description="Paper stock display color under every screen", default_value=(1.0, 1.0, 1.0, 1.0))
INK_LIFT: Final = Socket(key="ink_lift", kind=bpy.types.NodeSocketFloatFactor, description="Share of paper color full ink coverage keeps above black", default_value=0.0)
DOT_COLOR: Final = Socket(key="color", kind=bpy.types.NodeSocketColor, description="Ink display color at full coverage without lift", default_value=(0.0, 0.0, 0.0, 1.0))
DOT_GAIN: Final = Socket(key="dot_gain", kind=bpy.types.NodeSocketFloat, description="Change in effective ink coverage at half tone", min_value=-0.25, max_value=0.25)
MONO: Final = InterfacePanel.of("mono", Interface(inputs=(DOT_COLOR, DOT_GAIN)), description="Screens luma in one ink on paper")
OFFSET: Final = Socket(key="offset", kind=bpy.types.NodeSocketVector2D, description="Lattice shift in cells")
SCALE: Final = Socket(key="scale", kind=bpy.types.NodeSocketFloat, description="Multiple of halftone pitch", min_value=1e-6, default_value=1.0)
TURN: Final = Socket(key="turn", kind=bpy.types.NodeSocketFloatAngle, description="Ink screen rotation relative to the base angle")
BLACK_GENERATION: Final = Socket(key="black_generation", kind=bpy.types.NodeSocketFloatFactor, description="Share of neutral tone carried by black ink", default_value=1.0)
SEPARATIONS: Final = tuple(
    InterfacePanel.of(
        name,
        Interface(inputs=(DOT_COLOR, OFFSET, TURN, SCALE, DOT_GAIN)).defaulted({DOT_COLOR.key: (*color, 1.0), OFFSET.key: offset, TURN.key: radians(turn)}),
        description=f"{bpy.path.display_name(name)} ink and screen",
    )
    for name, color, offset, turn in (
        ("cyan", (0.0, 1.0, 1.0), (0.772, 0.208), -30.0),
        ("magenta", (1.0, 0.0, 1.0), (0.208, 0.772), 30.0),
        ("yellow", (1.0, 1.0, 0.0), (0.0, 0.8), -45.0),
        ("black", (0.0, 0.0, 0.0), (0.5656, 0.5656), 0.0),
    )
)
TOTAL_INK: Final = Socket(
    key="total_ink", kind=bpy.types.NodeSocketFloat, description="Combined ink coverage limit, 1.0 for one solid", min_value=0.0, max_value=len(SEPARATIONS), default_value=float(len(SEPARATIONS))
)
PLATE: Final = Socket(
    key="plate",
    kind=bpy.types.NodeSocketMenu,
    description="Overprint on paper or an individual screen as black ink on white",
    items=(MenuItem(name="Proof"), *(MenuItem(name=f"{ink.title} Plate") for ink in SEPARATIONS)),
)
PROCESS: Final = InterfacePanel.of("process", Interface(inputs=(BLACK_GENERATION, TOTAL_INK, PLATE), panels=SEPARATIONS), description="Prepares and proofs cyan, magenta, yellow, and black screens")
SCREENS: Final = Socket(key="screens", kind=bpy.types.NodeSocketMenu, description="One luma screen or four process screens", default_value=MONO.title, items=(MONO.item, PROCESS.item))
HALFTONE: Final = InterfacePanel.of(
    "halftone", Interface(inputs=(PITCH, ANGLE, DOT_JITTER, PAPER, INK_LIFT, SCREENS), panels=(MONO, PROCESS)), description="Prints tone as dots with edges antialiased over one pixel"
)
ROWS: Final = Socket(key="rows", kind=bpy.types.NodeSocketInt, description="Glyph cells across short side", min_value=1, default_value=24)
TONE_JITTER: Final = Socket(key="jitter", kind=bpy.types.NodeSocketFloatFactor, description="Random shift of each cell tone")
GLYPH_PAPER: Final = Socket(key="paper", kind=bpy.types.NodeSocketColor, description="Display color behind glyphs", default_value=(0.0, 0.0, 0.0, 1.0))
GLYPH_COLOR: Final = Socket(key="color", kind=bpy.types.NodeSocketColor, description="Glyph display color", default_value=(1.0, 1.0, 1.0, 1.0))
TWO_TONE: Final = InterfacePanel.of("two_tone", Interface(inputs=(GLYPH_COLOR,)), description="Draws every glyph in one color")
SATURATION: Final = Socket(key="saturation", kind=bpy.types.NodeSocketFloatFactor, description="Chroma of drawn colors", default_value=1.0)
RANDOM_COLOR: Final = InterfacePanel.of("random_color", Interface(inputs=(SATURATION,)), description="Draws each glyph in a random hue per cell")
SOURCE_COLOR: Final = MenuItem(name="Source Color", description="Draws each glyph in its cell's color")
COLORING: Final = Socket(key="coloring", kind=bpy.types.NodeSocketMenu, description="Glyph color source", default_value=SOURCE_COLOR.name, items=(SOURCE_COLOR, TWO_TONE.item, RANDOM_COLOR.item))
GLYPHS: Final = InterfacePanel.of(
    "glyphs", Interface(inputs=(ROWS, TONE_JITTER, GLYPH_PAPER, COLORING), panels=(TWO_TONE, RANDOM_COLOR)), description="Replaces text-grid cells with glyphs selected by their tone"
)
RIGHT: Final = MenuItem(name="Right")
HEADINGS: Final = MappingProxyType({MenuItem(name="Left"): (-1.0, 0.0, 0.0), RIGHT: (1.0, 0.0, 0.0), MenuItem(name="Up"): (0.0, 1.0, 0.0), MenuItem(name="Down"): (0.0, -1.0, 0.0)})
DIRECTION: Final = Socket(key="direction", kind=bpy.types.NodeSocketMenu, description="Streak direction", default_value=RIGHT.name, items=tuple(HEADINGS))
LOW: Final = Socket(key="low", kind=bpy.types.NodeSocketFloatFactor, description="Lower luma boundary, wrapping when above High")
HIGH: Final = Socket(key="high", kind=bpy.types.NodeSocketFloatFactor, description="Upper luma boundary", default_value=0.3)
LENGTH: Final = Socket(key="length", kind=bpy.types.NodeSocketFloatFactor, description="Longest streak as a frame share", default_value=0.3)
SOFTNESS: Final = Socket(key="softness", kind=bpy.types.NodeSocketFloat, description="Luma blur along axis before band key over greater frame side", min_value=0.0, default_value=0.01)
FALLOFF: Final = Socket(key="falloff", kind=bpy.types.NodeSocketFloat, description="Key blur along axis over greater frame side", min_value=0.0, default_value=0.04)
SCATTER: Final = Socket(key="scatter", kind=bpy.types.NodeSocketFloatFactor, description="Run start noise", default_value=0.2)
CLUMP: Final = Socket(key="clump", kind=StockInput(node=Noise.kind, input="Roughness"))
CHUNK: Final = Socket(key="chunk", kind=bpy.types.NodeSocketFloat, description="Streak map block size over greater frame side", min_value=0.0, default_value=0.0005)
EDGE_FADE: Final = Socket(key="edge_fade", kind=bpy.types.NodeSocketFloatFactor, description="Streak fade toward frame ends along axis")
PIXEL_SORT: Final = InterfacePanel.of(
    "pixel_sort", Interface(inputs=(DIRECTION, LOW, HIGH, LENGTH, SOFTNESS, FALLOFF, SCATTER, CLUMP, CHUNK, EDGE_FADE)), description="Streaks pixels in a wrapped luma band along one direction"
)
REPLACING: Final = Socket(key="structure", kind=bpy.types.NodeSocketMenu, description="Cells or runs over frame", default_value=HALFTONE.title, items=(HALFTONE.item, GLYPHS.item, PIXEL_SORT.item))
RGB: Final = MenuItem(name="RGB")
LUMINANCE: Final = MenuItem(name="Luminance")
LEVELS: Final = Socket(key="levels", kind=bpy.types.NodeSocketInt, description="Values each channel rounds to, evenly spaced from 0 to 1", min_value=2, default_value=9)
CHANNELS: Final = Socket(key="channels", kind=bpy.types.NodeSocketMenu, description="Each RGB channel or luminance as gray", default_value=RGB.name, items=(RGB, LUMINANCE))
RETAIN_HUE: Final = Socket(key="retain_hue", kind=bpy.types.NodeSocketFloatFactor, description="Blend toward input hue at rounded HSY saturation and luminance")
STRENGTH: Final = Socket(key="value", name="Dither", kind=bpy.types.NodeSocketFloatFactor, default_value=1.0)
DITHER: Final = InterfacePanel.of("dither", Interface(inputs=(STRENGTH,)), description="Ordered 8-by-8 Bayer offset of rounding threshold in levels", toggle=Some(False))
SIDE: Final = Socket(key="value", name="Dither Cell", kind=bpy.types.NodeSocketFloat, min_value=0.0)
DITHER_CELL: Final = InterfacePanel.of("dither_cell", Interface(inputs=(SIDE,)), description="Square Bayer cell size, one pixel when off or smaller", toggle=Some(False))
POSTERIZE: Final = InterfacePanel.of(
    "posterize",
    Interface(inputs=(LEVELS, CHANNELS, RETAIN_HUE), panels=(DITHER, DITHER_CELL)),
    description="Rounds display values to evenly spaced levels with hue retention and Bayer dithering",
    toggle=Some(True),
)
GRADIENT: Final = InterfacePanel(key="gradient", name="Gradient Map", description="Luminance mapped through a color ramp", toggle=Some(False))

# --- [TYPES] ----------------------------------------------------------------------------


class Pixelation(CompositorRecord, frozen=True, kw_only=True):
    """Resamples display values into blocks or cells before palette reduction, cell borders shaped by a Voronoi distance."""

    distance: Annotated[
        str, Descriptor(root=bpy.types.ShaderNodeTexVoronoi, prop=bpy.types.ShaderNodeTexVoronoi.bl_rna.properties["distance"]), msgspec.Meta(description="Voronoi distance shaping cell borders")
    ] = Voronoi().distance

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Builds mosaic block means and Voronoi cells filled at their sites, each replacing the whole frame."""
        frame = shell.space
        offset, middle, side = vector("FLOOR", drawn(type(self), shell, CELLS)), vector("SCALE", frame.extent, 0.5), shell.input(CELLS, SPACING)
        cell = Voronoi(voronoi_dimensions="2D", distance=self.distance, scale=1.0, randomness=shell.input(CELLS, SITE_JITTER), exponent=shell.input(CELLS, EXPONENT))
        site = cell.node((frame.point - middle) / side + offset, socket="Position")
        cells = uv_mapped(shell.color, frame.sampled(vector("MULTIPLY_ADD", site - offset, side, middle) / frame.extent), extension=("Extend", "Extend"))
        return Ok(shell.menu(SAMPLING, cases={MOSAIC.item: block_mean(frame, shell.color, shell.input(MOSAIC, BLOCK)), CELLS.item: cells}))

    requested = staticmethod(precise)


class Palette(CompositorRecord, frozen=True, kw_only=True):
    """Rounds display colors to evenly spaced levels, then maps luminance through a color ramp."""

    gradient: Annotated[Ramp, msgspec.Meta(description="Scene colors along luminance 0 to 1 of the gradient map")] = Ramp()

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Quantizes straight display color under an 8-by-8 Bayer threshold, three interleaved bit planes of the cell index, and maps luminance through the color ramp.

        Args:
            shell: Entry inputs and gradient ramp.

        Returns:
            Straight color, or the HSY group faults.
        """
        source = shell.color
        spans = (1.0, 2.0, 4.0)
        ranks = 4 ** len(spans)

        chosen = shell.menu(POSTERIZE, CHANNELS, cases={RGB: source, LUMINANCE: toned(source)})
        cell = switched(shell.input(POSTERIZE, DITHER_CELL), (1.0, 1.0, 0.0), vector("MAXIMUM", (1.0, 1.0, 0.0), shell.space.pixel_size(shell.input(POSTERIZE, DITHER_CELL, SIDE))))
        indices = vector("FLOOR", vector("DIVIDE", PixelGrid.of(source).point, cell))
        x_bits, y_bits = (vector("SNAP", indices[axis], spans) for axis in ("X", "Y"))
        periods = tuple(2.0 * span for span in spans)
        rank = vector("MULTIPLY_ADD", vector("MODULO", x_bits + y_bits, periods), (2.0,) * 3, vector("MODULO", y_bits, periods))
        weights = tuple(4.0 ** (len(spans) - 1 - bit) / (span * ranks) for bit, span in enumerate(spans))
        offset = switched(shell.input(POSTERIZE, DITHER), 0.0, (vector("DOT_PRODUCT", rank, weights) + (0.5 / ranks - 0.5)) * shell.input(POSTERIZE, DITHER, STRENGTH))
        steps = shell.input(POSTERIZE, LEVELS) - 1.0
        rounded = Expr(
            kind=bpy.types.ShaderNodeMapRange,
            inputs=(("Vector", vector("FLOOR", vector("MULTIPLY_ADD", chosen, steps, offset) + (0.5,) * 3)), ("From_Max_FLOAT3", steps)),
            members={"data_type": "FLOAT_VECTOR"},
            socket="Vector",
            socket_type=bpy.types.NodeSocketVector,
        )

        def finished(kept: Expr) -> Expr:
            retention = shell.input(POSTERIZE, RETAIN_HUE) * chosen.at(RGB.name)
            posterized = switched(shell.input(POSTERIZE), source, mixed(retention, rounded, kept))
            ramp = Expr(kind=bpy.types.ShaderNodeValToRGB, inputs=(("Fac", toned(posterized)),), content=Some(self.gradient), socket="Color", socket_type=bpy.types.NodeSocketColor).keyed(
                "gradient_value"
            )
            return switched(shell.input(GRADIENT), posterized, ramp)

        forward = PyOpenColorIO.TRANSFORM_DIR_FORWARD
        return (
            combined(hsy(shell.config, forward, source), hsy(shell.config, forward, rounded))
            .bind(lambda source_hsy, rounded_hsy: hsy(shell.config, PyOpenColorIO.TRANSFORM_DIR_INVERSE, rgba(source_hsy["Red"], rounded_hsy["Green"], rounded_hsy["Blue"])))
            .map(finished)
        )


class Pattern(CompositorRecord, frozen=True, kw_only=True):
    """Replaces display values with dots, glyphs, or streaks after palette reduction, glyphs drawn from characters ordered from least to most coverage."""

    glyphs: Annotated[str, msgspec.Meta(min_length=1, description="Characters ordered from least to most coverage")] = " .:-=+*#%@"

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Builds halftone screens, tone-ranked glyph strip lookups, and pixel sort streaks, each with its own coverage, kept as the structure weight."""
        source, frame = shell.color, shell.space
        centered = frame.point - vector("SCALE", frame.extent, 0.5)
        resolution = shorter(frame.scale)

        def screened(tone: Expr, instance: int, gain: Scalar, *, offset: Scalar | tuple[float, ...] = (0.0, 0.0, 0.0), multiple: Scalar = 1.0, turn: Scalar = 0.0) -> Expr:
            return halftone_screen(
                coordinate=centered,
                offset=vector("ADD", vector("FLOOR", drawn(type(self), shell, HALFTONE, instance)), offset),
                angle=math("ADD", shell.input(HALFTONE, ANGLE), turn),
                pitch=math("MULTIPLY", shell.input(HALFTONE, PITCH), multiple),
                resolution=resolution,
                jitter=shell.input(HALFTONE, DOT_JITTER),
                tone=math("MULTIPLY_ADD", 4.0 * tone * (1.0 - tone), gain, tone, clamp=True),
            )

        paper, lift = shell.input(HALFTONE, PAPER), shell.input(HALFTONE, INK_LIFT)
        mono = screened(1.0 - clamped(toned(source)), 0, shell.input(HALFTONE, MONO, DOT_GAIN))
        process = partial(shell.input, HALFTONE, PROCESS)
        plates = process_plates(source, process(BLACK_GENERATION), process(TOTAL_INK))
        coverage = {
            ink.key: screened(plates.at(ink.key), instance, process(ink, DOT_GAIN), offset=process(ink, OFFSET), multiple=process(ink, SCALE), turn=process(ink, TURN)).keyed(f"{ink.key}_screen")
            for instance, ink in enumerate(SEPARATIONS)
        }
        proof = reduce(lambda stock, ink: mixed(coverage[ink.key], stock, process(ink, DOT_COLOR), blend="MULTIPLY"), SEPARATIONS, paper)
        composite = with_alpha(mixed(lift, proof, paper), 1.0 - prod(1.0 - plate for plate in coverage.values()))
        prints = (composite, *(with_alpha(1.0 - plate, plate) for plate in coverage.values()))
        halftone = shell.menu(
            HALFTONE,
            SCREENS,
            cases={
                MONO.item: with_alpha(mixed(mono, paper, mixed(lift, shell.input(HALFTONE, MONO, DOT_COLOR), paper)), mono),
                PROCESS.item: shell.menu(HALFTONE, PROCESS, PLATE, cases=dict(zip(PLATE.items, prints, strict=True))),
            },
        )
        glyphs = self.glyphs
        levels = len(glyphs)
        height = shorter(frame.extent) / shell.input(GLYPHS, ROWS)
        strip = Expr(kind=bpy.types.CompositorNodeStringToImage, inputs=(("String", "\n".join(glyphs)), ("Size", height * frame.greater), ("Wrap", False)), socket="Image")
        sides = dimensions(strip)
        cell = xyz(height * (sides["X"] / sides["Y"] * levels), height, 1.0)
        indices, within = vector("FLOOR", frame.point / cell), vector("FRACTION", frame.point / cell)
        center = uv_mapped(source, frame.sampled(vector("ADD", indices, (0.5, 0.5, 0.0)) * cell / frame.extent), extension=("Extend", "Extend"))
        draw = WhiteNoise().node(indices + drawn(type(self), shell, GLYPHS))
        tone = math("MULTIPLY_ADD", draw - 0.5, shell.input(GLYPHS, TONE_JITTER), toned(center), clamp=True)
        rank = (levels - 1) - math("MINIMUM", math("FLOOR", tone * levels), levels - 1)
        mask = uv_mapped(strip, xyz(within["X"], (rank + within["Y"]) / levels, 1.0), extension=("Extend", "Extend"))["Red"]
        random = Expr(
            kind=bpy.types.CompositorNodeCombineColor,
            inputs=(("Red", draw.at("Color", bpy.types.NodeSocketColor)["Red"]), ("Green", shell.input(GLYPHS, RANDOM_COLOR, SATURATION)), ("Blue", 1.0), ("Alpha", 1.0)),
            members={"mode": "HSV"},
            socket="Image",
            socket_type=bpy.types.NodeSocketColor,
        )
        color = shell.menu(GLYPHS, COLORING, cases={SOURCE_COLOR: center, TWO_TONE.item: shell.input(GLYPHS, TWO_TONE, GLYPH_COLOR), RANDOM_COLOR.item: random})

        def sorted_along(heading: Expr) -> Expr:
            axis = abs(heading)

            def along(image: Scalar, reach: Socket) -> Expr:
                return blurred(image, frame.pixel_size(vector("SCALE", axis, shell.input(PIXEL_SORT, reach))))

            soft = along(toned(source), SOFTNESS)
            low, high = shell.input(PIXEL_SORT, LOW), shell.input(PIXEL_SORT, HIGH)
            above, below = 1.0 - (soft < low), 1.0 - (soft > high)
            band = mixed(low > high, above * below, math("MAXIMUM", above, below))
            grain = WhiteNoise(noise_dimensions="2D").node(frame.point + drawn(type(self), shell, PIXEL_SORT, 0))
            streak = Noise(noise_dimensions="1D", roughness=shell.input(PIXEL_SORT, CLUMP)).node(
                (0.0, 0.0, 0.0), vector("DOT_PRODUCT", frame.fraction, (1.0, 1.0, 0.0) - axis) + math("MULTIPLY_ADD", toned(source), 2.0, -1.0) + drawn(type(self), shell, PIXEL_SORT, 1)["X"]
            )
            position = vector("DOT_PRODUCT", frame.fraction, axis)
            fade = MapRange(from_min=shell.input(PIXEL_SORT, EDGE_FADE), from_max=0.0, to_min=1.0, to_max=0.0).node(math("MINIMUM", position, 1.0 - position))
            weight = math("MULTIPLY", block_mean(frame, math("MULTIPLY", along(band, FALLOFF), 1.0 - grain * shell.input(PIXEL_SORT, SCATTER)) * streak, shell.input(PIXEL_SORT, CHUNK)), fade)
            displaced = Expr(
                kind=bpy.types.CompositorNodeDisplace,
                inputs=(
                    ("Image", source),
                    ("Displacement", frame.pixel_size(vector("SCALE", vector("SCALE", heading, shell.input(PIXEL_SORT, LENGTH)), weight))),
                    ("Extension X", "Extend"),
                    ("Extension Y", "Extend"),
                ),
                socket="Image",
                socket_type=bpy.types.NodeSocketColor,
            )
            return with_alpha(mixed(weight, source, displaced), weight)

        structured = shell.menu(
            REPLACING,
            cases={
                HALFTONE.item: halftone,
                GLYPHS.item: with_alpha(mixed(mask, shell.input(GLYPHS, GLYPH_PAPER), color), mask),
                PIXEL_SORT.item: sorted_along(shell.menu(PIXEL_SORT, DIRECTION, cases=HEADINGS)),
            },
        )
        return Ok(structured.keeping(structured["Alpha"].keyed("structure_weight")))

    requested = staticmethod(precise)


# --- [OPERATIONS] -----------------------------------------------------------------------


def toned(image: Scalar) -> Expr:
    """Display luma of an image through the RGB to BW node."""
    return Expr(kind=bpy.types.CompositorNodeRGBToBW, inputs=(("Image", image),), socket="Val")


@grouped(kind=bpy.types.CompositorNodeTree)
def process_plates(image: Annotated[Expr, bpy.types.NodeSocketColor], black_generation: Expr, total_ink: Expr) -> Mapping[Identifier, Expr]:
    """Separates display color into four independent ink coverages, retaining black under the ink limit."""
    red, green, blue = (clamped(image[channel]) for channel in ("Red", "Green", "Blue"))
    peak = math("MAXIMUM", math("MAXIMUM", red, green), blue)
    key = math("MINIMUM", (1.0 - peak) * black_generation, total_ink)
    cyan, magenta, yellow = (math("DIVIDE", 1.0 - ink - key, 1.0 - key, clamp=True) for ink in (red, green, blue))
    scale = math("DIVIDE", total_ink - key, cyan + magenta + yellow, clamp=True)
    return dict(zip((separation.key for separation in SEPARATIONS), (scale * cyan, scale * magenta, scale * yellow, key), strict=True))


@grouped(kind=bpy.types.CompositorNodeTree)
def halftone_screen(
    coordinate: Annotated[Expr, bpy.types.NodeSocketVector], offset: Annotated[Expr, bpy.types.NodeSocketVector], angle: Expr, pitch: Expr, resolution: Expr, jitter: Expr, tone: Expr
) -> Mapping[Identifier, Expr]:
    """Unit-square dot coverage of a rotated dot lattice, antialiased over pixel derivative width.

    Args:
        coordinate: Displayed point about frame center.
        offset: Lattice shift in cells.
        angle: Screen turn.
        pitch: Lattice spacing.
        resolution: Sampling density of the coarser pixel axis in frame units.
        jitter: Dot displacement within its cell.
        tone: Share each cell covers.

    Returns:
        Coverage output.
    """
    lattice = rotated(coordinate, angle, inverted=True) / pitch + offset
    sites = Voronoi(voronoi_dimensions="2D", scale=1.0, randomness=jitter).node(lattice, socket="Distance")
    disc = sites * sites * numpy.pi
    radius = math("MAXIMUM", sites, 0.5)
    segment = math("MULTIPLY_ADD", radius * radius, math("ARCCOSINE", 0.5 / radius), math("SQRT", radius * radius - 0.25) * -0.5)
    area = where(sites < float(numpy.sqrt(0.5)), disc - segment * 4.0, 1.0)
    grid = PixelGrid.of(area)

    def slope(step: tuple[float, float, float]) -> Expr:
        return abs(math("SUBTRACT", uv_mapped(area, grid.at(step, grid.inverse), interpolation="Nearest", extension=("Extend", "Extend")), area))

    width = slope((1.0, 0.0, 0.0)) + slope((0.0, 1.0, 0.0))
    inside = where(width > 0.0, clamped(0.5 + (tone - area) / width), area < tone)
    dots = (tone > 0.0) * where(tone < 1.0, inside, 1.0)
    return {"coverage": mixed(clamped(pitch * resolution - 1.0), tone, dots)}


def drawn(kind: type[CompositorRecord], shell: GraphInputs, structure: InterfacePanel, instance: int = 0) -> Expr:
    """Decorrelation origin of one structure's draws, redrawn per whole clock unit."""
    return origin(shell.input(SEED), stream(kind, structure.key), math("FLOOR", clocked(shell.input, REDRAW)), instance)


# --- [COMPOSITION] ----------------------------------------------------------------------

pixelation: Final = CompositorEffect(
    Pixelation,
    interface=Interface(inputs=(SAMPLING, SEED), panels=(MOSAIC, CELLS, REDRAW)),
    mix=Mix.RESULT,
    scale=EffectScale.FINE,
    synonyms=("pixelate", "pixelation", "mosaic", "blocks", "8-bit", "retro", "censor", "crystallize", "voronoi", "cells", "stained glass"),
    main=path_key(MOSAIC, BLOCK),
    usual=(0.002, 0.03),
)
palette: Final = CompositorEffect(
    Palette,
    interface=Interface(panels=(POSTERIZE, GRADIENT)),
    mix=Mix.STRAIGHT,
    scale=EffectScale.FINE,
    synonyms=("posterize", "posterization", "quantize", "levels", "palette", "bayer", "ordered dither", "color reduction", "gradient map", "duotone", "color ramp"),
    main=path_key(POSTERIZE, LEVELS),
    usual=(3.0, 15.0),
)
pattern: Final = CompositorEffect(
    Pattern,
    interface=Interface(inputs=(REPLACING, SEED), panels=(HALFTONE, GLYPHS, PIXEL_SORT, REDRAW)),
    mix=Mix.STRAIGHT,
    scale=EffectScale.FINE,
    synonyms=("halftone", "dots", "screen", "newsprint", "comic", "cmyk", "print", "ascii", "glyphs", "text art", "pixel sort", "sorting", "glitch", "streaks"),
    main=path_key(HALFTONE, PITCH),
    usual=(0.005, 0.08),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["palette", "pattern", "pixelation"]
