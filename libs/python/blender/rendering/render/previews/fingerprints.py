"""Whether a preview still shows its source: fingerprints of what it is drawn from, and the revisions of a scene."""

from collections.abc import Generator, Iterable, Iterator, Mapping
from contextlib import contextmanager, ExitStack
from functools import cache
from itertools import chain, count, product, takewhile
import math
from typing import Final, overload

import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.collections import seq
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.addons.addon import Addon
from rasm.addons.drawing.overlays import RedrawSignal
from rasm.addons.lifecycle.callbacks import Handler
from rasm.addons.lifecycle.resources import Resource
from rasm.datablocks.evaluation.updates import when_updated
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import bpy_type, BpyStruct, definition_at, RnaOwner, struct_at
from rasm.datablocks.rna.values import DTYPES, Value
from rasm.datablocks.snapshots.records import Snapshot
from rasm.image_data.pixels import read_pixels
from rasm.nodes.trees.keys import runtime_properties
from rasm.nodes.trees.links import endpoints, interface_sockets
from rasm.nodes.trees.traversal import predecessors
from rasm.records.faults import accumulated, combined, Outcome
from rasm.records.hashes import content_hash, ContentHash
from rasm.records.iterables import reachable
from rasm.render.execution.render import private_scenes

# --- [TYPES] ----------------------------------------------------------------------------

type Elements[T] = bpy.types.bpy_prop_collection[T]
type Subject = bpy.types.ID | bpy.types.Node | bpy.types.SceneCompositorEffect


