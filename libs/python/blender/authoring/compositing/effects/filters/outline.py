"""Ink lines at the contours of depth, identity, surface angle and tone in a rendered picture."""

from enum import auto, Enum
from functools import partial
from math import pi, sqrt
from typing import Annotated, Final, override

import bpy
from expression import NOTHING, Option, Some
import msgspec

from rasm.compositing.color.curves import ramp
from rasm.compositing.color.working_space import DisplayColor, Unmanaged
from rasm.compositing.effects.declaration import CompositorEffect, CompositorRecord, Mix
from rasm.compositing.effects.graphs import GraphInputs
from rasm.compositing.operations.coordinates import PixelGrid, uv_mapped
from rasm.compositing.operations.filters import antialiased, blurred, filtered
from rasm.compositing.operations.masks import centered_stroke, grayscale, stroke_field
from rasm.compositing.operations.optics import camera_info
from rasm.datablocks.rna.enums import DescribedEnum
from rasm.nodes.expressions.conditions import menu_switch, switch
from rasm.nodes.expressions.values import clamp, combine_color, Expr, Input, math, mix, positive, separate_matrix, vector_math
from rasm.nodes.interfaces.sockets import Fixed, PanelToggle
from rasm.nodes.settings.curves import ColorRamp
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.fields import NonNegative, Unit
from rasm.render.view_layers.passes import CryptomatteKind, PassRequest

# --- [VALUES] ---------------------------------------------------------------------------

SURFACE: Final = frozenset({"use_pass_z", "use_pass_normal"})
IDENTITIES: Final = CryptomatteKind.OBJECT | CryptomatteKind.MATERIAL

# --- [TYPES] ----------------------------------------------------------------------------


class IdSource(Enum):
    """Passes that tell objects and materials apart."""

    CRYPTOMATTE = auto()
    INDEX = auto()
    NONE = auto()

    @property
    def requested(self) -> PassRequest:
        """Requests the passes with the engines writing them, none when lines come from surfaces and tone alone."""
        match self:
            case IdSource.CRYPTOMATTE:
                return IDENTITIES.matte_passes
            case IdSource.INDEX:
                return IDENTITIES.index_passes
            case IdSource.NONE:
                return PassRequest()

    def pass_name(self, entity: CryptomatteKind) -> Option[str]:
        """Render pass holding the entity's identities: its first Cryptomatte rank or its index."""
        match self:
            case IdSource.CRYPTOMATTE:
                return Some(f"{entity.pass_name}00")
            case IdSource.INDEX:
                return entity.index.map(lambda held: held[1])
            case IdSource.NONE:
                return NOTHING


class WidthMeasure(DescribedEnum):
    """What the width of a line is measured in."""

    FRAME = auto(), "Share of the greater frame side, the same at every resolution"
    WORLD = auto(), "Length on the surface, narrowing with camera distance"
    PIXELS = auto(), "Pixels of the finished frame"


class ContourSide(DescribedEnum):
    """Side of a contour its line covers."""

    CENTER = auto(), "Half on each side"
    INSIDE = auto(), "On the nearer surface"
    OUTSIDE = auto(), "On the farther surface"


class DepthGap(msgspec.Struct, frozen=True, kw_only=True):
    """Lines where one surface passes in front of another."""

    use: PanelToggle = True
    gap: Annotated[Input[Unit], msgspec.Meta(description="Least distance between the surfaces, over the distance of the farther one")] = 0.05


class CreaseAngle(msgspec.Struct, frozen=True, kw_only=True):
    """Lines where a surface turns."""

    use: PanelToggle = True
    angle: Annotated[Input[float], msgspec.Meta(ge=0.0, le=pi, description="Least turn", extra={"unit": "rad"})] = pi / 4.0


class Contrast(msgspec.Struct, frozen=True, kw_only=True):
    """Lines where the tone or color of the picture changes."""

    use: PanelToggle = False
    step: Annotated[Input[Unit], msgspec.Meta(description="Least perceived change, 1 from black to white")] = 0.1


