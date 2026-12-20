"""Run Cycles bake passes and restore the previous shading state."""

from collections.abc import Callable, Iterable, Mapping
from contextlib import ExitStack
from functools import cache, partial
from typing import overload, TypeIs, Unpack

import bpy
from expression import Error, identity, Ok, Option, option

from rasm.datablocks.errors import attempt
from rasm.datablocks.ids.blocks import retained
from rasm.datablocks.operators import called, Setting
from rasm.datablocks.rna.paths import struct_at
from rasm.datablocks.snapshots.restoration import temporary
from rasm.materials.baking.passes import Bake, BakeOptions, Projection, ShaderField
from rasm.materials.baking.routing import field_tree, group_outputs, route_signal
from rasm.materials.baking.targets import mount_materials, target_image
from rasm.nodes.trees.editing import created
from rasm.records.faults import completed, Fault, Outcome, Reason


def _named(passes: Iterable[Bake] | Mapping[str, Bake], /) -> TypeIs[Mapping[str, Bake]]:
    return isinstance(passes, Mapping)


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
    requests = tuple(passes.items()) if _named(passes) else tuple((receiver.name, item) for item in passes)
    if not requests:
        return Ok({} if _named(passes) else ())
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
    properties: dict[str, Setting] = {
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
        return created(tree, bpy.types.ShaderNodeTexImage).map(lambda node: (tree, node))

    def run() -> Outcome[tuple[bpy.types.Image, ...]]:
        with ExitStack() as allocation, ExitStack() as state:
            temporary(state, scene.render, engine="CYCLES")
            temporary(state, layer, material_override=None)
            state.enter_context(context.temp_override(screen=None, active_object=receiver, object=receiver, selected_objects=[receiver, *donors]))
            received = mount_materials(state, (receiver,), target, uv)
            if isinstance(received, Error):
                return received
            project_fields = projection is not None and any(not isinstance(item.source, str) for _, item in requests)
            sampled = mount_materials(state, donors, Ok) if project_fields else Ok({material: tree for material, (tree, _) in received.ok.items()})
            if isinstance(sampled, Error):
                return sampled
            render = partial(_rendered, scene, receiver, properties, sampled.ok, tuple(received.ok.values()), ports)
            images = completed(target_image(context, allocation, name, item, options.get("tiles", ())).bind(partial(render, name, item)) for name, item in requests)
            state.close()
            return retained(images, allocation)

    return attempt(receiver, run).bind(identity).map(lambda images: dict(zip((name for name, _ in requests), images, strict=True)) if _named(passes) else images)


def _rendered(
    scene: bpy.types.Scene,
    receiver: bpy.types.Object,
    properties: Mapping[str, Setting],
    sampled: Mapping[bpy.types.Material | None, bpy.types.ShaderNodeTree],
    targets: tuple[tuple[bpy.types.ShaderNodeTree, bpy.types.ShaderNodeTexImage], ...],
    ports: Callable[[bpy.types.Material | None], Mapping[str | int, bpy.types.NodeSocket]],
    name: str,
    item: Bake,
    image: bpy.types.Image,
    /,
) -> Outcome[bpy.types.Image]:
    kind, source = item.kind, item.source
    settings: dict[str, Setting | set[str] | Option[Setting]] = {
        **properties,
        **dict(zip(("normal_r", "normal_g", "normal_b"), item.normal_swizzle, strict=True)),
        **({"pass_filter": set(item.pass_filter)} if item.pass_filter is not None else {}),
        "margin": option.of_optional(item.margin),
        "margin_type": option.of_optional(item.margin_type),
        "type": kind,
        "normal_space": item.normal_space,
        "use_clear": item.clear,
    }
    with ExitStack() as scope:
        if kind == "NORMAL" and item.normal_space == "TANGENT" and not properties["use_selected_to_active"]:
            for modifier in (mod for mod in receiver.modifiers if isinstance(mod, bpy.types.MultiresModifier)):
                scope.callback(setattr, modifier, "uv_smooth", modifier.uv_smooth)
        if not isinstance(source, str):
            if kind == "EMIT":
                for cycles in struct_at(scene, ("cycles",), bpy.types.PropertyGroup).to_list():
                    temporary(scope, cycles, samples=item.field_samples, use_adaptive_sampling=False, film_exposure=1.0, sample_clamp_direct=0.0, sample_clamp_indirect=0.0)
            route = field_tree(scope, source) if isinstance(source, ShaderField) else Ok(source)
            routed = route.bind(lambda binding: completed(route_signal(scope, tree, material, binding, ports, name) for material, tree in sampled.items()))
            if isinstance(routed, Error):
                return routed
        for tree, node in targets:
            node.image = image
            node.select = True
            tree.nodes.active = node
        return called(bpy.ops.object.bake, settings, accept=frozenset({"FINISHED"})).map(lambda _: image)


# --- [EXPORTS] -------------------------------------------------------------------------

__all__ = ["bake_maps"]
