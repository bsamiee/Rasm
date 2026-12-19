"""Node content with native editors, image sources, and generated pixels."""

from abc import abstractmethod
from collections.abc import Mapping
from typing import override, Self

import bpy
from expression import Error, NOTHING, Ok, Option, Some
import msgspec
import msgspec.structs
import numpy
from numpy.typing import NDArray

from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Unit
from rasm.records.stores import content_hash, ContentHash
from rasm.records.trees import Owner, Tree

from ..data.ids.ownership import Mark
from ..data.lifecycle.identity import Identity
from ..data.rna.descriptors import Value
from ..data.rna.paths import rna_definition, RnaPath, struct_at
from ..data.rna.snapshots import Snapshot

# --- [TYPES] --------------------------------------------------------------------------------

type Points = tuple[tuple[float, float], ...]

# --- [MODELS] -------------------------------------------------------------------------------


class Content(msgspec.Struct, frozen=True, kw_only=True):
    """Node content a node's own members cannot state (ramp stops, curve points, images, groups, menu items, zone items, file output items), each case writing and reading itself."""

    @property
    def digest_form(self) -> object:
        """Builtin form the lowering digest reads."""
        return msgspec.to_builtins(self, enc_hook=str)

    @abstractmethod
    def holds(self, live: bpy.types.Node, identity: Identity, /) -> Outcome[bool]:
        """Whether the live node holds this content."""

    @abstractmethod
    def write(self, live: bpy.types.Node, identity: Identity, /) -> Outcome[None]:
        """Writes this content onto the live node."""


class ItemContent(Content, frozen=True, kw_only=True):
    """Node content whose items add sockets that links and values address by item key or item name."""

    @abstractmethod
    def sockets(self, live: bpy.types.Node, identity: Identity, /) -> Mapping[str, str]:
        """Socket identifiers by the item key or item name the content addresses them through."""

    def directed_sockets(self, live: bpy.types.Node, identity: Identity, /) -> Mapping[bool, Mapping[str, str]]:
        """Socket identifiers keyed by alias per socket direction (`False` for inputs, `True` for outputs)."""
        shared = self.sockets(live, identity)
        return {False: shared, True: shared}

    def positions(self, live: bpy.types.Node, identity: Identity, /) -> Mapping[bool, Mapping[int, str]]:
        """Native item identifiers the write retains, by enabled position per output side.

        Raises:
            NotImplementedError: For a case whose sockets follow a group interface in place of native items.
        """
        raise NotImplementedError(type(self).__name__)


class Edited(Content, frozen=True, kw_only=True):
    """Node content a node editor edits in place, rewritten when its record changes, `read` returning editor edits."""

    @classmethod
    def read(cls, live: bpy.types.Node, /) -> Outcome[Self]:
        """Reads the content a live node holds, editor edits included."""
        raise NotImplementedError(cls.__name__)

    @override
    def holds(self, live: bpy.types.Node, identity: Identity, /) -> Outcome[bool]:
        """Whether the live node last took this content, edits made since in its editor kept."""
        return Ok(Mark.read(identity, live).bind(lambda mark: mark.content) == Some(content_hash(type(self), self)))

    def stamped(self, live: bpy.types.Node, identity: Identity, /) -> Outcome[None]:
        """Marks the live node as having last taken this content, after a write."""
        return stamped_mark(identity, live, Some(content_hash(type(self), self)))


class Stop(msgspec.Struct, frozen=True, kw_only=True):
    """Native color-ramp stop with a position and all four color components."""

    position: Unit
    color: tuple[float, float, float]
    alpha: Unit = 1.0


class Ramp(Edited, frozen=True, kw_only=True):
    """`ColorRamp` elements and interpolation members holding host identifiers."""

    stops: tuple[Stop, ...] = (Stop(position=0.0, color=(0.0, 0.0, 0.0)), Stop(position=1.0, color=(1.0, 1.0, 1.0)))
    interpolation: str = "LINEAR"
    color_mode: str = "RGB"
    hue_interpolation: str = "NEAR"

    @classmethod
    @override
    def read(cls, live: bpy.types.Node | bpy.types.Texture, /) -> Outcome[Self]:
        """Reads elements in host order through `foreach_get` with the interpolation members of the ramp a node or texture holds."""

        def stops(ramp: bpy.types.ColorRamp) -> tuple[Stop, ...]:
            positions, colors = numpy.empty(len(ramp.elements), dtype=numpy.float32), numpy.empty((len(ramp.elements), 4), dtype=numpy.float32)
            ramp.elements.foreach_get("position", positions)
            ramp.elements.foreach_get("color", colors.reshape(-1))
            return tuple(Stop(position=position, color=(red, green, blue), alpha=alpha) for position, (red, green, blue, alpha) in zip(positions.tolist(), colors.tolist()))

        return ramp_of(live).map(lambda ramp: cls(stops=stops(ramp), interpolation=ramp.interpolation, color_mode=ramp.color_mode, hue_interpolation=ramp.hue_interpolation))

    @property
    def table(self) -> NDArray[numpy.float32]:
        """Stops as float32 rows of position and RGBA in stable position order."""
        return numpy.array([(stop.position, *stop.color, stop.alpha) for stop in sorted(self.stops, key=lambda stop: stop.position)], dtype=numpy.float32)

    def applied(self, ramp: bpy.types.ColorRamp) -> Outcome[None]:
        """Writes members and elements by position onto a host ramp, adding and removing elements to the stop count."""
        elements: tuple[RnaPath, ...] = tuple(("elements", index) for index in range(len(self.stops)))
        tree: Tree[Value, RnaPath, RnaPath] = Tree(
            roots=((),),
            rows=(
                ((), Owner(rows=((("interpolation",), self.interpolation), (("color_mode",), self.color_mode), (("hue_interpolation",), self.hue_interpolation)), children=(("elements",),))),
                (("elements",), Owner(children=elements)),
                *((key, Owner[Value, RnaPath, RnaPath](rows=((("position",), position), (("color",), tuple(color))))) for key, (position, *color) in zip(elements, self.table.tolist())),
            ),
        )
        return Snapshot(struct=bpy.types.ColorRamp.__name__, tree=tree).apply(ramp).outcome

    @override
    def write(self, live: bpy.types.Node, identity: Identity, /) -> Outcome[None]:
        return ramp_of(live).bind(self.applied).bind(lambda _: self.stamped(live, identity))


