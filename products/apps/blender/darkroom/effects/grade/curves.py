"""Curves over channels, and curves over hue, saturation and luminance."""

from functools import partial
from typing import Annotated, Final, override

import bpy
from expression import Ok
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
from rasm.addons.addon import Addon
from rasm.compositing.color.curves import curve, mark_curves, periodic
from rasm.compositing.color.transforms import hsy, logarithmic
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.records import CompositorRecord, Mix
from rasm.compositing.panels.viewers import READ
from rasm.image_data.color.management import ColorspaceName
from rasm.nodes.controls.curves import CurvePoints
from rasm.nodes.expressions.terms import Expr, Input, math, rgba
from rasm.nodes.interfaces.ports import Fixed
from rasm.nodes.interfaces.records import item_key
from rasm.rasters.analysis.metering import Samples
from rasm.rasters.color.processors import converted, lin_to_log
from rasm.rasters.files.images import ImageFile
from rasm.records.faults import combined, Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

STRAIGHT: Final = ((0.0, 0.0), (1.0, 1.0))
CHANNEL_CURVES: Final = CurvePoints(maps=(STRAIGHT,) * 4, clip=(0.0, 0.0, 1.0, 1.0), handle="AUTO", tone="STANDARD")
TONE_CURVE: Final = CurvePoints(maps=(STRAIGHT,), clip=(0.0, 0.0, 1.0, 1.0), handle="AUTO")
HUE_CURVE: Final = CurvePoints(maps=(tuple((index / 6.0, 0.5) for index in range(7)),), clip=(0.0, 0.0, 1.0, 1.0), handle="AUTO", clipped=True, extend="HORIZONTAL")
LEVEL_CURVE: Final = CurvePoints(maps=(((0.0, 0.5), (1.0, 0.5)),), clip=(0.0, 0.0, 1.0, 1.0), handle="AUTO", clipped=True, extend="HORIZONTAL")
RED: Final = 1.0 / 6.0
TONES: Final = 16.0

# --- [TYPES] ----------------------------------------------------------------------------


class Curves(CompositorRecord, frozen=True, kw_only=True):
    """Curves over all channels together and over red, green and blue apart."""

    curves: Annotated[Input[CurvePoints], bpy.types.NodeSocketClosure, msgspec.Meta(description="Dark values on the left, bright ones on the right, in the values of the grading space")] = (
        CHANNEL_CURVES
    )
    space: Annotated[ColorspaceName, Fixed] = PyOpenColorIO.ROLE_COLOR_TIMING

    @property
    @override
    def operation_space(self) -> str:
        return self.space

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        return Ok(curve(self.curves, inputs.color))


class HueCurves(CompositorRecord, frozen=True, kw_only=True):
    """Changes some colors and leaves the rest: by their hue, how bright or how saturated they are.

    Hue runs from red through green at a third and blue at two thirds back to red. Luminance runs
    from eight stops below middle gray to eight above.
    """

    hue_vs_hue: Annotated[Input[CurvePoints], bpy.types.NodeSocketClosure, msgspec.Meta(description="Hue turned per hue, unchanged at half height")] = HUE_CURVE
    hue_vs_saturation: Annotated[Input[CurvePoints], bpy.types.NodeSocketClosure, msgspec.Meta(description="Saturation per hue, gray at the bottom, unchanged at half height, double at the top")] = (
        HUE_CURVE
    )
    hue_vs_luminance: Annotated[Input[CurvePoints], bpy.types.NodeSocketClosure, msgspec.Meta(description="Brightness per hue, black at the bottom, unchanged at half height, double at the top")] = (
        HUE_CURVE
    )
    luminance_vs_saturation: Annotated[Input[CurvePoints], bpy.types.NodeSocketClosure, msgspec.Meta(description="Saturation per luminance, unchanged at half height")] = LEVEL_CURVE
    saturation_vs_saturation: Annotated[Input[CurvePoints], bpy.types.NodeSocketClosure, msgspec.Meta(description="Saturation per saturation, unchanged at half height")] = LEVEL_CURVE
    saturation_vs_luminance: Annotated[Input[CurvePoints], bpy.types.NodeSocketClosure, msgspec.Meta(description="Brightness per saturation, unchanged at half height")] = LEVEL_CURVE
    luminance_vs_luminance: Annotated[Input[CurvePoints], bpy.types.NodeSocketClosure, msgspec.Meta(description="Tone curve that keeps hue and saturation")] = TONE_CURVE

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Reads every curve on OCIO's linear hue, saturation and luma, saturation settled before the luminance that depends on it."""
        forward, inverse = PyOpenColorIO.TRANSFORM_DIR_FORWARD, PyOpenColorIO.TRANSFORM_DIR_INVERSE

        def strength(height: Expr) -> Expr:
            return math("MAXIMUM", height * 2.0, 0.0)

        def changed(spaced: Expr, encoded: Expr) -> Outcome[Expr]:
            hue, saturation, tone = spaced["Red"], spaced["Green"], encoded["Blue"] / TONES + 0.5
            turn = math("FRACT", hue - RED)
            vivid = saturation * strength(periodic(self.hue_vs_saturation, turn)) * strength(curve(self.luminance_vs_saturation, tone)) * strength(curve(self.saturation_vs_saturation, saturation))
            lit = 1.0 - (1.0 - strength(periodic(self.hue_vs_luminance, turn))) * math("MINIMUM", vivid, 1.0)
            stops = (curve(self.luminance_vs_luminance, tone) - 0.5) * TONES
            turned = math("FRACT", hue + periodic(self.hue_vs_hue, turn) - 0.5)
            return logarithmic(inverse, rgba(stops, stops, stops)).bind(
                lambda decoded: hsy(inputs.config, inverse, rgba(turned, vivid, decoded["Blue"] * lit * strength(curve(self.saturation_vs_luminance, vivid))))
            )

        return hsy(inputs.config, forward, inputs.color).bind(lambda spaced: logarithmic(forward, spaced).bind(partial(changed, spaced)))


