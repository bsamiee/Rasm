"""Native color ramps and their interpolation."""

from collections.abc import Mapping
from types import MappingProxyType
from typing import Literal, override, TYPE_CHECKING

import bpy
import msgspec

from rasm.datablocks.rna.availability import find_struct
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.structs import BpyStruct
from rasm.datablocks.rna.values import Value
from rasm.nodes.graphs.content import Edited
from rasm.records.faults import Outcome
from rasm.records.fields import Unit

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class Stop(msgspec.Struct, frozen=True, kw_only=True):
    """Native color-ramp stop with a position and all four color components."""

    position: Unit
    color: tuple[float, float, float]
    alpha: Unit = 1.0


class Ramp(Edited, frozen=True, kw_only=True):
    """Native ramp colors and interpolation."""

    editor = bpy.types.ColorRamp
    closures = MappingProxyType({"COLOR_RAMP": 1})
    stops: tuple[Stop, ...] = (Stop(position=0.0, color=(0.0, 0.0, 0.0)), Stop(position=1.0, color=(1.0, 1.0, 1.0)))
    interpolation: Literal["EASE", "CARDINAL", "LINEAR", "B_SPLINE", "CONSTANT"] = "LINEAR"
    color_mode: Literal["RGB", "HSV", "HSL"] = "RGB"
    hue_interpolation: Literal["NEAR", "FAR", "CW", "CCW"] = "NEAR"

    @classmethod
    @override
    def read(cls, holder: BpyStruct, _closure_type: "rna_enums.SocketClosureTypeItems | None" = None, /) -> "Outcome[Ramp]":
        """Captures the stops and interpolation of a native ramp."""

        def captured(ramp: bpy.types.ColorRamp) -> Ramp:
            return Ramp(
                stops=tuple(Stop(position=element.position, color=(red, green, blue), alpha=alpha) for element in ramp.elements for red, green, blue, alpha in (element.color[:],)),
                interpolation=ramp.interpolation,
                color_mode=ramp.color_mode,
                hue_interpolation=ramp.hue_interpolation,
            )

        return find_struct(holder, bpy.types.ColorRamp).map(captured)

    @property
    @override
    def points(self) -> Mapping[RnaPath, tuple[Mapping[str, Value], ...]]:
        return {("elements",): tuple({"position": stop.position, "color": (*stop.color, stop.alpha)} for stop in sorted(self.stops, key=lambda stop: stop.position))}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Ramp", "Stop"]
