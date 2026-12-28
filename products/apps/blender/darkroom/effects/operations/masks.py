"""Masks an effect states among its own controls."""

from enum import auto
from functools import partial
from math import pi, radians, tau
from typing import Annotated

import bpy
import msgspec
import PyOpenColorIO

from rasm.compositing.effects.entries import COLOR_INPUT
from rasm.compositing.operations.masks import ASPECT_SOCKET, KEY, KEYING, relayed, SCALE_SOCKET
from rasm.datablocks.rna.enums import DescribedEnum
from rasm.nodes.expressions.placement import place_group
from rasm.nodes.expressions.terms import clamped, Expr, Input, Term
from rasm.nodes.graphs.topology import End, NodeGroup
from rasm.nodes.interfaces.records import controls
from rasm.records.faults import accumulated, Outcome
from rasm.records.fields import NonNegative, Unit

from .nodes import menu_switch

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


class MaskShape(msgspec.Struct, frozen=True, kw_only=True):
    """Box or ellipse with a soft edge."""

    outline: Annotated[Input[MaskOutline], msgspec.Meta(description="Box or ellipse")] = MaskOutline.ELLIPSE
    position: Annotated[Input[tuple[float, float]], msgspec.Meta(description="Center in frame fractions")] = (0.5, 0.5)
    size: Annotated[Input[tuple[float, float]], msgspec.Meta(description="Half width and half height over greater frame side")] = (0.1, 0.05)
    rotation: Annotated[Input[float], msgspec.Meta(description="Turn about the center", extra={"unit": "rad"})] = 0.0
    feather: Annotated[Input[NonNegative], msgspec.Meta(description="Blur radius of the edge over greater frame side")] = 0.0


class HueRange(msgspec.Struct, frozen=True, kw_only=True):
    """Hues that count as selected."""

    use: Annotated[Input[bool], msgspec.Meta(description="Select by hue")] = True
    center: Annotated[Input[float], msgspec.Meta(description="Hue in the middle, magenta at zero and red at a sixth of a turn", extra={"unit": "rad"})] = tau / 6.0
    width: Annotated[Input[float], msgspec.Meta(ge=0.0, le=tau, description="Span of hues fully selected", extra={"unit": "rad"})] = radians(30.0)
    softness: Annotated[Input[float], msgspec.Meta(ge=0.0, le=pi, description="Width of the fade beyond each end", extra={"unit": "rad"})] = radians(10.0)


class Range(msgspec.Struct, frozen=True, kw_only=True):
    """Values that count as selected."""

    use: Annotated[Input[bool], msgspec.Meta(description="Select by this value")] = False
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
    angle: Annotated[Input[float], msgspec.Meta(description="Direction of travel, left to right at zero", extra={"unit": "rad"})] = 0.0
    softness: Annotated[Input[Unit], msgspec.Meta(description="Width of the edge over the way across")] = 0.1


class Mask(msgspec.Struct, frozen=True, kw_only=True):
    """Part of the picture an effect works on."""

    source: Annotated[Input[MaskSource], msgspec.Meta(description="Where the mask comes from")] = MaskSource.ALPHA
    invert: Annotated[Input[bool], msgspec.Meta(description="Select everything else")] = False
    shape: MaskShape = MaskShape()
    qualifier: Qualifier = Qualifier()
    transition: Transition = Transition()

    def coverage(self, image: Expr, aspect: Term, scale: Term, config: PyOpenColorIO.Config, /) -> Outcome[Expr]:
        """Coverage of the chosen source over the displayed frame of an image, inside a graph.

        Args:
            image: Picture the mask is taken from.
            aspect: Pixel aspect of the frame.
            scale: Share of the stored picture the frame covers.
            config: Color configuration a qualifier measures hue and luminance by.

        Returns:
            Coverage from 0 to 1, or the fault of a configuration that cannot measure luminance.
        """
        frame = {COLOR_INPUT.key: image, ASPECT_SOCKET.key: aspect, SCALE_SOCKET.key: scale}

        def keyed(panel: msgspec.Struct, group: NodeGroup) -> Expr:
            operands = {
                **frame,
                **{key.removesuffix("_use"): part.value if isinstance(part.value, Expr | End) else socket.default_value for key, part in controls(panel) for socket in part.socket.to_list()},
            }
            return place_group(group, relayed(operands.__getitem__, group.interface), KEY.key)

        def chosen(keys: tuple[Expr, ...]) -> Expr:
            return abs(self.invert - clamped(menu_switch(self.source, dict(zip(MaskSource, (image["Alpha"], *keys), strict=True)))))

        panels = (self.shape, self.qualifier, self.transition)
        return accumulated(build(config).map(partial(keyed, panel)) for panel, (_, _, build) in zip(panels, KEYING, strict=True)).map(chosen)


# --- [OPERATIONS] -----------------------------------------------------------------------


def grayscale(image: Term, /) -> Expr:
    """Luminance of an image by the working space's own weights."""
    return Expr(kind=bpy.types.CompositorNodeRGBToBW, inputs=(("Image", image),), socket="Val")


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["HueRange", "Mask", "MaskOutline", "MaskShape", "MaskSource", "Qualifier", "Range", "Transition", "grayscale"]
