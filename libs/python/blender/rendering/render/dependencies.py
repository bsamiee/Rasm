"""What a picture is made from: every data-block that a scene, a node or an effect reaches, each hashed by what it holds itself."""

from collections.abc import Callable, Iterable, Iterator, Mapping
from functools import cache
from itertools import chain, starmap, takewhile
import math
from typing import Final, overload

import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
from idprop.types import IDPropertyArray
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.blend_files.paths import external_files, ExternalFile
from rasm.datablocks.animation import animated_paths
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import bpy_type, BpyStruct, struct_at
from rasm.datablocks.rna.values import DTYPES, Value
from rasm.datablocks.snapshots.records import Snapshot
from rasm.image_data.pixels import read_pixels
from rasm.nodes.trees.keys import runtime_properties
from rasm.nodes.trees.links import endpoints, interface_of
from rasm.records.faults import accumulated, Outcome
from rasm.records.hashes import content_hash, ContentHash
from rasm.records.iterables import grouped, reachable
from rasm.render.compositor_effects import render_effects
from rasm.render.view_layers.selection import layer_of, rendered_layers, rendered_objects

# --- [TYPES] ----------------------------------------------------------------------------

type Numbers = NDArray[numpy.bool | numpy.uint8 | numpy.int32 | numpy.float32 | numpy.float64]
type Geometry = bpy.types.Mesh | bpy.types.Curve | bpy.types.Curves | bpy.types.PointCloud | bpy.types.GreasePencil | bpy.types.Key | bpy.types.Action
type Selected = tuple[BpyStruct, tuple[Descriptor, ...] | None]
type Subject = bpy.types.ID | bpy.types.Node | bpy.types.SceneCompositorEffect | bpy.types.ViewLayer
type Reached = Subject | tuple[bpy.types.ID]
"""Subject, or a data-block in a tuple for its shape without the materials it wears, as a view layer that overrides them shows it."""


class _Content(msgspec.Struct, frozen=True):
    """Hash of what a subject holds itself, what it refers to, and whether the hash tells all of it."""

    digest: ContentHash = b""
    refers: tuple[Reached, ...] = ()
    complete: bool = True


# --- [VALUES] ---------------------------------------------------------------------------

UNKNOWN: Final = _Content(complete=False)
UNSEEN: Final = frozenset(
    kind.bl_rna.properties[name]
    for kind, names in (
        (bpy.types.Node, {"color", "color_tag", "height", "hide", "label", "location", "location_absolute", "panel_states", "parent", "select", "show_options"}),
        (bpy.types.Node, {"show_preview", "show_texture", "use_custom_color", "width"}),
        (bpy.types.CompositorNodeOutputFile, {"directory", "file_name", "file_output_items"}),
        (bpy.types.ViewLayer, {"active_aov", "active_aov_index", "active_layer_collection", "active_lightgroup", "active_lightgroup_index", "depsgraph", "use"}),
        (bpy.types.Object, {"dimensions", "modifiers"}),
        (bpy.types.Scene, {"active_clip", "compositor_effects", "cursor", "frame_end", "frame_float", "frame_preview_end", "frame_preview_start"}),
        (bpy.types.Scene, {"frame_start", "frame_step", "frame_subframe", "keying_sets", "lock_frame_selection_to_range", "playback_loop_mode", "safe_areas"}),
        (bpy.types.Scene, {"show_keys_from_selected_only", "show_subframe", "sync_mode", "time_jump_delta", "time_jump_unit", "timeline_markers", "tool_settings"}),
        (bpy.types.Scene, {"transform_orientation_slots", "use_preview_range", "view_layers", "world", "wrap_timeline_navigation"}),
    )
    for name in names
)
"""Members no picture shows, or that its frames, its path or another subject tells."""

UNSEEN_LEAVES: Final = frozenset({
    *("active", "active_index", "active_material", "active_material_index", "active_shape_key_index", "hide_select", "hide_viewport", "paint_active_slot", "select", "show_expanded"),
    *("frame_current", "matrix", "matrix_basis", "matrix_local", "matrix_world"),
    *("stamp_note_text", "use_lock_interface", "use_overwrite", "use_placeholder", "use_single_layer", "use_stamp_note"),
})
"""Last steps of the paths an editor alone reads, that Blender computes from others or that a render sets for itself."""

