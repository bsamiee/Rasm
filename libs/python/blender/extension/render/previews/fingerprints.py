"""Preview fingerprints over native scene state and captured content."""

from collections.abc import Iterable, Iterator
from contextlib import nullcontext
from functools import cache, partial, reduce
import itertools
from itertools import product, takewhile
import math
from typing import Final, overload

import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec
import networkx
import numpy
from numpy.typing import NDArray

from rasm.records.faults import accumulated, combined, Fault, Outcome
from rasm.records.stores import content_hash, ContentHash
from rasm.records.trees import Tree

from ...data.ids.images import pixels
from ...data.ids.references import IdName
from ...data.lifecycle.registration import Resource
from ...data.rna.descriptors import Descriptor, DTYPES, Value
from ...data.rna.paths import definition_at, Native, rna_definition, RnaPath, Struct, struct_at
from ...data.rna.snapshots import Capture, Snapshot
from ...errors import HostReason
from ...nodes.trees import endpoints
from ..color.spaces import working_space

# --- [TYPES] ----------------------------------------------------------------------------

type Elements[T] = bpy.types.bpy_prop_collection[T]
type Subject = bpy.types.ID | bpy.types.Node | bpy.types.SceneCompositorEffect
type ScalarValue = bool | int | float | str | tuple[float | int | bool, ...] | None


# --- [MODELS] ---------------------------------------------------------------------------


class HotFingerprint(msgspec.Struct, frozen=True, kw_only=True):
    """L1 hot fingerprint (<0.1ms): monotonic revision + cheap scalar RNA tuple with zero Snapshot.capture, zero DiGraph, and zero pixel readback."""

    revision: int
    scene_uid: int
    frame: float
    slot: int | None
    color_config: tuple[str, ...]
    view_settings: tuple[ScalarValue, ...]
    active_effect_sockets: tuple[tuple[str, bool, bool, int, tuple[tuple[str, ScalarValue], ...]], ...]

    @property
    def digest(self) -> ContentHash:
        """Compact content hash of the L1 hot state."""
        return content_hash(HotFingerprint, self)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [L1_HOT_FINGERPRINT]


class Revisions:
    """Per-registration scene revisions advanced by preview invalidation events."""

    __slots__ = ("_baseline", "_clock", "_scenes")

    def __init__(self) -> None:
        """Starts with no scene updates."""
        self._clock = itertools.count(1)
        self._baseline = 0
        self._scenes: dict[int, int] = {}

    def revision(self, scene: bpy.types.Scene, /) -> int:
        """Returns the last revision affecting the scene."""
        return self._scenes.get(scene.session_uid, self._baseline)

    def advance(self, scene: bpy.types.Scene | None = None, /) -> None:
        """Invalidates one scene or all scenes after a file or history event."""
        match scene:
            case None:
                self._baseline = next(self._clock)
                self._scenes.clear()
            case _:
                self._scenes[scene.session_uid] = next(self._clock)

    def fingerprint(self, scene: bpy.types.Scene, /, *, slot: int | None = None) -> HotFingerprint:
        """Reads direct scene state and its latest revision for a preview cache key."""
        return hot_fingerprint(self.revision(scene), scene, slot=slot)


REVISIONS: Final = Resource[Revisions](made=lambda _identity: nullcontext(Revisions()))


def scalar_socket_value(value: object) -> ScalarValue:
    """Normalizes a cheap RNA input socket value into a hashable scalar or fixed tuple without reading pixel buffers."""
    match value:
        case bool() | int() | float() | str() | None:
            return value
        case bpy.types.ID() as block:
            return block.session_uid
        case Iterable() as values:
            return tuple(float(item) if isinstance(item, float) else int(item) if isinstance(item, int | bool) else 0 for item in values)
        case _:
            return None


def effect_socket_summary(entry: bpy.types.SceneCompositorEffect) -> tuple[str, bool, bool, int, tuple[tuple[str, ScalarValue], ...]]:
    """Reads an effect entry's active flags, node-group UID, and scalar input values in O(inputs) without Snapshot.capture."""
    group = entry.node_group
    group_uid = group.session_uid if group is not None else 0
    raw_inputs = getattr(getattr(entry, "properties", None), "inputs", None)
    sockets: tuple[tuple[str, ScalarValue], ...] = tuple((item.identifier, scalar_socket_value(getattr(item, "value", None))) for item in raw_inputs) if raw_inputs is not None else ()
    return (entry.name, entry.enable_for_render, entry.enable_for_preview, group_uid, sockets)


