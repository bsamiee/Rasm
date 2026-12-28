"""Parts of a picture: masks, track mattes, and the edges and strokes they are drawn with."""

from enum import auto
import functools
from math import pi, radians, tau
from typing import Annotated, Final

import bpy
from expression import Some
import msgspec
import PyOpenColorIO

from rasm.compositing.color.transforms import converted_color, hsy, logarithmic, straight
from rasm.compositing.operations.coordinates import dimensions, FrameSpace, uv_mapped
from rasm.compositing.operations.shapes import box, coverage, ellipse, Region
from rasm.datablocks.rna.enums import DescribedEnum
from rasm.nodes.expressions.conditions import menu_switch, switch
from rasm.nodes.expressions.values import clamp, combine_xyz, Expr, Input, math, vector_math
from rasm.nodes.groups.definitions import group_input, node_group, NodeGroup
from rasm.nodes.interfaces.panels import Interface
from rasm.nodes.interfaces.sockets import PanelToggle, Socket
from rasm.rasters.arithmetic import smoothstep
from rasm.records.faults import Outcome
from rasm.records.fields import NonNegative, Unit
from rasm.render.compositor_effects import COLOR_INPUT

# --- [VALUES] ---------------------------------------------------------------------------

LUMINANCE: Final = Socket(key="luminance", kind=bpy.types.NodeSocketFloat)

# --- [TYPES] ----------------------------------------------------------------------------


class MaskSource(DescribedEnum):
    """Where a mask comes from."""

    ALPHA = auto(), "The picture's own alpha"
    SHAPE = auto(), "A box or an ellipse"
    QUALIFIER = auto(), "Pixels of a range of hue, saturation and luminance"
    TRANSITION = auto(), "A wipe across the frame"


class MaskOutline(DescribedEnum):
    """Outline of a drawn mask or vignette."""

    BOX = auto(), "Rectangle"
    ELLIPSE = auto(), "Ellipse within the width and height"


class MatteChannel(DescribedEnum):
    """What a track matte reads of the layer beneath."""

    ALPHA = auto(), "How much the layer beneath covers"
    LUMINANCE = auto(), "How bright the layer beneath is"


class MaskShape(msgspec.Struct, frozen=True, kw_only=True):
    """Box or ellipse with a soft edge."""

    outline: Annotated[Input[MaskOutline], msgspec.Meta(description="Box or ellipse")] = MaskOutline.ELLIPSE
    center: Annotated[Input[tuple[float, float]], msgspec.Meta(description="Center in frame fractions")] = (0.5, 0.5)
    size: Annotated[Input[tuple[NonNegative, NonNegative]], msgspec.Meta(description="Half width and half height over greater frame side")] = (0.1, 0.05)
    rotation: Annotated[Input[float], msgspec.Meta(description="Turn about the center", extra={"unit": "rad"})] = 0.0
    roundness: Annotated[Input[Unit], msgspec.Meta(description="Corner radius of a box over its shorter half side")] = 0.0
    feather: Annotated[Input[NonNegative], msgspec.Meta(description="Width of the fade across the outline over greater frame side", extra={"usual": (0.0, 0.5)})] = 0.0

    def region(self, frame: FrameSpace, /) -> Region:
        """Area over the frame, inside a graph."""
        local, sides = frame.about(self.center, self.rotation), vector_math("SCALE", self.size, 2.0)
        areas = {MaskOutline.BOX: box(local, sides["X"], sides["Y"], self.roundness), MaskOutline.ELLIPSE: ellipse(local, sides["X"], sides["Y"])}
        return Region.of(menu_switch(self.outline, {outline: area.packed for outline, area in areas.items()}))

    def coverage(self, frame: FrameSpace, /) -> Expr:
        """Coverage from 1 inside to 0 outside, one half on the outline, inside a graph. A shape narrower than its fade is weaker, as under a blur."""
        area = self.region(frame)
        return smoothstep(coverage(area.distance, Some(area.width), self.feather, 1.0 / frame.greater)) * (area.width > 0.0)


class HueRange(msgspec.Struct, frozen=True, kw_only=True):
    """Hues that count as selected."""

    use: PanelToggle = True
    center: Annotated[Input[float], msgspec.Meta(description="Hue in the middle, magenta at zero and red at a sixth of a turn", extra={"unit": "rad"})] = tau / 6.0
    width: Annotated[Input[float], msgspec.Meta(ge=0.0, le=tau, description="Span of hues fully selected", extra={"unit": "rad"})] = radians(30.0)
    softness: Annotated[Input[float], msgspec.Meta(ge=0.0, le=pi, description="Width of the fade beyond each end", extra={"unit": "rad"})] = radians(10.0)


class Range(msgspec.Struct, frozen=True, kw_only=True):
    """Values that count as selected."""

    use: PanelToggle = False
    low: Annotated[Input[float], msgspec.Meta(description="Lowest value fully selected")] = 0.0
    high: Annotated[Input[float], msgspec.Meta(description="Highest value fully selected")] = 1.0
    softness: Annotated[Input[NonNegative], msgspec.Meta(description="Width of the fade beyond each end")] = 0.1


