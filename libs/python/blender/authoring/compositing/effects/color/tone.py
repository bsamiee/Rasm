"""Tone mappers from scene light to display light."""

from collections.abc import Mapping
from enum import auto, StrEnum
from functools import cache, partial
from importlib import resources
from math import log2
from types import MappingProxyType
from typing import Annotated, Final, override, Self

import bpy
from expression import Error, NOTHING, Ok, Option, Some
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.compositing.color import tone_curves
from rasm.compositing.color.luts import tabled, TILES
from rasm.compositing.color.tone_curves import Hable, Logarithmic, PiecewisePower, Reinhard, Rendering, Sigmoid
from rasm.compositing.effects.declaration import CompositorEffect, CompositorRecord, Mix, Prepared, Stage, StagedEffect
from rasm.compositing.effects.entries import PlacedEffect
from rasm.compositing.effects.graphs import GraphInputs
from rasm.compositing.panels.viewers import READ
from rasm.image_data.color import ColorspaceName
from rasm.nodes.expressions.conditions import menu_switch
from rasm.nodes.expressions.values import Expr, Input
from rasm.nodes.interfaces.controls import item_key
from rasm.nodes.interfaces.menus import MenuItem
from rasm.nodes.interfaces.sockets import Fixed, NodeInput
from rasm.rasters.analysis.metering import Extent, Samples
from rasm.rasters.color.lattices import cube_split, Lattice, Rational
from rasm.rasters.color.processors import REC709_SCENE, rendering_basis
from rasm.rasters.files.buffers import pixels
from rasm.rasters.files.images import ImageFile
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Unit

# --- [TYPES] ----------------------------------------------------------------------------


class Curve(StrEnum):
    """Curve a tone mapper takes, valued by the panel holding its controls."""

    SIGMOID = auto()
    PIECEWISE_POWER = auto()
    LOGARITHMIC = auto()
    REINHARD = auto()
    HABLE = auto()


class ToneCurve(StagedEffect, frozen=True, kw_only=True):
    """Maps scene light to display light on each rendering channel."""

    curve: Annotated[Input[Curve], msgspec.Meta(description="Curve each rendering channel takes")] = Curve.SIGMOID
    measure_white: Annotated[Input[bool], msgspec.Meta(description="Take scene white from the brightest part of the picture, for the curves that have one. A black picture keeps the stated white")] = (
        False
    )
    space: Annotated[ColorspaceName, Fixed] = PyOpenColorIO.ROLE_SCENE_LINEAR
    sigmoid: Sigmoid = Sigmoid()
    piecewise_power: PiecewisePower = PiecewisePower()
    logarithmic: Logarithmic = Logarithmic()
    reinhard: Reinhard = Reinhard()
    hable: Hable = Hable()
    rendering: Rendering = Rendering()

    @property
    def curves(self) -> Mapping[Curve, tone_curves.ToneCurve]:
        """Controls of every curve."""
        return MappingProxyType({Curve.SIGMOID: self.sigmoid, Curve.PIECEWISE_POWER: self.piecewise_power, Curve.LOGARITHMIC: self.logarithmic, Curve.REINHARD: self.reinhard, Curve.HABLE: self.hable})

    @property
    def whitening(self) -> Logarithmic | Reinhard | Hable | None:
        """Chosen curve where it has a scene white."""
        match self.curve:
            case Curve() as chosen if isinstance(held := self.curves[chosen], Logarithmic | Reinhard | Hable):
                return held
            case _:
                return None

    @property
    @override
    def has_preparation(self) -> bool:
        return self.measure_white is True and self.whitening is not None

    @property
    @override
    def operation_space(self) -> str:
        return self.space

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Runs the chosen curve between the rendering primaries."""

        def shaped(channels: Expr) -> Expr:
            return menu_switch(self.curve, {MenuItem.of(choice): curve(channels) for choice, curve in self.curves.items()})

        return rendering_basis(inputs.config, self.space).map(lambda basis: self.rendering(inputs.color, basis, shaped))

    @override
    def prepare(self, stage: Stage, /) -> Outcome[Option[Prepared]]:
        """Measures the chosen curve's scene white in the entering image, a black one leaving it as stated."""

        def entered(stops: float | None) -> Option[Prepared]:
            return NOTHING if stops is None else Some({item_key(self.curve, "white"): stops})

        return pixels(stage.image).bind(partial(scene_white, stage.config)).map(entered) if self.has_preparation else Ok(NOTHING)

    def whitened(self, stops: float, /) -> Outcome[Self]:
        """Returns the record with the chosen curve's scene white in stops from 1.0, refusing a curve without one."""
        held = self.whitening
        if held is None:
            return Error(Fault.of(Reason.ABSENT, self.curve, member="scene white"))
        return Ok(msgspec.structs.replace(self, **{item_key(self.curve): msgspec.structs.replace(held, white=stops)}))