# --- [OPERATIONS] -----------------------------------------------------------------------


def dependencies(*parts: tuple[bpy.types.Scene, str | None, *tuple[bpy.types.Object, ...]]) -> Outcome[tuple[Mapping[str, str | None], ...]]:
    """Returns what the picture of each scene, or of one of its view layers, is made from, through its own cameras and any others named after it.

    A picture that would come out the same has the same answer after a save, on another day and under another output path, so two answers differ in the data-blocks that changed in between.
    Frames are left out, and a data-block that many pictures share is read once. A library counts by its file, as a render reads what someone saved there since this file was opened.

    Returns:
        A hash of each data-block by its type and name, `None` for one nobody can tell, such as an image painted on and not saved, or the fault of a view layer that is not there.
    """
    read = _reader()

    def pictured(scene: bpy.types.Scene, name: str | None, *cameras: bpy.types.Object) -> Outcome[Mapping[str, str | None]]:
        layers = Ok(rendered_layers(scene)) if name is None else layer_of(scene, name).map(lambda layer: (layer,))
        return layers.bind(lambda held: _reached((scene, *cameras), read, lambda subject: not isinstance(subject, bpy.types.ViewLayer) or subject.id_data != scene or subject in held)).map(_by_name)

    return accumulated(starmap(pictured, parts))


def settings_fingerprint(scene: bpy.types.Scene, /) -> Outcome[ContentHash]:
    """Hashes the settings of a scene that a picture shows, those of its layers and all it refers to left out."""
    return _reader()(scene).map(lambda held: held.digest)


@overload
def content_fingerprint(owner: Subject, *, before_modifier: str | None = None) -> Outcome[Option[ContentHash]]: ...


@overload
def content_fingerprint(owner: tuple[Subject, ...], *, before_modifier: str | None = None) -> Outcome[tuple[Option[ContentHash], ...]]: ...


def content_fingerprint(owner: Subject | tuple[Subject, ...], *, before_modifier: str | None = None) -> Outcome[Option[ContentHash]] | Outcome[tuple[Option[ContentHash], ...]]:
    """Hashes a data-block, an effect, or a node with those it reads, together with all they reach.

    Args:
        owner: What to hash. Several read once what they share.
        before_modifier: Last modifier that counts of an object among the owners.

    Returns:
        A hash for each, Nothing where nobody can tell a part of it, such as the render of a scene or a file that is not there.
    """
    owners = owner if isinstance(owner, tuple) else (owner,)
    read = _reader(frozenset(owners), before_modifier)

    def whole(subject: Subject) -> Outcome[Option[ContentHash]]:
        return _reached((subject,), read).map(lambda found: NOTHING if None in found.values() else Some(content_hash(type(subject), *found.values())))

    return accumulated(map(whole, owner)) if isinstance(owner, tuple) else whole(owner)


# --- [REACH]


def _reached(seeds: tuple[Reached, ...], read: Callable[[Reached], Outcome[_Content]], shown: Callable[[Reached], bool] = lambda _: True, /) -> Outcome[Mapping[Reached, ContentHash | None]]:
    """Returns the hash of everything subjects reach, themselves among it, `None` for what nobody can tell."""
    found = reachable(seeds, lambda subject: read(subject).map(lambda held: tuple(filter(shown, held.refers))).default_value(()))
    return accumulated(read(subject).map(lambda held, subject=subject: (subject, held.digest if held.complete else None)) for subject in found).map(dict[Reached, ContentHash | None])