class Qualifier(msgspec.Struct, frozen=True, kw_only=True):
    """Pixels selected by their color, every range in use having to match."""

    hue: HueRange = HueRange()
    saturation: Annotated[Range, msgspec.Meta(description="Range of saturation")] = Range(low=0.2)
    luminance: Annotated[Range, msgspec.Meta(description="Range of luminance in stops from middle gray")] = Range(low=-2.0, high=2.0, softness=1.0)


class Transition(msgspec.Struct, frozen=True, kw_only=True):
    """Wipe that opens as it completes."""

    completion: Annotated[Input[Unit], msgspec.Meta(description="Share of the way across, hidden at 0 and shown at 1")] = 0.5
    direction: Annotated[Input[float], msgspec.Meta(description="Way the wipe travels, counterclockwise from the right", extra={"unit": "rad"})] = 0.0
    softness: Annotated[Input[Unit], msgspec.Meta(description="Width of the edge over the way across")] = 0.1


class Mask(msgspec.Struct, frozen=True, kw_only=True):
    """Part of a picture that is worked on."""

    source: Annotated[Input[MaskSource], msgspec.Meta(description="Where the mask comes from")] = MaskSource.ALPHA
    invert: Annotated[Input[bool], msgspec.Meta(description="Select everything else")] = False
    shape: MaskShape = MaskShape()
    qualifier: Qualifier = Qualifier()
    transition: Transition = Transition()

    def coverage(self, image: Expr, aspect: Input[float], scale: Input[float], config: PyOpenColorIO.Config, /) -> Outcome[Expr]:
        """Coverage of the chosen source over the displayed frame of an image, inside a graph.

        Args:
            image: Picture the mask is taken from.
            aspect: Pixel aspect of the frame.
            scale: Share of the stored picture the frame covers.
            config: Color configuration a qualifier measures hue and luminance by.

        Returns:
            Coverage from 0 to 1, or the fault of a configuration that cannot measure luminance.
        """
        forward = PyOpenColorIO.TRANSFORM_DIR_FORWARD

        def chosen(color: Expr, logged: Expr) -> Expr:
            sources = {
                MaskSource.ALPHA: image["Alpha"],
                MaskSource.SHAPE: shape_mask(image, aspect, scale, self.shape),
                MaskSource.QUALIFIER: qualifier_mask(combine_xyz(color["Red"], color["Green"], logged["Blue"]), self.qualifier),
                MaskSource.TRANSITION: transition_mask(image, aspect, scale, self.transition),
            }
            return abs(self.invert - clamp(menu_switch(self.source, sources)))

        return hsy(config, forward, straight(image)).bind(lambda color: logarithmic(forward, color).map(functools.partial(chosen, color)))


class TrackMatte(msgspec.Struct, frozen=True, kw_only=True):
    """Shows a layer where the one beneath it covers or is bright."""

    channel: Annotated[Input[MatteChannel], msgspec.Meta(description="What of the layer beneath shows this one")] = MatteChannel.ALPHA
    invert: Annotated[Input[bool], msgspec.Meta(description="Show this layer everywhere else")] = False

    def coverage(self, below: Expr, config: PyOpenColorIO.Config, /) -> Outcome[Expr]:
        """Coverage read from the layer beneath, inside a graph.

        Returns:
            Coverage from 0 to 1, or the fault of a configuration that cannot measure luminance.
        """
        return luminance(config, below).map(lambda level: abs(self.invert - clamp(menu_switch(self.channel, {MatteChannel.ALPHA: below["Alpha"], MatteChannel.LUMINANCE: level}))))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [LUMINANCE]


def grayscale(image: Input, /) -> Expr:
    """Luminance of an image by the working space's own weights."""
    return Expr(kind=bpy.types.CompositorNodeRGBToBW, inputs=(("Image", image),), socket="Val")


def luminance(config: PyOpenColorIO.Config, image: Input) -> Outcome[Expr]:
    """Places the working-space Y of an image."""
    return luminance_group(config).map(lambda group: group.node({COLOR_INPUT.key: image}, LUMINANCE.key))


def luminance_group(config: PyOpenColorIO.Config) -> Outcome[NodeGroup]:
    """Returns the working-space Y group from scene-linear conversion."""
    return converted_color("xyz", config, PyOpenColorIO.ROLE_SCENE_LINEAR, PyOpenColorIO.ROLE_INTERCHANGE_DISPLAY, group_input(COLOR_INPUT)).bind(
        lambda xyz_space: NodeGroup.of("working_luminance", Interface(inputs=(COLOR_INPUT,), outputs=(LUMINANCE,)), {LUMINANCE.key: xyz_space["Green"]}, bpy.types.CompositorNodeTree)
    )


# --- [EDGES]


def dilated(mask: Input, steps: int) -> Expr:
    """Grows a mask by whole pixels, or shrinks it by a negative count."""
    return Expr(kind=bpy.types.CompositorNodeDilateErode, inputs=(("Mask", mask), ("Size", steps)), socket="Mask")


