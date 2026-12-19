"""Editor-owned Blender node content."""

from abc import abstractmethod
from collections.abc import Callable, Iterable, Mapping
from contextlib import ExitStack
from functools import partial
from typing import Literal, override, Self

import bpy
from expression import Error, NOTHING, Ok, Option, Some
from mathutils import Color
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.records.faults import completed, Fault, Outcome, Reason
from rasm.records.fields import Unit
from rasm.records.stores import content_hash, ContentHash

from ..data.ids.ownership import Mark
from ..data.lifecycle.identity import Identity
from ..data.rna.descriptors import Descriptor, Value, written
from ..data.rna.paths import RnaPath, Struct, struct_at
from ..errors import HostReason

# --- [TYPES] --------------------------------------------------------------------------------

type Points = tuple[tuple[float, float], ...]
type Handle = Literal["AUTO", "AUTO_CLAMPED", "VECTOR"]

# --- [MODELS] -------------------------------------------------------------------------------


class Content(msgspec.Struct, frozen=True, kw_only=True):
    """Native node content whose state extends beyond member assignments."""

    @property
    def digest_form(self) -> object:
        """Builtin form included in expression identity."""
        return msgspec.to_builtins(self, enc_hook=str)

    @abstractmethod
    def holds(self, live: bpy.types.Node, identity: Identity, /) -> Outcome[bool]:
        """Whether the live node holds this content."""

    @abstractmethod
    def write(self, live: bpy.types.Node, identity: Identity, /, *, scope: Option[ExitStack] = NOTHING) -> Outcome[None]:
        """Writes live content, assigning any new data-blocks to the supplied scope."""

    def reconcile(self, live: bpy.types.Node, identity: Identity, /, *, scope: Option[ExitStack], rollback: ExitStack) -> Outcome[bool]:
        """Applies a changed declaration, preserving content already in place."""

        def change() -> Outcome[bool]:
            for mark in Mark.read(identity, live).to_list():
                rollback.callback(mark.write, identity, live)
            return self._edit(live, identity, scope, rollback).map(lambda _: True)

        return self.holds(live, identity).bind(lambda held: Ok(False) if held else change())

    def _edit(self, live: bpy.types.Node, identity: Identity, scope: Option[ExitStack], rollback: ExitStack, /) -> Outcome[None]:
        path = ("image",)
        for holder, descriptor in Descriptor.located(live, path, bpy.types.PointerProperty).to_option().to_list():
            rollback.callback(written, live, path, descriptor.live(holder))
        return self.write(live, identity, scope=scope)


class ItemContent(Content, frozen=True, kw_only=True):
    """Content with semantic addresses for native sockets."""

    @abstractmethod
    def sockets(self, live: bpy.types.Node, identity: Identity, /) -> Mapping[str, str]:
        """Socket identifiers by semantic address."""

    def directed_sockets(self, live: bpy.types.Node, identity: Identity, /) -> Mapping[bool, Mapping[str, str]]:
        """Socket identifiers by declaration address, separated by native direction."""
        shared = self.sockets(live, identity)
        return {False: shared, True: shared}


class Edited(Content, frozen=True, kw_only=True):
    """Content that preserves subsequent editor changes until its declaration changes."""

    @abstractmethod
    def applied_to(self, live: bpy.types.Node, /) -> Outcome[None]:
        """Applies the declaration to the native editor."""

    @classmethod
    @abstractmethod
    def read(cls, live: bpy.types.Node, /) -> Outcome[Self]:
        """Captures the editor's native content."""

    @override
    def holds(self, live: bpy.types.Node, identity: Identity, /) -> Outcome[bool]:
        return Ok(Mark.read(identity, live).bind(lambda mark: mark.content) == Some(content_hash(type(self), self)))

    @override
    def write(self, live: bpy.types.Node, identity: Identity, /, *, scope: Option[ExitStack] = NOTHING) -> Outcome[None]:
        return self.applied_to(live).bind(lambda _: stamped_mark(identity, live, Some(content_hash(type(self), self))))

    @override
    def _edit(self, live: bpy.types.Node, identity: Identity, scope: Option[ExitStack], rollback: ExitStack, /) -> Outcome[None]:
        def restore(prior: Self) -> Outcome[None]:
            rollback.callback(prior.applied_to, live)
            return self.write(live, identity, scope=scope)

        return self.read(live).bind(restore)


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
    def read(cls, live: bpy.types.Node, /) -> Outcome[Self]:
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
    def applied_to(self, live: bpy.types.Node, /) -> Outcome[None]:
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


# --- [OPERATIONS] ---------------------------------------------------------------------------


def applied_changes(changes: Iterable[Outcome[bool]], /) -> Outcome[bool]:
    return completed(changes).map(any)


def written_member(rollback: ExitStack, holder: Callable[[], Outcome[Struct]], path: RnaPath, value: Value | Struct, /) -> Outcome[bool]:
    def retained(previous: Value | Struct) -> None:
        rollback.callback(lambda: holder().bind(lambda live: written(live, path, previous)))

    return holder().bind(lambda live: written(live, path, value)).map(lambda previous: previous.map(retained).is_some())


def _ramp(holder: bpy.types.Node | bpy.types.Texture, /) -> Outcome[bpy.types.ColorRamp]:
    return struct_at(holder, ("color_ramp",), bpy.types.ColorRamp).to_result_with(partial(Fault.of, Reason.ABSENT, holder, member="color_ramp"))


def _mapping(live: bpy.types.Node, /) -> Outcome[bpy.types.CurveMapping]:
    return struct_at(live, ("mapping",), bpy.types.CurveMapping).to_result_with(partial(Fault.of, Reason.ABSENT, live, member="mapping"))


def stamped_mark(identity: Identity, live: bpy.types.Node, content: Option[ContentHash]) -> Outcome[None]:
    """Updates the declaration stamp on an owned node."""
    return (
        Mark
        .read(identity, live)
        .to_result_with(partial(Fault.of, Reason.ABSENT, live, member=identity.manifest.id))
        .bind(lambda mark: msgspec.structs.replace(mark, content=content).write(identity, live))
    )


__all__ = ["Content", "CurveAxes", "CurvePoints", "ItemContent", "Points", "Ramp", "Stop"]