def _by_name(found: Mapping[Reached, ContentHash | None], /) -> Mapping[str, str | None]:
    """Joins the hashes of each data-block with those of its nodes and effects under its type and name."""
    owners = {subject: subject[0] if isinstance(subject, tuple) else subject if isinstance(subject, bpy.types.ViewLayer) else subject.id_data for subject in found}
    trees = {tree: owner for owner in owners.values() if isinstance(tree := getattr(owner, "node_tree", None), bpy.types.NodeTree) and tree.is_embedded_data}

    def name(owner: bpy.types.ID | bpy.types.ViewLayer) -> str:
        return f"{owner.bl_rna.name} {owner.name_full if isinstance(owner, bpy.types.ID) else f'{owner.name} of {owner.id_data.name_full}'}"

    joined = grouped((name(trees.get(owners[subject], owners[subject])), digest) for subject, digest in found.items())
    return {key: None if None in digests else content_hash(_Content, *dict.fromkeys(digests)).hex() for key, digests in joined.items()}


# --- [CONTENT]


def _reader(roots: frozenset[Subject] = frozenset(), before_modifier: str | None = None, /) -> Callable[[Reached], Outcome[_Content]]:
    """Returns what reads a subject, once however many reach it. From roots, a scene counts for its render, which nobody can tell, and a library for what the open file read of it."""

    @cache
    def links(tree: bpy.types.NodeTree) -> Mapping[bpy.types.Node, tuple[bpy.types.NodeLink, ...]]:
        return grouped((endpoints(link)[2], link) for link in sorted(tree.links, key=lambda link: link.multi_input_sort_id))

    @cache
    def weights(mesh: bpy.types.Mesh) -> Numbers:
        return numpy.fromiter((value for index, vertex in enumerate(mesh.vertices) for held in vertex.groups for value in (index, held.group, held.weight)), numpy.float64)

    @cache
    def stamps(block: bpy.types.ID) -> tuple[tuple[str, int, int] | None, ...]:
        return tuple(_stamp(file) for file in external_files(caches=True, subset={block}) if file.owner == block)

    def content(subject: Reached) -> Outcome[_Content]:
        match subject:
            case (block,):
                return read(block).map(lambda held: msgspec.structs.replace(held, refers=_unworn(held.refers)))
            case bpy.types.Node(id_data=bpy.types.NodeTree() as tree) as node:
                items = node.file_output_items if isinstance(node, bpy.types.CompositorNodeOutputFile) else ()
                ends = tuple((*endpoints(link), link.is_muted) for link in links(tree).get(node, ()))
                rows = tuple((source.name, outlet.identifier, inlet.identifier, muted) for source, outlet, _, inlet, muted in ends)
                return _sealed(node, ((node, _seen(node)), *((item, None) for item in items)), rows, refers=(source for source, *_ in ends))
            case bpy.types.NodeTree() as tree:
                nodes = (node for node in sorted(tree.nodes, key=lambda node: node.name) if not isinstance(node, bpy.types.NodeFrame))
                own = Descriptor.saved(tree, lambda prop: not isinstance(prop, bpy.types.CollectionProperty) and prop.identifier != "interface")
                return _sealed(tree, ((tree, own), *((item, None) for item in interface_of(tree).items_tree)), refers=nodes)
            case bpy.types.SceneCompositorEffect() as effect:
                inputs = ((held, None) for held in runtime_properties(effect, "inputs").to_option().to_list())
                return _sealed(effect, inputs, (effect.enable_for_render, effect.enable_for_preview), refers=option.of_optional(effect.node_group).to_list())
            case bpy.types.Scene() if roots:
                return Ok(UNKNOWN)
            case bpy.types.Scene() as scene:
                cameras = (camera for marker in scene.timeline_markers if (camera := marker.camera) is not None)
                return _sealed(scene, ((scene, _seen(scene)),), refers=(*render_effects(scene), *cameras, *rendered_layers(scene)))
            case bpy.types.ViewLayer(id_data=bpy.types.Scene() as scene) as layer:
                items = rendered_objects(layer)
                world = option.of_optional(layer.world_override or scene.world).to_list()
                return _sealed(
                    layer, ((layer, _seen(layer)),), tuple(sorted(item.name_full for item in items)), refers=(*(items if layer.material_override is None else ((item,) for item in items)), *world)
                )
            case bpy.types.Object() as item:
                earlier = tuple(takewhile(lambda modifier: item not in roots or modifier.name != before_modifier, item.modifiers))
                bones = () if item.pose is None else ((bone, ()) for bone in item.pose.bones)
                arrays = (weights(item.data),) if item.vertex_groups and isinstance(item.data, bpy.types.Mesh) else ()
                modifiers = ((modifier, None) for modifier in item.modifiers[: len(earlier) + 1])
                return _sealed(item, ((item, _seen(item)), *modifiers, *bones), tuple(group.name for group in item.vertex_groups), arrays=arrays)
            case bpy.types.Library():
                return Ok(_Content())
            case bpy.types.Image():
                return _image(subject)
            case bpy.types.Mesh() | bpy.types.Curve() | bpy.types.Curves() | bpy.types.PointCloud() | bpy.types.GreasePencil() | bpy.types.Key() | bpy.types.Action():
                return _geometry(subject)
            case bpy.types.ID():
                return _block(subject)
            case _:
                raise TypeError(subject)

    @cache
    def read(subject: Reached) -> Outcome[_Content]:
        block = subject if isinstance(subject, bpy.types.ID) else subject.id_data if isinstance(subject, bpy.types.Node) else None
        files = () if block is None else stamps(block)
        library = None if roots or block is None else block.library
        whole = content(subject) if library is None else content(subject).map(lambda held: msgspec.structs.replace(held, refers=(*held.refers, library)))
        return whole.map(lambda held: msgspec.structs.replace(held, digest=content_hash(_Content, held.digest, files), complete=held.complete and None not in files)) if files else whole

    return read


