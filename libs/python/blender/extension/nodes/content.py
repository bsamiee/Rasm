"""Node content with native editors, image sources, and generated pixels."""

from abc import abstractmethod
from collections.abc import Callable, Mapping
from functools import partial
from pathlib import Path
from typing import override, Self

import bpy
from expression import Error, NOTHING, Ok, Option, Some
from expression.extra.result import catch
import msgspec
import msgspec.structs
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.imaging.color.processors import called, color_space
from rasm.records.faults import Fault, Outcome, paired, Reason
from rasm.records.fields import Unit
from rasm.records.stores import content_hash, ContentHash
from rasm.records.trees import Owner, Tree

from ..data.ids.images import filled, loaded, Tag
from ..data.ids.ownership import kept_block, Mark, Ownership
from ..data.lifecycle.identity import Identity
from ..data.rna.descriptors import differing, Value, written
from ..data.rna.paths import rna_definition, RnaPath, struct_at
from ..data.rna.snapshots import assigned, Snapshot
from ..errors import HostReason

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
    """`ColorRampElement` position and color, written at alpha 1."""

    position: Unit
    color: tuple[float, float, float]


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
            return tuple(Stop(position=position, color=(red, green, blue)) for position, (red, green, blue, _) in zip(positions.tolist(), colors.tolist()))

        return ramp_of(live).map(lambda ramp: cls(stops=stops(ramp), interpolation=ramp.interpolation, color_mode=ramp.color_mode, hue_interpolation=ramp.hue_interpolation))

    @property
    def table(self) -> NDArray[numpy.float32]:
        """Stops as float32 rows of position and RGB in position order."""
        return numpy.array(sorted((stop.position, *stop.color) for stop in self.stops), dtype=numpy.float32)

    def applied(self, ramp: bpy.types.ColorRamp) -> Outcome[None]:
        """Writes members and elements by position onto a host ramp, adding and removing elements to the stop count."""
        elements: tuple[RnaPath, ...] = tuple(("elements", index) for index in range(len(self.stops)))
        tree: Tree[Value, RnaPath, RnaPath] = Tree(
            roots=((),),
            rows=(
                ((), Owner(rows=((("interpolation",), self.interpolation), (("color_mode",), self.color_mode), (("hue_interpolation",), self.hue_interpolation)), children=(("elements",),))),
                (("elements",), Owner(children=elements)),
                *((key, Owner[Value, RnaPath, RnaPath](rows=((("position",), position), (("color",), (*color, 1.0))))) for key, (position, *color) in zip(elements, self.table.tolist())),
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
    """Curve map points with view bounds and evaluation clipping, `handle` a `CurveMapPoint.handle_type` identifier."""

    maps: tuple[Points, *tuple[Points, ...]]
    clip: Option[tuple[float, float, float, float]] = NOTHING
    handle: str = "VECTOR"
    clipped: bool = False

    @classmethod
    @override
    def read(cls, live: bpy.types.Node, /) -> Outcome[Self]:
        """Reads the points of every curve the node's mapping holds, its view bounds and clipping, and the handle of its first point."""

        def held(mapping: bpy.types.CurveMapping) -> Outcome[Self]:
            match tuple(tuple((point.location.x, point.location.y) for point in curve.points) for curve in mapping.curves):
                case (first, *rest) if first:
                    return Ok(
                        cls(
                            maps=(first, *rest),
                            clip=Some((mapping.clip_min_x, mapping.clip_min_y, mapping.clip_max_x, mapping.clip_max_y)),
                            handle=mapping.curves[0].points[0].handle_type,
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
        bounds = self.clip.map(lambda span: tuple(zip((("clip_min_x",), ("clip_min_y",), ("clip_max_x",), ("clip_max_y",)), span))).default_value(())
        return Tree(
            roots=(("mapping",),),
            rows=(
                (("mapping",), Owner(rows=((("use_clip",), self.clipped), (("extend",), "EXTRAPOLATED"), *bounds), children=(("mapping", "curves"),))),
                (("mapping", "curves"), Owner(children=tuple(curves))),
                *((curve, Owner[Value, RnaPath, RnaPath](children=((*curve, "points"),))) for curve in curves),
                *(((*curve, "points"), Owner[Value, RnaPath, RnaPath](children=keys[curve])) for curve in curves),
                *((key, Owner[Value, RnaPath, RnaPath](rows=((("location",), point), (("handle_type",), self.handle)))) for curve, points in curves.items() for key, point in zip(keys[curve], points)),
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


class ImageFrames(msgspec.Struct, frozen=True, kw_only=True):
    """Frame window of image users and compositor image nodes, each field the member it writes."""

    frame_start: int
    frame_duration: int
    frame_offset: int

    @property
    def members(self) -> dict[RnaPath, Value]:
        """Frame fields by the member path each writes."""
        return {(name,): value for name, value in msgspec.structs.asdict(self).items()}


def image_tag(tag: Tag) -> Outcome[Tag]:
    """Resolves OCIO roles, aliases and interop identifiers to the canonical name Blender stores on an image."""
    return tag.space.map(
        lambda name: called(PyOpenColorIO.GetCurrentConfig, name).bind(lambda config: color_space(config, name)).map(lambda space: msgspec.structs.replace(tag, space=Some(space.getName())))
    ).default_value(Ok(tag))


class Loaded(Content, frozen=True, kw_only=True):
    """Image file or sequence a node shows."""

    path: Path
    tag: Tag = Tag()
    frames: Option[ImageFrames] = NOTHING

    @override
    def holds(self, live: bpy.types.Node, identity: Identity, /) -> Outcome[bool]:
        def shown(image: bpy.types.Image) -> Outcome[bool]:
            path = Path(bpy.path.abspath(image.filepath, library=image.library)).resolve()
            return image_tag(self.tag).map(lambda tag: path == Path(bpy.path.abspath(str(self.path))).resolve() and not differing(image, tag.members()))

        return paired(
            self.frames.map(lambda want: framed_holder(live).map(lambda user: not differing(user, want.members))).default_value(Ok(True)),
            struct_at(live, ("image",), bpy.types.Image).map(shown).default_value(Ok(False)),
        ).map(all)

    @override
    def write(self, live: bpy.types.Node, identity: Identity, /) -> Outcome[None]:
        return (
            image_tag(self.tag)
            .bind(partial(loaded, str(self.path)))
            .bind(lambda image: written(live, ("image",), image))
            .bind(lambda _: self.frames.map(lambda want: framed_holder(live).bind(lambda user: assigned(user, want.members))).default_value(Ok(None)))
        )


class Generated(Content, frozen=True, kw_only=True, eq=False):
    """Packed image generated from a plane, built once per content hash and owned for one purpose."""

    ownership: Ownership[bpy.types.Image]
    content: ContentHash
    name: str
    plane: Callable[[], Outcome[Option[NDArray[numpy.float32]]]]
    tag: Tag = Tag()

    def made(self, identity: Identity, *, of: Option[bpy.types.ID] = NOTHING) -> Outcome[Option[bpy.types.Image]]:
        """Reuses the equal-content image before reading the plane, else packs the plane into a new image."""
        return self.context_hash().bind(lambda digest: self.made_with(identity, digest, of))

    @property
    @override
    def digest_form(self) -> object:
        """Ownership key, content hash, name, and requested reading, without reading the plane."""
        return (self.ownership.key, self.content, self.name, self.tag)

    @override
    def holds(self, live: bpy.types.Node, identity: Identity, /) -> Outcome[bool]:
        return self.context_hash().map(
            lambda digest: (
                struct_at(live, ("image",), bpy.types.Image)
                .map(lambda image: Mark.read(identity, image) == Some(Mark(key=self.ownership.key, content=Some(digest))))
                .default_with(lambda: Mark.read(identity, live).map(lambda mark: mark.content == Some(digest)).default_value(value=False))
            )
        )

    @override
    def write(self, live: bpy.types.Node, identity: Identity, /) -> Outcome[None]:
        return self.context_hash().bind(
            lambda digest: self.made_with(identity, digest, NOTHING).bind(
                lambda image: written(live, ("image",), image.to_optional()).bind(lambda _: stamped_mark(identity, live, Some(digest) if image.is_none() else NOTHING))
            )
        )

    def context_hash(self) -> Outcome[ContentHash]:
        """Captures the native configuration and hashes its identity with requested content and reading."""
        return called(PyOpenColorIO.GetCurrentConfig, self.name).bind(lambda config: called(config.getCacheID, self.name).map(lambda cache: content_hash(type(self), self.digest_form, cache)))

    def made_with(self, identity: Identity, content: ContentHash, of: Option[bpy.types.ID]) -> Outcome[Option[bpy.types.Image]]:
        """Reuses or packs pixels under one captured configuration and content identity."""

        def built(values: NDArray[numpy.float32]) -> Outcome[bpy.types.Image]:
            height, width, channels = values.shape
            return kept_block(
                catch(bpy.data.images.new, exception=RuntimeError)(self.name, width, height, alpha=channels == 4, float_buffer=True).map_error(partial(Fault.of, HostReason.REFUSED, self.name)),
                lambda image: (
                    image_tag(self.tag)
                    .bind(lambda tag: tag.applied(image))
                    .bind(lambda _: filled(image, values))
                    .bind(lambda _: catch(image.pack, exception=RuntimeError)().map_error(partial(Fault.of, HostReason.REFUSED, image)))
                    .map(lambda _: image)
                ),
            )

        def owned_image(values: NDArray[numpy.float32]) -> Outcome[Option[bpy.types.Image]]:
            return built(values).bind(lambda image: self.ownership.owned(identity, image, of=of, content=Some(content))).map(Some)

        return (
            self.ownership
            .reused(identity, of=of, content=Some(content))
            .map(lambda image: Ok(Some(image)))
            .default_with(lambda: self.plane().bind(lambda values: values.map(owned_image).default_value(Ok(NOTHING))))
        )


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


def framed_holder(live: bpy.types.Node) -> Outcome[bpy.types.ImageUser | bpy.types.CompositorNodeImage]:
    """Frame window holder, compositor image node itself or shader image node `image_user`."""
    match live:
        case bpy.types.CompositorNodeImage():
            return Ok(live)
        case bpy.types.ShaderNodeTexImage() | bpy.types.ShaderNodeTexEnvironment():
            return Ok(live.image_user)
        case _:
            return Error(Fault.of(Reason.ABSENT, live, member="image_user"))


# --- [EXPORTS] ------------------------------------------------------------------------------

__all__ = ["Content", "CurveAxes", "CurvePoints", "Edited", "Generated", "ImageFrames", "ItemContent", "Loaded", "Points", "Ramp", "Stop"]
