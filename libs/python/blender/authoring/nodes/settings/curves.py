"""Curve maps and color ramps, and the nodes that hold them."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from types import MappingProxyType
from typing import Annotated, Final, Literal, override, TYPE_CHECKING

import bpy
from expression import Some
import msgspec

from rasm.datablocks.rna.structs import BpyStruct, find_struct
from rasm.datablocks.rna.values import Value
from rasm.nodes.expressions.values import Expr, Input
from rasm.nodes.settings.contents import EditorSettings
from rasm.records.faults import Outcome
from rasm.records.fields import Unit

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


class CurvePoints(EditorSettings, frozen=True, kw_only=True):
    """Curve maps, clipping, endpoint extension, and per-point interpolation."""

    editor = bpy.types.CurveMapping
    closures = MappingProxyType({"FLOAT_CURVE": 1, "VECTOR_CURVES": 3, "RGB_CURVES": 4})
    maps: Annotated[tuple[Points, ...], msgspec.Meta(min_length=1)]
    clip: tuple[float, float, float, float] | None = None
    handle: Handle | tuple[tuple[Handle, ...], ...] = "VECTOR"
    clipped: bool = False
    extend: Literal["HORIZONTAL", "EXTRAPOLATED"] = "EXTRAPOLATED"
    tone: Literal["STANDARD", "FILMLIKE"] | None = None
    black_level: tuple[float, ...] | None = None
    white_level: tuple[float, ...] | None = None

    @classmethod
    @override
    def read(cls, holder: BpyStruct, closure_type: "rna_enums.SocketClosureTypeItems | None" = None, /) -> "Outcome[CurvePoints]":
        """Captures the points, handles and clipping of every curve the holder uses, a closure socket's own kind deciding where none is given."""
        kind = holder.closure_type if closure_type is None and isinstance(holder, bpy.types.NodeSocketClosure | bpy.types.NodeTreeInterfaceSocketClosure) else closure_type
        used = None if kind is None else cls.closures.get(kind)

        def captured(mapping: bpy.types.CurveMapping) -> CurvePoints:
            curves = mapping.curves[:used]
            return CurvePoints(
                maps=tuple(tuple((point.location.x, point.location.y) for point in curve.points) for curve in curves),
                clip=(mapping.clip_min_x, mapping.clip_min_y, mapping.clip_max_x, mapping.clip_max_y),
                handle=tuple(tuple(point.handle_type for point in curve.points) for curve in curves),
                clipped=mapping.use_clip,
                extend=mapping.extend,
                tone=mapping.tone,
                black_level=mapping.black_level[:],
                white_level=mapping.white_level[:],
            )

        return find_struct(holder, bpy.types.CurveMapping).map(captured)

    def node(self, value: Input, /, *, factor: Input[float] = 1.0) -> Expr:
        """Builds the Float, Vector or RGB Curves node its maps fill, over a value and at a factor."""
        kind, shape = _NODES[self.closure_type]
        return msgspec.structs.replace(Expr.of(kind, factor, value, socket_type=shape), content=Some(self))

    @property
    @override
    def members(self) -> Mapping[str, Value]:
        limits = {} if self.clip is None else dict(zip(("clip_min_x", "clip_min_y", "clip_max_x", "clip_max_y"), self.clip, strict=True))
        return {**super().members, "use_clip": self.clipped, **limits}

    @property
    @override
    def points(self) -> Mapping[str, tuple[Mapping[str, Value], ...]]:
        """Points of every map, deselected because clipping moves a selected point."""
        handles = tuple((self.handle,) * len(points) for points in self.maps) if isinstance(self.handle, str) else self.handle
        return {
            f"curves[{index}].points": tuple({"location": point, "handle_type": handle, "select": False} for point, handle in zip(points, modes, strict=True))
            for index, (points, modes) in enumerate(zip(self.maps, handles, strict=True))
        }

    @override
    def drawn(self, holder: Callable[[], Outcome[BpyStruct]], rollback: ExitStack, /) -> Outcome[bool]:
        def framed() -> Outcome[None]:
            return holder().bind(lambda live: find_struct(live, bpy.types.CurveMapping)).map(lambda mapping: mapping.reset_view())

        return super().drawn(holder, rollback).bind(lambda changed: framed().map(lambda _: changed))


_NODES: Final[Mapping[object, tuple[type[bpy.types.Node], type[bpy.types.NodeSocket]]]] = MappingProxyType({
    "FLOAT_CURVE": (bpy.types.ShaderNodeFloatCurve, bpy.types.NodeSocketFloat),
    "VECTOR_CURVES": (bpy.types.ShaderNodeVectorCurve, bpy.types.NodeSocketVector),
    "RGB_CURVES": (bpy.types.ShaderNodeRGBCurve, bpy.types.NodeSocketColor),
})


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
    def points(self) -> Mapping[str, tuple[Mapping[str, Value], ...]]:
        return {"elements": tuple({"position": stop.position, "color": (*stop.color, stop.alpha)} for stop in sorted(self.stops, key=lambda stop: stop.position))}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ColorRamp", "ColorStop", "CurveAxes", "CurvePoints", "Handle", "Points"]