def _stamp(file: ExternalFile, /) -> tuple[str, int, int] | None:
    """Tells a file by its name, size and time, `None` for one that is not there, unless it is a cache nobody baked."""
    found = catch(file.path.stat, exception=OSError)().map(lambda held: (file.path.name, held.st_size, held.st_mtime_ns))
    return found.default_value((file.path.name, 0, 0) if file.metadata.is_cache else None)


def _unworn(refers: tuple[Reached, ...], /) -> tuple[Reached, ...]:
    """Leaves out the materials data-blocks wear, all the way down. Those a node tree gives stay."""
    return tuple((held,) if isinstance(held, bpy.types.ID) and not isinstance(held, bpy.types.NodeTree) else held for held in refers if not isinstance(held, bpy.types.Material))


def _seen(struct: BpyStruct, /) -> tuple[Descriptor, ...]:
    return Descriptor.saved(struct, lambda prop: prop not in UNSEEN)


def _captured(struct: BpyStruct, selection: tuple[Descriptor, ...] | None, /) -> Outcome[tuple[tuple[object, ...], tuple[bpy.types.ID, ...]]]:
    """Reads what a struct holds, the numbers of its custom properties among it, as shaders and drivers read them.

    Left out are what only an editor shows, what animation gives it at one frame or another, and the paths of files and libraries, which are others in a copy of the file.

    Returns:
        The type of the struct with its values and numbers, and the data-blocks among the values.
    """
    moving = frozenset(animated_paths(struct, muted=False).default_value(()))

    def unseen(path: str, value: Value) -> bool:
        leaf = path.rpartition(".")[2]
        found = Descriptor.resolve(struct, path, bpy.types.StringProperty) if isinstance(value, str) and not {"/", "\\"}.isdisjoint(value) else None
        names_file = found is not None and found.map(lambda held: held.prop.subtype.endswith("_PATH")).default_value(value=False)
        return names_file or path in moving or leaf in UNSEEN_LEAVES or leaf.startswith(("preview_", "use_preview_"))

    def told(held: Snapshot) -> tuple[tuple[object, ...], tuple[bpy.types.ID, ...]]:
        values = {path: value for path, value in held.values.items() if not unseen(path, value)}
        blocks = tuple(block for path, value in values.items() if isinstance(value, IdName) for block in struct_at(struct, path, bpy.types.ID).to_list())
        custom = catch(lambda: {key: value for key, value in struct.items() if f'["{key}"]' not in moving}, exception=TypeError)().default_value({})
        numbers = {key: tuple(value) if isinstance(value, IDPropertyArray) else value for key, value in custom.items() if isinstance(value, bool | int | float | IDPropertyArray)}
        return (held.struct, {path: value.name if isinstance(value, IdName) else value for path, value in values.items()}, numbers), blocks

    return Snapshot.capture(struct, selection).map(told)