def hot_fingerprint(revision: int, scene: bpy.types.Scene, /, *, slot: int | None = None) -> HotFingerprint:
    """Computes the L1 hot fingerprint (<0.1ms) using only monotonic revision and direct scalar RNA reads."""
    display = scene.display_settings
    view = scene.view_settings
    colorspace = bpy.data.colorspace
    working = working_space()
    render_image = scene.render_image
    active_slot = slot if slot is not None else (render_image.render_slots.active_index if render_image is not None and render_image.render_slots.active is not None else None)
    view_tuple: tuple[ScalarValue, ...] = (
        display.display_device,
        display.emulation,
        view.view_transform,
        view.look,
        view.exposure,
        view.gamma,
        view.use_curve_mapping,
        view.use_white_balance,
        view.white_balance_temperature,
        view.white_balance_tint,
    )
    active_effects = tuple(effect_socket_summary(entry) for entry in scene.compositor_effects if entry.enable_for_preview or entry.enable_for_render)
    return HotFingerprint(
        revision=revision,
        scene_uid=scene.session_uid,
        frame=scene.frame_current_final,
        slot=active_slot,
        color_config=(colorspace.ocio_config_source, colorspace.ocio_config_path, working.name, working.interop_id or ""),
        view_settings=view_tuple,
        active_effect_sockets=active_effects,
    )


# --- [L2_COLD_FINGERPRINT]