def boundaries(regions: Expr, /) -> Expr:
    """Marks the pixels on both sides of each change in region value."""
    return dilated(regions, 1) > dilated(regions, -1)


def stroke_field(core: Expr, width: Input[float], /) -> tuple[Expr, Expr]:
    """Returns a mask's signed pixel distance and stroke width sampled at the nearest feature pixel."""
    signed = Expr(kind=bpy.types.CompositorNodeMaskToSDF, inputs=(("Mask", core),), socket="SDF")
    seeded = core * width
    step = vector_math("DIVIDE", (1.0, 1.0, 0.0), dimensions(seeded))
    nearest = signed.at("Nearest Pixel", bpy.types.NodeSocketIntVector2D)
    uv = vector_math("MULTIPLY_ADD", nearest, step, vector_math("MULTIPLY_ADD", step, (0.5, 0.5, 0.0), (0.0, 0.0, 1.0)))
    return signed, uv_mapped(seeded, uv, interpolation="Nearest")["Red"]


def centered_stroke(core: Expr, width: Input[float], /) -> Expr:
    """Expands the two sides of a contour into an antialiased stroke of the declared pixel width."""
    signed, sampled = stroke_field(core, width)
    return math("MULTIPLY_ADD", signed, -1.0, sampled * 0.5, clamp=True)


@node_group(bpy.types.CompositorNodeTree, key="masks_edge")
def edge(distance: Expr, softness: Input[float]) -> Expr:
    """Smoothstep edge over a signed distance, an inclusive step at zero softness."""
    soft = Expr(
        kind=bpy.types.ShaderNodeMapRange,
        inputs=(("Value", distance), ("From Min", math("MULTIPLY", softness, -1.0)), ("From Max", 0.0), ("To Min", 0.0), ("To Max", 1.0)),
        members={"interpolation_type": "SMOOTHSTEP", "clamp": True},
        socket="Result",
    )
    return switch(math("GREATER_THAN", softness, 0.0), 1.0 - (distance < 0.0), soft)


@node_group(bpy.types.CompositorNodeTree, key="masks_band")
def band(value: Expr, low: Input[float], high: Input[float], softness: Input[float]) -> Expr:
    """Feathered interval key, empty when high is below low."""
    return edge(value - low, softness) * edge(math("SUBTRACT", high, value), softness) * (1.0 - math("LESS_THAN", high, low))


# --- [KEYS]


@node_group(bpy.types.CompositorNodeTree)
def shape_mask(image: Annotated[Expr, bpy.types.NodeSocketColor], aspect: Input[float], scale: Input[float], shape: MaskShape) -> Expr:
    """Coverage of a box or an ellipse over the displayed frame of an image."""
    return shape.coverage(FrameSpace.of(image, aspect, scale))


@node_group(bpy.types.CompositorNodeTree)
def transition_mask(image: Annotated[Expr, bpy.types.NodeSocketColor], aspect: Input[float], scale: Input[float], transition: Transition) -> Expr:
    """Coverage of a wipe over the displayed frame of an image, exactly empty at 0 and full at 1 whatever its angle."""
    frame, completion, softness = FrameSpace.of(image, aspect, scale), transition.completion, transition.softness
    direction = combine_xyz(math("COSINE", transition.direction), math("SINE", transition.direction))
    corner = frame.extent * direction
    low, high = (math(operation, corner["X"], 0.0) + math(operation, corner["Y"], 0.0) for operation in ("MINIMUM", "MAXIMUM"))
    travel = (vector_math("DOT_PRODUCT", frame.point, direction) - low) / (high - low)
    soft = math("DIVIDE", math("MULTIPLY", completion, math("ADD", softness, 1.0)) - travel, softness, clamp=True)
    revealed = switch(math("GREATER_THAN", softness, 0.0), 1.0 - (travel > completion), soft)
    return switch(math("LESS_THAN", completion, 1.0), 1.0, switch(math("GREATER_THAN", completion, 0.0), 0.0, revealed))


@node_group(bpy.types.CompositorNodeTree)
def qualifier_mask(measured: Annotated[Expr, bpy.types.NodeSocketVector], qualifier: Qualifier) -> Expr:
    """Coverage of the pixels whose hue, saturation and luminance lie in every range in use.

    Args:
        measured: Hue in turns, saturation, and luminance in stops from middle gray.
        qualifier: Ranges to select by.

    Returns:
        Coverage from 0 to 1, whole where no range is in use.
    """
    hue, saturation, level = qualifier.hue, qualifier.saturation, qualifier.luminance
    distance = pi - abs(abs(measured["X"] * tau - hue.center) % tau - pi)
    return (
        switch(hue.use, 1.0, edge(math("MULTIPLY", hue.width, 0.5) - distance, hue.softness))
        * switch(saturation.use, 1.0, band(measured["Y"], saturation.low, saturation.high, saturation.softness))
        * switch(level.use, 1.0, band(measured["Z"], level.low, level.high, level.softness))
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Mask", "MaskOutline", "MaskShape", "MaskSource", "MatteChannel", "TrackMatte", "boundaries", "centered_stroke", "edge", "grayscale", "luminance", "stroke_field"]
