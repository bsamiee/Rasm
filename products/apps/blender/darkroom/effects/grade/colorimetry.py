"""Scene-linear white balance, channel mixing, colorspace conversion, and gamut compression."""

from functools import partial, reduce
from typing import Final, override

import bpy
from expression import Error, Ok, Some
import numpy
import PyOpenColorIO

from rasm.addons.lifecycle.identity import Identity
from rasm.compositing.color import transforms
from rasm.compositing.color.transforms import AXES, color_balance, converted_color, matrixed
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.inputs import entered
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.records import CompositorRecord, Mix
from rasm.image_data.color.views import ColorSpace, tint_of
from rasm.nodes.expressions.terms import Expr, rgba, xyz
from rasm.nodes.geometry.matrices import matrix, transformed
from rasm.nodes.interfaces.declarations import Interface, InterfacePanel
from rasm.nodes.interfaces.menus import MenuItem
from rasm.nodes.interfaces.ports import Socket
from rasm.nodes.interfaces.stock import StockInput
from rasm.rasters.analysis.metering import Samples
from rasm.rasters.color.colorimetry import WhitePoint
from rasm.rasters.color.processors import bracketed, color_space, optimized_group, processor
from rasm.rasters.files.images import ImageFile
from rasm.records.faults import Fault, Faults, Outcome, Reason
from rasm.render_sessions.editors.viewers import READ

# --- [VALUES] ---------------------------------------------------------------------------

ACES_RGC_LOOK: Final = "ACES 2.0 - Reference Gamut Compression"
ACES_RGC_BUILTIN: Final = "ACES-LMT - ACES 1.3 Reference Gamut Compression"
ACES_RGC_FUNCTION: Final = PyOpenColorIO.FIXED_FUNCTION_ACES_GAMUT_COMP_13
*REFERENCE_CHANNELS, REFERENCE_POWER = next(
    operation.getParams()
    for operation in PyOpenColorIO.Config.CreateRaw().getProcessor(PyOpenColorIO.BuiltinTransform(style=ACES_RGC_BUILTIN)).createGroupTransform()
    if isinstance(operation, PyOpenColorIO.FixedFunctionTransform) and operation.getStyle() == ACES_RGC_FUNCTION
)
WHITE_POINT_TYPE: Final = "White Point"
WHITE_POINT_INPUTS: Final = tuple(
    (side, tuple((field, StockInput(node=bpy.types.CompositorNodeColorBalance, input=f"{side} {field}")) for field in ("Temperature", "Tint"))) for side in ("Input", "Output")
)
WHITES: Final = tuple(
    InterfacePanel.of(key, Interface(inputs=tuple(Socket(key=field.lower(), kind=stock) for field, stock in stocks)), description=description)
    for (key, description), (_, stocks) in zip((("source", "Frame white"), ("target", "Output white")), WHITE_POINT_INPUTS)
)
TEMPERATURE: Final = WHITES[0].inputs[0]
MIXER: Final = InterfacePanel.of(
    "mixer",
    Interface(
        inputs=tuple(
            Socket(
                key=channel,
                kind=bpy.types.NodeSocketVector,
                description=f"Red, green, and blue input weights summed by the {channel} output",
                default_value=tuple(float(axis == index) for axis in range(len(AXES))),
            )
            for index, channel in enumerate(("red", "green", "blue"))
        )
    ),
    description="Linear channel mixing with signed weights and unclamped output",
)
CONVERSION: Final = MenuItem(name="Conversion", description="Colorspace interpretation and conversion through the OCIO config")
REMAP: Final = Socket(key="remap", kind=bpy.types.NodeSocketMenu, description="Channel mixing or colorspace interpretation", default_value=MIXER.item.name, items=(MIXER.item, CONVERSION))
HALF: Final = float(numpy.finfo(numpy.float16).max)
ACES_REFERENCE: Final = MenuItem(name="ACES 2.0 Reference", description="Reference Gamut Compression look from the OCIO config, using the ACES 1.3 compressor in Blender's bundled config")
CUSTOM_GAMUT: Final = MenuItem(name="Custom", description="Per-channel limits, thresholds, and power in the target colorspace")
GAMUT_MODE: Final = Socket(
    key="mode", kind=bpy.types.NodeSocketMenu, description="ACES 2.0 reference gamut compression or custom channel parameters", default_value=ACES_REFERENCE.name, items=(ACES_REFERENCE, CUSTOM_GAMUT)
)
POWER: Final = Socket(key="power", kind=bpy.types.NodeSocketFloat, description="Curve sharpness between threshold and limit", min_value=1.0, max_value=HALF, default_value=REFERENCE_POWER)
CHANNELS: Final = tuple(
    InterfacePanel.of(
        channel,
        Interface(
            inputs=(
                Socket(key="limit", kind=bpy.types.NodeSocketFloat, description="Distance compressed onto the gamut boundary", min_value=1.001, max_value=HALF, default_value=limit),
                Socket(key="threshold", kind=bpy.types.NodeSocketFloat, description="Largest unchanged distance", min_value=0.0, max_value=0.9995, default_value=threshold),
            )
        ),
        description=f"{source} channel toward {channel}",
    )
    for channel, source, limit, threshold in zip(("cyan", "magenta", "yellow"), ("Red", "Green", "Blue"), REFERENCE_CHANNELS[:3], REFERENCE_CHANNELS[3:], strict=True)
)