class KhronosPBRNeutral(CompositorRecord, frozen=True, kw_only=True):
    """Khronos PBR Neutral, base colors kept as authored and highlights rolled to white."""

    shoulder: Annotated[Input[float], msgspec.Meta(ge=0.1, le=0.99, description="Brightest value left as authored", extra={"usual": (0.6, 0.95)})] = tone_curves.Neutral().shoulder
    desaturation: Annotated[Input[Unit], msgspec.Meta(description="How fast highlights turn white")] = tone_curves.Neutral().desaturation

    @property
    @override
    def operation_space(self) -> str:
        return REC709_SCENE

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        return Ok(tone_curves.Neutral(shoulder=self.shoulder, desaturation=self.desaturation).rendered(inputs.color))


class Photoreceptor(CompositorRecord, frozen=True, kw_only=True):
    """Reinhard and Devlin's response of the eye, adapting to the picture or to each pixel."""

    intensity: Annotated[Input[float], NodeInput(node=bpy.types.CompositorNodeTonemap, input="Intensity")] = 0.0
    contrast: Annotated[Input[float], NodeInput(node=bpy.types.CompositorNodeTonemap, input="Contrast")] = 0.0
    light_adaptation: Annotated[Input[float], NodeInput(node=bpy.types.CompositorNodeTonemap, input="Light Adaptation")] = 0.0
    chromatic_adaptation: Annotated[Input[float], NodeInput(node=bpy.types.CompositorNodeTonemap, input="Chromatic Adaptation")] = 0.0

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Runs the Tonemap node, a contrast of zero read from the picture's range."""
        controls = (("Intensity", self.intensity), ("Contrast", self.contrast), ("Light Adaptation", self.light_adaptation), ("Chromatic Adaptation", self.chromatic_adaptation))
        return Ok(Expr(kind=bpy.types.CompositorNodeTonemap, inputs=(("Image", inputs.color), *controls), socket="Image", socket_type=bpy.types.NodeSocketColor))


class Tony(CompositorRecord, frozen=True, kw_only=True):
    """Tony McMapface, a neutral picture whose bright colors fade before they clip."""

    @property
    @override
    def operation_space(self) -> str:
        return REC709_SCENE

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        return tony_table().bind(lambda table: tabled(item_key(Tony), "Tony McMapface", *table, inputs.color, inputs.config))


# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def tony_table() -> Outcome[tuple[Lattice, NDArray[numpy.float32]]]:
    """Reads Tony McMapface's published table, its nodes spaced by x / (x + 1)."""
    with resources.as_file(resources.files(__name__).joinpath("tony", "tony_mc_mapface.spi3d")) as path:
        return (
            cube_split(PyOpenColorIO.Config(), PyOpenColorIO.FileTransform(src=str(path)))
            .bind(lambda parts: parts[1].to_result_with(partial(Fault.of, Reason.ABSENT, path, member="3D table")))
            .map(lambda table: (msgspec.structs.replace(table[0], shaper=Rational()), table[1]))
        )


def scene_white(config: PyOpenColorIO.Config, plane: NDArray[numpy.float32], /) -> Outcome[float | None]:
    """Brightest covered light of a scene-linear picture in stops from 1.0, none for a picture without any."""
    return Samples.of(config, plane).map(lambda samples: samples.percentile(Extent.percentile).filter(lambda white: white > 0.0).map(log2).to_optional())


def measure_scene_white(placed: PlacedEffect[ToneCurve], file: ImageFile, /) -> Outcome[bool]:
    """Measure scene white in the picture entering the curve."""

    def entered(stops: float | None) -> Outcome[bool]:
        dark = Fault.of(Reason.OUTSIDE, "Scene white", str(file.pixels.shape), member="a picture that holds light")
        return Error(dark) if stops is None else placed.change(lambda record: record.whitened(stops))

    return scene_white(PyOpenColorIO.GetCurrentConfig(), file.pixels).bind(entered)


# --- [COMPOSITION] ----------------------------------------------------------------------

tone_curve: Final = READ.measuring(
    CompositorEffect(
        ToneCurve,
        mix=Mix.STRAIGHT,
        pointwise=True,
        synonyms=("tone curve", "tonemap", "filmic", "sigmoid", "drago", "reinhard", "hable", "uncharted", "piecewise", "rolloff", "highlights", "shoulder", "toe"),
        main=("sigmoid", "contrast"),
    ),
    measure_scene_white,
)
neutral: Final = CompositorEffect(KhronosPBRNeutral, mix=Mix.STRAIGHT, pointwise=True, synonyms=("neutral", "khronos", "pbr neutral", "tonemap", "gltf", "commerce"))
photoreceptor: Final = CompositorEffect(Photoreceptor, mix=Mix.RESULT, synonyms=("photoreceptor", "reinhard", "devlin", "tonemap", "adaptation", "hdr"), usual=(-2.0, 2.0))
tony: Final = CompositorEffect(Tony, mix=Mix.STRAIGHT, pointwise=True, synonyms=("tony", "mcmapface", "tonemap", "sdr", "lut", "filmic"), registers=(TILES,))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Curve", "KhronosPBRNeutral", "Photoreceptor", "ToneCurve", "Tony", "neutral", "photoreceptor", "tone_curve", "tony"]