class SceneRevisions:
    """How often each scene changed, by its edits, renders and frames, as an add-on hears of them. A private scene never changes."""

    __slots__ = ("_baseline", "_clock", "_scenes", "changed")

    def __init__(self) -> None:
        """Starts before the first change."""
        self.changed = RedrawSignal()
        self._clock = count(1)
        self._baseline = 0
        self._scenes: dict[int, int] = {}

    def revision(self, scene: bpy.types.Scene, /) -> int:
        """Returns the number of the last change of a scene."""
        return self._scenes.get(scene.session_uid, self._baseline)

    def advance(self, scene: bpy.types.Scene | None = None, /) -> Outcome[None]:
        """Counts a change of one scene, or of all after another file or an undo step, and tells who follows `changed`."""
        if scene is None:
            self._baseline = next(self._clock)
            self._scenes.clear()
        else:
            self._scenes[scene.session_uid] = next(self._clock)
        return self.changed.fired()

    def fingerprint(self, scene: bpy.types.Scene, /) -> tuple[object, ...]:
        """Reads what a picture of a scene depends on without a deep read: its last change, frame, slot and view, the color configuration, and the live inputs of its effects."""
        display, view, colorspace, image = scene.display_settings, scene.view_settings, bpy.data.colorspace, scene.render_image
        return (
            self.revision(scene),
            scene.session_uid,
            scene.frame_current_final,
            None if image is None or image.render_slots.active is None else image.render_slots.active_index,
            (colorspace.ocio_config_source, colorspace.ocio_config_path, colorspace.working_space, colorspace.working_space_interop_id),
            (display.display_device, display.emulation, view.view_transform, view.look, view.exposure, view.gamma, view.use_curve_mapping),
            (view.use_white_balance, view.white_balance_temperature, view.white_balance_tint),
            tuple(_effect_state(entry) for entry in scene.compositor_effects if entry.enable_for_preview or entry.enable_for_render),
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


@overload
def content_fingerprint(owner: Subject, *, weighted: bool = False, before_modifier: Option[str] = NOTHING) -> Outcome[Option[ContentHash]]: ...


@overload
def content_fingerprint(owner: tuple[Subject, ...], *, weighted: bool = False, before_modifier: Option[str] = NOTHING) -> Outcome[tuple[Option[ContentHash], ...]]: ...


def content_fingerprint(
    owner: Subject | tuple[Subject, ...], *, weighted: bool = False, before_modifier: Option[str] = NOTHING
) -> Outcome[Option[ContentHash]] | Outcome[tuple[Option[ContentHash], ...]]:
    """Hash shared dependencies once. Transient images and uncaptured external content leave the preview uncached."""
    roots = frozenset(owner if isinstance(owner, tuple) else (owner,))

    def sealed(
        subject: Subject,
        captures: Iterable[Outcome[tuple[object, Iterable[bpy.types.ID | None]]]],
        records: Iterable[object] = (),
        *,
        arrays: tuple[NDArray[numpy.bool | numpy.int32 | numpy.float32 | numpy.float64], ...] = (),
        needs: Iterable[Subject | tuple[Subject]] = (),
    ) -> Outcome[Option[ContentHash]]:
        """Hashes captured records, then folds in the hash of each referenced block and need, Nothing once one has none."""

        def combined_parts(parts: tuple[tuple[object, Iterable[bpy.types.ID | None]], ...]) -> Outcome[Option[ContentHash]]:
            references = dict.fromkeys(reference for _, linked in parts for reference in linked)

            def digested(keys: tuple[Option[ContentHash], ...]) -> Option[ContentHash]:
                digests = tuple(digest for key in keys for digest in key.to_list())
                return Some(content_hash(type(subject), *(record for record, _ in parts), *records, *digests, arrays=arrays)) if len(digests) == len(keys) else NOTHING

            return accumulated(chain((hashed(reference) if reference is not None else Ok(NOTHING) for reference in references), map(hashed, needs))).map(digested)

        return accumulated(captures).bind(combined_parts)

    def references(struct: RnaOwner, values: Mapping[str, object]) -> Iterable[bpy.types.ID | None]:
        """Returns each block the captured values reference once, in first-seen order, `None` standing for an external file."""

        def blocks(path: str, value: object) -> Iterable[bpy.types.ID | None]:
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

        return dict.fromkeys(block for path, value in values.items() for block in blocks(path, value))

    def capture(struct: RnaOwner, selection: tuple[Descriptor, ...] | None = None) -> Outcome[tuple[Snapshot, Iterable[bpy.types.ID | None]]]:
        return Snapshot.capture(struct, selection).map(lambda snapshot: (snapshot, references(struct, snapshot.values)))

    capture_node = cache(capture)

    @cache
    def tree_members(tree: bpy.types.NodeTree) -> Outcome[tuple[Snapshot, Iterable[bpy.types.ID | None]]]:
        return capture(tree, Descriptor.saved(tree, lambda prop: not isinstance(prop, bpy.types.CollectionProperty)))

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
                return combined(read_pixels(block), Snapshot.capture(block, members)).map(lambda arrays, snapshot: Some(content_hash(bpy.types.Image, snapshot, settings, arrays=(arrays, *packed))))

    @cache
    def linked(link: bpy.types.NodeLink) -> Outcome[tuple[ContentHash, tuple[()]]]:
        source, outlet, target, inlet = endpoints(link)
        connection = msgspec.msgpack.encode((source.name, outlet.identifier, target.name, inlet.identifier, link.multi_input_sort_id))
        return Snapshot.capture(link, Descriptor.saved(link, lambda prop: not prop.is_readonly)).map(lambda snapshot: (content_hash(bpy.types.NodeLink, connection, snapshot), ()))

    def graph(owner: bpy.types.NodeTree | bpy.types.Node, tree: bpy.types.NodeTree, nodes: Iterable[bpy.types.Node]) -> Outcome[Option[ContentHash]]:
        ordered = sorted(nodes, key=lambda node: node.name)
        kept = frozenset(ordered)
        return sealed(owner, chain((tree_members(tree),), map(capture_node, ordered), (linked(link) for link in tree.links if link.to_node in kept)))

    def elements(
        block: bpy.types.Mesh | bpy.types.Curve | bpy.types.Curves | bpy.types.PointCloud | bpy.types.GreasePencil | bpy.types.Lattice | bpy.types.MetaBall | bpy.types.Volume,
        *weights: NDArray[numpy.float64],
    ) -> Outcome[Option[ContentHash]]:
        shapes = option.of_optional(block.shape_keys).to_list() if isinstance(block, bpy.types.Mesh | bpy.types.Curve | bpy.types.Lattice) else []
        keys = tuple(key for shape in shapes for key in shape.key_blocks)

        def parts() -> tuple[tuple[BpyStruct, ...], tuple[bpy.types.Attribute, ...], tuple[NDArray[numpy.bool | numpy.int32 | numpy.float32], ...], tuple[tuple[str, str | None], ...]]:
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
                capture(struct, Descriptor.saved(struct, lambda prop: not (isinstance(prop, bpy.types.CollectionProperty) or (isinstance(prop, bpy.types.PointerProperty) and prop.is_readonly))))
                for struct in (block, *shapes, *keys, *structs)
            ),
            (named,),
            arrays=(
                *(
                    array
                    for attribute in attributes
                    for item in definition_at(attribute, "data[0]").to_list()
                    for array in buffers(item.properties, *struct_at(attribute, "data", bpy.types.bpy_prop_collection).to_list())
                ),
                *arrays,
                *weights,
            ),
        )

    def members(block: bpy.types.ID) -> Outcome[Option[ContentHash]]:
        def linked(prop: bpy.types.Property) -> bool:
            match prop:
                case bpy.types.CollectionProperty(fixed_type=fixed) | bpy.types.PointerProperty(fixed_type=fixed, is_readonly=True):
                    return fixed is not None and (fixed.identifier == bpy.types.ID.__name__ or bpy_type(bpy.types.ID, fixed.identifier).is_ok())
                case _:
                    return False

        def named(descriptor: Descriptor) -> Value | tuple[IdName | None, ...]:
            return (
                tuple(option.of_optional(held).map(IdName.of).to_optional() for held in getattr(block, descriptor.prop.identifier))
                if isinstance(descriptor.prop, bpy.types.CollectionProperty)
                else descriptor.read(block)
            )

        blocks = {descriptor.path: named(descriptor) for descriptor in Descriptor.saved(block, linked, inactive=True)}
        captured = Snapshot.capture(block, inactive=True).map(lambda snapshot: ((snapshot, blocks), references(block, {**snapshot.values, **blocks})))
        bones = (
            (msgspec.msgpack.encode(tuple((bone.path_from_id(), option.of_optional(bone.parent).map(lambda parent: parent.path_from_id()).to_optional()) for bone in block.bones)),)
            if isinstance(block, bpy.types.Armature)
            else ()
        )
        return sealed(block, (captured,), bones)

    def item(block: bpy.types.Object) -> Outcome[Option[ContentHash]]:
        earlier = tuple(takewhile(lambda modifier: block not in roots or before_modifier != Some(modifier.name), block.modifiers))
        data = tuple(option.of_optional(block.data).to_list())
        selection = Descriptor.saved(block, lambda prop: prop != bpy.types.Object.bl_rna.properties["modifiers"])
        return sealed(
            block,
            (captured.map(lambda part: (part[0], tuple(held for held in part[1] if held not in data))) for captured in (capture(block, selection), *map(capture, block.modifiers[: len(earlier) + 1]))),
            (msgspec.msgpack.encode(tuple(group.name for group in block.vertex_groups)),),
            needs=((held,) if block.vertex_groups else held for held in data),
        )

    def effect(entry: bpy.types.SceneCompositorEffect) -> Outcome[Option[ContentHash]]:
        return sealed(
            entry,
            map(capture, runtime_properties(entry, "inputs").to_option().to_list()),
            (msgspec.msgpack.encode((entry.enable_for_render, entry.enable_for_preview)),),
            needs=option.of_optional(entry.node_group).to_list(),
        )

    feeding = cache(predecessors)

    active: set[Subject | tuple[Subject]] = set()

    @cache
    def hashed(key: Subject | tuple[Subject]) -> Outcome[Option[ContentHash]]:
        match key in active:
            case True:
                return Ok(NOTHING)
            case False:
                active.add(key)
        try:
            return captured_subject(key)
        finally:
            active.remove(key)

    def captured_subject(key: Subject | tuple[Subject]) -> Outcome[Option[ContentHash]]:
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
                return graph(key, tree, reachable((key,), lambda node: feeding(tree)[node]))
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


