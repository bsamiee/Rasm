"""What a picture is made from: every data-block that a scene, a node or an effect reaches, each hashed by what it holds itself."""

from collections.abc import Callable, Iterable, Iterator, Mapping
from functools import cache, partial
from itertools import chain, starmap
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
from rasm.datablocks.rna.structs import bpy_type, BpyStruct, property_at, rna_definition, RnaCollection, struct_at
from rasm.datablocks.rna.values import DTYPES, Value
from rasm.datablocks.snapshots.records import Snapshot
from rasm.image_data.pixels import read_pixels
from rasm.nodes.trees.keys import runtime_properties
from rasm.nodes.trees.links import endpoints, interface_of
from rasm.records.faults import accumulated, keyed, Outcome
from rasm.records.hashes import content_hash, ContentHash
from rasm.records.iterables import grouped, reachable
from rasm.render.compositor_effects import Enabled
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
        (bpy.types.NodeTree, {"annotation", "interface"}),
        (bpy.types.CompositorNodeOutputFile, {"directory", "file_name", "file_output_items"}),
        (bpy.types.ViewLayer, {"active_aov", "active_aov_index", "active_layer_collection", "active_lightgroup", "active_lightgroup_index", "depsgraph", "use"}),
        (bpy.types.Object, {"dimensions", "display_bounds_type", "lock_location", "lock_rotation", "lock_rotation_w", "lock_rotations_4d", "lock_scale", "modifiers"}),
        (bpy.types.Object, {"show_all_edges", "show_axis", "show_bounds", "show_name", "show_texture_space", "show_wire"}),
        (bpy.types.Modifier, {"is_active", "show_in_editmode", "show_on_cage", "show_viewport"}),
        (bpy.types.NodesModifier, {"node_warnings"}),
        (bpy.types.SubsurfModifier, {"levels"}),
        (bpy.types.MultiresModifier, {"levels", "sculpt_levels"}),
        (bpy.types.Armature, {"edit_bones"}),
        (bpy.types.CacheFile, {"object_paths"}),
        (bpy.types.Image, {"layers", "pixels", "render_slots"}),
        (bpy.types.Material, {"paint_clone_slot", "texture_paint_images", "texture_paint_slots"}),
        (bpy.types.MovieClip, {"annotation"}),
        (bpy.types.Volume, {"grids"}),
        (bpy.types.Scene, {"active_clip", "annotation", "camera", "compositor_effects", "cursor", "frame_end", "frame_float", "frame_preview_end", "frame_preview_start"}),
        (bpy.types.Scene, {"frame_start", "frame_step", "frame_subframe", "keying_sets", "keying_sets_all", "lock_frame_selection_to_range", "playback_loop_mode", "safe_areas"}),
        (bpy.types.Scene, {"show_keys_from_selected_only", "show_subframe", "sync_mode", "time_jump_delta", "time_jump_unit", "timeline_markers", "tool_settings"}),
        (bpy.types.Scene, {"transform_orientation_slots", "use_preview_range", "view_layers", "world", "wrap_timeline_navigation"}),
    )
    for name in names
)
"""Members no picture shows, that Blender fills in while a file is open, or that the frames of a picture, its path or another subject tells."""

UNSEEN_LEAVES: Final = frozenset({
    *("active", "active_index", "active_material", "active_material_index", "active_shape_key_index", "hide_select", "hide_viewport", "paint_active_slot", "select", "show_expanded"),
    *("select_control_point", "select_head", "select_left_handle", "select_right_handle", "select_tail"),
    *("simplify_child_particles", "simplify_subdivision", "taa_samples", "use_shadow_jitter_viewport", "use_taa_reprojection", "viewport_aa"),
    *("frame_current", "matrix", "matrix_basis", "matrix_local", "matrix_world"),
    *("stamp_note_text", "use_lock_interface", "use_overwrite", "use_placeholder", "use_single_layer", "use_stamp_note"),
})
"""Last steps of the paths an editor alone reads, that Blender computes from others or that a render sets for itself."""

# --- [OPERATIONS] -----------------------------------------------------------------------