@overload
def fingerprinted(owner: Subject, *, weighted: bool = False, before_modifier: Option[str] = NOTHING) -> Outcome[Option[ContentHash]]: ...
@overload
def fingerprinted(owner: tuple[Subject, ...], *, weighted: bool = False, before_modifier: Option[str] = NOTHING) -> Outcome[tuple[Option[ContentHash], ...]]: ...
def fingerprinted(owner: Subject | tuple[Subject, ...], *, weighted: bool = False, before_modifier: Option[str] = NOTHING) -> Outcome[Option[ContentHash]] | Outcome[tuple[Option[ContentHash], ...]]:
    """L2 cold content hash over captured data-block members, buffers, pixels, node graphs, and compositor entries, sharing dependencies across roots.

    Args:
        owner: Image, node tree, node, compositor entry, object, any data-block, or tuple of roots; geometry adds element buffers to members.
        weighted: Whether mesh vertex group weights join the key.
        before_modifier: Object modifier whose input geometry the key covers: object data, vertex groups, earlier modifiers with their groups, and its own members.

    Returns:
        Content hash or tuple of hashes, Nothing for transient images or uncaptured external content, capture faults in root and dependency order.
    """

    def sealed(
        subject: Subject,
        captures: Iterable[Outcome[tuple[object, Iterable[bpy.types.ID | None]]]],
        records: Iterable[object] = (),
        *,
        arrays: tuple[NDArray[numpy.bool | numpy.int32 | numpy.float32 | numpy.float64], ...] = (),
        needs: Iterable[Subject | tuple[Subject]] = (),
    ) -> Outcome[Option[ContentHash]]:
        """Hashes captured records, then folds in the hash of each referenced block and need, Nothing once one has none."""
        held = accumulated(
            captured.bind(
                lambda part: accumulated(hashed(block) if isinstance(block, bpy.types.NodeTree | bpy.types.Image) else Ok(NOTHING) for block in part[1]).map(lambda hashes: (part[0], hashes))
            )
            for captured in captures
        )
        return combined(
            lambda held_parts, needed: (
                Some((*(upstream for _, hashes in held_parts for upstream in hashes), *needed))
                .filter(lambda hashes: NOTHING not in hashes)
                .map(
                    lambda hashes: reduce(
                        partial(content_hash, type(subject)),
                        (key for upstream in hashes for key in upstream.to_list()),
                        content_hash(type(subject), *(record for record, _ in held_parts), *records, arrays=arrays),
                    )
                )
            ),
            held,
            accumulated(map(hashed, needs)),
        )

    def references[T](struct: Native, tree: Tree[T, RnaPath, RnaPath]) -> Iterable[bpy.types.ID | None]:
        """Returns each block the captured values reference once, in first-seen order, `None` standing for an external file."""

        def blocks(path: RnaPath, value: object) -> Iterable[bpy.types.ID | None]:
            match value:
                case IdName():
                    return struct_at(struct, path, bpy.types.ID).to_list()
                case [IdName() | None, *_]:
                    return (block for collection in struct_at(struct, path, bpy.types.bpy_prop_collection).to_list() for block in collection if block is not None)
                case str() if value:
                    return (
                        None
                        for descriptor in Descriptor.resolve(struct, path, bpy.types.Property).to_option().to_list()
                        if descriptor.prop.subtype == "FILE_PATH" and not descriptor.prop.is_path_output
                    )
                case _:
                    return ()

        return dict.fromkeys(block for at, held in tree.rows for name, value in held.rows for block in blocks((*at, *name), value))

    def capture(struct: Native, selection: Option[tuple[Descriptor, ...]] = NOTHING) -> Outcome[tuple[Snapshot, Iterable[bpy.types.ID | None]]]:
        return Snapshot.capture(struct, selection).map(lambda snapshot: (snapshot, references(struct, snapshot.tree)))

    def buffers[T](members: Iterable[bpy.types.Property], *collections: Elements[T]) -> Iterator[NDArray[numpy.bool | numpy.int32 | numpy.float32]]:
        fields = tuple((member.identifier, math.prod(Descriptor.dimensions(member)), DTYPES[type(member)]) for member in members if type(member) in DTYPES)

        def read(row: tuple[Elements[T], tuple[str, int, type[numpy.bool | numpy.int32 | numpy.float32]]]) -> NDArray[numpy.bool | numpy.int32 | numpy.float32]:
            values, (name, size, dtype) = row
            buffer = numpy.empty(len(values) * size, dtype)
            values.foreach_get(name, buffer)
            return buffer

        return map(read, product(collections, fields))

    def image(block: bpy.types.Image) -> Outcome[Option[ContentHash]]:
        match block:
            case (
                bpy.types.Image(source="MOVIE" | "SEQUENCE" | "TILED")
                | bpy.types.Image(type="MULTILAYER" | "RENDER_RESULT")
                | bpy.types.Image(is_multiview=True)
                | bpy.types.Image(source="VIEWER", has_data=False)
            ):
                return Ok(NOTHING)
            case _ if not numpy.asarray(block.size).prod():
                return Ok(NOTHING)
            case _:
                members = Descriptor.saved(block, lambda prop: prop != bpy.types.Image.bl_rna.properties["pixels"])
                settings = msgspec.msgpack.encode((block.type, block.is_float))
                packed = tuple(numpy.frombuffer(file.data, numpy.uint8) for part in block.packed_files for file in option.of_optional(part.packed_file).to_list())
                return combined(lambda arrays, snapshot: Some(content_hash(bpy.types.Image, snapshot, settings, arrays=(arrays, *packed))), pixels(block), Snapshot.capture(block, Some(members)))

    def graph(owner: bpy.types.NodeTree | bpy.types.Node, tree: bpy.types.NodeTree, nodes: Iterable[bpy.types.Node]) -> Outcome[Option[ContentHash]]:
        ordered = sorted(nodes, key=lambda node: node.name)
        kept = frozenset(ordered)

        def linked(link: bpy.types.NodeLink) -> Outcome[tuple[ContentHash, tuple[()]]]:
            source, outlet, target, inlet = endpoints(link)
            connection = msgspec.msgpack.encode((source.name, outlet.identifier, target.name, inlet.identifier, link.multi_input_sort_id))
            return Snapshot.capture(link, Some(Descriptor.saved(link, lambda prop: not prop.is_readonly))).map(lambda snapshot: (content_hash(bpy.types.NodeLink, connection, snapshot), ()))

        return sealed(
            owner,
            (
                capture(tree, Some(Descriptor.saved(tree, lambda prop: not isinstance(prop, bpy.types.CollectionProperty)))),
                *map(capture, ordered),
                *(linked(link) for link in tree.links if link.to_node in kept),
            ),
        )

    def elements(
        block: bpy.types.Mesh | bpy.types.Curve | bpy.types.Curves | bpy.types.PointCloud | bpy.types.GreasePencil | bpy.types.Lattice | bpy.types.MetaBall | bpy.types.Volume,
        *weights: NDArray[numpy.float64],
    ) -> Outcome[Option[ContentHash]]:
        shapes = option.of_optional(block.shape_keys).to_list() if isinstance(block, bpy.types.Mesh | bpy.types.Curve | bpy.types.Lattice) else []
        keys = tuple(key for shape in shapes for key in shape.key_blocks)

        def parts() -> tuple[tuple[Struct, ...], tuple[bpy.types.Attribute, ...], tuple[NDArray[numpy.bool | numpy.int32 | numpy.float32], ...], tuple[tuple[str, str | None], ...]]:
            match block:
                case bpy.types.Mesh():
                    arrays = (
                        *buffers((bpy.types.MeshPolygon.bl_rna.properties["loop_start"],), block.polygons),
                        *buffers(bpy.types.ShapeKeyPoint.bl_rna.properties, *(key.points for key in keys)),
                        *buffers(bpy.types.MeshSkinVertex.bl_rna.properties, *(layer.data for layer in block.skin_vertices)),
                    )
                    return (), tuple(block.attributes), arrays, ()
                case bpy.types.Curve():
                    profiles = tuple(option.of_optional(block.bevel_profile).to_list())
                    arrays = (
                        *buffers(bpy.types.Spline.bl_rna.properties, block.splines),
                        *buffers(bpy.types.SplinePoint.bl_rna.properties, *(spline.points for spline in block.splines)),
                        *buffers(bpy.types.BezierSplinePoint.bl_rna.properties, *(spline.bezier_points for spline in block.splines)),
                        *buffers((bpy.types.ShapeKeyPoint.bl_rna.properties["co"],), *(key.data for key in keys)),
                        *buffers(bpy.types.CurveProfilePoint.bl_rna.properties, *(profile.points for profile in profiles)),
                        *(
                            (*buffers(bpy.types.TextCharacterFormat.bl_rna.properties, block.body_format), *buffers(bpy.types.TextBox.bl_rna.properties, block.text_boxes))
                            if isinstance(block, bpy.types.TextCurve)
                            else ()
                        ),
                    )
                    return profiles, (), arrays, ()
                case bpy.types.Curves():
                    return (), tuple(block.attributes), tuple(buffers(bpy.types.IntAttributeValue.bl_rna.properties, block.curve_offset_data)), ()
                case bpy.types.PointCloud():
                    return (), tuple(block.attributes), (), ()
                case bpy.types.Lattice():
                    arrays = (
                        *buffers((descriptor.prop for descriptor in Descriptor.saved(bpy.types.LatticePoint, lambda prop: not prop.is_readonly)), block.points),
                        *buffers(bpy.types.ShapeKeyPoint.bl_rna.properties, *(key.points for key in keys)),
                    )
                    return (), (), arrays, ()
                case bpy.types.MetaBall():
                    return (), (), tuple(buffers(bpy.types.MetaElement.bl_rna.properties, block.elements)), ()
                case bpy.types.GreasePencil():
                    nodes = (*block.layers, *block.layer_groups)
                    drawings = tuple(drawing for layer in block.layers for frame in layer.frames for drawing in option.of_optional(frame.drawing).to_list())
                    arrays = (
                        *buffers(bpy.types.GreasePencilFrame.bl_rna.properties, *(layer.frames for layer in block.layers)),
                        *buffers(bpy.types.IntAttributeValue.bl_rna.properties, *(drawing.curve_offsets for drawing in drawings)),
                    )
                    labels = tuple((node.name, option.of_optional(node.parent_group).map(lambda group: group.name).to_optional()) for node in nodes)
                    return nodes, (*block.attributes, *(attribute for drawing in drawings for attribute in drawing.attributes)), arrays, labels
                case bpy.types.Volume():
                    return (), (), (), ()

        structs, attributes, arrays, labels = parts()
        named = msgspec.msgpack.encode((
            tuple((attribute.name, attribute.domain, attribute.data_type) for attribute in attributes),
            tuple(option.of_optional(material).map(IdName.of).to_optional() for material in (() if isinstance(block, bpy.types.Lattice) else block.materials)),
            tuple(key.relative_key.name for key in keys),
            labels,
            *(tuple(item.value for item in attribute.data) for attribute in attributes if isinstance(attribute, bpy.types.StringAttribute)),
        ))
        return sealed(
            block,
            (
                capture(struct, Some(Descriptor.saved(struct, lambda prop: not (isinstance(prop, bpy.types.CollectionProperty) or (isinstance(prop, bpy.types.PointerProperty) and prop.is_readonly)))))
                for struct in (block, *shapes, *keys, *structs)
            ),
            (named,),
            arrays=(
                *(
                    array
                    for attribute in attributes
                    for item in definition_at(rna_definition(attribute), ("data", 0)).to_list()
                    for array in buffers(item.properties, *struct_at(attribute, ("data",), bpy.types.bpy_prop_collection).to_list())
                ),
                *arrays,
                *weights,
            ),
        )

    def members(block: bpy.types.ID) -> Outcome[Option[ContentHash]]:
        native = Capture[Value | tuple[IdName | None, ...]](
            block,
            lambda descriptor, struct, _compound: Some(
                tuple(option.of_optional(held).map(IdName.of).to_optional() for held in getattr(struct, descriptor.prop.identifier))
                if isinstance(descriptor.prop, bpy.types.CollectionProperty)
                else descriptor.read(struct)
            ),
            valued=Some(lambda descriptor: not isinstance(descriptor.prop, bpy.types.CollectionProperty | bpy.types.PointerProperty) or isinstance(descriptor.prop.fixed_type, bpy.types.ID)),
            inactive=True,
        )
        captured = catch(native.tree, exception=ReferenceError)().map_error(partial(Fault.of, HostReason.REFUSED, block)).map(lambda tree: (tree, references(block, tree)))
        bones = (
            (msgspec.msgpack.encode(tuple((bone.path_from_id(), option.of_optional(bone.parent).map(lambda parent: parent.path_from_id()).to_optional()) for bone in block.bones)),)
            if isinstance(block, bpy.types.Armature)
            else ()
        )
        return sealed(block, (captured,), bones)

    def item(block: bpy.types.Object) -> Outcome[Option[ContentHash]]:
        earlier = tuple(takewhile(lambda modifier: before_modifier != Some(modifier.name), block.modifiers))
        data = tuple(option.of_optional(block.data).to_list())
        selection = Descriptor.saved(block, lambda prop: prop != bpy.types.Object.bl_rna.properties["modifiers"])
        return sealed(
            block,
            (
                captured.map(lambda part: (part[0], tuple(None for held in part[1] if not isinstance(held, bpy.types.NodeTree) if held not in data)))
                for captured in (capture(block, Some(selection)), *map(capture, block.modifiers[: len(earlier) + 1]))
            ),
            (msgspec.msgpack.encode(tuple(group.name for group in block.vertex_groups)),),
            needs=(
                *(group for modifier in earlier if isinstance(modifier, bpy.types.NodesModifier) for group in option.of_optional(modifier.node_group).to_list()),
                *((held,) if block.vertex_groups else held for held in data),
            ),
        )

    def effect(entry: bpy.types.SceneCompositorEffect) -> Outcome[Option[ContentHash]]:
        return sealed(
            entry,
            map(capture, struct_at(entry, ("properties", "inputs")).to_list()),
            (msgspec.msgpack.encode((entry.enable_for_render, entry.enable_for_preview)),),
            needs=option.of_optional(entry.node_group).to_list(),
        )

    @cache
    def feeding(tree: bpy.types.NodeTree) -> "networkx.DiGraph[bpy.types.Node, dict[str, object], dict[str, object]]":
        links: networkx.DiGraph[bpy.types.Node, dict[str, object], dict[str, object]] = networkx.DiGraph((source, target) for source, _, target, _ in map(endpoints, tree.links))
        links.add_nodes_from(tree.nodes)
        return links

    @cache
    def hashed(key: Subject | tuple[Subject]) -> Outcome[Option[ContentHash]]:
        """Hashes each subject once, a mesh in a tuple of its own together with its vertex group weights."""
        match key:
            case (bpy.types.Mesh() as mesh,):
                weights = (value for index, vertex in enumerate(mesh.vertices) for element in vertex.groups for value in (index, element.group, element.weight))
                return elements(mesh, numpy.fromiter(weights, numpy.float64))
            case (subject,):
                return hashed(subject)
            case bpy.types.Image():
                return image(key)
            case bpy.types.Object():
                return item(key)
            case bpy.types.SceneCompositorEffect():
                return effect(key)
            case bpy.types.NodeTree():
                return graph(key, key, key.nodes)
            case bpy.types.Node(id_data=bpy.types.NodeTree() as tree):
                return graph(key, tree, {key, *networkx.ancestors(feeding(tree), key)})
            case bpy.types.Mesh() | bpy.types.Curve() | bpy.types.Curves() | bpy.types.PointCloud() | bpy.types.GreasePencil() | bpy.types.Lattice() | bpy.types.MetaBall() | bpy.types.Volume():
                return elements(key)
            case bpy.types.ID():
                return members(key)
            case _:
                raise TypeError(key)

    match owner:
        case bpy.types.ID() | bpy.types.Node() | bpy.types.SceneCompositorEffect():
            return hashed((owner,) if weighted else owner)
        case _:
            return accumulated(hashed((subject,) if weighted else subject) for subject in owner)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["REVISIONS", "HotFingerprint", "Revisions", "fingerprinted"]
