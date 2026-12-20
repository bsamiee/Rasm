"""Native color ramps and their interpolation."""

from functools import partial
from typing import Literal, override, Self

import bpy
from expression import Error, Ok
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.datablocks.errors import HostReason
from rasm.datablocks.rna.paths import struct_at
from rasm.nodes.graphs.content import Edited
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Unit


class Stop(msgspec.Struct, frozen=True, kw_only=True):
    """Native color-ramp stop with a position and all four color components."""

    position: Unit
    color: tuple[float, float, float]
    alpha: Unit = 1.0


class Ramp(Edited, frozen=True, kw_only=True):
    """Native ramp colors and interpolation."""

    stops: tuple[Stop, ...] = (Stop(position=0.0, color=(0.0, 0.0, 0.0)), Stop(position=1.0, color=(1.0, 1.0, 1.0)))
    interpolation: Literal["EASE", "CARDINAL", "LINEAR", "B_SPLINE", "CONSTANT"] = "LINEAR"
    color_mode: Literal["RGB", "HSV", "HSL"] = "RGB"
    hue_interpolation: Literal["NEAR", "FAR", "CW", "CCW"] = "NEAR"

    @classmethod
    @override
    def read(cls, live: bpy.types.Node | bpy.types.Texture, /) -> Outcome[Self]:
        """Captures native stops and interpolation from a node or texture."""
        return _ramp(live).map(
            lambda ramp: cls(
                stops=tuple(Stop(position=element.position, color=(red, green, blue), alpha=alpha) for element in ramp.elements for red, green, blue, alpha in (element.color[:],)),
                interpolation=ramp.interpolation,
                color_mode=ramp.color_mode,
                hue_interpolation=ramp.hue_interpolation,
            )
        )

    @property
    def table(self) -> NDArray[numpy.float32]:
        """Stops as float32 rows of position and RGBA in stable position order."""
        return numpy.array([(stop.position, *stop.color, stop.alpha) for stop in sorted(self.stops, key=lambda stop: stop.position)], dtype=numpy.float32)

    def applied(self, ramp: bpy.types.ColorRamp) -> Outcome[None]:
        """Resizes the ramp and assigns its positions, colors, and interpolation."""
        try:
            elements = ramp.elements
            stops = self.table
            for position in stops[len(elements) :, 0]:
                elements.new(float(position))
            for _ in range(len(elements) - len(stops)):
                elements.remove(elements[-1])
            ramp.interpolation = self.interpolation
            ramp.color_mode = self.color_mode
            ramp.hue_interpolation = self.hue_interpolation
            elements.foreach_set("position", stops[:, 0].copy())
            elements.foreach_set("color", stops[:, 1:].flatten())
        except (RuntimeError, TypeError, ValueError) as error:
            return Error(Fault.of(HostReason.REFUSED, ramp, error))
        return Ok(None)

    @override
    def applied_to(self, live: bpy.types.Node, /) -> Outcome[None]:
        return _ramp(live).bind(self.applied)


def _ramp(holder: bpy.types.Node | bpy.types.Texture, /) -> Outcome[bpy.types.ColorRamp]:
    return struct_at(holder, ("color_ramp",), bpy.types.ColorRamp).to_result_with(partial(Fault.of, Reason.ABSENT, holder, member="color_ramp"))


__all__ = ["Ramp", "Stop"]
