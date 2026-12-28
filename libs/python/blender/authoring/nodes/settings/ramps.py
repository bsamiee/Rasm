"""Color ramps and the node that holds one."""

from collections.abc import Mapping
from types import MappingProxyType
from typing import Literal, override, TYPE_CHECKING

import bpy
from expression import Some
import msgspec
from rasm.nodes.expressions.values import Expr, Input
from rasm.nodes.settings.contents import EditorSettings

from rasm.datablocks.rna.availability import find_struct
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.structs import BpyStruct
from rasm.datablocks.rna.values import Value
from rasm.records.faults import Outcome
from rasm.records.fields import Unit

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class ColorStop(msgspec.Struct, frozen=True, kw_only=True):
    """Native color-ramp stop with a position and all four color components."""

    position: Unit
    color: tuple[float, float, float]
    alpha: Unit = 1.0


class ColorRamp(EditorSettings, frozen=True, kw_only=True):
    """Native ramp colors and interpolation."""

    editor = bpy.types.ColorRamp
    closures = MappingProxyType({"COLOR_RAMP": 1})
    stops: tuple[ColorStop, ...] = (ColorStop(position=0.0, color=(0.0, 0.0, 0.0)), ColorStop(position=1.0, color=(1.0, 1.0, 1.0)))
    interpolation: Literal["EASE", "CARDINAL", "LINEAR", "B_SPLINE", "CONSTANT"] = "LINEAR"
    color_mode: Literal["RGB", "HSV", "HSL"] = "RGB"
    hue_interpolation: Literal["NEAR", "FAR", "CW", "CCW"] = "NEAR"

    @classmethod
    @override
    def read(cls, holder: BpyStruct, _closure_type: "rna_enums.SocketClosureTypeItems | None" = None, /) -> "Outcome[ColorRamp]":
        """Captures the stops and interpolation of a native ramp."""

        def captured(ramp: bpy.types.ColorRamp) -> ColorRamp:
            return ColorRamp(
                stops=tuple(ColorStop(position=element.position, color=(red, green, blue), alpha=alpha) for element in ramp.elements for red, green, blue, alpha in (element.color[:],)),
                interpolation=ramp.interpolation,
                color_mode=ramp.color_mode,
                hue_interpolation=ramp.hue_interpolation,
            )

        return find_struct(holder, bpy.types.ColorRamp).map(captured)

    def node(self, factor: Input[float], /) -> Expr:
        """Builds the Color Ramp node reading this ramp at a factor."""
        return Expr(kind=bpy.types.ShaderNodeValToRGB, inputs=(("Fac", factor),), content=Some(self), socket="Color", socket_type=bpy.types.NodeSocketColor)

    @property
    @override
    def points(self) -> Mapping[RnaPath, tuple[Mapping[str, Value], ...]]:
        return {("elements",): tuple({"position": stop.position, "color": (*stop.color, stop.alpha)} for stop in sorted(self.stops, key=lambda stop: stop.position))}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ColorRamp", "ColorStop"]
