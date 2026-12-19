"""Scene-linear colorimetry ahead of grading: white balance between two white points, primaries remapped by channel mixing or colorspace conversion with Blender 5.4 interop IDs, and ACES 2.0 reference or custom gamut compression."""

from functools import partial, reduce
from typing import Final, override

import bpy
from expression import Error, Ok, Some
import numpy
import PyOpenColorIO

from rasm.blender.data.lifecycle.identity import Identity
from rasm.blender.nodes.interface import Interface, InterfacePanel, Socket
from rasm.blender.nodes.items import MenuItem
from rasm.blender.nodes.matrices import matrix, transformed
from rasm.blender.nodes.stock import StockInput
from rasm.blender.nodes.terms import Expr, math, rgba, xyz
from rasm.blender.render.color.spaces import ColorSpace, tint_of
from rasm.blender.render.compositor import color_ops
from rasm.blender.render.compositor.color_ops import color_balance, converted_color, matrixed
from rasm.blender.render.compositor.effects import CompositorEffect, CompositorRecord, EffectScale, Mix
from rasm.blender.render.compositor.inputs import entered, GraphInputs
from rasm.blender.render.compositor.viewers import READ
from rasm.imaging.analysis.metering import Samples
from rasm.imaging.color.colorimetry import WhitePoint
from rasm.imaging.color.processors import basis, bracketed, color_space, processor
from rasm.imaging.files.images import ImageFile
from rasm.records.faults import Fault, Faults, joined, Outcome, Reason

# --- [CONSTANTS] ------------------------------------------------------------------------

ACES_RGC_LOOK: Final = "ACES 2.0 - Reference Gamut Compression"
WHITES: Final = tuple(
    InterfacePanel.of(
        key,
        Interface(inputs=tuple(Socket(key=field.lower(), kind=StockInput(node=bpy.types.CompositorNodeColorBalance, input=f"{side} {field}")) for field in ("Temperature", "Tint"))),
        description=description,
    )
    for key, side, description in (("source", "Input", "Frame white"), ("target", "Output", "Output white"))
)
TEMPERATURE: Final = WHITES[0].inputs[0]
MIXER: Final = InterfacePanel.of(
    "mixer",
    Interface(
        inputs=tuple(
            Socket(key=channel, kind=bpy.types.NodeSocketVector, description=f"Red, green, and blue input weights summed by the {channel} output", default_value=weights)
            for channel, weights in (("red", (1.0, 0.0, 0.0)), ("green", (0.0, 1.0, 0.0)), ("blue", (0.0, 0.0, 1.0)))
        )
    ),
    description="Linear channel mixing with signed weights and unclamped output",
)
CONVERSION: Final = MenuItem(name="Conversion", description="Colorspace interpretation and conversion through the OCIO config")
REMAP: Final = Socket(key="remap", kind=bpy.types.NodeSocketMenu, description="Channel mixing or colorspace interpretation", default_value=MIXER.item.name, items=(MIXER.item, CONVERSION))
HALF: Final = float(numpy.finfo(numpy.float16).max)
ACES_REFERENCE: Final = MenuItem(name="ACES 2.0 Reference", description="Blender 5.4 bundled ACES 2.0 - Reference Gamut Compression look")
CUSTOM_GAMUT: Final = MenuItem(name="Custom", description="Per-channel limits, thresholds, and power in the target colorspace")
GAMUT_MODE: Final = Socket(
    key="mode", kind=bpy.types.NodeSocketMenu, description="ACES 2.0 reference gamut compression or custom channel parameters", default_value=ACES_REFERENCE.name, items=(ACES_REFERENCE, CUSTOM_GAMUT)
)
POWER: Final = Socket(key="power", kind=bpy.types.NodeSocketFloat, description="Curve sharpness between threshold and limit", min_value=1.0, max_value=HALF, default_value=1.2)
CHANNELS: Final = tuple(
    InterfacePanel.of(
        channel,
        Interface(
            inputs=(
                Socket(key="limit", kind=bpy.types.NodeSocketFloat, description="Distance compressed onto the gamut boundary", min_value=1.001, max_value=HALF, default_value=limit),
                Socket(key="threshold", kind=bpy.types.NodeSocketFloat, description="Largest unchanged distance", min_value=0.0, max_value=0.9995, default_value=threshold),
            )
        ),
        description=description,
    )
    for channel, description, limit, threshold in (
        ("cyan", "Red channel toward cyan", 1.147, 0.815),
        ("magenta", "Green channel toward magenta", 1.264, 0.803),
        ("yellow", "Blue channel toward yellow", 1.312, 0.880),
    )
)

