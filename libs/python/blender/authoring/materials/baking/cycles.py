"""Run Cycles bake passes and restore the previous shading state."""

from collections.abc import Callable, Iterable, Mapping
from contextlib import ExitStack
from functools import cache, partial
from itertools import chain
from typing import overload, TypeIs, Unpack

import bpy
from expression import Error, identity, Ok, Option, option

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.blocks import build_id, copy_id
from rasm.datablocks.operators import call_operator, OperatorValue
from rasm.datablocks.rna.structs import struct_at
from rasm.datablocks.rna.writes import write
from rasm.materials.baking.passes import Bake, BakeOptions, Projection, ShaderField
from rasm.materials.baking.routing import field_tree, group_outputs, route_signal
from rasm.nodes.trees.editing import new_node, tree_of
from rasm.records.faults import completed, Fault, Outcome, Reason
from rasm.records.transactions import commit, unwrap

# --- [OPERATIONS] -----------------------------------------------------------------------


@overload
def bake_maps(context: bpy.types.Context, receiver: bpy.types.Object, passes: Mapping[str, Bake], /, **options: Unpack[BakeOptions]) -> Outcome[dict[str, bpy.types.Image]]: ...


@overload
def bake_maps(context: bpy.types.Context, receiver: bpy.types.Object, passes: Iterable[Bake], /, **options: Unpack[BakeOptions]) -> Outcome[tuple[bpy.types.Image, ...]]: ...


def bake_maps(
    context: bpy.types.Context, receiver: bpy.types.Object, passes: Iterable[Bake] | Mapping[str, Bake], /, **options: Unpack[BakeOptions]
) -> Outcome[dict[str, bpy.types.Image] | tuple[bpy.types.Image, ...]]:
    """Bake ordered requests on a receiving UV chart, with optional donor projection.

    Named requests select outputs by identifier, display name, or declared key.
    Specify a group per material or use its active group. With neither, each key
    resolves to the sole material group offering it. Sized targets use the UDIM
    inventory when supplied.

    Returns:
        Images in request order with their original map keys. A fault removes
        newly allocated images and preserves writes to caller-supplied images.
    """
    named = _is_named(passes)
    requests = tuple(passes.items()) if named else tuple((receiver.name, item) for item in passes)
    if not requests:
        return Ok({} if named else ())
    scene, layer, mesh = context.scene, context.view_layer, receiver.data
    if scene is None or layer is None or not isinstance(mesh, bpy.types.Mesh) or receiver.mode != "OBJECT":
        return Error(Fault.of(Reason.UNMET, receiver, member="a mesh in Object Mode in a scene view layer"))
    uv_map = options["uv_map"]
    uv = mesh.uv_layers.find(uv_map)
    if uv < 0:
        return Error(Fault.of(Reason.ABSENT, mesh, member=uv_map))

    projection = options.get("projection")
    project = projection or Projection(sources=())
    cage = project.cage
    donors = tuple(obj for obj in dict.fromkeys(project.sources) if obj not in {receiver, cage})
    properties: dict[str, OperatorValue] = {
        "target": "IMAGE_TEXTURES",
        "save_mode": "INTERNAL",
        "uv_layer": uv_map,
        "use_selected_to_active": projection is not None,
        "use_cage": cage is not None,
        "cage_object": cage.name if isinstance(cage, bpy.types.Object) else "",
        "cage_extrusion": cage if isinstance(cage, float | int) else 0.0,
        "max_ray_distance": project.max_ray_distance,
    }

    ports = cache(partial(group_outputs, options.get("groups", {}), options.get("namespace")))

    def target(tree: bpy.types.ShaderNodeTree, /) -> Outcome[tuple[bpy.types.ShaderNodeTree, bpy.types.ShaderNodeTexImage]]:
        return new_node(tree, bpy.types.ShaderNodeTexImage).map(lambda node: (tree, node))

    def run() -> Outcome[tuple[bpy.types.Image, ...]]:
        project_fields = projection is not None and any(not isinstance(item.source, str) for _, item in requests)
        tiles = options.get("tiles", ())
        with ExitStack() as allocation, ExitStack() as state:
            unwrap(write(scene.render, {"engine": "CYCLES"}, scope=state))
            unwrap(write(layer, {"material_override": None}, scope=state))
            state.enter_context(context.temp_override(screen=None, active_object=receiver, object=receiver, selected_objects=[receiver, *donors]))
            received = _mount_materials(state, (receiver,), target, uv)
            if isinstance(received, Error):
                return received
            sampled = _mount_materials(state, donors, Ok) if project_fields else Ok({material: tree for material, (tree, _) in received.ok.items()})
            if isinstance(sampled, Error):
                return sampled
            render = partial(_rendered, scene, receiver, properties, sampled.ok, tuple(received.ok.values()), ports)
            images = completed(_target_image(context, allocation, name, item, tiles).bind(partial(render, name, item)) for name, item in requests)
            state.close()
            return commit(images, allocation)

    return bpy_call(receiver, run).bind(identity).map(lambda images: dict(zip((name for name, _ in requests), images, strict=True)) if named else images)


