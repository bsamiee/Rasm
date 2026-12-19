"""Desired node graphs, node content, Blender 5.4 zone pairs (Repeat/Closure/Simulation/ForEach) and bundles, and pure expression algebra."""

from collections.abc import Callable, Iterable, Iterator, Mapping
from functools import partial, reduce
from itertools import groupby, starmap
from pathlib import Path
from types import MappingProxyType
from typing import Final, Literal, override, Self, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.imaging.color.processors import called
from rasm.records import accumulated, content_hash, ContentHash, Fault, Outcome, Owner, paired, Reason, Tree, Unit

from ..data.ids.images import filled, loaded, Tag
from ..data.ids.ownership import kept_block, Mark, Ownership
from ..data.lifecycle.identity import Identity, Key
from ..data.rna.descriptors import differing, Value, written
from ..data.rna.paths import rna_definition, RnaPath, struct_at
from ..data.rna.snapshots import assigned, Snapshot
from ..errors import HostReason
from .interface import base_socket, Content, DATA_TYPES, ItemContent, matched_items, MenuItem, MenuItems, node_side_sockets, ordered_items, StructureType

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type Component = Literal["X", "Y", "Z", "Red", "Green", "Blue", "Alpha"]
type GraphTree = bpy.types.CompositorNodeTree | bpy.types.GeometryNodeTree | bpy.types.ShaderNodeTree
type Members = Mapping[str | RnaPath, Value]
type Points = tuple[tuple[float, float], ...]
type Scalar = Expr | End | float
type Term = Expr | End | Value

# --- [CONSTANTS] ------------------------------------------------------------------------

INPUTS: Final[Key] = "inputs"
OUTPUTS: Final[Key] = "outputs"
RESULT: Final[Key] = "result"
BROADCAST_OPS: Final = frozenset({"ADD", "SUBTRACT", "MULTIPLY", "DIVIDE", "POWER"})
SCALAR_SOCKETS: Final = frozenset({bpy.types.NodeSocketFloat, bpy.types.NodeSocketInt, bpy.types.NodeSocketBool})

# --- [MODELS] ---------------------------------------------------------------------------

# --- [CONTENT]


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


