"""Data-block content hashes over members, buffers, pixels, node graphs, and compositor entries, sharing dependencies across roots."""

from collections.abc import Iterable, Iterator
from functools import cache, partial, reduce
from itertools import product, takewhile
import math
from typing import overload

import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec
import networkx
import numpy
from numpy.typing import NDArray

from rasm.records import accumulated, combined, content_hash, ContentHash, Fault, Outcome, Tree

from ...data._ids.images import pixels
from ...data._ids.store import IdName
from ...data._lifecycle.reports import Refusal
from ...data._rna.descriptors import Descriptor, DTYPES, Value
from ...data._rna.paths import definition_at, Native, rna_definition, RnaPath, Struct, struct_at
from ...data._rna.snapshots import Capture, Snapshot
from ...nodes._trees import endpoints

# --- [TYPES] ----------------------------------------------------------------------------

type _Elements[T] = bpy.types.bpy_prop_collection[T]
type _Subject = bpy.types.ID | bpy.types.Node | bpy.types.SceneCompositorEffect

# --- [OPERATIONS] -----------------------------------------------------------------------


@overload
def fingerprinted(owner: _Subject, *, weighted: bool = False, before_modifier: Option[str] = NOTHING) -> Outcome[Option[ContentHash]]: ...
@overload
def fingerprinted(owner: tuple[_Subject, ...], *, weighted: bool = False, before_modifier: Option[str] = NOTHING) -> Outcome[tuple[Option[ContentHash], ...]]: ...
def fingerprinted(owner: _Subject | tuple[_Subject, ...], *, weighted: bool = False, before_modifier: Option[str] = NOTHING) -> Outcome[Option[ContentHash]] | Outcome[tuple[Option[ContentHash], ...]]:
    """Hashes captured data-block content, upstream node graphs, or compositor entries, sharing dependencies across tuple roots.

    Args:
        owner: Image, node tree, node, compositor entry, object, any data-block, or tuple of roots; geometry adds element buffers to members.
        weighted: Whether mesh vertex group weights join the key.
        before_modifier: Object modifier whose input geometry the key covers: object data, vertex groups, earlier modifiers with their groups, and its own members.

    Returns:
        Content hash or tuple of hashes, Nothing for transient images or uncaptured external content, capture faults in root and dependency order.

    Notes:
        Graph keys capture saved members and referenced node trees and images. Evaluated frame, scene, engine, and color context belong to callers.
    """

    def sealed(
        subject: _Subject,
        captures: Iterable[Outcome[tuple[object, Iterable[bpy.types.ID | None]]]],
        records: Iterable[object] = (),
        *,
        arrays: tuple[NDArray[numpy.bool | numpy.int32 | numpy.float32 | numpy.float64], ...] = (),
        needs: Iterable[_Subject | tuple[_Subject]] = (),
    ) -> Outcome[Option[ContentHash]]:
        """Hashes captured records, then folds in the hash of each referenced block and need, Nothing once one has none."""
        held = accumulated(
            captured.bind(
                lambda part: accumulated(hashed(block) if isinstance(block, bpy.types.NodeTree | bpy.types.Image) else Ok(NOTHING) for block in part[1]).map(lambda hashes: (part[0], hashes))
            )
            for captured in captures
        )
        return combined(
            lambda held, needed: (
                Some((*(upstream for _, hashes in held for upstream in hashes), *needed))
                .filter(lambda hashes: NOTHING not in hashes)
                .map(
                    lambda hashes: reduce(
                        partial(content_hash, type(subject)),
                        (key for upstream in hashes for key in upstream.to_list()),
                        content_hash(type(subject), *(record for record, _ in held), *records, arrays=arrays),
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

    def buffers[T](members: Iterable[bpy.types.Property], *collections: _Elements[T]) -> Iterator[NDArray[numpy.bool | numpy.int32 | numpy.float32]]:
        fields = tuple((member.identifier, math.prod(Descriptor.dimensions(member)), DTYPES[type(member)]) for member in members if type(member) in DTYPES)

        def read(row: tuple[_Elements[T], tuple[str, int, type[numpy.bool | numpy.int32 | numpy.float32]]]) -> NDArray[numpy.bool | numpy.int32 | numpy.float32]:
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
        captured = catch(native.tree, exception=ReferenceError)().map_error(partial(Fault.of, Refusal.REFUSED, block)).map(lambda tree: (tree, references(block, tree)))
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
    def hashed(key: _Subject | tuple[_Subject]) -> Outcome[Option[ContentHash]]:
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

__all__ = ["fingerprinted"]
