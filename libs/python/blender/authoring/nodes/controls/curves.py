"""Native curve maps, their clipping, and coordinate transforms."""

from collections.abc import Mapping
from contextlib import ExitStack
from functools import partial
from typing import ClassVar, Literal, override, Self, TYPE_CHECKING

import bpy
from expression import NOTHING, Option, Some
import msgspec

from rasm.datablocks.rna.paths import RnaPath, Struct
from rasm.datablocks.rna.values import Value
from rasm.nodes.graphs.content import Edited
from rasm.records.faults import Outcome, typed

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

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

    editor: ClassVar[type[Struct]] = bpy.types.CurveMapping
    maps: tuple[Points, *tuple[Points, ...]]
    clip: Option[tuple[float, float, float, float]] = NOTHING
    handle: Handle | tuple[tuple[Handle, ...], ...] = "VECTOR"
    clipped: bool = False
    extend: Literal["HORIZONTAL", "EXTRAPOLATED"] = "EXTRAPOLATED"
    tone: Literal["STANDARD", "FILMLIKE"] | None = None
    black_level: tuple[float, ...] | None = None
    white_level: tuple[float, ...] | None = None

    @classmethod
    def read(cls, holder: Struct, /) -> Outcome[Self]:
        """Captures the points, handles and clipping of every native curve."""

        def captured(mapping: bpy.types.CurveMapping) -> Self:
            first, *rest = (tuple((point.location.x, point.location.y) for point in curve.points) for curve in mapping.curves)
            return cls(
                maps=(first, *rest),
                clip=Some((mapping.clip_min_x, mapping.clip_min_y, mapping.clip_max_x, mapping.clip_max_y)),
                handle=tuple(tuple(point.handle_type for point in curve.points) for curve in mapping.curves),
                clipped=mapping.use_clip,
                extend=mapping.extend,
                tone=mapping.tone,
                black_level=mapping.black_level[:],
                white_level=mapping.white_level[:],
            )

        return cls.held(holder).bind(partial(typed, bpy.types.CurveMapping, holder)).map(captured)

    @property
    @override
    def closure_type(self) -> "rna_enums.SocketClosureTypeItems":
        match self.maps:
            case (_,):
                return "FLOAT_CURVE"
            case (_, _, _):
                return "VECTOR_CURVES"
            case _:
                return "RGB_CURVES"

    @property
    @override
    def members(self) -> Mapping[str, Value]:
        levels = {"tone": self.tone, "black_level": self.black_level, "white_level": self.white_level}
        limits = {name: value for clip in self.clip.to_list() for name, value in zip(("clip_min_x", "clip_min_y", "clip_max_x", "clip_max_y"), clip, strict=True)}
        return {"extend": self.extend, "use_clip": self.clipped, **limits, **{name: level for name, level in levels.items() if level is not None}}

    @property
    @override
    def points(self) -> Mapping[RnaPath, tuple[Mapping[str, Value], ...]]:
        handles = tuple((self.handle,) * len(points) for points in self.maps) if isinstance(self.handle, str) else self.handle
        return {
            ("curves", index, "points"): tuple({"location": point, "handle_type": handle} for point, handle in zip(points, modes, strict=True))
            for index, (points, modes) in enumerate(zip(self.maps, handles, strict=True))
        }

    @override
    def drawn(self, holder: Struct, rollback: ExitStack, /) -> Outcome[None]:
        return super().drawn(holder, rollback).bind(lambda _: self.held(holder)).bind(partial(typed, bpy.types.CurveMapping, holder)).map(bpy.types.CurveMapping.reset_view)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CurveAxes", "CurvePoints", "Handle", "Points"]