class CurveAxes(msgspec.Struct, frozen=True, kw_only=True):
    """Record curve placed in its node's own axes, the shown height `scale * y + slope * x + offset`."""

    scale: float = 1.0
    slope: float = 0.0
    offset: float = 0.0

    def shown(self, x: float, y: float) -> float:
        """Returns node height of record point."""
        return self.scale * y + self.slope * x + self.offset

    def held(self, x: float, y: float) -> float:
        """Returns record height of node point."""
        return (y - self.slope * x - self.offset) / self.scale


class CurvePoints(Edited, frozen=True, kw_only=True):
    """Curve map points with view bounds, clipping and shared or per-point handles."""

    maps: tuple[Points, *tuple[Points, ...]]
    clip: Option[tuple[float, float, float, float]] = NOTHING
    handle: str | tuple[tuple[str, ...], ...] = "VECTOR"
    clipped: bool = False

    @classmethod
    @override
    def read(cls, live: bpy.types.Node, /) -> Outcome[Self]:
        """Reads each curve's points and handles with the native view bounds and clipping."""

        def held(mapping: bpy.types.CurveMapping) -> Outcome[Self]:
            match tuple(tuple((point.location.x, point.location.y) for point in curve.points) for curve in mapping.curves):
                case (first, *rest) if first:
                    return Ok(
                        cls(
                            maps=(first, *rest),
                            clip=Some((mapping.clip_min_x, mapping.clip_min_y, mapping.clip_max_x, mapping.clip_max_y)),
                            handle=tuple(tuple(point.handle_type for point in curve.points) for curve in mapping.curves),
                            clipped=mapping.use_clip,
                        )
                    )
                case _:
                    return Error(Fault.of(Reason.ABSENT, mapping, member="curves"))

        return struct_at(live, ("mapping",), bpy.types.CurveMapping).to_result_with(lambda: Fault.of(Reason.ABSENT, live, member="mapping")).bind(held)

    @property
    def tree(self) -> Tree[Value, RnaPath, RnaPath]:
        """Curve point settings by node RNA path, collections owning items as `Snapshot.capture` reads them."""
        curves: Mapping[RnaPath, Points] = {("mapping", "curves", index): points for index, points in enumerate(self.maps)}
        keys: Mapping[RnaPath, tuple[RnaPath, ...]] = {curve: tuple((*curve, "points", index) for index in range(len(points))) for curve, points in curves.items()}
        handles = tuple((self.handle,) * len(points) for points in self.maps) if isinstance(self.handle, str) else self.handle
        bounds = self.clip.map(lambda span: tuple(zip((("clip_min_x",), ("clip_min_y",), ("clip_max_x",), ("clip_max_y",)), span))).default_value(())
        return Tree(
            roots=(("mapping",),),
            rows=(
                (("mapping",), Owner(rows=((("use_clip",), self.clipped), (("extend",), "EXTRAPOLATED"), *bounds), children=(("mapping", "curves"),))),
                (("mapping", "curves"), Owner(children=tuple(curves))),
                *((curve, Owner[Value, RnaPath, RnaPath](children=((*curve, "points"),))) for curve in curves),
                *(((*curve, "points"), Owner[Value, RnaPath, RnaPath](children=keys[curve])) for curve in curves),
                *(
                    (key, Owner[Value, RnaPath, RnaPath](rows=((("location",), point), (("handle_type",), handle))))
                    for (curve, points), curve_handles in zip(curves.items(), handles, strict=True)
                    for key, point, handle in zip(keys[curve], points, curve_handles, strict=True)
                ),
            ),
        )

    @override
    def write(self, live: bpy.types.Node, identity: Identity, /) -> Outcome[None]:
        def refreshed(_: object) -> Outcome[None]:
            match struct_at(live, ("mapping",), bpy.types.CurveMapping):
                case Some(curves):
                    curves.reset_view()
                    curves.update()
                case _:
                    pass
            return self.stamped(live, identity)

        return Snapshot(struct=rna_definition(live).identifier, tree=self.tree).apply(live).outcome.bind(refreshed)


# --- [OPERATIONS] ---------------------------------------------------------------------------


def ramp_of(holder: bpy.types.Node | bpy.types.Texture) -> Outcome[bpy.types.ColorRamp]:
    """Holder's `color_ramp`, else `absent` fault naming it."""
    return struct_at(holder, ("color_ramp",), bpy.types.ColorRamp).to_result_with(lambda: Fault.of(Reason.ABSENT, holder, member="color_ramp"))


def stamped_mark(identity: Identity, live: bpy.types.Node, content: Option[ContentHash]) -> Outcome[None]:
    """Writes the content stamp of a live node's ownership mark, `absent` fault for an unmarked node."""
    return (
        Mark
        .read(identity, live)
        .map(lambda mark: msgspec.structs.replace(mark, content=content).write(identity, live))
        .default_value(Error(Fault.of(Reason.ABSENT, live, member=identity.manifest.id)))
    )


__all__ = ["Content", "CurveAxes", "CurvePoints", "Edited", "ItemContent", "Points", "Ramp", "Stop"]