# --- [OPERATIONS] -----------------------------------------------------------------------


def _picked(config: PyOpenColorIO.Config, entry: bpy.types.SceneCompositorEffect, file: ImageFile) -> Outcome[tuple[NDArray[numpy.float32], NDArray[numpy.float32]]]:
    """Mean light of a picked spot, and gray of the same luminance."""
    return Samples.of(config, file.rgba(), working=file.colorspace).bind(
        lambda samples: (
            samples
            .mean()
            .map(lambda mean: (mean.astype(numpy.float32), numpy.full(3, samples.basis[1] @ mean, dtype=numpy.float32)))
            .to_result_with(partial(Fault.of, Reason.OUTSIDE, entry.name, member="a spot of the picture that holds light"))
        )
    )


def add_curve_points(addon: Addon, _scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, file: ImageFile) -> Outcome[bool]:
    """Add a point to every curve at the color you click on."""
    config = PyOpenColorIO.GetCurrentConfig()

    def placed(light: NDArray[numpy.float32], gray: NDArray[numpy.float32], space: str) -> Outcome[bool]:
        entering = PyOpenColorIO.ColorSpaceTransform(src=PyOpenColorIO.ROLE_SCENE_LINEAR, dst=space)
        return combined(converted(config, entering, light), converted(config, entering, gray)).bind(
            lambda channels, level: mark_curves(entry, addon.manifest.id, {item_key(Curves.curves): (*((float(channel),) for channel in channels), (float(level[0]),))})
        )

    return combined(_picked(config, entry, file), curves.structure(addon, entry)).bind(lambda picked, held: placed(*picked, held.record.space))


def add_hue_points(addon: Addon, _scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, file: ImageFile) -> Outcome[bool]:
    """Add points to every curve at the color you click on, with one on each side of its hue."""
    config, raw = PyOpenColorIO.GetCurrentConfig(), PyOpenColorIO.Config()

    def placed(spaced: NDArray[numpy.float32], stops: NDArray[numpy.float32]) -> Outcome[bool]:
        turn, saturation, tone = float(spaced[0] - RED) % 1.0, float(spaced[1]), float(stops[0]) / TONES + 0.5
        hues = tuple((turn + step) % 1.0 for step in (-RED / 2.0, 0.0, RED / 2.0))
        by_hue = (HueCurves.hue_vs_hue, HueCurves.hue_vs_saturation, HueCurves.hue_vs_luminance)
        by_tone, by_saturation = (HueCurves.luminance_vs_saturation, HueCurves.luminance_vs_luminance), (HueCurves.saturation_vs_saturation, HueCurves.saturation_vs_luminance)
        rows = {field: (places,) for fields, places in ((by_hue, hues), (by_tone, (tone,)), (by_saturation, (min(saturation, 1.0),))) for field in fields}
        return mark_curves(entry, addon.manifest.id, {item_key(field): places for field, places in rows.items()})

    def located(light: NDArray[numpy.float32], gray: NDArray[numpy.float32]) -> Outcome[bool]:
        return combined(converted(raw, PyOpenColorIO.FixedFunctionTransform(PyOpenColorIO.FIXED_FUNCTION_RGB_TO_HSY_LIN), light), converted(raw, lin_to_log(), gray)).bind(placed)

    return _picked(config, entry, file).bind(lambda picked: located(*picked))


# --- [COMPOSITION] ----------------------------------------------------------------------

curves: Final = CompositorEffect(
    Curves,
    mix=Mix.STRAIGHT,
    pointwise=True,
    synonyms=("curves", "rgb curves", "tone curve", "s-curve", "contrast curve", "master curve", "spline", "color curves", "custom curves"),
    registers=(READ.picking(add_curve_points),),
)
hue_curves: Final = CompositorEffect(
    HueCurves,
    mix=Mix.STRAIGHT,
    pointwise=True,
    synonyms=("hue curves", "hue vs hue", "hue vs sat", "hue vs lum", "lum vs sat", "hsy", "hsl", "selective color", "secondary", "hue correct"),
    registers=(READ.picking(add_hue_points),),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Curves", "HueCurves", "add_curve_points", "add_hue_points", "curves", "hue_curves"]