class Loaded(Content, frozen=True, kw_only=True):
    """Image file or sequence a node shows."""

    path: Path
    tag: Tag = Tag()
    frames: Option[ImageFrames] = NOTHING

    @override
    def holds(self, live: bpy.types.Node, identity: Identity, /) -> Outcome[bool]:
        def shown(image: bpy.types.Image) -> Outcome[bool]:
            return Ok(Path(bpy.path.abspath(image.filepath, library=image.library)).resolve() == Path(bpy.path.abspath(str(self.path))).resolve() and not differing(image, self.tag.members()))

        return paired(
            self.frames.map(lambda want: framed_holder(live).map(lambda user: not differing(user, want.members))).default_value(Ok(True)),
            struct_at(live, ("image",), bpy.types.Image).map(shown).default_value(Ok(False)),
        ).map(all)

    @override
    def write(self, live: bpy.types.Node, identity: Identity, /) -> Outcome[None]:
        return (
            loaded(str(self.path), self.tag)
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
                    self.tag
                    .applied(image)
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


# --- [ZONES_AND_BUNDLES]


class SocketItem(msgspec.Struct, frozen=True, kw_only=True):
    """Dynamic socket item declared on Blender 5.4 zone outputs, closures, or bundles."""

    name: str
    socket_type: "rna_enums.NodeSocketDataTypeItems"
    structure_type: StructureType = "AUTO"

    @classmethod
    def of(cls, name: str, socket_type: type[bpy.types.NodeSocket], /, *, structure_type: StructureType = "AUTO") -> Self:
        """Builds a dynamic socket item from a Blender `NodeSocket` class."""
        return cls(name=name, socket_type=DATA_TYPES[base_socket(socket_type)], structure_type=structure_type)


class ZoneItems(ItemContent, frozen=True, kw_only=True):
    """Ordered dynamic socket item sections for Blender 5.4 Repeat, Closure, Simulation, ForEach, and Bundle nodes."""

    sections: tuple[tuple[str, tuple[SocketItem, ...]], ...]

    @classmethod
    def of(cls, collection: str, items: Iterable[SocketItem], /) -> Self:
        """Builds a single-section `ZoneItems` for `collection` (e.g. `repeat_items`, `bundle_items`, `state_items`)."""
        return cls(sections=((collection, tuple(items)),))

    def side_section(self, target: bpy.types.Node, *, output: bool) -> tuple[str, tuple[SocketItem, ...]] | Literal["FIXED", "UNKNOWN"]:
        """Resolves which dynamic section drives `target`'s inputs (`output=False`) or outputs (`output=True`), `"FIXED"` for fixed-only sides, or `"UNKNOWN"`."""
        by_name = dict(self.sections)
        match target, output:
            case bpy.types.GeometryNodeRepeatOutput() | bpy.types.GeometryNodeRepeatInput(), _:
                return ("repeat_items", by_name["repeat_items"]) if "repeat_items" in by_name else "UNKNOWN"
            case bpy.types.GeometryNodeSimulationOutput() | bpy.types.GeometryNodeSimulationInput(), _:
                return ("state_items", by_name["state_items"]) if "state_items" in by_name else "UNKNOWN"
            case bpy.types.NodeClosureOutput(), False:
                return ("output_items", by_name["output_items"]) if "output_items" in by_name else "UNKNOWN"
            case bpy.types.NodeClosureOutput(), True:
                return "FIXED"
            case bpy.types.NodeClosureInput(), False:
                return "FIXED"
            case bpy.types.NodeClosureInput(), True:
                return ("input_items", by_name["input_items"]) if "input_items" in by_name else "UNKNOWN"
            case bpy.types.NodeEvaluateClosure(), False:
                return ("input_items", by_name["input_items"]) if "input_items" in by_name else "UNKNOWN"
            case bpy.types.NodeEvaluateClosure(), True:
                return ("output_items", by_name["output_items"]) if "output_items" in by_name else "UNKNOWN"
            case bpy.types.NodeCombineBundle(), False:
                return ("bundle_items", by_name["bundle_items"]) if "bundle_items" in by_name else "UNKNOWN"
            case bpy.types.NodeCombineBundle(), True:
                return "FIXED"
            case bpy.types.NodeSeparateBundle(), False:
                return "FIXED"
            case bpy.types.NodeSeparateBundle(), True:
                return ("bundle_items", by_name["bundle_items"]) if "bundle_items" in by_name else "UNKNOWN"
            case _:
                return "UNKNOWN"

    def side_positions(self, holder: bpy.types.Node, target: bpy.types.Node, *, output: bool) -> Mapping[int, str]:
        """Returns retained future-position socket identifiers for one side of `target` driven by `holder`'s item sections."""
        sockets = target.outputs if output else target.inputs
        non_virtual = tuple(socket for socket in (sockets or ()) if socket.enabled and not isinstance(socket, bpy.types.NodeSocketVirtual))
        match self.side_section(target, output=output):
            case "FIXED":
                return {index: socket.identifier for index, socket in enumerate(non_virtual)}
            case "UNKNOWN":
                return dict[int, str]()
            case (collection_name, expected):
                live_collection = getattr(holder, collection_name, None)
                if live_collection is None:
                    return dict[int, str]()
                live_items = tuple(live_collection)
                count = len(live_items)
                if count > len(non_virtual):
                    return dict[int, str]()
                matched = matched_items((((item.name, item.socket_type), index) for index, item in enumerate(live_items)), ((wanted.name, wanted.socket_type) for wanted in expected))
                fixed = non_virtual[: len(non_virtual) - count]
                dynamic = non_virtual[len(non_virtual) - count :]
                future_slots = (*(socket.identifier for socket in fixed), *(dynamic[old_idx].identifier if old_idx is not None else None for old_idx in matched))
                return {index: identifier for index, identifier in enumerate(future_slots) if identifier is not None}

    @override
    def holds(self, live: bpy.types.Node, identity: Identity, /) -> Outcome[bool]:
        def item_matches(live_item: object, wanted: SocketItem) -> bool:
            return (
                getattr(live_item, "name", None) == wanted.name
                and getattr(live_item, "socket_type", None) == wanted.socket_type
                and (not hasattr(live_item, "structure_type") or getattr(live_item, "structure_type", None) == wanted.structure_type)
            )

        def section_matches(collection_name: str, expected: tuple[SocketItem, ...]) -> Outcome[bool]:
            collection = getattr(live, collection_name, None)
            if collection is None:
                return Error(Fault.of(Reason.ABSENT, live, member=collection_name))
            live_items = tuple(collection)
            return Ok(len(live_items) == len(expected) and all(starmap(item_matches, zip(live_items, expected, strict=True))))

        return accumulated(starmap(section_matches, self.sections)).map(all)

    @override
    def write(self, live: bpy.types.Node, identity: Identity, /) -> Outcome[None]:
        refused = partial(Fault.of, HostReason.REFUSED, live)

        def write_section(collection_name: str, expected: tuple[SocketItem, ...]) -> Outcome[None]:
            collection = getattr(live, collection_name, None)
            if collection is None:
                return Error(Fault.of(Reason.ABSENT, live, member=collection_name))
            try:
                live_items = tuple(collection)
                matched = matched_items((((item.name, item.socket_type), index) for index, item in enumerate(live_items)), ((wanted.name, wanted.socket_type) for wanted in expected))
                retained = frozenset(index for index in matched if index is not None)
                seq.iter(collection.remove)(tuple(collection[index] for index in reversed(range(len(live_items))) if index not in retained))
                survivors = tuple(f"k{index}" for index in range(len(live_items)) if index in retained)

                def append_new(pos: int, wanted: SocketItem) -> str:
                    collection.new(wanted.socket_type, wanted.name)
                    return f"n{pos}"

                created = tuple(append_new(pos, wanted) for pos, (wanted, old_idx) in enumerate(zip(expected, matched, strict=True)) if old_idx is None)
                desired_tokens = tuple(f"k{old_idx}" if old_idx is not None else f"n{pos}" for pos, old_idx in enumerate(matched))
                ordered_items((*survivors, *created), desired_tokens, collection.move)
                return accumulated(
                    written(item, ("structure_type",), wanted.structure_type)
                    for item, wanted in zip(collection, expected, strict=True)
                    if hasattr(item, "structure_type") and getattr(item, "structure_type", None) != wanted.structure_type
                ).map(lambda _: None)
            except (RuntimeError, TypeError, ValueError) as error:
                return Error(refused(error))

        return accumulated(starmap(write_section, self.sections)).map(lambda _: None)

    @override
    def sockets(self, live: bpy.types.Node, identity: Identity, /) -> Mapping[str, str]:
        return {**node_side_sockets(live.outputs), **node_side_sockets(live.inputs)}

    @override
    def directed_sockets(self, live: bpy.types.Node, identity: Identity, /) -> Mapping[bool, Mapping[str, str]]:
        return {False: node_side_sockets(live.inputs), True: node_side_sockets(live.outputs)}

    @override
    def positions(self, live: bpy.types.Node, identity: Identity, /) -> Mapping[bool, Mapping[int, str]]:
        return {False: self.side_positions(live, live, output=False), True: self.side_positions(live, live, output=True)}

    def paired_positions(self, output_node: bpy.types.Node, input_node: bpy.types.Node, /) -> Mapping[bool, Mapping[int, str]]:
        """Returns retained future-position socket identifiers on a paired zone input node, empty when not yet paired to `output_node`."""
        if getattr(input_node, "paired_output", None) != output_node:
            return {False: dict[int, str](), True: dict[int, str]()}
        return {False: self.side_positions(output_node, input_node, output=False), True: self.side_positions(output_node, input_node, output=True)}


class ZonePair(msgspec.Struct, frozen=True, kw_only=True):
    """First-class Blender 5.4 zone pairing linking a zone input node (`GeometryNodeRepeatInput`, `NodeClosureInput`, `GeometryNodeSimulationInput`, `GeometryNodeForeachGeometryElementInput`) to its paired output node via `pair_with_output`."""

    input_key: Key
    output_key: Key


# --- [GRAPHS]


class End(msgspec.Struct, frozen=True, kw_only=True):
    """Link end at node key and socket address: identifier, item key, item name, or enabled position."""

    node: Key
    socket: str | int = "Value"


class Link(msgspec.Struct, frozen=True, kw_only=True):
    """Declared link between two ends, equal links one link."""

    source: End
    target: End


class Membered(msgspec.Struct, frozen=True, kw_only=True):
    """Record holding RNA members under their paths, an identifier given as its one-step path."""

    members: Members = MappingProxyType({})

    def __post_init__(self) -> None:
        """Holds members under their paths."""
        msgspec.structs.force_setattr(self, "members", member_paths(self.members))

    @property
    def paths(self) -> Mapping[RnaPath, Value]:
        """Members by RNA path."""
        return member_paths(self.members)


class Node(Membered, frozen=True, kw_only=True):
    """Desired node with members by path and socket values by address."""

    kind: type[bpy.types.Node]
    inputs: Mapping[str | int, Value] = MappingProxyType({})
    outputs: Mapping[str | int, Value] = MappingProxyType({})
    content: Option[Content] = NOTHING


class FrameNode(Membered, frozen=True, kw_only=True):
    """Frame node members and framed nodes."""

    nodes: Mapping[Key, "Node | FrameNode"] = MappingProxyType({})


class Graph(Membered, frozen=True, kw_only=True):
    """Desired contents of one node tree, including nodes, links, and Blender 5.4 zone pairs."""

    kind: type[GraphTree]
    nodes: Mapping[Key, Node | FrameNode] = MappingProxyType({})
    links: tuple[Link, ...] = ()
    zones: tuple[ZonePair, ...] = ()

    @property
    def placed(self) -> dict[Key, tuple[Node, Option[Key]]]:
        """Node and parent frame key per key in preorder, frames as `NodeFrame` nodes."""

        def rows(key: Key, node: Node | FrameNode, parent: Option[Key], /) -> Iterator[tuple[Key, tuple[Node, Option[Key]]]]:
            match node:
                case FrameNode(members=members, nodes=inner):
                    yield key, (Node(kind=bpy.types.NodeFrame, members=members), parent)
                    yield from (row for name, child in inner.items() for row in rows(name, child, Some(key)))
                case Node():
                    yield key, (node, parent)

        return dict(row for key, node in self.nodes.items() for row in rows(key, node, NOTHING))

    @property
    def contents(self) -> dict[Key, Content]:
        """Content each placed node holds, by key."""
        return {key: content for key, (node, _) in self.placed.items() for content in node.content.to_list()}

    @classmethod
    def merged(cls, kind: type[GraphTree], parts: Iterable["Graph"]) -> Outcome["Graph"]:
        """Joins graph parts of one tree class purely via comprehensions, keeping one node per key, each link once, and conflict-free zone pairs."""
        held = tuple(parts)
        entries = tuple((key, item) for part in held for key, item in part.nodes.items())
        key_order = tuple(dict.fromkeys(key for key, _ in entries))
        grouped = {key: tuple(item for _, item in group) for key, group in groupby(sorted(entries, key=lambda row: row[0]), key=lambda row: row[0])}

        def distinct_items(items: tuple[Node | FrameNode, ...]) -> tuple[Node | FrameNode, ...]:
            return reduce(lambda acc, item: acc if any(prev == item for prev in acc) else (*acc, item), items, ())

        node_checks = accumulated(
            Ok((key, unique[0])) if len(unique) == 1 else Error(Fault.of(HostReason.REFUSED, f"Graph.nodes[{key!r}]", ValueError(f"{len(unique)} different nodes share key {key!r}")))
            for key in key_order
            for unique in (distinct_items(grouped[key]),)
        )
        zone_list = tuple(dict.fromkeys(zone for part in held for zone in part.zones))
        zone_inputs = {key: tuple(z for _, z in group) for key, group in groupby(sorted(((z.input_key, z) for z in zone_list), key=lambda row: row[0]), key=lambda row: row[0])}
        zone_checks = accumulated(
            Ok(pairs[0]) if len(pairs) == 1 else Error(Fault.of(HostReason.REFUSED, f"Graph.zones[{key!r}]", ValueError(f"Zone input {key!r} pairs with multiple outputs")))
            for key, pairs in zone_inputs.items()
        )
        return paired(node_checks, zone_checks).map(
            lambda checked: cls(
                kind=kind,
                members={path: value for part in held for path, value in part.members.items()},
                nodes=dict(checked[0]),
                links=tuple(dict.fromkeys(link for part in held for link in part.links)),
                zones=zone_list,
            )
        )


# --- [EXPRESSIONS]


class Expr(Membered, frozen=True, kw_only=True, eq=False):
    """Output socket of one desired node over term inputs, supporting arithmetic, vector/color components, kept roots, and Blender 5.4 zone pairing."""

    kind: type[bpy.types.Node]
    inputs: tuple[tuple[str | int, Term], ...] = ()
    content: Option[Content] = NOTHING
    socket: str | int = "Value"
    socket_type: type[bpy.types.NodeSocket] = bpy.types.NodeSocketFloat
    key: Option[Key] = NOTHING
    kept: tuple["Expr", ...] = ()
    paired: Option["Expr"] = NOTHING

    @override
    def __post_init__(self) -> None:
        """Holds members under their paths and the socket type as its base socket class."""
        super().__post_init__()
        msgspec.structs.force_setattr(self, "socket_type", base_socket(self.socket_type))

    def __add__(self, other: Term, /) -> "Expr":
        """Builds the sum node."""
        return combined_op("ADD", self, other)

    def __radd__(self, other: Term, /) -> "Expr":
        """Builds the sum node of a leading term."""
        return combined_op("ADD", other, self)

    def __sub__(self, other: Term, /) -> "Expr":
        """Builds the difference node."""
        return combined_op("SUBTRACT", self, other)

    def __rsub__(self, other: Term, /) -> "Expr":
        """Builds the difference node from a leading term."""
        return combined_op("SUBTRACT", other, self)

    def __mul__(self, other: Term, /) -> "Expr":
        """Builds the product node."""
        return combined_op("MULTIPLY", self, other)

    def __rmul__(self, other: Term, /) -> "Expr":
        """Builds the product node of a leading term."""
        return combined_op("MULTIPLY", other, self)

    def __truediv__(self, other: Term, /) -> "Expr":
        """Builds the quotient node."""
        return combined_op("DIVIDE", self, other)

    def __rtruediv__(self, other: Term, /) -> "Expr":
        """Builds the quotient node of a leading term."""
        return combined_op("DIVIDE", other, self)

    def __pow__(self, other: Term, /) -> "Expr":
        """Builds the power node."""
        return combined_op("POWER", self, other)

    def __rpow__(self, other: Term, /) -> "Expr":
        """Builds the power node of a leading base."""
        return combined_op("POWER", other, self)

    def __mod__(self, other: Term, /) -> "Expr":
        """Builds the floored modulo node."""
        return combined_op("FLOORED_MODULO", self, other)

    def __rmod__(self, other: Term, /) -> "Expr":
        """Builds the floored modulo node of a leading term."""
        return combined_op("FLOORED_MODULO", other, self)

    def __lt__(self, other: Term, /) -> "Expr":
        """Builds the less-than node."""
        return combined_op("LESS_THAN", self, other)

    def __gt__(self, other: Term, /) -> "Expr":
        """Builds the greater-than node."""
        return combined_op("GREATER_THAN", self, other)

    def __neg__(self) -> "Expr":
        """Builds the negation node."""
        return combined_op("MULTIPLY", self, -1.0)

    def __abs__(self) -> "Expr":
        """Takes the magnitude of every component."""
        match self.socket_type:
            case bpy.types.NodeSocketVector:
                return vector("ABSOLUTE", self)
            case bpy.types.NodeSocketColor:
                raise TypeError(f"{self.kind.__name__}.{self.socket} is a color, which has no absolute value")
            case _:
                return math("ABSOLUTE", self)

    def __getitem__(self, component: Component) -> "Expr":
        """Reads one vector or color component."""
        match component:
            case "X" | "Y" | "Z":
                return Expr(kind=bpy.types.ShaderNodeSeparateXYZ, inputs=(("Vector", self),), socket=component)
            case "Red" | "Green" | "Blue" | "Alpha":
                return Expr(kind=bpy.types.ShaderNodeSeparateColor, inputs=((0, self),), members={"mode": "RGB"}, socket=component)

    def at(self, socket: str | int, socket_type: type[bpy.types.NodeSocket] = bpy.types.NodeSocketFloat, /) -> "Expr":
        """Reads another output of the same node."""
        return msgspec.structs.replace(self, socket=socket, socket_type=socket_type)

    def keyed(self, key: Key) -> "Expr":
        """Returns the same node under a stable key."""
        return msgspec.structs.replace(self, key=Some(key))

    def keeping(self, *roots: "Expr") -> "Expr":
        """Returns the same node holding `roots` in every graph it lowers into."""
        return msgspec.structs.replace(self, kept=(*self.kept, *roots))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [PATHS]


def member_paths(members: Members) -> Mapping[RnaPath, Value]:
    """Returns members by RNA path, an identifier as its one-step path."""
    return MappingProxyType({(key,) if isinstance(key, str) else key: value for key, value in members.items()})


# --- [ALGEBRA]


def math(operation: "rna_enums.NodeMathItems", /, *operands: Term, clamp: bool = False) -> Expr:
    """Builds Math node of one operation over its enabled inputs in order."""
    return Expr(kind=bpy.types.ShaderNodeMath, inputs=tuple(enumerate(operands)), members={"operation": operation, "use_clamp": clamp})


def vector(operation: "rna_enums.NodeVecMathItems", /, *operands: Term) -> Expr:
    """Builds Vector Math node of one operation over its enabled inputs in order."""
    scalar, scaled = operation in {"DOT_PRODUCT", "DISTANCE", "LENGTH"}, operation in {"SCALE", "REFRACT"}
    broadcast = tuple(operand if scaled and index == len(operands) - 1 else broadcast_term(operand, bpy.types.NodeSocketVector) for index, operand in enumerate(operands))
    return Expr(
        kind=bpy.types.ShaderNodeVectorMath,
        inputs=tuple(enumerate(broadcast)),
        members={"operation": operation},
        socket="Value" if scalar else "Vector",
        socket_type=bpy.types.NodeSocketFloat if scalar else bpy.types.NodeSocketVector,
    )


def mixed(factor: Scalar, a: Term, b: Term, /, *, blend: "rna_enums.RampBlendItems" = "MIX") -> Expr:
    """Builds Mix node of the operands' shape, `a` at factor 0 and `b` at factor 1."""
    return typed_mix(widest(a, b), factor, a, b, blend=blend)


def switched(gate: Scalar, off: Term, on: Term, /) -> Expr:
    """Builds lazy Switch node of the branches' shape over a single-value gate."""
    shape = widest(off, on)
    return Expr(kind=bpy.types.GeometryNodeSwitch, inputs=(("Switch", gate), ("False", off), ("True", on)), members={"input_type": DATA_TYPES[shape]}, socket="Output", socket_type=shape)


def enable_output(enable: Term, value: Term, /, *, socket_type: Option[type[bpy.types.NodeSocket]] = NOTHING) -> Expr:
    """Builds Blender 5.4 `NodeEnableOutput`, passing through `value` when `enable` is true else outputting the socket fallback."""
    shape = socket_type.map(base_socket).default_with(lambda: widest(value))
    return Expr(kind=bpy.types.NodeEnableOutput, inputs=(("Enable", enable), ("Value", value)), members={"data_type": DATA_TYPES[shape]}, socket="Value", socket_type=shape)


def menu(selector: Term | MenuItem, cases: Mapping[MenuItem, Term], /, *, socket_type: Option[type[bpy.types.NodeSocket]] = NOTHING) -> Expr:
    """Builds Menu Switch over items in case order."""
    kind = socket_type.default_with(lambda: widest(*cases.values()))
    chosen, selected = (None, selector) if isinstance(selector, MenuItem) else (selector, None)
    return Expr(
        kind=bpy.types.GeometryNodeMenuSwitch,
        inputs=(*(() if chosen is None else (("Menu", chosen),)), *enumerate(cases.values(), 1)),
        members={"data_type": DATA_TYPES[kind]},
        content=Some(MenuItems(items=tuple(cases), selected=selected)),
        socket="Output",
        socket_type=kind,
    )


def menus(selector: Term | MenuItem, cases: Mapping[MenuItem, tuple[Term, ...]], /) -> tuple[Expr, *tuple[Expr, ...]]:
    """Selects outputs by one menu through one Menu Switch."""
    head, *rest = zip(*cases.values(), strict=True)
    switch = menu(selector, dict(zip(cases, head, strict=True)))

    def chosen(column: tuple[Term, ...]) -> Expr:
        initial = menu(None, {}, socket_type=Some(widest(*column)))
        return reduce(lambda held, case: switched(switch.at(case[0]), held, case[1]), enumerate(column, 1), initial)

    return (switch, *map(chosen, rest))


def where(gate: Term, on: Term, off: Term) -> Expr:
    """Selects each pixel by binary mask over both evaluated branches, dropping nonfinite values on the unselected branch."""
    shape = widest(on, off)
    inverse = math("SUBTRACT", 1.0, gate)
    match shape:
        case bpy.types.NodeSocketVector:
            return vector("ADD", vector("DIVIDE", broadcast_term(off, shape), inverse), vector("DIVIDE", broadcast_term(on, shape), gate))
        case bpy.types.NodeSocketColor:
            red, green, blue, alpha = (
                where(gate, *(Expr(kind=bpy.types.ShaderNodeSeparateColor, inputs=((0, broadcast_term(branch, shape)),), members={"mode": "RGB"}, socket=channel) for branch in (on, off)))
                for channel in ("Red", "Green", "Blue", "Alpha")
            )
            return rgba(red, green, blue, alpha)
        case _:
            return math("ADD", math("DIVIDE", off, inverse), math("DIVIDE", on, gate))


def equal(a: Scalar, b: Scalar, /) -> Expr:
    """Builds exact float Compare of two scalars."""
    return Expr(
        kind=bpy.types.FunctionNodeCompare, inputs=(("A", a), ("B", b), ("Epsilon", 0.0)), members={"data_type": "FLOAT", "operation": "EQUAL"}, socket="Result", socket_type=bpy.types.NodeSocketBool
    )


def group_input(key: Key, socket_type: type[bpy.types.NodeSocket] = bpy.types.NodeSocketFloat) -> Expr:
    """Reads one Group Input output of the group being built, by interface item key."""
    return Expr(kind=bpy.types.NodeGroupInput, socket=key, socket_type=socket_type, key=Some(INPUTS))


def xyz(x: Scalar = 0.0, y: Scalar = 0.0, z: Scalar = 0.0) -> Expr:
    """Builds Combine XYZ vector of three scalars."""
    return Expr(kind=bpy.types.ShaderNodeCombineXYZ, inputs=(("X", x), ("Y", y), ("Z", z)), socket="Vector", socket_type=bpy.types.NodeSocketVector)


def rgba(red: Scalar, green: Scalar, blue: Scalar, alpha: Scalar = 1.0) -> Expr:
    """Builds Combine Color of RGB channels, an opaque alpha left to the node's default."""
    opacity = () if isinstance(alpha, float) and alpha == 1.0 else (("Alpha", alpha),)
    return Expr(kind=bpy.types.ShaderNodeCombineColor, inputs=(("Red", red), ("Green", green), ("Blue", blue), *opacity), members={"mode": "RGB"}, socket=0, socket_type=bpy.types.NodeSocketColor)


def widest(*terms: Term) -> type[bpy.types.NodeSocket]:
    """Returns the first socket class holding more than a scalar among terms, else the first non-float scalar class."""

    def of(term: Term) -> type[bpy.types.NodeSocket]:
        match term:
            case Expr(socket_type=shape):
                return shape
            case bool():
                return bpy.types.NodeSocketBool
            case str():
                return bpy.types.NodeSocketString
            case (_, _, _):
                return bpy.types.NodeSocketVector
            case (_, _, _, _):
                return bpy.types.NodeSocketColor
            case _:
                return bpy.types.NodeSocketFloat

    shapes = tuple(map(of, terms))
    return next((shape for shape in shapes if shape not in SCALAR_SOCKETS), next((shape for shape in shapes if shape is not bpy.types.NodeSocketFloat), bpy.types.NodeSocketFloat))


def typed_mix(socket_type: type[bpy.types.NodeSocket], factor: Term, a: Term, b: Term, *, blend: str) -> Expr:
    """Builds typed `ShaderNodeMix` over `factor`, `a`, and `b`."""
    shape = bpy.types.NodeSocketFloat if socket_type in SCALAR_SOCKETS else socket_type
    return Expr(kind=bpy.types.ShaderNodeMix, inputs=tuple(enumerate((factor, a, b))), members={"data_type": DATA_TYPES[shape], "blend_type": blend}, socket=0, socket_type=shape)


# --- [MATRICES]


def matrix(cells: Mapping[tuple[int, int], Scalar], /) -> Expr:
    """Builds Combine Matrix of cells keyed by 1-based `(row, column)`, identity elsewhere."""
    return Expr(
        kind=bpy.types.FunctionNodeCombineMatrix, inputs=tuple((f"Column {column} Row {row}", value) for (row, column), value in cells.items()), socket="Matrix", socket_type=bpy.types.NodeSocketMatrix
    )


def cell(source: Expr, row: int, column: int, /) -> Expr:
    """Reads one matrix entry by 1-based `(row, column)`."""
    return Expr(kind=bpy.types.FunctionNodeSeparateMatrix, inputs=(("Matrix", source),), socket=f"Column {column} Row {row}")


def composed(first: Expr, second: Expr, /) -> Expr:
    """Matrix product of two matrix terms, `second` applied first."""
    return Expr(kind=bpy.types.FunctionNodeMatrixMultiply, inputs=(("Matrix", first), ("Matrix_001", second)), socket="Matrix", socket_type=bpy.types.NodeSocketMatrix)


def inverted(source: Expr, /) -> Expr:
    """Inverse of a matrix term, its `Invertible` output beside."""
    return Expr(kind=bpy.types.FunctionNodeInvertMatrix, inputs=(("Matrix", source),), socket="Matrix", socket_type=bpy.types.NodeSocketMatrix)


def transform(component: Literal["Translation", "Rotation", "Scale"], value: Expr, /) -> Expr:
    """Transform matrix of one component."""
    return Expr(kind=bpy.types.FunctionNodeCombineTransform, inputs=((component, value),), socket="Transform", socket_type=bpy.types.NodeSocketMatrix)


def transformed(
    value: Term,
    source: Expr,
    /,
    *,
    kind: type[bpy.types.FunctionNodeTransformPoint | bpy.types.FunctionNodeTransformDirection | bpy.types.FunctionNodeProjectPoint] = bpy.types.FunctionNodeTransformPoint,
) -> Expr:
    """Applies a matrix to a point, a direction without translation, or a point with perspective division."""
    socket = "Direction" if kind is bpy.types.FunctionNodeTransformDirection else "Vector"
    return Expr(kind=kind, inputs=((socket, value), ("Transform", source)), socket=socket, socket_type=bpy.types.NodeSocketVector)


# --- [ZONES_AND_BUNDLES_BUILDERS]


def combine_bundle(items: Mapping[str, tuple[type[bpy.types.NodeSocket], Term]], /, *, define_signature: bool = False) -> Expr:
    """Builds Blender 5.4 `NodeCombineBundle` packing named typed values into a `NodeSocketBundle`."""
    specs = tuple(SocketItem.of(name, kind) for name, (kind, _) in items.items())
    return Expr(
        kind=bpy.types.NodeCombineBundle,
        inputs=tuple((name, term) for name, (_, term) in items.items()),
        members={"define_signature": define_signature},
        content=Some(ZoneItems.of("bundle_items", specs)),
        socket="Bundle",
        socket_type=bpy.types.NodeSocketBundle,
    )


def separate_bundle(bundle: Expr, items: Mapping[str, type[bpy.types.NodeSocket]], /, *, define_signature: bool = False) -> Mapping[str, Expr]:
    """Builds Blender 5.4 `NodeSeparateBundle`, returning one output `Expr` per named bundle item."""
    specs = tuple(starmap(SocketItem.of, items.items()))
    root = Expr(
        kind=bpy.types.NodeSeparateBundle,
        inputs=(("Bundle", bundle),),
        members={"define_signature": define_signature},
        content=Some(ZoneItems.of("bundle_items", specs)),
        socket=next(iter(items), "Bundle"),
        socket_type=next(iter(items.values()), bpy.types.NodeSocketFloat),
    )
    return MappingProxyType({name: root.at(name, kind) for name, kind in items.items()})


def get_bundle_item(bundle: Expr, path: Term, socket_type: type[bpy.types.NodeSocket], /, *, remove: Term = False, structure_type: StructureType = "AUTO") -> Expr:
    """Builds Blender 5.4 `NodeGetBundleItem` reading a typed item by path from `bundle`, with `Exists` and `Bundle` sibling outputs."""
    base = base_socket(socket_type)
    return Expr(
        kind=bpy.types.NodeGetBundleItem,
        inputs=(("Bundle", bundle), ("Path", path), ("Remove", remove)),
        members={"socket_type": DATA_TYPES[base], "structure_type": structure_type},
        socket="Item",
        socket_type=base,
    )


def store_bundle_item(bundle: Expr, path: Term, item: Term, socket_type: type[bpy.types.NodeSocket], /, *, structure_type: StructureType = "AUTO") -> Expr:
    """Builds Blender 5.4 `NodeStoreBundleItem` writing `item` at `path` into `bundle`."""
    base = base_socket(socket_type)
    return Expr(
        kind=bpy.types.NodeStoreBundleItem,
        inputs=(("Bundle", bundle), ("Path", path), ("Item", item)),
        members={"socket_type": DATA_TYPES[base], "structure_type": structure_type},
        socket="Bundle",
        socket_type=bpy.types.NodeSocketBundle,
    )


def repeat_zone(
    iterations: Term,
    items: tuple[tuple[str, type[bpy.types.NodeSocket], Term], ...],
    body: Callable[[Expr, Mapping[str, Expr]], Mapping[str, Term]],
    /,
    *,
    inspection_index: int = 0,
    key: Option[Key] = NOTHING,
) -> Mapping[str, Expr]:
    """Builds a paired Blender 5.4 Repeat Zone (`GeometryNodeRepeatInput` + `GeometryNodeRepeatOutput`), returning final output `Expr`s keyed by item name."""
    specs = tuple(SocketItem.of(name, kind) for name, kind, _ in items)
    input_key = key.map(lambda base: f"{base}_in")
    output_key = key.map(lambda base: f"{base}_out")
    zone_input = Expr(
        kind=bpy.types.GeometryNodeRepeatInput,
        inputs=(("Iterations", iterations), *((name, initial) for name, _, initial in items)),
        socket="Iteration",
        socket_type=bpy.types.NodeSocketInt,
        key=input_key,
    )
    state_in = MappingProxyType({name: zone_input.at(name, kind) for name, kind, _ in items})
    updated = body(zone_input, state_in)
    zone_output = Expr(
        kind=bpy.types.GeometryNodeRepeatOutput,
        inputs=tuple((name, updated[name]) for name, _, _ in items),
        members={"inspection_index": inspection_index},
        content=Some(ZoneItems.of("repeat_items", specs)),
        socket=items[0][0],
        socket_type=items[0][1],
        key=output_key,
        paired=Some(zone_input),
    )
    return MappingProxyType({name: zone_output.at(name, kind) for name, kind, _ in items})


def closure_zone(
    inputs: tuple[tuple[str, type[bpy.types.NodeSocket]], ...],
    outputs: tuple[tuple[str, type[bpy.types.NodeSocket]], ...],
    body: Callable[[Mapping[str, Expr]], Mapping[str, Term]],
    /,
    *,
    define_signature: bool = False,
    key: Option[Key] = NOTHING,
) -> Expr:
    """Builds a paired Blender 5.4 Closure Zone (`NodeClosureInput` + `NodeClosureOutput`), returning its `NodeSocketClosure` output `Expr`."""
    in_specs = tuple(starmap(SocketItem.of, inputs))
    out_specs = tuple(starmap(SocketItem.of, outputs))
    zone_input = Expr(kind=bpy.types.NodeClosureInput, socket=inputs[0][0] if inputs else 0, socket_type=inputs[0][1] if inputs else bpy.types.NodeSocketFloat, key=key.map(lambda base: f"{base}_in"))
    args = MappingProxyType({name: zone_input.at(name, kind) for name, kind in inputs})
    results = body(args)
    return Expr(
        kind=bpy.types.NodeClosureOutput,
        inputs=tuple((name, results[name]) for name, _ in outputs),
        members={"define_signature": define_signature},
        content=Some(ZoneItems(sections=(("input_items", in_specs), ("output_items", out_specs)))),
        socket="Closure",
        socket_type=bpy.types.NodeSocketClosure,
        key=key.map(lambda base: f"{base}_out"),
        paired=Some(zone_input),
    )


def evaluate_closure(
    closure: Expr, inputs: tuple[tuple[str, type[bpy.types.NodeSocket], Term], ...], outputs: tuple[tuple[str, type[bpy.types.NodeSocket]], ...], /, *, define_signature: bool = False
) -> Mapping[str, Expr]:
    """Builds Blender 5.4 `NodeEvaluateClosure`, returning output `Expr`s keyed by output name."""
    in_specs = tuple(SocketItem.of(name, kind) for name, kind, _ in inputs)
    out_specs = tuple(starmap(SocketItem.of, outputs))
    node = Expr(
        kind=bpy.types.NodeEvaluateClosure,
        inputs=(("Closure", closure), *((name, term) for name, _, term in inputs)),
        members={"define_signature": define_signature},
        content=Some(ZoneItems(sections=(("input_items", in_specs), ("output_items", out_specs)))),
        socket=outputs[0][0] if outputs else 0,
        socket_type=outputs[0][1] if outputs else bpy.types.NodeSocketFloat,
    )
    return MappingProxyType({name: node.at(name, kind) for name, kind in outputs})


# --- [HELPERS]


def combined_op(operation: str, a: Term, b: Term) -> Expr:
    """Dispatches binary arithmetic/comparison across Math, Vector Math, or Mix nodes by operand shape."""
    shape = widest(a, b)
    match shape:
        case bpy.types.NodeSocketVector if operation in BROADCAST_OPS:
            return Expr(
                kind=bpy.types.ShaderNodeVectorMath,
                inputs=((0, broadcast_term(a, shape)), (1, broadcast_term(b, shape))),
                members={"operation": operation},
                socket="Vector",
                socket_type=bpy.types.NodeSocketVector,
            )
        case bpy.types.NodeSocketVector:
            raise TypeError(f"Vector operands hold no component-wise {operation}")
        case bpy.types.NodeSocketColor if operation in {"POWER", "FLOORED_MODULO"}:
            raise TypeError(f"Mix nodes hold no {operation} blend")
        case bpy.types.NodeSocketColor if operation in BROADCAST_OPS:
            return typed_mix(shape, 1.0, broadcast_term(a, shape), broadcast_term(b, shape), blend=operation)
        case _:
            return Expr(kind=bpy.types.ShaderNodeMath, inputs=((0, a), (1, b)), members={"operation": operation, "use_clamp": False})


def broadcast_term(term: Term, socket_type: type[bpy.types.NodeSocket]) -> Term:
    """Broadcasts numeric literals into 3D vectors or opaque RGBA colors when combined with vector/color expressions."""
    match term, socket_type:
        case (int() | float()) as value, bpy.types.NodeSocketVector if not isinstance(value, bool):
            return (value, value, value)
        case (int() | float()) as value, bpy.types.NodeSocketColor if not isinstance(value, bool):
            return (value, value, value, 1.0)
        case _:
            return term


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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "INPUTS",
    "OUTPUTS",
    "RESULT",
    "Component",
    "CurveAxes",
    "CurvePoints",
    "Edited",
    "End",
    "Expr",
    "FrameNode",
    "Generated",
    "Graph",
    "GraphTree",
    "ImageFrames",
    "Link",
    "Loaded",
    "Membered",
    "Members",
    "Node",
    "Points",
    "Ramp",
    "Scalar",
    "SocketItem",
    "Stop",
    "Term",
    "ZoneItems",
    "ZonePair",
    "cell",
    "closure_zone",
    "combine_bundle",
    "composed",
    "enable_output",
    "equal",
    "evaluate_closure",
    "get_bundle_item",
    "group_input",
    "inverted",
    "math",
    "matrix",
    "member_paths",
    "menu",
    "menus",
    "mixed",
    "repeat_zone",
    "rgba",
    "separate_bundle",
    "store_bundle_item",
    "switched",
    "transform",
    "transformed",
    "typed_mix",
    "vector",
    "where",
    "widest",
    "xyz",
]
