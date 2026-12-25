"""Native color ramps and their interpolation."""

from collections.abc import Mapping
from functools import partial
from typing import ClassVar, Literal, override, Self, TYPE_CHECKING

import bpy
import msgspec

from rasm.datablocks.rna.paths import RnaPath, Struct
from rasm.datablocks.rna.values import Value
from rasm.nodes.graphs.content import Edited
from rasm.records.faults import Outcome, typed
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

    editor: ClassVar[type[Struct]] = bpy.types.ColorRamp
    stops: tuple[Stop, ...] = (Stop(position=0.0, color=(0.0, 0.0, 0.0)), Stop(position=1.0, color=(1.0, 1.0, 1.0)))
    interpolation: Literal["EASE", "CARDINAL", "LINEAR", "B_SPLINE", "CONSTANT"] = "LINEAR"
    color_mode: Literal["RGB", "HSV", "HSL"] = "RGB"
    hue_interpolation: Literal["NEAR", "FAR", "CW", "CCW"] = "NEAR"

    @classmethod
    def read(cls, holder: Struct, /) -> Outcome[Self]:
        """Captures the stops and interpolation of a native ramp."""
        return (
            cls
            .held(holder)
            .bind(partial(typed, bpy.types.ColorRamp, holder))
            .map(
                lambda ramp: cls(
                    stops=tuple(Stop(position=element.position, color=(red, green, blue), alpha=alpha) for element in ramp.elements for red, green, blue, alpha in (element.color[:],)),
                    interpolation=ramp.interpolation,
                    color_mode=ramp.color_mode,
                    hue_interpolation=ramp.hue_interpolation,
                )
            )
        )

    @property
    @override
    def closure_type(self) -> "rna_enums.SocketClosureTypeItems":
        return "COLOR_RAMP"

    @property
    @override
    def members(self) -> Mapping[str, Value]:
        return {"interpolation": self.interpolation, "color_mode": self.color_mode, "hue_interpolation": self.hue_interpolation}

    @property
    @override
    def points(self) -> Mapping[RnaPath, tuple[Mapping[str, Value], ...]]:
        return {("elements",): tuple({"position": stop.position, "color": (*stop.color, stop.alpha)} for stop in sorted(self.stops, key=lambda stop: stop.position))}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Ramp", "Stop"]