def _sealed(subject: Subject, structs: Iterable[Selected], *records: object, arrays: Iterable[Numbers] = (), refers: Iterable[Reached] = ()) -> Outcome[_Content]:
    """Hashes what structs of a subject hold together with its other records, and lists all they refer to."""
    return accumulated(starmap(_captured, structs)).map(
        lambda parts: _Content(
            digest=content_hash(type(subject), *(record for record, _ in parts), *records, arrays=tuple(arrays)),
            refers=tuple(dict.fromkeys(chain(chain.from_iterable(blocks for _, blocks in parts), refers))),
        )
    )


def _block(block: bpy.types.ID, *records: object, structs: Iterable[Selected] = (), arrays: Iterable[Numbers] | None = None) -> Outcome[_Content]:
    """Reads a data-block of any type with those its collections and fixed pointers hold. Where `arrays` hold its other collections, no item of them is read."""

    def linked(prop: bpy.types.Property) -> bool:
        match prop:
            case bpy.types.CollectionProperty(fixed_type=fixed) | bpy.types.PointerProperty(fixed_type=fixed, is_readonly=True):
                return fixed is not None and (fixed.identifier == bpy.types.ID.__name__ or bpy_type(bpy.types.ID, fixed.identifier).is_ok())
            case _:
                return False

    values = (getattr(block, found.prop.identifier) for found in Descriptor.saved(block, linked))
    blocks = tuple(item for value in values for item in ((value,) if isinstance(value, bpy.types.ID) else value or ()) if item is not None)
    bones = tuple(
        (bone.name, None if bone.parent is None else bone.parent.name, *map(tuple, bone.matrix_local), bone.length) for bone in (block.bones if isinstance(block, bpy.types.Armature) else ())
    )
    own = Descriptor.saved(block, lambda prop: arrays is None or not isinstance(prop, bpy.types.CollectionProperty))
    return _sealed(block, ((block, own), *structs), tuple(held.name for held in blocks), bones, *records, arrays=arrays or (), refers=blocks)


def _image(image: bpy.types.Image, /) -> Outcome[_Content]:
    """Reads an image by its file or its packed data, else by its pixels, which a render, a painted tile and a viewer without data do not give."""
    settings = ((image, Descriptor.saved(image, lambda prop: prop != bpy.types.Image.bl_rna.properties["pixels"])),)
    packed = tuple(numpy.frombuffer(file.data, numpy.uint8) for part in image.packed_files if (file := part.packed_file) is not None)
    match image:
        case bpy.types.Image(is_dirty=False, source="FILE" | "SEQUENCE" | "MOVIE" | "TILED", filepath=path) if packed or path:
            return _sealed(image, settings, arrays=packed)
        case (
            bpy.types.Image(type="RENDER_RESULT" | "MULTILAYER")
            | bpy.types.Image(source="SEQUENCE" | "MOVIE" | "TILED")
            | bpy.types.Image(is_multiview=True)
            | bpy.types.Image(source="VIEWER", has_data=False)
        ):
            return Ok(UNKNOWN)
        case _ if not all(image.size):
            return Ok(UNKNOWN)
        case _:
            return read_pixels(image).bind(lambda pixels: _sealed(image, settings, (image.type, image.is_float), arrays=(pixels,)))


# --- [NUMBERS]


def _numbers[T: BpyStruct](items: bpy.types.bpy_prop_collection[T], *names: str) -> Iterator[Numbers]:
    """Copies each numeric member of every item at once, those of the names alone when given, without what an editor selects or hides."""
    for prop in items[0].bl_rna.properties if len(items) else ():
        if type(prop) in DTYPES and (prop.identifier in names if names else not prop.identifier.startswith(("hide", "select"))):
            values = numpy.empty(len(items) * math.prod(Descriptor.dimensions(prop)), DTYPES[type(prop)])
            items.foreach_get(prop.identifier, values)
            yield values


