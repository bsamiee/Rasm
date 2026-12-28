"""Bake passes in Cycles, each one leaving the scene as it was."""

from collections.abc import Callable, Generator, Iterable, Mapping
from contextlib import ExitStack
from functools import cache, partial
from itertools import chain
from types import MappingProxyType

import bpy
from expression import Error, identity, Ok

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.blocks import build_id, copy_id
from rasm.datablocks.operators import call_operator, OperatorValue
from rasm.datablocks.rna.structs import struct_at
from rasm.datablocks.rna.writes import write
from rasm.materials.baking.passes import Bake
from rasm.materials.baking.routing import field_tree, group_outputs, route_signal
from rasm.nodes.expressions.values import Expr
from rasm.nodes.groups.graphs import RESULT
from rasm.nodes.trees.editing import new_node, tree_of
from rasm.records.faults import combined, completed, Fault, Outcome, Reason
from rasm.records.transactions import commit, unwrap

# --- [OPERATIONS] -----------------------------------------------------------------------


def bake_maps(
    context: bpy.types.Context,
    receiver: bpy.types.Object,
    passes: Mapping[str, Bake],
    /,
    *,
    uv_map: str,
    selected: Iterable[bpy.types.Object] = (),
    use_cage: bool = False,
    cage_object: bpy.types.Object | None = None,
    cage_extrusion: float = 0.0,
    max_ray_distance: float = 0.0,
    groups: Mapping[bpy.types.Material, bpy.types.ShaderNodeGroup] = MappingProxyType({}),
    namespace: str | None = None,
    tiles: tuple[int, ...] = (),
) -> Generator[float, None, Outcome[dict[str, bpy.types.Image]]]:
    """Bakes named passes one after the other onto the UV map of an object, which needs to be in Object Mode.

    At each yield the object, its materials and the scene are as they were before. Closing the generator there removes the images it made.

    Args:
        context: Scene and view layer to bake in.
        receiver: Mesh object the texels lie on.
        passes: What to bake, by the name a new image takes.
        uv_map: UV map of the receiver to bake onto.
        selected: Objects whose surface the receiver takes, in place of its own.
        use_cage: Cast rays to those objects from the smoothed receiver, which leaves no gap at a hard edge.
        cage_object: Object to cast them from instead. It has the faces of the receiver in the same order.
        cage_extrusion: Distance the receiver grows by before the rays start, without a cage object.
        max_ray_distance: Distance a ray reaches, any with 0.
        groups: Shader group of each material that a pass without a source reads. Left out, the active group, else the only one with an output of that name.
        namespace: Owner of the groups, whose declared keys then name their outputs beside the names an artist sees.
        tiles: UDIM tiles of a new image.

    Returns:
        Images by the name of their pass, or the first fault, which removes new images and keeps what an earlier pass wrote into a given one.

    Yields:
        Share of the passes done.
    """
    sources = tuple(dict.fromkeys(selected))
    donors = tuple(item for item in sources if item not in {receiver, cage_object})
    projection: dict[str, OperatorValue] = {
        "use_selected_to_active": bool(sources),
        "use_cage": use_cage or cage_object is not None,
        "cage_object": "" if cage_object is None else cage_object.name,
        "cage_extrusion": cage_extrusion,
        "max_ray_distance": max_ray_distance,
    }

    def baked(images: ExitStack, name: str, item: Bake, /) -> Outcome[bpy.types.Image]:
        scene, layer, mesh = context.scene, context.view_layer, receiver.data
        if scene is None or layer is None or not isinstance(mesh, bpy.types.Mesh) or receiver.mode != "OBJECT":
            return Error(Fault.of(Reason.UNMET, receiver, member="a mesh in Object Mode in a scene view layer"))
        if (uv := mesh.uv_layers.find(uv_map)) < 0:
            return Error(Fault.of(Reason.ABSENT, mesh, member=uv_map))
        with ExitStack() as state:
            unwrap(write(scene.render, {"engine": "CYCLES"}, scope=state))
            unwrap(write(layer, {"material_override": None}, scope=state))
            state.enter_context(context.temp_override(screen=None, active_object=receiver, object=receiver, selected_objects=[receiver, *donors]))
            received = _mount_materials(state, (receiver,), lambda tree: new_node(tree, bpy.types.ShaderNodeTexImage).map(lambda node: (tree, node)), uv)
            sampled = _mount_materials(state, donors, Ok) if sources and not isinstance(item.source, str) else received.map(lambda held: {material: tree for material, (tree, _) in held.items()})
            routed = combined(received, sampled).bind(lambda held, trees: _routed(state, scene, receiver, item, name, trees, partial(group_outputs, groups, namespace)).map(lambda _: held))
            return combined(_target_image(context, images, name, item, tiles), routed).bind(lambda image, held: _rendered({**projection, "uv_layer": uv_map}, item, tuple(held.values()), image))

    with ExitStack() as images:
        finished = dict[str, bpy.types.Image]()
        for name, item in passes.items():
            match bpy_call(receiver, baked, images, name, item).bind(identity):
                case Ok(image):
                    finished[name] = image
                case Error(faults):
                    return Error(faults)
            yield len(finished) / len(passes)
        return commit(Ok(finished), images)


