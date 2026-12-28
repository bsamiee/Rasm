"""Primary grade of a picture: its balance, contrast and saturation, its shadows and highlights apart, and its channels mixed."""

from enum import auto, StrEnum
from functools import partial
from math import log2
from typing import Annotated, Final, override

import bpy
from expression import Ok
import msgspec
import numpy
import PyOpenColorIO

from rasm.compositing.color.grading import Contrast, Gain, LiftGammaGain, Linear, Log, Shift, tone, Zone
from rasm.compositing.color.transforms import AXES, color_balance, converted_color, matrixed
from rasm.compositing.color.working_space import Unmanaged
from rasm.compositing.effects.declaration import CompositorEffect, CompositorRecord, Mix, Start
from rasm.compositing.effects.entries import PlacedEffect
from rasm.compositing.effects.graphs import GraphInputs
from rasm.compositing.operations.masks import luminance
from rasm.compositing.panels.viewers import READ
from rasm.image_data.color import ColorspaceName
from rasm.nodes.expressions.conditions import menu_switch, switch
from rasm.nodes.expressions.values import Expr, Input, math, vector_math
from rasm.nodes.interfaces.menus import MenuItem
from rasm.nodes.interfaces.sockets import Fixed, NodeInput
from rasm.rasters.analysis.metering import Extent, Samples
from rasm.rasters.color.colorimetry import WhitePoint
from rasm.rasters.color.processors import converted, GRAY
from rasm.rasters.files.images import ImageFile
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.records.fields import NonNegative

# --- [TYPES] ----------------------------------------------------------------------------


class Style(StrEnum):
    """Controls a primary grade offers, valued by the panel holding them."""

    LINEAR = auto()
    LOG = auto()
    LIFT_GAMMA_GAIN = auto()


class PrimaryGrade(CompositorRecord, frozen=True, kw_only=True):
    """Balances and shapes the whole picture, on scene light, in log, or with lift, gamma and gain."""

    style: Annotated[Input[Style], msgspec.Meta(description="Controls the grade uses")] = Style.LINEAR
    space: Annotated[ColorspaceName, Fixed] = PyOpenColorIO.ROLE_COLOR_TIMING
    linear: Linear = Linear()
    log: Annotated[Log, Unmanaged] = Log()
    lift_gamma_gain: Annotated[LiftGammaGain, Unmanaged] = LiftGammaGain()

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Grades scene light directly, and log, lift, gamma and gain in the grading space."""
        config, working = inputs.config, PyOpenColorIO.ROLE_SCENE_LINEAR
        entering = PyOpenColorIO.ColorSpaceTransform(src=working, dst=self.space)
        gray = converted(config, entering, numpy.full((1, 3), GRAY, dtype=numpy.float32)).map(lambda found: float(found[0, 1]))

        def graded(encoded: Expr, middle: float) -> Outcome[Expr]:
            return combined(
                converted_color("log_result", config, self.space, working, self.log(encoded, middle)),
                converted_color("lift_gamma_gain_result", config, self.space, working, self.lift_gamma_gain(encoded)),
            ).map(lambda log, video: menu_switch(self.style, {MenuItem.of(Style.LINEAR): self.linear(inputs.color), MenuItem.of(Style.LOG): log, MenuItem.of(Style.LIFT_GAMMA_GAIN): video}))

        return combined(converted_color("grading_space", config, working, self.space, inputs.color), gray).bind(graded)


class White(msgspec.Struct, frozen=True, kw_only=True):
    """Color of a white light."""

    temperature: Annotated[
        Input[float],
        NodeInput(node=bpy.types.CompositorNodeColorBalance, input="Input Temperature"),
        msgspec.Meta(description="Candles near 2000, daylight near 6500, open shade above 8000", extra={"unit": "K", "usual": (3000.0, 9000.0)}),
    ] = 6500.0
    tint: Annotated[Input[float], NodeInput(node=bpy.types.CompositorNodeColorBalance, input="Input Tint"), msgspec.Meta(description="Greener above 10, more magenta below, daylight at 10")] = 10.0


class WhiteBalance(CompositorRecord, frozen=True, kw_only=True):
    """Turns the light a picture was lit by into another, so that white looks white."""

    source: Annotated[White, msgspec.Meta(description="Light in the picture. A higher temperature warms the result")] = White()
    target: Annotated[White, msgspec.Meta(description="Light the result shows")] = White()

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Adapts one white to the other through the Bradford cone response."""
        whites = {"Input Temperature": self.source.temperature, "Input Tint": self.source.tint, "Output Temperature": self.target.temperature, "Output Tint": self.target.tint}
        return Ok(color_balance(inputs.color, "White Point", inputs=whites))


