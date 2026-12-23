"""Native curve maps, their clipping, and coordinate transforms."""

from functools import partial
from typing import Literal, override, Self

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from mathutils import Color
import msgspec

from rasm.datablocks.errors import HostReason
from rasm.datablocks.rna.paths import struct_at
from rasm.nodes.graphs.content import Edited
from rasm.records.faults import Fault, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------

type Points = tuple[tuple[float, float], ...]
type Handle = Literal["AUTO", "AUTO_CLAMPED", "VECTOR"]


class CurveAxes(msgspec.Struct, frozen=True, kw_only=True):
    """Height transform from record to native curve coordinates."""

    scale: float = 1.0
    slope: float = 0.0
    offset: float = 0.0

    def shown(self, x: float, y: float) -> float:
        """Converts a record height to Blender curve coordinates."""
        return self.scale * y + self.slope * x + self.offset

    def held(self, x: float, y: float) -> float:
        """Converts a Blender curve height to record coordinates."""
        return (y - self.slope * x - self.offset) / self.scale


class CurvePoints(Edited, frozen=True, kw_only=True):
    """Curve maps, clipping, endpoint extension, and per-point interpolation."""

    maps: tuple[Points, *tuple[Points, ...]]
    clip: Option[tuple[float, float, float, float]] = NOTHING
    handle: Handle | tuple[tuple[Handle, ...], ...] = "VECTOR"
    clipped: bool = False
    extend: Literal["HORIZONTAL", "EXTRAPOLATED"] = "EXTRAPOLATED"
    tone: Literal["STANDARD", "FILMLIKE"] | None = None
    black_level: tuple[float, ...] | None = None
    white_level: tuple[float, ...] | None = None

    @classmethod
    @override
    def read(cls, live: bpy.types.Node | bpy.types.CurveMapping | bpy.types.NodeSocketClosure | bpy.types.NodeTreeInterfaceSocketClosure, /) -> Outcome[Self]:
        """Captures native interpolation and point coordinates for each channel."""

        def captured(mapping: bpy.types.CurveMapping) -> Outcome[Self]:
            match tuple(tuple((point.location.x, point.location.y) for point in curve.points) for curve in mapping.curves):
                case (first, *rest) if first:
                    return Ok(
                        cls(
                            maps=(first, *rest),
                            clip=Some((mapping.clip_min_x, mapping.clip_min_y, mapping.clip_max_x, mapping.clip_max_y)),
                            handle=tuple(tuple(point.handle_type for point in curve.points) for curve in mapping.curves),
                            clipped=mapping.use_clip,
                            extend=mapping.extend,
                            tone=mapping.tone,
                            black_level=mapping.black_level[:],
                            white_level=mapping.white_level[:],
                        )
                    )
                case _:
                    return Error(Fault.of(Reason.ABSENT, mapping, member="curves"))

        return _mapping(live).bind(captured)

    @override
    def applied_to(self, live: bpy.types.Node | bpy.types.CurveMapping | bpy.types.NodeSocketClosure | bpy.types.NodeTreeInterfaceSocketClosure, /) -> Outcome[None]:
        return _mapping(live).bind(self._apply)

    def _apply(self, mapping: bpy.types.CurveMapping, /) -> Outcome[None]:
        handles = tuple((self.handle,) * len(points) for points in self.maps) if isinstance(self.handle, str) else self.handle
        try:
            for curve, points, modes in zip(mapping.curves, self.maps, handles, strict=True):
                for x, y in points[len(curve.points) :]:
                    curve.points.new(x, y)
                for _ in range(len(curve.points) - len(points)):
                    curve.points.remove(curve.points[-1])
                for point, (x, y), mode in zip(curve.points, points, modes, strict=True):
                    point.location.x, point.location.y = x, y
                    point.handle_type = mode
            for x_min, y_min, x_max, y_max in self.clip.to_list():
                mapping.clip_max_x, mapping.clip_max_y = max(x_max, mapping.clip_min_x), max(y_max, mapping.clip_min_y)
                mapping.clip_min_x, mapping.clip_min_y = x_min, y_min
                mapping.clip_max_x, mapping.clip_max_y = x_max, y_max
                mapping.reset_view()
            mapping.extend = self.extend
            if self.tone is not None:
                mapping.tone = self.tone
            if self.black_level is not None:
                mapping.black_level = Color(self.black_level)
            if self.white_level is not None:
                mapping.white_level = Color(self.white_level)
            mapping.use_clip = self.clipped
            mapping.update()
        except (RuntimeError, TypeError, ValueError) as error:
            return Error(Fault.of(HostReason.REFUSED, mapping, error))
        return Ok(None)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _mapping(live: bpy.types.Node | bpy.types.CurveMapping | bpy.types.NodeSocketClosure | bpy.types.NodeTreeInterfaceSocketClosure, /) -> Outcome[bpy.types.CurveMapping]:
    match live:
        case bpy.types.CurveMapping():
            return Ok(live)
        case bpy.types.NodeSocketClosure() | bpy.types.NodeTreeInterfaceSocketClosure():
            return option.of_optional(live.curve_mapping if live.closure_type in {"FLOAT_CURVE", "VECTOR_CURVES", "RGB_CURVES"} else None).to_result_with(
                partial(Fault.of, Reason.ABSENT, live, member="curve_mapping")
            )
        case _:
            return struct_at(live, ("mapping",), bpy.types.CurveMapping).to_result_with(partial(Fault.of, Reason.ABSENT, live, member="mapping"))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CurveAxes", "CurvePoints", "Handle", "Points"]