# --- [MODELS] ---------------------------------------------------------------------------


class WhiteBalance(CompositorRecord, frozen=True, kw_only=True):
    """Adapts the source white to the target white through Bradford cone response."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Adapts straight scene-linear color between the white points through Blender 5.4 Color Balance white point sockets."""
        return Ok(color_balance(shell.color, "White Point", inputs={stock.input: shell.input(socket) for panel in WHITES for socket in panel.inputs for stock in socket.stock.to_list()}))


class Primaries(CompositorRecord, frozen=True, kw_only=True):
    """Remaps scene-linear channels before gamut compression, the conversion between the colorspaces values read as and convert to."""

    source: ColorSpace = PyOpenColorIO.ROLE_SCENE_LINEAR
    target: ColorSpace = PyOpenColorIO.ROLE_SCENE_LINEAR

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Switches at the remap menu between the matrix form of the mixer weights and a Blender 5.4 colorspace conversion with interop IDs."""
        red, green, blue = map(shell.input, MIXER.inputs)
        return converted_color("conversion", shell.config, self.source, self.target, shell.color).map(
            lambda conversion: shell.menu(REMAP, cases={MIXER.item: matrixed(shell.color, (red, green, blue), xyz()), CONVERSION: conversion})
        )


class GamutCompression(CompositorRecord, frozen=True, kw_only=True):
    """Compresses scene-linear excursions via Blender 5.4 ACES 2.0 Reference Gamut Compression or custom channel bounds in the target colorspace."""

    space: ColorSpace = PyOpenColorIO.ROLE_SCENE_LINEAR

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Switches between Blender 5.4 bundled ACES 2.0 Reference Gamut Compression and custom per-channel limits, thresholds, and power."""
        limits, thresholds = zip(*(tuple(map(shell.input, panel.inputs)) for panel in CHANNELS), strict=True)
        cyan_limit, magenta_limit, yellow_limit = limits
        cyan_threshold, magenta_threshold, yellow_threshold = thresholds
        custom = color_ops.gamut_compression(shell.color, limits=(cyan_limit, magenta_limit, yellow_limit), thresholds=(cyan_threshold, magenta_threshold, yellow_threshold), power=shell.input(POWER))
        return reference_gamut_compression(shell.config, self.space, shell.color).map(lambda reference: shell.menu(GAMUT_MODE, cases={ACES_REFERENCE: reference, CUSTOM_GAMUT: custom}))

    @property
    @override
    def operation_space(self) -> str:
        return self.space


# --- [OPERATIONS] -----------------------------------------------------------------------


def matrix_step(entering: Expr, operation: PyOpenColorIO.MatrixTransform) -> Expr:
    """Applies one 4x4 OCIO matrix transform to straight RGB, returning a Color expression."""
    rows = numpy.asarray(operation.getMatrix(), dtype=numpy.float64).reshape(4, 4)[:3, :3]
    affine = numpy.column_stack((rows, operation.getOffset()[:3]))
    cells = {(row + 1, column + 1): float(cell) for (row, column), cell in numpy.ndenumerate(affine)}
    mapped = transformed(entering, matrix(cells))
    return rgba(mapped["X"], mapped["Y"], mapped["Z"])


def constant_scalar(value: float) -> Expr:
    """Constant scalar node term for compositor inputs expecting an Expr."""
    return math("ADD", value, 0.0)


