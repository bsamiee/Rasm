"""Light colored by tone, in a graph and sampled at values."""

from collections.abc import Callable
from enum import auto
from typing import Annotated

import bpy
from expression import Ok
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.compositing.color.curves import ramp
from rasm.compositing.color.working_space import SceneColor
from rasm.compositing.operations.masks import LUMINANCE, luminance_group
from rasm.datablocks.rna.enums import DescribedEnum
from rasm.nodes.expressions.conditions import menu_switch
from rasm.nodes.expressions.values import Expr, Input, math, mix, vector_math
from rasm.nodes.geometry.attributes import named_attribute
from rasm.nodes.geometry.evaluation import evaluate_fields
from rasm.nodes.groups.definitions import NodeGroup
from rasm.nodes.interfaces.sockets import NodeInput, PanelToggle
from rasm.nodes.settings.curves import ColorRamp
from rasm.rasters.color import colorimetry
from rasm.rasters.color.processors import rgb, Stops, WorkingSpace
from rasm.records.faults import Outcome
from rasm.records.structs import Case
from rasm.render.compositor_effects import COLOR_INPUT

# --- [TYPES] ----------------------------------------------------------------------------

type TemperatureField = Annotated[float, NodeInput(node=bpy.types.ShaderNodeBlackbody, input="Temperature")]
type Spectrum = Tint | Incandescence | Gradient


class Tint(Case, frozen=True, kw_only=True):
    """Color graded from start to end by field tone."""

    start: Annotated[SceneColor, msgspec.Meta(description="Scene-linear color at tone 0")] = (1.0, 1.0, 1.0, 1.0)
    end: Annotated[SceneColor, msgspec.Meta(description="Scene-linear color at tone 1")] = (1.0, 1.0, 1.0, 1.0)


class Incandescence(Case, frozen=True, kw_only=True):
    """Unit-luminance blackbody color graded from cool to hot temperature by field tone."""

    cool: Annotated[TemperatureField, msgspec.Meta(description="Temperature at tone 0")] = 1000.0
    hot: Annotated[TemperatureField, msgspec.Meta(description="Temperature at tone 1")] = 2000.0


class Gradient(Case, frozen=True, kw_only=True):
    """Color read from a color ramp at field tone."""

    ramp: Annotated[ColorRamp, bpy.types.NodeSocketClosure, msgspec.Meta(description="Color of each tone")] = ColorRamp()


class SpectrumKind(DescribedEnum):
    """What colors light by its tone."""

    TINT = auto(), "Two colors and what lies between them"
    INCANDESCENCE = auto(), "The glow of hot matter between two temperatures"
    GRADIENT = auto(), "A color ramp"


class Coloring(msgspec.Struct, frozen=True, kw_only=True):
    """Color of each tone, from two colors, a temperature or a ramp."""

    kind: Annotated[Input[SpectrumKind], msgspec.Meta(description="What colors each tone")] = SpectrumKind.INCANDESCENCE
    tint: Tint = Tint()
    incandescence: Incandescence = Incandescence()
    gradient: Gradient = Gradient()

    @property
    def spectrum(self) -> Spectrum:
        """Colors of the chosen kind, from a record holding values."""
        match self.kind:
            case Expr(kind=node):
                raise TypeError(f"kind reads {node.__name__}, not a value")
            case kind:
                return {SpectrumKind.TINT: self.tint, SpectrumKind.INCANDESCENCE: self.incandescence, SpectrumKind.GRADIENT: self.gradient}[kind]


class Emission(Coloring, frozen=True, kw_only=True):
    """Brightness of the light and the color of each tone."""

    intensity: Annotated[Input[Stops], msgspec.Meta(description="Brightness at full density in stops over white", extra={"usual": (-4.0, 6.0)})] = 2.0

    def emitter(self, config: PyOpenColorIO.Config, /) -> Outcome[Callable[[Expr], Expr]]:
        """Binds the light to a color configuration, giving the scene-linear light of any tone, one computed within a zone included."""
        brightness = math("POWER", 2.0, self.intensity)

        def emitting(luminance: NodeGroup) -> Callable[[Expr], Expr]:
            def lit(tone: Expr) -> Expr:
                temperature = mix(tone, self.incandescence.cool, self.incandescence.hot)
                glowing = Expr(kind=bpy.types.ShaderNodeBlackbody, inputs=(("Temperature", temperature),), socket="Color", socket_type=bpy.types.NodeSocketColor)
                level = luminance.node({COLOR_INPUT.key: glowing}, LUMINANCE.key)
                colors = {
                    SpectrumKind.TINT: mix(tone, self.tint.start, self.tint.end),
                    SpectrumKind.INCANDESCENCE: vector_math("DIVIDE", glowing, level),
                    SpectrumKind.GRADIENT: ramp(self.gradient.ramp, tone),
                }
                return vector_math("SCALE", menu_switch(self.kind, colors), brightness)

            return lit

        return luminance_group(config).map(emitting)


class OptionalEmission(Emission, frozen=True, kw_only=True):
    """Light added while the panel's checkbox is on."""

    use: PanelToggle = False


# --- [OPERATIONS] -----------------------------------------------------------------------


def spectrum(
    namespace: str, request: Spectrum, tones: NDArray[numpy.float64], config: PyOpenColorIO.Config, *, working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR
) -> Outcome[NDArray[numpy.float64]]:
    """Samples authored RGB tints and ramps or maps unit-luminance blackbodies to the requested working space."""
    match request:
        case Tint(start=start, end=end):
            return Ok((1.0 - tones[:, None]) * numpy.asarray(start[:3]) + tones[:, None] * numpy.asarray(end[:3]))
        case Gradient(ramp=colors):
            return evaluate_fields(namespace, {"w": tones}, colors.node(named_attribute("w"))).map(lambda values: values[0][:, :3].astype(numpy.float64))
        case Incandescence(cool=cool, hot=hot):
            return rgb(config, working, colorimetry.blackbody((1.0 - tones) * cool + tones * hot))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Coloring", "Emission", "Gradient", "Incandescence", "OptionalEmission", "Spectrum", "SpectrumKind", "Tint", "spectrum"]
