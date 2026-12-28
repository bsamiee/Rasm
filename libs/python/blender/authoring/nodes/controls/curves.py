"""Native curve maps, their clipping, and coordinate transforms."""

from collections.abc import Mapping
from contextlib import ExitStack
from types import MappingProxyType
from typing import Literal, override

import bpy
from expression import NOTHING, Option, Some
import msgspec

from rasm.datablocks.rna.availability import find_struct
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.structs import BpyStruct
from rasm.datablocks.rna.values import Value
from rasm.nodes.graphs.content import Edited
from rasm.records.faults import Outcome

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

    editor = bpy.types.CurveMapping
    closures = MappingProxyType({"FLOAT_CURVE": 1, "VECTOR_CURVES": 3, "RGB_CURVES": 4})
    maps: tuple[Points, *tuple[Points, ...]]
    clip: Option[tuple[float, float, float, float]] = NOTHING
    handle: Handle | tuple[tuple[Handle, ...], ...] = "VECTOR"
    clipped: bool = False
    extend: Literal["HORIZONTAL", "EXTRAPOLATED"] = "EXTRAPOLATED"
    tone: Literal["STANDARD", "FILMLIKE"] | None = None
    black_level: tuple[float, ...] | None = None
    white_level: tuple[float, ...] | None = None

    @staticmethod
    def read(holder: BpyStruct, /) -> "Outcome[CurvePoints]":
        """Captures the points, handles and clipping of every curve the holder uses."""
        used = CurvePoints.closures.get(holder.closure_type) if isinstance(holder, bpy.types.NodeSocketClosure | bpy.types.NodeTreeInterfaceSocketClosure) else None

        def captured(mapping: bpy.types.CurveMapping) -> CurvePoints:
            curves = mapping.curves[:used]
            first, *rest = (tuple((point.location.x, point.location.y) for point in curve.points) for curve in curves)
            return CurvePoints(
                maps=(first, *rest),
                clip=Some((mapping.clip_min_x, mapping.clip_min_y, mapping.clip_max_x, mapping.clip_max_y)),
                handle=tuple(tuple(point.handle_type for point in curve.points) for curve in curves),
                clipped=mapping.use_clip,
                extend=mapping.extend,
                tone=mapping.tone,
                black_level=mapping.black_level[:],
                white_level=mapping.white_level[:],
            )

        return find_struct(holder, bpy.types.CurveMapping).map(captured)

    @property
    @override
    def members(self) -> Mapping[str, Value]:
        limits = (dict(zip(("clip_min_x", "clip_min_y", "clip_max_x", "clip_max_y"), clip, strict=True)) for clip in self.clip.to_list())
        return {**super().members, "use_clip": self.clipped, **next(limits, {})}

    @property
    @override
    def points(self) -> Mapping[RnaPath, tuple[Mapping[str, Value], ...]]:
        """Points of every map, deselected because clipping moves a selected point."""
        handles = tuple((self.handle,) * len(points) for points in self.maps) if isinstance(self.handle, str) else self.handle
        return {
            ("curves", index, "points"): tuple({"location": point, "handle_type": handle, "select": False} for point, handle in zip(points, modes, strict=True))
            for index, (points, modes) in enumerate(zip(self.maps, handles, strict=True))
        }

    @override
    def drawn(self, holder: BpyStruct, rollback: ExitStack, /) -> Outcome[None]:
        return super().drawn(holder, rollback).bind(lambda _: find_struct(holder, bpy.types.CurveMapping)).map(lambda mapping: mapping.reset_view())


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CurveAxes", "CurvePoints", "Handle", "Points"]
