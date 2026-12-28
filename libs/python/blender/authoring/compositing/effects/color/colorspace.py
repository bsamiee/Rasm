"""Colors carried into another space: a named one, one a LUT file states, and the gamut of a display."""

from enum import auto, StrEnum
from functools import partial
from pathlib import Path
from typing import Annotated, Final, override

import bpy
from expression import Ok
import msgspec
import numpy
import PyOpenColorIO

from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.compositing.color import transforms
from rasm.compositing.color.luts import reloaded, TILES
from rasm.compositing.color.transform_nodes import transform_nodes
from rasm.compositing.color.transforms import converted_color
from rasm.compositing.effects.entries import Named
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.installation import CompositorEffect, FromFile
from rasm.compositing.effects.records import CompositorRecord, Mix
from rasm.compositing.panels.fields import FilePath
from rasm.datablocks.rna.structs import context_member
from rasm.image_data.color import ColorspaceName
from rasm.nodes.expressions.conditions import menu_switch
from rasm.nodes.expressions.values import Expr, Input
from rasm.nodes.interfaces.menus import MenuItem
from rasm.nodes.interfaces.sockets import Fixed
from rasm.rasters.color.processors import bracketed, color_space
from rasm.rasters.files.luts import LutFormat
from rasm.records.faults import Outcome

# --- [TYPES] ----------------------------------------------------------------------------


class ConvertColorspace(CompositorRecord, frozen=True, kw_only=True):
    """Converts a picture from one colorspace to another, or corrects one read in the wrong colorspace."""

    source: Annotated[ColorspaceName, Fixed] = PyOpenColorIO.ROLE_SCENE_LINEAR
    target: Annotated[ColorspaceName, Fixed] = PyOpenColorIO.ROLE_SCENE_LINEAR

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        return converted_color("conversion", inputs.config, self.source, self.target, inputs.color)


class CompressionLimits(StrEnum):
    """Where the limits of the compression come from."""

    REFERENCE = auto()
    CUSTOM = auto()


HALF: Final = float(numpy.finfo(numpy.float16).max)


class Boundary(msgspec.Struct, frozen=True, kw_only=True):
    """Colors beyond one edge of the gamut."""

    limit: Annotated[Input[float], msgspec.Meta(ge=1.001, le=HALF, description="Distance from gray that lands on the edge", extra={"usual": (1.0, 2.0)})]
    threshold: Annotated[Input[float], msgspec.Meta(ge=0.0, le=0.9995, description="Distance from gray up to which colors stay unchanged")]


REFERENCE_TRANSFORM: Final = PyOpenColorIO.BuiltinTransform(style="ACES-LMT - ACES 1.3 Reference Gamut Compression")
(CYAN_LIMIT, MAGENTA_LIMIT, YELLOW_LIMIT, CYAN_THRESHOLD, MAGENTA_THRESHOLD, YELLOW_THRESHOLD, REFERENCE_POWER) = next(
    operation.getParams()
    for operation in PyOpenColorIO.Config.CreateRaw().getProcessor(REFERENCE_TRANSFORM).createGroupTransform()
    if isinstance(operation, PyOpenColorIO.FixedFunctionTransform) and operation.getStyle() == PyOpenColorIO.FIXED_FUNCTION_ACES_GAMUT_COMP_13
)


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


class LUT(CompositorRecord, frozen=True, kw_only=True):
    """Applies a look-up table or transform file, as a camera or grading program delivers it."""

    file: FilePath
    input_space: Annotated[ColorspaceName, Fixed, msgspec.Meta(description="Colorspace the file expects")] = PyOpenColorIO.ROLE_COLOR_PICKING
    output_space: Annotated[ColorspaceName, Fixed, msgspec.Meta(description="Colorspace the file returns")] = PyOpenColorIO.ROLE_COLOR_PICKING

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Converts scene light to the input space, runs every operation of the file in nodes, and converts the output space back."""
        config, working = inputs.config, PyOpenColorIO.ROLE_SCENE_LINEAR

        def applied(path: str, entering: Expr) -> Outcome[Expr]:
            return transform_nodes("file", Path(self.file).name, config, PyOpenColorIO.FileTransform(src=path, interpolation=PyOpenColorIO.INTERP_BEST), entering)

        return reloaded(inputs.addon, self.file, config).bind(
            lambda path: (
                converted_color("entering", config, working, self.input_space, inputs.color).bind(partial(applied, path)).bind(partial(converted_color, "leaving", config, self.output_space, working))
            )
        )


# --- [VALUES] ---------------------------------------------------------------------------

REFERENCE_LOOK: Final = "ACES 2.0 - Reference Gamut Compression"

# --- [OPERATIONS] -----------------------------------------------------------------------


def reference(config: PyOpenColorIO.Config, space: str, /) -> Outcome[PyOpenColorIO.Transform]:
    """Reference Gamut Compression of colors in a space, from the look the configuration holds or OCIO's built-in transform."""
    if REFERENCE_LOOK in config.getLookNames():
        return color_space(config, space).map(lambda held: PyOpenColorIO.LookTransform(src=held.getName(), dst=held.getName(), looks=REFERENCE_LOOK))
    return bracketed(config, PyOpenColorIO.ROLE_INTERCHANGE_SCENE, REFERENCE_TRANSFORM, working=space)


def reload_lut(call: Call[Named]) -> Outcome[OperatorResult]:
    """Read the file of this effect again."""
    return (
        context_member(call.context, bpy.types.Scene)
        .bind(lambda scene: lut.named(call.addon, scene, call.properties.name).bind(lambda entry: lut.revised(call.addon, scene, entry, Ok)))
        .map(lambda changed: Finished() if changed else Cancelled(reason=f"The file of {call.properties.name} has not changed"))
    )


# --- [COMPOSITION] ----------------------------------------------------------------------

convert_colorspace: Final = CompositorEffect(ConvertColorspace, mix=Mix.STRAIGHT, pointwise=True, synonyms=("colorspace", "color space", "convert", "ocio", "interop", "gamut", "transform"))

gamut_compression: Final = CompositorEffect(
    GamutCompression,
    mix=Mix.STRAIGHT,
    pointwise=True,
    synonyms=("gamut compression", "aces", "aces 2.0", "rgc", "clipping", "neon", "laser", "out of gamut", "boundary"),
    main=(GamutCompression.power,),
)

lut: Final = CompositorEffect(
    LUT,
    mix=Mix.STRAIGHT,
    pointwise=True,
    synonyms=("lut", "lookup table", "3d lut", "cube", "clf", "ctf", "color lookup", "film lut", "show lut", "transform"),
    source=FromFile(extensions=LutFormat.readable_suffixes, of=lambda path: LUT(file=path)),
    registers=(TILES, Operator(form=Named, run=reload_lut, label="Reload LUT", icon="FILE_REFRESH")),
)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LUT", "CompressionLimits", "ConvertColorspace", "GamutCompression", "convert_colorspace", "gamut_compression", "lut"]