def _is_named(passes: Iterable[Bake] | Mapping[str, Bake], /) -> TypeIs[Mapping[str, Bake]]:
    return isinstance(passes, Mapping) and all(isinstance(key, str) for key in passes)


def _mount_materials[T](
    scope: ExitStack, objects: tuple[bpy.types.Object, ...], describe: Callable[[bpy.types.ShaderNodeTree], Outcome[T]], uv: int | None = None, /
) -> Outcome[dict[bpy.types.Material | None, T]]:
    """Temporarily assign a working copy of each material and collect its bake targets."""

    @cache
    def copied(material: bpy.types.Material | None, /) -> Outcome[tuple[bpy.types.Material, T]]:
        made = Ok(bpy.data.materials.new(objects[0].name)) if material is None else copy_id(material)
        return build_id(made, lambda block: tree_of(block).bind(describe).map(lambda value: (block, value)), scope)

    def mount(slot: bpy.types.MaterialSlot, /) -> Outcome[tuple[bpy.types.Material | None, T]]:
        original = slot.material

        def installed(copy: tuple[bpy.types.Material, T], /) -> tuple[bpy.types.Material | None, T]:
            block, value = copy
            unwrap(write(slot, {"link": "OBJECT", "material": block}, scope=scope))
            return original, value

        return copied(original).map(installed)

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
    """Reuse the requested image or allocate a float image with the selected UDIM tiles."""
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


def _rendered(
    scene: bpy.types.Scene,
    receiver: bpy.types.Object,
    properties: Mapping[str, OperatorValue],
    sampled: Mapping[bpy.types.Material | None, bpy.types.ShaderNodeTree],
    targets: tuple[tuple[bpy.types.ShaderNodeTree, bpy.types.ShaderNodeTexImage], ...],
    ports: Callable[[bpy.types.Material | None], Mapping[str | int, bpy.types.NodeSocket]],
    name: str,
    item: Bake,
    image: bpy.types.Image,
    /,
) -> Outcome[bpy.types.Image]:
    kind, source = item.kind, item.source
    settings: dict[str, OperatorValue | set[str] | Option[OperatorValue]] = {
        **properties,
        **{f"normal_{axis}": value for axis, value in zip("rgb", item.normal_swizzle, strict=True)},
        **({"pass_filter": set(item.pass_filter)} if item.pass_filter is not None else {}),
        "margin": option.of_optional(item.margin),
        "margin_type": option.of_optional(item.margin_type),
        "type": kind,
        "normal_space": item.normal_space,
        "use_clear": item.clear,
    }
    with ExitStack() as scope:
        if (
            kind == "NORMAL"
            and item.normal_space == "TANGENT"
            and not properties["use_selected_to_active"]
            and (multires := next((mod for mod in receiver.modifiers if isinstance(mod, bpy.types.MultiresModifier)), None)) is not None
        ):
            scope.callback(setattr, multires, "uv_smooth", multires.uv_smooth)
        if not isinstance(source, str):
            if kind == "EMIT":
                for cycles in struct_at(scene, "cycles", bpy.types.PropertyGroup).to_list():
                    unwrap(write(cycles, {"samples": item.field_samples, "use_adaptive_sampling": False, "film_exposure": 1.0, "sample_clamp_direct": 0.0, "sample_clamp_indirect": 0.0}, scope=scope))
            route = field_tree(scope, source) if isinstance(source, ShaderField) else Ok(source)
            routed = route.bind(lambda binding: completed(route_signal(scope, tree, material, binding, ports, name, displaced=item.displaced) for material, tree in sampled.items()))
            if isinstance(routed, Error):
                return routed
        for tree, node in targets:
            node.image = image
            node.select = True
            tree.nodes.active = node
        return call_operator(bpy.ops.object.bake, settings, accept=frozenset({"FINISHED"})).map(lambda _: image)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["bake_maps"]