def reference_gamut_compression(config: PyOpenColorIO.Config, space: str, entering: Expr) -> Outcome[Expr]:
    """Lowers Blender 5.4 bundled `ACES 2.0 - Reference Gamut Compression` (or its equivalent OCIO builtin) into exact compositor nodes."""

    def transform_for(name: str) -> Outcome[PyOpenColorIO.Transform]:
        return (
            Ok(PyOpenColorIO.LookTransform(src=name, dst=name, looks=ACES_RGC_LOOK))
            if ACES_RGC_LOOK in config.getLookNames()
            else bracketed(config, PyOpenColorIO.ROLE_INTERCHANGE_SCENE, PyOpenColorIO.BuiltinTransform(style="ACES-LMT - ACES 1.3 Reference Gamut Compression"), working=name)
        )

    def stepped(current: Outcome[Expr], operation: PyOpenColorIO.Transform) -> Outcome[Expr]:
        def applied(color: Expr) -> Outcome[Expr]:
            match operation:
                case PyOpenColorIO.MatrixTransform() as matrix_op:
                    return Ok(matrix_step(color, matrix_op))
                case PyOpenColorIO.FixedFunctionTransform() as fixed_op if fixed_op.getStyle() == PyOpenColorIO.FIXED_FUNCTION_ACES_GAMUT_COMP_13:
                    lim_c, lim_m, lim_y, thr_c, thr_m, thr_y, pwr = map(constant_scalar, fixed_op.getParams())
                    return Ok(color_ops.gamut_compression(color, limits=(lim_c, lim_m, lim_y), thresholds=(thr_c, thr_m, thr_y), power=pwr))
                case _:
                    return Error(Fault.of(Reason.OUTSIDE, ACES_RGC_LOOK, type(operation).__name__, member="MatrixTransform or FIXED_FUNCTION_ACES_GAMUT_COMP_13"))

        return current.bind(applied)

    def lowered(built: PyOpenColorIO.Processor) -> Outcome[Expr]:
        operations = tuple(built.getOptimizedProcessor(PyOpenColorIO.OPTIMIZATION_DEFAULT).createGroupTransform())
        return reduce(stepped, operations, Ok(entering))

    return color_space(config, space).map(PyOpenColorIO.ColorSpace.getName).bind(transform_for).bind(partial(processor, config)).bind(lowered)


def unread(entry: bpy.types.SceneCompositorEffect) -> Faults:
    """Absent fault of a frame entering an entry that holds nothing its effect reads."""
    return Fault.of(Reason.ABSENT, f"Region of frame entering {entry.name}", member="value its effect reads")


def white_pick(identity: Identity, _scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, file: ImageFile) -> Outcome[bool]:
    """Measure the source white from the stage input's covered mean."""
    config = PyOpenColorIO.GetCurrentConfig()
    temperature, tint = WHITES[0].inputs
    return joined(
        lambda mean, to_linear: WhitePoint.of(to_linear @ mean).to_result_with(partial(unread, entry)),
        Samples.of(config, file.pixels).bind(lambda samples: samples.mean().to_result_with(partial(unread, entry))),
        basis(config, PyOpenColorIO.ROLE_SCENE_LINEAR),
    ).bind(lambda white: entered(identity, entry, {temperature.key: white.temperature, tint.key: tint_of(white)}))


# --- [COMPOSITION] ----------------------------------------------------------------------

white_balance: Final = CompositorEffect(
    WhiteBalance,
    mix=Mix.STRAIGHT,
    interface=Interface(panels=WHITES),
    pointwise=True,
    scale=EffectScale.BROAD,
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
    scale=EffectScale.BROAD,
    synonyms=("primaries", "channel mixer", "matrix", "colorspace", "convert", "interop", "gamut", "calibration"),
)
gamut_compression: Final = CompositorEffect(
    GamutCompression,
    mix=Mix.STRAIGHT,
    interface=Interface(inputs=(GAMUT_MODE, POWER), panels=CHANNELS),
    pointwise=True,
    scale=EffectScale.BROAD,
    synonyms=("gamut compression", "aces", "aces 2.0", "rgc", "clipping", "neon", "out of gamut", "boundary"),
    main=POWER.key,
    usual=(1.0, 2.5),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ACES_RGC_LOOK", "MIXER", "REMAP", "TEMPERATURE", "GamutCompression", "Primaries", "WhiteBalance", "gamut_compression", "primaries", "unread", "white_balance"]