# --- [TYPES] ----------------------------------------------------------------------------


class WhiteBalance(CompositorRecord, frozen=True, kw_only=True):
    """Adapts the source white to the target white through Bradford cone response."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        return Ok(color_balance(shell.color, WHITE_POINT_TYPE, inputs=shell.stock(*WHITES)))


class Primaries(CompositorRecord, frozen=True, kw_only=True):
    """Remaps primaries using signed channel weights or a conversion between source and target colorspaces."""

    source: ColorSpace = PyOpenColorIO.ROLE_SCENE_LINEAR
    target: ColorSpace = PyOpenColorIO.ROLE_SCENE_LINEAR

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        red, green, blue = map(shell.input, MIXER.inputs)
        return converted_color("conversion", shell.config, self.source, self.target, shell.color).map(
            lambda conversion: shell.menu(REMAP, cases={MIXER.item: matrixed(shell.color, (red, green, blue), xyz()), CONVERSION: conversion})
        )


class GamutCompression(CompositorRecord, frozen=True, kw_only=True):
    """Compresses colors outside the target gamut using the reference look or custom channel bounds."""

    space: ColorSpace = PyOpenColorIO.ROLE_SCENE_LINEAR

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        limits, thresholds = zip(*(tuple(map(shell.input, panel.inputs)) for panel in CHANNELS), strict=True)
        cyan_limit, magenta_limit, yellow_limit = limits
        cyan_threshold, magenta_threshold, yellow_threshold = thresholds
        custom = transforms.gamut_compression(shell.color, limits=(cyan_limit, magenta_limit, yellow_limit), thresholds=(cyan_threshold, magenta_threshold, yellow_threshold), power=shell.input(POWER))
        return reference_gamut_compression(shell.config, self.space, shell.color).map(lambda reference: shell.menu(GAMUT_MODE, cases={ACES_REFERENCE: reference, CUSTOM_GAMUT: custom}))

    @property
    @override
    def operation_space(self) -> str:
        return self.space


# --- [OPERATIONS] -----------------------------------------------------------------------


def reference_gamut_compression(config: PyOpenColorIO.Config, space: str, entering: Expr) -> Outcome[Expr]:
    """Evaluates the configured reference look's matrix and gamut compression operations in the compositor."""

    def transform_for(name: str) -> Outcome[PyOpenColorIO.Transform]:
        return (
            Ok(PyOpenColorIO.LookTransform(src=name, dst=name, looks=ACES_RGC_LOOK))
            if ACES_RGC_LOOK in config.getLookNames()
            else bracketed(config, PyOpenColorIO.ROLE_INTERCHANGE_SCENE, PyOpenColorIO.BuiltinTransform(style=ACES_RGC_BUILTIN), working=name)
        )

    def applied(operation: PyOpenColorIO.Transform, color: Expr) -> Outcome[Expr]:
        match operation:
            case PyOpenColorIO.MatrixTransform():
                return Ok(matrix_step(color, operation))
            case PyOpenColorIO.FixedFunctionTransform() if operation.getStyle() == ACES_RGC_FUNCTION:
                lim_c, lim_m, lim_y, thr_c, thr_m, thr_y, power = operation.getParams()
                return Ok(transforms.gamut_compression(color, limits=(lim_c, lim_m, lim_y), thresholds=(thr_c, thr_m, thr_y), power=power))
            case _:
                return Error(Fault.of(Reason.OUTSIDE, ACES_RGC_LOOK, type(operation).__name__, member="MatrixTransform or FIXED_FUNCTION_ACES_GAMUT_COMP_13"))

    return (
        color_space(config, space)
        .map(PyOpenColorIO.ColorSpace.getName)
        .bind(transform_for)
        .bind(partial(processor, config))
        .map(optimized_group)
        .bind(lambda operations: reduce(lambda current, operation: current.bind(partial(applied, operation)), operations, Ok(entering)))
    )