class LineStyle(msgspec.Struct, frozen=True, kw_only=True):
    """Color and width of a line."""

    color: Annotated[Input[DisplayColor], msgspec.Meta(description="Line display color")] = (0.0, 0.0, 0.0, 1.0)
    measure: Input[WidthMeasure] = WidthMeasure.FRAME
    frame_width: Annotated[Input[NonNegative], msgspec.Meta(description="Line width over greater frame side", extra={"usual": (0.0005, 0.005)})] = 1 / 640
    world_width: Annotated[Input[NonNegative], msgspec.Meta(description="Line width on the surface", extra={"unit": "m"})] = 0.00635
    limit: Annotated[Input[NonNegative], msgspec.Meta(description="Widest a line measured on the surface becomes near the camera, over greater frame side")] = 1 / 240
    pixel_width: Annotated[Input[NonNegative], msgspec.Meta(description="Line width in pixels", extra={"usual": (0.5, 4.0)})] = 1.5


class OuterLines(LineStyle, frozen=True, kw_only=True):
    """Lines around objects and where one surface passes in front of another."""

    use: PanelToggle = True
    objects: Annotated[Input[bool], msgspec.Meta(description="Lines between objects")] = False
    placement: Input[ContourSide] = ContourSide.CENTER
    depth_gap: DepthGap = DepthGap()


class InnerLines(LineStyle, frozen=True, kw_only=True):
    """Lines within objects."""

    use: PanelToggle = True
    materials: Annotated[Input[bool], msgspec.Meta(description="Lines between materials")] = False
    crease_angle: CreaseAngle = CreaseAngle()
    contrast: Contrast = Contrast()


class DepthTaper(msgspec.Struct, frozen=True, kw_only=True):
    """Lines thinning with distance from the camera."""

    use: PanelToggle = False
    near: Annotated[Input[float], msgspec.Meta(ge=1e-6, description="Distance up to which lines keep their width", extra={"unit": "m"})] = 3.048
    width: Annotated[Input[ColorRamp], bpy.types.NodeSocketClosure, Unmanaged, msgspec.Meta(description="Share of the width kept, at the near distance over the line's distance")] = ColorRamp()


class Paper(msgspec.Struct, frozen=True, kw_only=True):
    """Flat color in place of the picture, with its light and dark shapes showing through."""

    use: PanelToggle = False
    color: Annotated[Input[DisplayColor], msgspec.Meta(description="Paper display color")] = (1.0, 1.0, 1.0, 1.0)
    underlay: Annotated[Input[Unit], msgspec.Meta(description="Share of the picture's softened luminance showing through")] = 0.0
    blur: Annotated[Input[NonNegative], msgspec.Meta(description="Blur radius of that luminance over greater frame side")] = 1 / 128