def _mount_materials[T](
    scope: ExitStack, objects: tuple[bpy.types.Object, ...], describe: Callable[[bpy.types.ShaderNodeTree], Outcome[T]], uv: int | None = None, /
) -> Outcome[dict[bpy.types.Material | None, T]]:
    """Gives every slot a working copy of its material until the scope closes, and describes the tree of each."""

    @cache
    def copied(material: bpy.types.Material | None, /) -> Outcome[tuple[bpy.types.Material, T]]:
        made = Ok(bpy.data.materials.new(objects[0].name)) if material is None else copy_id(material)
        return build_id(made, lambda block: tree_of(block).bind(describe).map(lambda value: (block, value)), scope)

    def mount(slot: bpy.types.MaterialSlot, /) -> Outcome[tuple[bpy.types.Material | None, T]]:
        original = slot.material

        def installed(copy: tuple[bpy.types.Material, T], /) -> Outcome[tuple[bpy.types.Material | None, T]]:
            block, value = copy
            return write(slot, {"link": "OBJECT", "material": block}, scope=scope).map(lambda _: (original, value))

        return copied(original).bind(installed)

    return completed(_slots(scope, obj, uv) for obj in objects).bind(lambda slots: completed(map(mount, chain.from_iterable(slots))).map(dict[bpy.types.Material | None, T]))


def _slots(scope: ExitStack, owner: bpy.types.Object, uv: int | None, /) -> Outcome[tuple[bpy.types.MaterialSlot, ...]]:
    def assigned(data: bpy.types.Mesh | bpy.types.Curve | bpy.types.MetaBall, /) -> tuple[bpy.types.MaterialSlot, ...]:
        if not owner.material_slots:
            data.materials.append(None)
        scope.callback(setattr, owner, "active_material_index", owner.active_material_index)
        unwrap(write(owner, {"data": data}, scope=scope))
        return chart(data)

    def chart(data: bpy.types.ID | None, /) -> tuple[bpy.types.MaterialSlot, ...]:
        if uv is not None and isinstance(data, bpy.types.Mesh):
            unwrap(write(data.uv_layers, {"active_index": uv}, scope=scope))
        return tuple(owner.material_slots)

    data = owner.data
    changes_shared_chart = isinstance(data, bpy.types.Mesh) and uv is not None and data.uv_layers.active_index != uv and (data.users > 1 or data.library is not None)
    if isinstance(data, bpy.types.Mesh | bpy.types.Curve | bpy.types.MetaBall) and (not owner.material_slots or changes_shared_chart):
        return build_id(copy_id(data), Ok, scope).map(assigned)
    return Ok(chart(data))


def _target_image(context: bpy.types.Context, scope: ExitStack, name: str, item: Bake, tiles: tuple[int, ...], /) -> Outcome[bpy.types.Image]:
    """Returns the image a pass names, or makes one with the tiles asked for."""
    if isinstance(item.image, bpy.types.Image):
        return Ok(item.image)
    width, height = item.image

    def tiled(image: bpy.types.Image, /) -> Outcome[bpy.types.Image]:
        first = image.tiles[0]
        with context.temp_override(edit_image=image):
            added = completed(
                call_operator(bpy.ops.image.tile_add, {"number": number, "width": width, "height": height, "float": True, "alpha": False}) for number in sorted(set(tiles) - {first.number})
            )
        if isinstance(added, Error):
            return added
        if first.number not in tiles:
            image.tiles.remove(first)
        image.tiles.active_index = 0
        return Ok(image)

    return build_id(Ok(bpy.data.images.new(name, width, height, float_buffer=True, is_data=item.is_data, tiled=bool(tiles))), tiled if tiles else Ok, scope)


def _routed(
    scope: ExitStack,
    scene: bpy.types.Scene,
    receiver: bpy.types.Object,
    item: Bake,
    name: str,
    trees: Mapping[bpy.types.Material | None, bpy.types.ShaderNodeTree],
    ports: Callable[[bpy.types.Material | None], Mapping[str | int, bpy.types.NodeSocket]],
    /,
) -> Outcome[None]:
    """Puts what a pass samples in place of every surface, unshaded and at its own sample count, until the scope closes."""
    if (
        item.bake_type == "NORMAL"
        and item.normal_space == "TANGENT"
        and (multires := next((modifier for modifier in receiver.modifiers if isinstance(modifier, bpy.types.MultiresModifier)), None)) is not None
    ):
        scope.callback(setattr, multires, "uv_smooth", multires.uv_smooth)
    if isinstance(item.source, str):
        return Ok(None)
    if item.kind == "EMIT":
        for cycles in struct_at(scene, "cycles", bpy.types.PropertyGroup).to_list():
            unwrap(write(cycles, {"samples": item.samples, "use_adaptive_sampling": False, "film_exposure": 1.0, "sample_clamp_direct": 0.0, "sample_clamp_indirect": 0.0}, scope=scope))
    route = field_tree(scope, {RESULT: item.source}) if isinstance(item.source, Expr | float | int | tuple) else Ok(item.source)
    return route.bind(lambda held: completed(route_signal(scope, tree, material, held, ports, name, kind=item.kind, displaced=item.displaced) for material, tree in trees.items())).map(lambda _: None)


def _rendered(
    properties: Mapping[str, OperatorValue], item: Bake, targets: tuple[tuple[bpy.types.ShaderNodeTree, bpy.types.ShaderNodeTexImage], ...], image: bpy.types.Image, /
) -> Outcome[bpy.types.Image]:
    settings: dict[str, OperatorValue | set[str] | None] = {
        **properties,
        **{f"normal_{axis}": value for axis, value in zip("rgb", item.normal_swizzle, strict=True)},
        **({"pass_filter": set(item.pass_filter)} if item.pass_filter is not None else {}),
        "target": "IMAGE_TEXTURES",
        "save_mode": "INTERNAL",
        "margin": item.margin,
        "margin_type": item.margin_type,
        "type": item.bake_type,
        "normal_space": item.normal_space,
        "use_clear": item.clear,
    }
    for tree, node in targets:
        node.image = image
        node.select = True
        tree.nodes.active = node
    return call_operator(bpy.ops.object.bake, settings, accept=frozenset({"FINISHED"})).map(lambda _: image)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["bake_maps"]