class Saturation(CompositorRecord, frozen=True, kw_only=True):
    """Strengthens or weakens colors without changing their brightness."""

    saturation: Annotated[Input[NonNegative], msgspec.Meta(description="Intensity of every color, gray at 0 and unchanged at 1", extra={"usual": (0.0, 2.0)})] = 1.0
    vibrance: Annotated[Input[float], msgspec.Meta(ge=-1.0, le=1.0, description="More color where there is little of it, or less where there is much")] = 0.0

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Moves each color along its line to the gray of the same luminance."""
        color = inputs.color
        red, green, blue = (color[axis] for axis in AXES)
        muted = math("MAXIMUM", math("MINIMUM", math("MINIMUM", red, green), blue), 0.0) / math("MAXIMUM", math("MAXIMUM", red, green), blue)
        vivid = 1.0 - muted
        weight = switch(math("GREATER_THAN", self.vibrance, 0.0), vivid * vivid * 0.5, muted * muted)
        factor = math("MULTIPLY_ADD", self.vibrance, weight, 1.0) * self.saturation
        return luminance(inputs.config, color).map(lambda level: vector_math("MULTIPLY_ADD", vector_math("SUBTRACT", color, level), factor, level))


NEUTRAL: Final = PyOpenColorIO.GradingTone(PyOpenColorIO.GRADING_LIN)


class TonalZones(CompositorRecord, frozen=True, kw_only=True):
    """Brightens, darkens and tints blacks, shadows, midtones, highlights and whites apart from each other."""

    contrast: Annotated[Input[float], msgspec.Meta(ge=0.01, le=1.99, description="Contrast about middle gray that rolls off toward black and white, unchanged at 1", extra={"usual": (0.5, 1.5)})] = 1.0
    blacks: Zone = Zone(start=NEUTRAL.blacks.start, width=NEUTRAL.blacks.width)
    shadows: Zone = Zone(start=NEUTRAL.shadows.start, width=NEUTRAL.shadows.start - NEUTRAL.shadows.width)
    midtones: Zone = Zone(start=NEUTRAL.midtones.start, width=NEUTRAL.midtones.width)
    highlights: Zone = Zone(start=NEUTRAL.highlights.start, width=NEUTRAL.highlights.width - NEUTRAL.highlights.start)
    whites: Zone = Zone(start=NEUTRAL.whites.start, width=NEUTRAL.whites.width)

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        return tone(inputs.color, blacks=self.blacks, shadows=self.shadows, midtones=self.midtones, highlights=self.highlights, whites=self.whites, contrast=self.contrast)


class ChannelMixer(CompositorRecord, frozen=True, kw_only=True):
    """Builds each channel from shares of red, green and blue, negative shares included."""

    red: Annotated[Input[tuple[float, float, float]], msgspec.Meta(description="Shares of red, green and blue in the red channel")] = (1.0, 0.0, 0.0)
    green: Annotated[Input[tuple[float, float, float]], msgspec.Meta(description="Shares of red, green and blue in the green channel")] = (0.0, 1.0, 0.0)
    blue: Annotated[Input[tuple[float, float, float]], msgspec.Meta(description="Shares of red, green and blue in the blue channel")] = (0.0, 0.0, 1.0)
    offset: Annotated[Input[tuple[float, float, float]], msgspec.Meta(description="Light added to the red, green and blue channels")] = (0.0, 0.0, 0.0)

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        return Ok(matrixed(inputs.color, (self.red, self.green, self.blue), self.offset))


# --- [OPERATIONS] -----------------------------------------------------------------------


def auto_levels(placed: PlacedEffect[PrimaryGrade], file: ImageFile, /) -> Outcome[bool]:
    """Set offset and gain so that the darkest light in the picture turns black and the brightest white."""

    def leveled(held: PrimaryGrade, extent: Extent) -> PrimaryGrade:
        linear = msgspec.structs.replace(held.linear, offset=Shift(master=-extent.low), gain=Gain(stops=-log2(extent.white - extent.low)))
        return msgspec.structs.replace(held, style=Style.LINEAR, linear=linear)

    refused = partial(Fault.of, Reason.OUTSIDE, primary_grade.title, member="a picture with both darker and brighter light")
    return (
        Samples
        .of(PyOpenColorIO.GetCurrentConfig(), file.rgba(), working=file.colorspace)
        .bind(lambda samples: samples.extent().filter(lambda extent: extent.white > extent.low).to_result_with(refused))
        .bind(lambda extent: placed.change(lambda held: Ok(leveled(held, extent))))
    )


def sample_white(placed: PlacedEffect[WhiteBalance], file: ImageFile, /) -> Outcome[bool]:
    """Take the light in the picture from a spot that should be white or gray."""
    return (
        Samples
        .of(PyOpenColorIO.GetCurrentConfig(), file.rgba(), working=file.colorspace)
        .bind(
            lambda samples: (
                samples
                .mean()
                .bind(lambda mean: WhitePoint.of(samples.basis @ mean))
                .to_result_with(partial(Fault.of, Reason.OUTSIDE, white_balance.title, member="a spot that looks white or gray under its light"))
            )
        )
        .bind(lambda white: placed.change(lambda held: Ok(msgspec.structs.replace(held, source=White(temperature=white.temperature, tint=white.tint)))))
    )


# --- [COMPOSITION] ----------------------------------------------------------------------

primary_grade: Final = READ.measuring(
    CompositorEffect(
        PrimaryGrade,
        mix=Mix.STRAIGHT,
        pointwise=True,
        synonyms=("primary", "primaries", "grade", "color correct", "lift gamma gain", "color wheels", "gain", "offset", "contrast", "pivot", "brightness", "gamma", "log"),
        main=(PrimaryGrade.linear, Linear.contrast, Contrast.master),
        starts=(Start(name="Levels", record=PrimaryGrade(), synonyms=("auto levels", "black point", "white point", "input levels", "stretch", "range")),),
    ),
    auto_levels,
    icon="SEQ_HISTOGRAM",
)

white_balance: Final = READ.picking(
    CompositorEffect(
        WhiteBalance,
        mix=Mix.STRAIGHT,
        pointwise=True,
        synonyms=("white balance", "kelvin", "temperature", "tint", "warmth", "cool", "chromatic adaptation", "bradford"),
        main=(WhiteBalance.source, White.temperature),
    ),
    sample_white,
)

saturation: Final = CompositorEffect(
    Saturation, mix=Mix.STRAIGHT, pointwise=True, synonyms=("saturation", "vibrance", "chroma", "desaturate", "monochrome", "black and white", "vivid", "muted"), main=(Saturation.saturation,)
)

tonal_zones: Final = CompositorEffect(
    TonalZones,
    mix=Mix.STRAIGHT,
    pointwise=True,
    synonyms=("zones", "blacks", "shadows", "midtones", "highlights", "whites", "contrast", "s-curve", "tonal", "hdr wheels", "grading tone"),
    main=(TonalZones.contrast,),
)

channel_mixer: Final = CompositorEffect(ChannelMixer, mix=Mix.STRAIGHT, pointwise=True, synonyms=("channel mixer", "matrix", "rgb mixer", "infrared", "calibration", "primaries"))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ChannelMixer", "PrimaryGrade", "Saturation", "Style", "TonalZones", "White", "WhiteBalance", "channel_mixer", "primary_grade", "saturation", "tonal_zones", "white_balance"]