def matrix_step(entering: Expr, operation: PyOpenColorIO.MatrixTransform) -> Expr:
    """Applies one 4x4 OCIO matrix transform to straight RGB, returning a Color expression."""
    rows = numpy.asarray(operation.getMatrix(), dtype=numpy.float64).reshape(4, 4)[:3, :3]
    affine = numpy.column_stack((rows, operation.getOffset()[:3]))
    cells = {(row + 1, column + 1): float(cell) for (row, column), cell in numpy.ndenumerate(affine)}
    mapped = transformed(entering, matrix(cells))
    return rgba(mapped["X"], mapped["Y"], mapped["Z"])


def unread(entry: bpy.types.SceneCompositorEffect) -> Faults:
    """Absent fault of a frame entering an entry that holds nothing its effect reads."""
    return Fault.of(Reason.ABSENT, f"Region of frame entering {entry.name}", member="value its effect reads")


def white_pick(identity: Identity, _scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, file: ImageFile) -> Outcome[bool]:
    """Measure the source white from the stage input's covered mean."""
    config = PyOpenColorIO.GetCurrentConfig()
    temperature, tint = WHITES[0].inputs
    return (
        Samples
        .of(config, file.rgba(), working=file.colorspace)
        .bind(lambda samples: samples.mean().bind(lambda mean: WhitePoint.of(samples.basis @ mean)).to_result_with(partial(unread, entry)))
        .bind(lambda white: entered(identity, entry, {temperature.key: white.temperature, tint.key: tint_of(white)}))
    )


# --- [COMPOSITION] ----------------------------------------------------------------------

white_balance: Final = CompositorEffect(
    WhiteBalance,
    mix=Mix.STRAIGHT,
    interface=Interface(panels=WHITES),
    pointwise=True,
    synonyms=("white balance", "kelvin", "temperature", "tint", "warmth", "cool", "chromatic adaptation", "bradford"),
    main=TEMPERATURE.key,
    usual=(3000.0, 9000.0),
    registers=(READ.measuring(white_pick, icon=Some("EYEDROPPER")),),
)
primaries: Final = CompositorEffect(
    Primaries,
    mix=Mix.STRAIGHT,
    interface=Interface(inputs=(REMAP,), panels=(MIXER,)),
    pointwise=True,
    synonyms=("primaries", "channel mixer", "matrix", "colorspace", "convert", "interop", "gamut", "calibration"),
)
gamut_compression: Final = CompositorEffect(
    GamutCompression,
    mix=Mix.STRAIGHT,
    interface=Interface(inputs=(GAMUT_MODE, POWER), panels=CHANNELS),
    pointwise=True,
    synonyms=("gamut compression", "aces", "aces 2.0", "rgc", "clipping", "neon", "out of gamut", "boundary"),
    main=POWER.key,
    usual=(1.0, 2.5),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ACES_RGC_LOOK", "MIXER", "REMAP", "TEMPERATURE", "WHITE_POINT_INPUTS", "WHITE_POINT_TYPE", "Primaries", "gamut_compression", "primaries", "unread", "white_balance"]