def _effect_state(entry: bpy.types.SceneCompositorEffect, /) -> tuple[object, ...]:
    """Reads an effect's flags, group and live inputs by their interface identifiers."""
    group = entry.node_group
    inputs = (
        (socket.identifier, value)
        for tree in option.of_optional(group).to_list()
        for socket in interface_sockets(tree, "INPUT")
        for held in runtime_properties(entry, f"inputs.{socket.identifier}").to_option().to_list()
        for value in Descriptor.resolve(held, "value", bpy.types.Property).map(lambda descriptor, held=held: descriptor.read(held)).to_option().to_list()
    )
    return entry.name, entry.enable_for_render, entry.enable_for_preview, None if group is None else group.session_uid, *inputs


@contextmanager
def _revisions(addon: Addon, /) -> Generator[SceneRevisions]:
    held, handlers = SceneRevisions(), bpy.app.handlers

    def edited(scene: bpy.types.Scene, *_: object) -> Outcome[None]:
        return Ok(None) if scene.session_uid in private_scenes() else held.advance(scene)

    def replaced() -> Outcome[None]:
        return held.advance()

    hooks = (
        Handler(handlers.depsgraph_update_post, when_updated((bpy.types.ID,), edited)),
        *(Handler(event, edited) for event in (handlers.render_complete, handlers.render_cancel, handlers.render_post, handlers.frame_change_post, handlers.animation_playback_post)),
        *(Handler(event, replaced) for event in (handlers.load_post, handlers.undo_post, handlers.redo_post)),
    )
    with ExitStack() as scope:
        seq.iter(lambda hook: addon.log.faults(scope.enter_context(hook.held(addon))))(hooks)
        yield held


# --- [COMPOSITION] ----------------------------------------------------------------------

REVISIONS: Final = Resource[SceneRevisions](made=_revisions)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["REVISIONS", "content_fingerprint"]
