"""Ink lines around objects, along creases, and at changes of material or tone."""

from collections.abc import Callable
from enum import auto, Enum
from functools import partial
from math import pi
from typing import Annotated, Final, override

import bpy
from expression import NOTHING, Ok, Option, Some
import msgspec

from rasm.compositing.effects.camera_inputs import FRAME_SCALE
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.records import CompositorRecord, Mix
from rasm.compositing.operations.contours import creases, depth_contours, identity_changes, tone_contours, world_scale
from rasm.compositing.operations.coordinates import PixelGrid
from rasm.compositing.operations.filters import blurred
from rasm.compositing.operations.masks import centered_stroke, stroke_field
from rasm.compositing.operations.optics import camera_info
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import DescribedEnum
from rasm.nodes.controls.ramps import Ramp
from rasm.nodes.expressions.choices import switched
from rasm.nodes.expressions.terms import clamped, Expr, Input, math, mixed, rgba
from rasm.nodes.interfaces.ports import Fixed
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.fields import NonNegative, Unit
from rasm.render.view_layers.passes import CryptomatteKind, DEPTH, PassRequest

from ..operations.filters import antialiased
from ..operations.masks import grayscale
from ..operations.nodes import color_ramp, menu_switch, PanelToggle

# --- [VALUES] ---------------------------------------------------------------------------

SURFACE: Final = frozenset({DEPTH, Descriptor(root=bpy.types.ViewLayer, prop=bpy.types.ViewLayer.bl_rna.properties["use_pass_normal"])})
IDENTITIES: Final = CryptomatteKind.OBJECT | CryptomatteKind.MATERIAL

# --- [TYPES] ----------------------------------------------------------------------------


class IdSource(Enum):
    """Passes that tell objects and materials apart."""

    CRYPTOMATTE = auto()
    INDEX = auto()
    NONE = auto()

    def requested(self, layer: str) -> PassRequest:
        """Requests the passes with the engines writing them, none when lines come from surfaces and tone alone."""
        match self:
            case IdSource.CRYPTOMATTE:
                return PassRequest.matted(layer, IDENTITIES)
            case IdSource.INDEX:
                return PassRequest.indexed(layer, IDENTITIES)
            case IdSource.NONE:
                return PassRequest(layer=layer)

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

    color: Annotated[Input[tuple[float, float, float, float]], bpy.types.NodeSocketColor, msgspec.Meta(description="Line display color")] = (0.0, 0.0, 0.0, 1.0)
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
    width: Annotated[Ramp, msgspec.Meta(description="Share of the width kept, at the near distance over the line's distance")] = Ramp()


class Paper(msgspec.Struct, frozen=True, kw_only=True):
    """Flat color in place of the picture, with its light and dark shapes showing through."""

    use: PanelToggle = False
    color: Annotated[Input[tuple[float, float, float, float]], bpy.types.NodeSocketColor, msgspec.Meta(description="Paper display color")] = (1.0, 1.0, 1.0, 1.0)
    underlay: Annotated[Input[Unit], msgspec.Meta(description="Share of the picture's softened luminance showing through")] = 0.0
    softening: Annotated[Input[NonNegative], msgspec.Meta(description="Blur radius of that luminance over greater frame side")] = 1 / 128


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
        surface = world_scale(nearest, orthographic, inputs.input(FRAME_SCALE))
        kept = color_ramp(self.taper.width, math("MULTIPLY", self.taper.near, nearest, clamp=True))
        tapered = Expr(kind=bpy.types.CompositorNodeSeparateColor, inputs=(("Image", kept),), members={"mode": "HSV"}, socket="Blue")
        level = clamped(blurred(grayscale(source), frame.pixel_size(paper.softening), socket_type=bpy.types.NodeSocketFloat))
        canvas = switched(paper.use, source, mixed(paper.underlay, paper.color, rgba(level, level, level)))

        def reach(line: LineStyle) -> Expr:
            """Line width in pixels at each contour."""
            width = menu_switch(
                line.measure,
                {WidthMeasure.FRAME: frame.pixels(line.frame_width), WidthMeasure.WORLD: frame.pixels(math("MINIMUM", line.world_width * surface, line.limit)), WidthMeasure.PIXELS: line.pixel_width},
            )
            return switched(self.taper.use, width, width * tapered)

        def inked(line: OuterLines | InnerLines, stroke: Expr, below: Expr) -> Expr:
            """Canvas with the line over it."""
            inputs = (("Background", below), ("Foreground", line.color), ("Fac", antialiased(stroke)))
            return switched(line.use, below, Expr(kind=bpy.types.CompositorNodeAlphaOver, inputs=inputs, socket="Image", socket_type=bpy.types.NodeSocketColor))

        def drawn(identities: tuple[Expr, ...]) -> Expr:
            objects, materials = map(identity_changes, identities) if identities else (0.0, 0.0)
            outer_core = math("MAXIMUM", switched(outer.depth_gap.use, 0.0, occluding), switched(outer.objects, 0.0, objects))
            creased = switched(inner.crease_angle.use, 0.0, creases(normals, inner.crease_angle.angle, grid, frame.greater))
            toned = switched(inner.contrast.use, 0.0, tone_contours(source, inner.contrast.step, grid, frame.greater))
            inner_terms = math("MAXIMUM", math("MAXIMUM", creased, switched(inner.materials, 0.0, materials)), toned)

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
    def requested(self) -> Callable[[str], Outcome[PassRequest]]:
        """Requests depth, normals and the identity passes at full precision."""

        def requested(layer: str) -> Outcome[PassRequest]:
            identities = self.source.requested(layer)
            return Ok(msgspec.structs.replace(identities, flags=identities.flags | SURFACE, precise=True))

        return requested


# --- [COMPOSITION] ----------------------------------------------------------------------

outline: Final = CompositorEffect(
    Outline,
    main=(Outline.outer, LineStyle.frame_width),
    mix=Mix.RESULT,
    synonyms=("lines", "ink", "edges", "silhouette", "contour", "toon", "cel", "sketch", "line art", "blueprint", "technical", "cyanotype", "illustration"),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Outline", "outline"]
