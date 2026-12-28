"""Light an effect adds, colored by tone."""

from collections.abc import Callable
from enum import auto
from typing import Annotated

import bpy
import msgspec
import PyOpenColorIO

from rasm.compositing.operations.emission import Gradient, Incandescence, Tint
from rasm.compositing.operations.masks import LUMINANCE, luminance_group
from rasm.datablocks.rna.enums import DescribedEnum
from rasm.nodes.expressions.conditions import menu_switch
from rasm.nodes.expressions.values import Expr, Input, math, mix, vector_math
from rasm.nodes.groups.definitions import NodeGroup
from rasm.nodes.interfaces.sockets import PanelToggle
from rasm.rasters.color.processors import Stops
from rasm.records.faults import Outcome
from rasm.render.compositor_effects import COLOR_INPUT

# --- [TYPES] ----------------------------------------------------------------------------


class SpectrumKind(DescribedEnum):
    """What colors light by its tone."""

    TINT = auto(), "Two colors and what lies between them"
    INCANDESCENCE = auto(), "The glow of hot matter between two temperatures"
    GRADIENT = auto(), "A color ramp"


class Emission(msgspec.Struct, frozen=True, kw_only=True):
    """Brightness of the light and the color of each tone."""

    intensity: Annotated[Input[Stops], msgspec.Meta(description="Brightness at full density in stops over white", extra={"usual": (-4.0, 6.0)})] = 2.0
    kind: Annotated[Input[SpectrumKind], msgspec.Meta(description="What colors each tone")] = SpectrumKind.INCANDESCENCE
    tint: Tint = Tint()
    incandescence: Incandescence = Incandescence()
    gradient: Gradient = Gradient()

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
                    SpectrumKind.GRADIENT: self.gradient.ramp.node(tone),
                }
                return vector_math("SCALE", menu_switch(self.kind, colors), brightness)

            return lit

        return luminance_group(config).map(emitting)


class OptionalEmission(Emission, frozen=True, kw_only=True):
    """Light added while the panel's checkbox is on."""

    use: PanelToggle = False


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Emission", "OptionalEmission", "SpectrumKind"]