def dependencies(*parts: tuple[bpy.types.Scene, str | None, *tuple[bpy.types.Object, ...]]) -> Outcome[tuple[Mapping[str, str | None], ...]]:
    """Returns what the picture of each scene, or of one of its view layers, is made from, through the cameras named after it, else through its own.

    A picture that would come out the same has the same answer after a save, on another day and under another output path, so two answers differ in the data-blocks that changed in between.
    Frames are left out, and a data-block that many pictures share is read once. A library counts by its file, as a render reads what someone saved there since this file was opened. Another
    camera counts where something in the picture reads it, or in multiview, which finds its cameras by name. What an open Edit Mode or Sculpt Mode holds counts once `bpy.ops.ed.flush_edits()`
    has written it to its data.

    Returns:
        A hash of each data-block by its type and name, `None` for one nobody can tell, such as an image painted on and not saved or a mask, whose keyed shapes Blender shows no script, or the fault of a view layer that is not there.
    """
    read = _reader()

    def pictured(scene: bpy.types.Scene, name: str | None, *cameras: bpy.types.Object) -> Outcome[Mapping[str, str | None]]:
        others = frozenset(_cameras(scene)).difference(cameras) if cameras else frozenset[bpy.types.Object]()

        def reached(layers: tuple[bpy.types.ViewLayer, ...]) -> Outcome[Mapping[Reached, ContentHash | None]]:
            return _reached((scene, *cameras), read, lambda owner, subject: owner != scene or (subject in layers if isinstance(subject, bpy.types.ViewLayer) else subject not in others))

        return (Ok(rendered_layers(scene)) if name is None else layer_of(scene, name).map(lambda layer: (layer,))).bind(reached).map(_by_name)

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
        A hash for each, Nothing where nobody can tell a part of it, such as the render of a scene, a mask or a file that is not there.
    """
    if isinstance(owner, bpy.types.ID | bpy.types.Node | bpy.types.SceneCompositorEffect | bpy.types.ViewLayer):
        return content_fingerprint((owner,), before_modifier=before_modifier).map(lambda held: held[0])
    read = _reader(frozenset(owner), before_modifier)

    def whole(subject: Subject) -> Outcome[Option[ContentHash]]:
        return _reached((subject,), read).map(lambda found: NOTHING if None in found.values() else Some(content_hash(type(subject), *found.values())))

    return accumulated(map(whole, owner))


# --- [REACH]


def _reached(
    seeds: tuple[Reached, ...], read: Callable[[Reached], Outcome[_Content]], shown: Callable[[Reached, Reached], bool] = lambda _owner, _subject: True, /
) -> Outcome[Mapping[Reached, ContentHash | None]]:
    """Returns the hash of everything subjects reach, themselves among it, `None` for what nobody can tell. `shown` says of a subject and one it refers to whether the second counts there."""
    found = reachable(seeds, lambda subject: read(subject).map(lambda held: tuple(filter(partial(shown, subject), held.refers))).default_value(()))
    return keyed((subject, read(subject).map(lambda held: held.digest if held.complete else None)) for subject in found)


def _by_name(found: Mapping[Reached, ContentHash | None], /) -> Mapping[str, str | None]:
    """Joins the hashes of each data-block with those of its nodes and effects under its type and name."""
    digests = {subject[0] if isinstance(subject, tuple) else subject: digest for subject, digest in found.items()}
    owners = {subject: subject if isinstance(subject, bpy.types.ViewLayer) else block for subject in digests if (block := subject.id_data) is not None}
    trees = {tree: owner for owner in owners.values() if isinstance(tree := getattr(owner, "node_tree", None), bpy.types.NodeTree) and tree.is_embedded_data}

    def name(owner: bpy.types.ID | bpy.types.ViewLayer) -> str:
        if isinstance(owner, bpy.types.ID):
            held = owner.name_full
        else:
            held = owner.name if owner.id_data is None else f"{owner.name} of {owner.id_data.name_full}"
        return f"{rna_definition(owner).name} {held}"

    joined = grouped((name(trees.get(owner, owner)), digests[subject]) for subject, owner in owners.items())
    return {key: None if None in parts else content_hash(_Content, *parts).hex() for key, parts in joined.items()}


# --- [CONTENT]


def _cameras(scene: bpy.types.Scene, /) -> tuple[bpy.types.Object, ...]:
    """Returns the cameras a scene renders through when none is named: those its markers switch to, else the one it holds, which Blender sets from the markers at each frame."""
    switched = tuple(dict.fromkeys(camera for marker in scene.timeline_markers if (camera := marker.camera) is not None and not camera.hide_render))
    return switched or tuple(option.of_optional(scene.camera).to_list())


def _reader(roots: frozenset[Subject] = frozenset(), before_modifier: str | None = None, /) -> Callable[[Reached], Outcome[_Content]]:
    """Returns what reads a subject, once however many reach it. From roots, a scene counts for its render, which nobody can tell, and a library for what the open file read of it."""

    @cache
    def links(tree: bpy.types.NodeTree) -> Mapping[bpy.types.Node, tuple[tuple[bpy.types.Node, str, str, bool], ...]]:
        rows = ((endpoints(link), link) for link in tree.links)
        ordered = sorted(rows, key=lambda row: (row[0][3].identifier, row[1].multi_input_sort_id))
        return grouped((target, (source, outlet.identifier, inlet.identifier, link.is_muted)) for (source, outlet, target, inlet), link in ordered)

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
                ends = links(tree).get(node, ())
                rows = tuple((source.name, outlet, inlet, muted) for source, outlet, inlet, muted in ends)
                return _sealed(node, ((node, _seen(node)), *((item, None) for item in items)), rows, refers=(source for source, *_ in ends))
            case bpy.types.NodeTree() as tree:
                nodes = (node for node in sorted(tree.nodes, key=lambda node: node.name) if not isinstance(node, bpy.types.NodeFrame))
                own = _seen(tree, collections=False)
                return _sealed(tree, ((tree, own), *((item, None) for item in interface_of(tree).items_tree)), refers=nodes)
            case bpy.types.SceneCompositorEffect() as effect:
                flags = tuple(flag.descriptor for flag in Enabled if roots or flag is Enabled.RENDER)
                inputs = ((held, None) for held in runtime_properties(effect, "inputs").to_option().to_list())
                groups = option.of_optional(effect.node_group).to_list()
                return _sealed(effect, ((effect, flags), *inputs), tuple(group.name for group in groups), refers=groups)
            case bpy.types.Scene() if roots:
                return Ok(UNKNOWN)
            case bpy.types.Scene() as scene:
                cuts = tuple(sorted((marker.frame, camera.name) for marker in scene.timeline_markers if (camera := marker.camera) is not None))
                effects = tuple(
                    effect
                    for effect in (scene.compositor_effects if scene.render.use_compositing else ())
                    if effect.node_group is not None and (effect.enable_for_render or Enabled.RENDER in animated_paths(effect, muted=False).default_value(()))
                )
                return _sealed(scene, ((scene, _seen(scene)),), cuts, bpy.data.colorspace.working_space_interop_id, refers=(*effects, *_cameras(scene), *rendered_layers(scene)))
            case bpy.types.ViewLayer(id_data=bpy.types.Scene() as scene) as layer:
                items = tuple(item for item in rendered_objects(layer) if scene.render.use_multiview or not isinstance(item.data, bpy.types.Camera))
                world = option.of_optional(layer.world_override or scene.world).to_list()
                return _sealed(
                    layer, ((layer, _seen(layer)),), tuple(sorted(item.name_full for item in items)), refers=(*(items if layer.material_override is None else ((item,) for item in items)), *world)
                )
            case bpy.types.Object() as item:
                limit = item.modifiers.find(before_modifier) + 1 if before_modifier is not None and item in roots else 0
                bones = () if item.pose is None else ((bone, ()) for bone in item.pose.bones)
                arrays = (weights(item.data),) if item.vertex_groups and isinstance(item.data, bpy.types.Mesh) else ()
                modifiers = ((modifier, None if roots else _seen(modifier)) for modifier in (item.modifiers[:limit] if limit else item.modifiers))
                return _sealed(item, ((item, _seen(item)), *modifiers, *bones), tuple(group.name for group in item.vertex_groups), arrays=arrays)
            case bpy.types.Library():
                return Ok(_Content())
            case bpy.types.Mask():
                return Ok(UNKNOWN)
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


def _seen(struct: BpyStruct, /, *, collections: bool = True) -> tuple[Descriptor, ...]:
    return Descriptor.saved(struct, lambda prop: prop not in UNSEEN and (collections or not isinstance(prop, bpy.types.CollectionProperty)))


def _captured(struct: BpyStruct, selection: tuple[Descriptor, ...] | None, /) -> Outcome[tuple[tuple[object, ...], tuple[bpy.types.ID, ...]]]:
    """Reads what a struct holds, the numbers of its custom properties among it, as shaders and drivers read them.

    Left out are what only an editor shows, what animation gives it at one frame or another, and the paths of files and libraries, which are others in a copy of the file. An animated member
    is told by its place, as its F-curve can name another path to it: a socket by its index, or a bone by its name.

    Returns:
        The type of the struct with its values and numbers, and the data-blocks among the values. Values keep the order of their collections, as constraints and tracks act one after the other,
        but for the collections of a view layer, which show the same in any order.
    """

    def member(path: str) -> Option[object]:
        return catch(property_at, exception=ValueError)(struct, path).to_option()

    def last(path: str) -> str:
        return path.rpartition(".")[2]

    animated = animated_paths(struct, muted=False).default_value(())
    names, places = frozenset(map(last, animated)), frozenset(found for path in animated for found in member(path).to_list())

    def moves(path: str) -> bool:
        return last(path) in names and member(path).filter(places.__contains__).is_some()

    def unseen(path: str, value: Value) -> bool:
        leaf = last(path)
        found = Descriptor.resolve(struct, path, bpy.types.StringProperty) if isinstance(value, str) and not {"/", "\\"}.isdisjoint(value) else None
        names_file = found is not None and found.map(lambda held: held.prop.subtype.endswith("_PATH")).default_value(value=False)
        tidied = leaf == "hide" and isinstance(struct, bpy.types.Node | bpy.types.Object | bpy.types.Armature)
        return names_file or tidied or leaf in UNSEEN_LEAVES or leaf.startswith(("open_", "preview_", "use_preview_")) or moves(path)

    def told(held: Snapshot) -> tuple[tuple[object, ...], tuple[bpy.types.ID, ...]]:
        values = {path: value for path, value in held.values.items() if not unseen(path, value)}
        blocks = tuple(block for path, value in values.items() if isinstance(value, IdName) for block in struct_at(struct, path, bpy.types.ID).to_list())
        custom = catch(lambda: {key: value for key, value in struct.items() if not moves(f'["{bpy.utils.escape_identifier(key)}"]')}, exception=TypeError)().default_value({})
        numbers = {key: tuple(value) if isinstance(value, IDPropertyArray) else value for key, value in custom.items() if isinstance(value, bool | int | float | IDPropertyArray)}
        named = {path: value.name if isinstance(value, IdName) else value for path, value in values.items()}
        return (held.struct, named if isinstance(struct, bpy.types.ViewLayer) else tuple(named.items()), numbers), blocks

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
    """Reads a data-block of any type with those its collections and fixed pointers hold, and the file packed into it. Where `arrays` hold its other collections, no item of them is read."""

    def linked(prop: bpy.types.Property) -> bool:
        match prop:
            case bpy.types.CollectionProperty(fixed_type=fixed) | bpy.types.PointerProperty(fixed_type=fixed, is_readonly=True):
                return fixed is not None and (fixed.identifier == bpy.types.ID.__name__ or bpy_type(bpy.types.ID, fixed.identifier).is_ok())
            case _:
                return False

    fields = _seen(block)
    values = (getattr(block, found.prop.identifier) for found in fields if linked(found.prop))
    blocks = tuple(item for value in values for item in ((value,) if isinstance(value, bpy.types.ID) else value or ()) if item is not None)
    bones = tuple(
        (bone.name, None if bone.parent is None else bone.parent.name, *((*row,) for row in bone.matrix_local), bone.length) for bone in (block.bones if isinstance(block, bpy.types.Armature) else ())
    )
    packed = _packed(block.packed_file) if isinstance(block, bpy.types.Sound | bpy.types.VectorFont | bpy.types.Volume) else ()
    selection = fields if arrays is None else tuple(field for field in fields if not isinstance(field.prop, bpy.types.CollectionProperty))
    return _sealed(block, ((block, selection), *structs), tuple(held.name for held in blocks), bones, *records, arrays=(*(arrays or ()), *packed), refers=blocks)


def _packed(*files: bpy.types.PackedFile | None) -> tuple[Numbers, ...]:
    """Reads the bytes of packed files, as their paths tell nothing of them."""
    return tuple(numpy.frombuffer(file.data, numpy.uint8) for file in files if file is not None)


def _image(image: bpy.types.Image, /) -> Outcome[_Content]:
    """Reads an image by its file or its packed data, else by its pixels, which a render, a painted tile and a viewer without data do not give."""
    settings = ((image, _seen(image)),)
    packed = _packed(*(part.packed_file for part in image.packed_files))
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


def _numbers[T: BpyStruct](items: RnaCollection[T], *names: str) -> Iterator[Numbers]:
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
    return named, tuple(chain.from_iterable(_numbers(data) for attribute in held if (data := getattr(attribute, "data", None)) is not None))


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