def _attributes(attributes: Iterable[bpy.types.Attribute], /) -> tuple[tuple[object, ...], tuple[Numbers, ...]]:
    """Names attributes with the text they hold, and reads their numbers."""
    held = tuple(attribute for attribute in attributes if not attribute.name.startswith((".hide", ".select", ".uv_select")))
    texts = ((item.value for item in attribute.data) if isinstance(attribute, bpy.types.StringAttribute) else () for attribute in held)
    named = tuple((attribute.name, attribute.domain, attribute.data_type, tuple(text)) for attribute, text in zip(held, texts, strict=True))
    return named, tuple(chain.from_iterable(_numbers(attribute.data) for attribute in held))


def _geometry(block: Geometry, /) -> Outcome[_Content]:
    """Reads the elements of geometry, shape keys and actions as arrays, as one at a time would take minutes."""

    def plain(struct: BpyStruct, *names: str) -> Selected:
        return struct, Descriptor.saved(struct, lambda prop: prop.identifier not in names)

    match block:
        case bpy.types.Mesh():
            named, arrays = _attributes(block.attributes)
            maps = tuple((layer.name, layer.active_render) for layer in block.uv_layers)
            skins = chain.from_iterable(_numbers(layer.data) for layer in block.skin_vertices)
            return _block(block, named, maps, block.color_attributes.render_color_index, arrays=(*arrays, *_numbers(block.polygons, "loop_start"), *skins))
        case bpy.types.Curves() | bpy.types.PointCloud():
            named, arrays = _attributes(block.attributes)
            return _block(block, named, arrays=(*arrays, *(_numbers(block.curve_offset_data) if isinstance(block, bpy.types.Curves) else ())))
        case bpy.types.Curve():
            text = (*_numbers(block.body_format), *_numbers(block.text_boxes)) if isinstance(block, bpy.types.TextCurve) else ()
            points = chain.from_iterable((*_numbers(spline.points), *_numbers(spline.bezier_points)) for spline in block.splines)
            return _block(block, arrays=(*_numbers(block.splines), *points, *text))
        case bpy.types.GreasePencil():
            nodes = (*block.layers, *block.layer_groups)
            drawings = tuple(drawing for layer in block.layers for frame in layer.frames if (drawing := frame.drawing) is not None)
            named, arrays = _attributes(chain(block.attributes, *(drawing.attributes for drawing in drawings)))
            numbers = chain.from_iterable((*(_numbers(layer.frames) for layer in block.layers), *(_numbers(drawing.curve_offsets) for drawing in drawings)))
            groups = tuple((node.name, None if node.parent_group is None else node.parent_group.name) for node in nodes)
            return _block(block, named, groups, structs=(plain(node, "frames") for node in nodes), arrays=(*arrays, *numbers))
        case bpy.types.Key():
            keys = tuple(block.key_blocks)
            relative = tuple((key.name, key.relative_key.name) for key in keys)
            return _block(block, relative, structs=(plain(key, "data", "points") for key in keys), arrays=tuple(chain.from_iterable(_numbers(key.data) for key in keys)))
        case bpy.types.Action():
            bags = tuple(bag for layer in block.layers for strip in layer.strips if isinstance(strip, bpy.types.ActionKeyframeStrip) for bag in strip.channelbags)
            curves = tuple((bag.slot_handle, curve) for bag in bags for curve in bag.fcurves)
            rows = tuple((slot, curve.data_path, curve.array_index, curve.extrapolation, curve.auto_smoothing, curve.mute) for slot, curve in curves)
            modifiers = ((modifier, None) for _, curve in curves for modifier in curve.modifiers)
            keyframes = chain.from_iterable((*_numbers(curve.keyframe_points), *_numbers(curve.sampled_points)) for _, curve in curves)
            return _block(block, tuple((slot.handle, slot.identifier) for slot in block.slots), rows, structs=modifiers, arrays=tuple(keyframes))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["content_fingerprint", "dependencies"]