class Outline(CompositorRecord, frozen=True, kw_only=True):
    """Ink lines around objects, along creases and at changes of material or tone, over the picture or over paper."""

    source: Annotated[IdSource, Fixed, msgspec.Meta(description="Passes that tell objects and materials apart")] = IdSource.CRYPTOMATTE
    outer: OuterLines = OuterLines()
    inner: InnerLines = InnerLines(frame_width=1 / 1280)
    taper: DepthTaper = DepthTaper()
    paper: Paper = Paper()

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Finds the contours, then strokes the inner lines and the outer lines over the canvas.

        Returns:
            Associated color, or the fault of an identity pass the source lacks.
        """
        frame, source, outer, inner, paper = inputs.space, inputs.color, self.outer, self.inner, self.paper
        grid, orthographic = PixelGrid.of(source), camera_info("Is Orthographic")
        depth, normals = inputs.layer("Depth", bpy.types.NodeSocketFloat), inputs.layer("Normal", bpy.types.NodeSocketVector)
        occluding, nearest, nearer = depth_contours(depth, outer.depth_gap.gap, orthographic)
        surface = world_scale(nearest, orthographic, inputs.frame.scale)
        kept = ramp(self.taper.width, math("MULTIPLY", self.taper.near, nearest, clamp=True))
        tapered = Expr(kind=bpy.types.CompositorNodeSeparateColor, inputs=(("Image", kept),), members={"mode": "HSV"}, socket="Blue")
        level = clamp(blurred(grayscale(source), frame.pixel_size(paper.blur), socket_type=bpy.types.NodeSocketFloat))
        canvas = switch(paper.use, source, mix(paper.underlay, paper.color, combine_color(level, level, level)))

        def reach(line: LineStyle) -> Expr:
            """Line width in pixels at each contour."""
            width = menu_switch(
                line.measure,
                {WidthMeasure.FRAME: frame.pixels(line.frame_width), WidthMeasure.WORLD: frame.pixels(math("MINIMUM", line.world_width * surface, line.limit)), WidthMeasure.PIXELS: line.pixel_width},
            )
            return switch(self.taper.use, width, width * tapered)

        def inked(line: OuterLines | InnerLines, stroke: Expr, below: Expr) -> Expr:
            """Canvas with the line over it."""
            inputs = (("Background", below), ("Foreground", line.color), ("Fac", antialiased(stroke)))
            return switch(line.use, below, Expr(kind=bpy.types.CompositorNodeAlphaOver, inputs=inputs, socket="Image", socket_type=bpy.types.NodeSocketColor))

        def drawn(identities: tuple[Expr, ...]) -> Expr:
            objects, materials = map(identity_changes, identities) if identities else (0.0, 0.0)
            outer_core = math("MAXIMUM", switch(outer.depth_gap.use, 0.0, occluding), switch(outer.objects, 0.0, objects))
            creased = switch(inner.crease_angle.use, 0.0, creases(normals, inner.crease_angle.angle, grid, frame.greater))
            toned = switch(inner.contrast.use, 0.0, tone_contours(source, inner.contrast.step, grid, frame.greater))
            inner_terms = math("MAXIMUM", math("MAXIMUM", creased, switch(inner.materials, 0.0, materials)), toned)

            near_core, outer_reach = outer_core * nearer, reach(outer)
            (near_distance, near_width), (far_distance, far_width) = stroke_field(near_core, outer_reach), stroke_field(outer_core - near_core, outer_reach)
            claimed = (near_width > 0.0) * math("MULTIPLY_ADD", far_distance - near_distance, 0.5, 0.5, clamp=True)
            placed = menu_switch(
                outer.placement,
                {
                    ContourSide.CENTER: centered_stroke(outer_core, outer_reach),
                    ContourSide.INSIDE: math("SUBTRACT", near_width, near_distance, clamp=True) * claimed,
                    ContourSide.OUTSIDE: math("SUBTRACT", far_width, far_distance, clamp=True) * (1.0 - claimed),
                },
            )
            return inked(outer, placed, inked(inner, centered_stroke(math("SUBTRACT", inner_terms, outer_core, clamp=True), reach(inner)), canvas))

        names = () if self.source is IdSource.NONE else IDENTITIES
        found = (self.source.pass_name(entity).to_result_with(partial(Fault.of, Reason.ABSENT, entity.label, member=self.source.name)) for entity in names)
        return accumulated(found).map(lambda passes: drawn(tuple(inputs.layer(name)["Red"] for name in passes)))

    @property
    @override
    def requested(self) -> PassRequest:
        """Requests depth, normals and the identity passes at full precision."""
        identities = self.source.requested
        return msgspec.structs.replace(identities, passes=identities.passes | SURFACE, precise=True)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SURFACES]


def depth_contours(depth: Expr, gap: Input[float], orthographic: Expr) -> tuple[Expr, Expr, Expr]:
    """Finds where one surface passes in front of another, sloping surfaces canceling in the second difference.

    Args:
        depth: Distance of each pixel's surface.
        gap: Least distance between the surfaces, over the distance of the farther one.
        orthographic: Whether the camera projects without perspective.

    Returns:
        Mask of the contour, the reciprocal distance of the nearest surface beside each pixel, and the mask of the nearer side.
    """
    inverse = math("DIVIDE", 1.0, depth)
    coordinate = switch(orthographic, inverse, depth)
    occluding = math("DIVIDE", filtered(coordinate, "Laplace"), coordinate) * (8.0 / (3.0 * sqrt(2.0))) > gap
    return occluding, dilated(inverse, 1), math("LESS_THAN", filtered(inverse, "Soften"), inverse * math("MULTIPLY_ADD", gap, -0.25, 1.0))


def creases(normals: Expr, angle: Input[float], grid: PixelGrid, greater: Expr) -> Expr:
    """Masks pixels whose surface turns past an angle, none beside a pixel without a surface."""
    change, samples = differences(normals, grid, greater)
    bare = sum((vector_math("LENGTH", sample) < 0.5 for sample in samples[1:]), vector_math("LENGTH", samples[0]) < 0.5)
    return (change > math("SINE", math("MULTIPLY", angle, 0.5)) * 2.0) * (bare < 0.5)


def world_scale(nearest: Expr, orthographic: Expr, share: Input[float]) -> Expr:
    """Share of the greater frame side a unit length on the surface covers at a reciprocal distance."""
    focal = math("MINIMUM", *(abs(separate_matrix(camera_info("Projection Matrix"), index, index)) for index in (1, 2))) * 0.5 / share
    return switch(orthographic, focal * nearest, focal)


# --- [PICTURE]


def identity_changes(identities: Expr) -> Expr:
    """Masks pixels beside one of another object or material."""
    return dilated(identities, 1) > dilated(identities, -1)


def tone_contours(image: Expr, step: Input[float], grid: PixelGrid, greater: Expr) -> Expr:
    """Masks pixels where cube-root lightness changes by a step, 1 being the change from black to white."""
    lightness = Expr(kind=bpy.types.ShaderNodeGamma, inputs=(("Color", positive(image)), ("Gamma", 1.0 / 3.0)), socket="Color", socket_type=bpy.types.NodeSocketColor)
    return differences(lightness, grid, greater)[0] / sqrt(3.0) > step


# --- [NEIGHBORHOODS]


def dilated(mask: Input, steps: int) -> Expr:
    """Grows a mask by whole pixels, or shrinks it by a negative count."""
    return Expr(kind=bpy.types.CompositorNodeDilateErode, inputs=(("Mask", mask), ("Size", steps)), socket="Mask")


def differences(image: Expr, grid: PixelGrid, greater: Expr) -> tuple[Expr, tuple[Expr, Expr, Expr, Expr]]:
    """Measures how far three components change across 1/1920 of the greater frame side, and at least two pixels.

    A crease rounded by a bevel and a soft edge spread over more pixels as a picture grows, so a
    test between neighboring pixels loses them at print size. This one spans the same part of the
    frame above 3840 pixels.

    Returns:
        Length of the change, and the samples to the right, left, above and below.
    """
    span = math("MAXIMUM", math("ROUND", greater / 3840.0), 1.0)

    def sampled(x: float, y: float) -> Expr:
        uv = grid.at(vector_math("SCALE", (x, y, 0.0), span), grid.inverse)
        return uv_mapped(image, uv, interpolation="Nearest", extension=("Extend", "Extend"), socket_type=bpy.types.NodeSocketVector)

    right, left, above, below = sampled(1.0, 0.0), sampled(-1.0, 0.0), sampled(0.0, 1.0), sampled(0.0, -1.0)
    across, along = right - left, above - below
    return math("SQRT", vector_math("DOT_PRODUCT", across, across) + vector_math("DOT_PRODUCT", along, along)), (right, left, above, below)


# --- [COMPOSITION] ----------------------------------------------------------------------

outline: Final = CompositorEffect(
    Outline,
    category="Creative",
    main=(Outline.outer, LineStyle.frame_width),
    mix=Mix.RESULT,
    synonyms=("lines", "ink", "edges", "silhouette", "contour", "toon", "cel", "sketch", "line art", "blueprint", "technical", "cyanotype", "illustration"),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ContourSide", "IdSource", "Outline", "WidthMeasure", "outline"]
