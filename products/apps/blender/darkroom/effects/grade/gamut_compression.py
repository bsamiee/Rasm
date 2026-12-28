"""Compression of colors outside a gamut."""

from enum import auto, StrEnum
from typing import Annotated, Final, override

import msgspec
import numpy
import PyOpenColorIO

from rasm.compositing.color import transforms
from rasm.compositing.color.transform_nodes import transform_nodes
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.records import CompositorRecord, Mix
from rasm.image_data.color.management import ColorspaceName
from rasm.nodes.expressions.conditions import menu_switch
from rasm.nodes.expressions.values import Expr, Input
from rasm.nodes.interfaces.menus import MenuItem
from rasm.nodes.interfaces.sockets import Fixed
from rasm.rasters.color.processors import bracketed, color_space
from rasm.records.faults import Outcome

# --- [VALUES] ---------------------------------------------------------------------------

REFERENCE_LOOK: Final = "ACES 2.0 - Reference Gamut Compression"
REFERENCE_TRANSFORM: Final = PyOpenColorIO.BuiltinTransform(style="ACES-LMT - ACES 1.3 Reference Gamut Compression")
(CYAN_LIMIT, MAGENTA_LIMIT, YELLOW_LIMIT, CYAN_THRESHOLD, MAGENTA_THRESHOLD, YELLOW_THRESHOLD, REFERENCE_POWER) = next(
    operation.getParams()
    for operation in PyOpenColorIO.Config.CreateRaw().getProcessor(REFERENCE_TRANSFORM).createGroupTransform()
    if isinstance(operation, PyOpenColorIO.FixedFunctionTransform) and operation.getStyle() == PyOpenColorIO.FIXED_FUNCTION_ACES_GAMUT_COMP_13
)
HALF: Final = float(numpy.finfo(numpy.float16).max)

# --- [TYPES] ----------------------------------------------------------------------------


class CompressionLimits(StrEnum):
    """Where the limits of the compression come from."""

    REFERENCE = auto()
    CUSTOM = auto()


class Boundary(msgspec.Struct, frozen=True, kw_only=True):
    """Colors beyond one edge of the gamut."""

    limit: Annotated[Input[float], msgspec.Meta(ge=1.001, le=HALF, description="Distance from gray that lands on the edge", extra={"usual": (1.0, 2.0)})]
    threshold: Annotated[Input[float], msgspec.Meta(ge=0.0, le=0.9995, description="Distance from gray up to which colors stay unchanged")]


class GamutCompression(CompositorRecord, frozen=True, kw_only=True):
    """Pulls colors too saturated for a gamut back inside it, so neon light and lasers keep their shading."""

    mode: Annotated[Input[CompressionLimits], msgspec.Meta(description="ACES Reference Gamut Compression, or the limits set below")] = CompressionLimits.REFERENCE
    power: Annotated[Input[float], msgspec.Meta(ge=1.0, le=HALF, description="How sharply the compression sets in", extra={"usual": (1.0, 2.5)})] = REFERENCE_POWER
    space: Annotated[ColorspaceName, Fixed] = PyOpenColorIO.ROLE_SCENE_LINEAR
    cyan: Boundary = Boundary(limit=CYAN_LIMIT, threshold=CYAN_THRESHOLD)
    magenta: Boundary = Boundary(limit=MAGENTA_LIMIT, threshold=MAGENTA_THRESHOLD)
    yellow: Boundary = Boundary(limit=YELLOW_LIMIT, threshold=YELLOW_THRESHOLD)

    @property
    @override
    def operation_space(self) -> str:
        return self.space

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Offers the look of the OCIO configuration, or its built-in form, beside the same compression under the limits set here."""
        edges = (self.cyan, self.magenta, self.yellow)
        cyan, magenta, yellow = (edge.limit for edge in edges)
        cyan_threshold, magenta_threshold, yellow_threshold = (edge.threshold for edge in edges)
        custom = transforms.gamut_compression(inputs.color, limits=(cyan, magenta, yellow), thresholds=(cyan_threshold, magenta_threshold, yellow_threshold), power=self.power)
        return (
            reference(inputs.config, self.space)
            .bind(lambda transform: transform_nodes("reference", "Reference Gamut Compression", inputs.config, transform, inputs.color))
            .map(lambda expr: menu_switch(self.mode, {MenuItem.of(CompressionLimits.REFERENCE): expr, MenuItem.of(CompressionLimits.CUSTOM): custom}))
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def reference(config: PyOpenColorIO.Config, space: str, /) -> Outcome[PyOpenColorIO.Transform]:
    """Reference Gamut Compression of colors in a space, from the look the configuration holds or OCIO's built-in transform."""
    if REFERENCE_LOOK in config.getLookNames():
        return color_space(config, space).map(lambda held: PyOpenColorIO.LookTransform(src=held.getName(), dst=held.getName(), looks=REFERENCE_LOOK))
    return bracketed(config, PyOpenColorIO.ROLE_INTERCHANGE_SCENE, REFERENCE_TRANSFORM, working=space)


# --- [COMPOSITION] ----------------------------------------------------------------------

gamut_compression: Final = CompositorEffect(
    GamutCompression,
    mix=Mix.STRAIGHT,
    pointwise=True,
    synonyms=("gamut compression", "aces", "aces 2.0", "rgc", "clipping", "neon", "laser", "out of gamut", "boundary"),
    main=(GamutCompression.power,),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CompressionLimits", "GamutCompression", "gamut_compression"]
