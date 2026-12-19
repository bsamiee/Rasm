"""Bake native passes and authored shader outputs through Cycles."""

from collections import Counter
from collections.abc import Callable, Iterable, Mapping
from contextlib import ExitStack
from functools import cache, partial
from itertools import chain
from typing import NotRequired, overload, TYPE_CHECKING, TypedDict, Unpack

import bpy
from expression import Error, identity, Ok, Option, option, Some
import msgspec

from rasm.blender.commands.native import called, Setting
from rasm.blender.data.ids.ownership import copied_block, kept_block, retained, tracked
from rasm.blender.data.lifecycle.identity import Identity
from rasm.blender.data.rna.descriptors import written
from rasm.blender.data.rna.paths import id_path, struct_at
from rasm.blender.data.rna.restoration import temporary
from rasm.blender.errors import attempt
from rasm.blender.nodes.addressing import InterfaceKeys
from rasm.blender.nodes.graph import RESULT
from rasm.blender.nodes.groups import built
from rasm.blender.nodes.interface import Interface, Socket
from rasm.blender.nodes.reconcile import NodeGroup, reconciled
from rasm.blender.nodes.sockets import new_group, socket_index
from rasm.blender.nodes.terms import Term, widest
from rasm.blender.nodes.trees import created, group_set, linked_sockets, links_of, tree_of
from rasm.records.faults import completed, Fault, Outcome, Reason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type Signal = bpy.types.NodeSocket | Channel | tuple[Channel, Channel, Channel]
type Source = rna_enums.BakePassTypeItems | Field | Normals | Mapping[bpy.types.Material, Signal]

# --- [MODELS] ---------------------------------------------------------------------------


class Channel(msgspec.Struct, frozen=True, kw_only=True):
    """Live scalar encoded as socket times scale plus offset."""

    socket: bpy.types.NodeSocket
    scale: float = 1.0
    offset: float = 0.0


class Normals(msgspec.Struct, frozen=True, kw_only=True):
    """Live shader normals. Omit sockets to select the named group output."""

    sockets: Mapping[bpy.types.Material, bpy.types.NodeSocket] | None = None


class Field(msgspec.Struct, frozen=True, kw_only=True):
    """A shader term evaluated on all sampled material slots."""

    identity: Identity
    value: Term


class Projection(msgspec.Struct, frozen=True, kw_only=True):
    """Project selected donors onto the receiver through native Cycles rays.

    An object cage shares the receiver's face and corner order. A numeric cage
    offsets the receiver by that distance. Zero ray distance leaves rays unbounded.
    """

    sources: tuple[bpy.types.Object, ...]
    cage: bpy.types.Object | float | None = None
    max_ray_distance: float = 0.0


class Bake(msgspec.Struct, frozen=True, kw_only=True):
    """One Cycles pass or unlit field, stored in an image or new float32 buffer.

    Use width and height to allocate an image. `is_data` sets the new image's
    color interpretation. A three-channel binding packs RGB. An omitted source
    uses the map key to select an output from each supplied live shader group.
    Deterministic fields sample once to avoid accumulating identical float32
    values. Increase `field_samples` for stochastic nodes such as occlusion.
    Native passes retain the scene's sample count.
    An unset margin or pass filter inherits the scene setting. Clearing affects
    every tile. Cycles uses Extend margins for tangent normals and UV passes.
    """

    image: bpy.types.Image | tuple[int, int]
    source: Source | None = None
    normal_space: "rna_enums.NormalSpaceItems" = "TANGENT"
    normal_swizzle: "tuple[rna_enums.NormalSwizzleItems, rna_enums.NormalSwizzleItems, rna_enums.NormalSwizzleItems]" = ("POS_X", "POS_Y", "POS_Z")
    clear: bool = False
    margin: int | None = None
    margin_type: "rna_enums.BakeMarginTypeItems | None" = None
    pass_filter: "frozenset[rna_enums.BakePassFilterTypeItems] | None" = None
    is_data: bool = True
    field_samples: int = 1

    @property
    def kind(self) -> "rna_enums.BakePassTypeItems":
        """Native sampling pass."""
        return self.source if isinstance(self.source, str) else "NORMAL" if isinstance(self.source, Normals) else "EMIT"


class Options(TypedDict):
    uv_map: str
    projection: NotRequired[Projection | None]
    identity: NotRequired[Identity]
    groups: NotRequired[Mapping[bpy.types.Material, bpy.types.ShaderNodeGroup]]
    tiles: NotRequired[tuple[int, ...]]


# --- [OPERATIONS] -----------------------------------------------------------------------


@overload
def baked_maps(context: bpy.types.Context, receiver: bpy.types.Object, passes: Mapping[str, Bake], /, **options: Unpack[Options]) -> Outcome[dict[str, bpy.types.Image]]: ...


@overload
def baked_maps(context: bpy.types.Context, receiver: bpy.types.Object, passes: Iterable[Bake], /, **options: Unpack[Options]) -> Outcome[tuple[bpy.types.Image, ...]]: ...


def baked_maps(
    context: bpy.types.Context, receiver: bpy.types.Object, passes: Iterable[Bake] | Mapping[str, Bake], /, **options: Unpack[Options]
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
    requests = tuple(passes.items()) if isinstance(passes, Mapping) else tuple((receiver.name, item) for item in passes)
    if not requests:
        return Ok({} if isinstance(passes, Mapping) else ())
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

    ports = cache(partial(_group_ports, options.get("groups", {}), options.get("identity")))

    def target(tree: bpy.types.ShaderNodeTree, /) -> Outcome[tuple[bpy.types.ShaderNodeTree, bpy.types.ShaderNodeTexImage]]:
        return created(tree, bpy.types.ShaderNodeTexImage).map(lambda node: (tree, node))

    def run() -> Outcome[tuple[bpy.types.Image, ...]]:
        with ExitStack() as allocation, ExitStack() as state:
            temporary(state, scene.render, engine="CYCLES")
            temporary(state, layer, material_override=None)
            state.enter_context(context.temp_override(screen=None, active_object=receiver, object=receiver, selected_objects=[receiver, *donors]))
            received = _mounted(state, (receiver,), target, uv)
            if isinstance(received, Error):
                return received
            project_fields = projection is not None and any(not isinstance(item.source, str) for _, item in requests)
            sampled = _mounted(state, donors, Ok) if project_fields else Ok({material: tree for material, (tree, _) in received.ok.items()})
            if isinstance(sampled, Error):
                return sampled
            render = partial(_rendered, scene, receiver, properties, sampled.ok, tuple(received.ok.values()), ports)
            images = completed(_image_for(context, allocation, name, item, options.get("tiles", ())).bind(partial(render, name, item)) for name, item in requests)
            state.close()
            return retained(images, allocation)

    return attempt(receiver, run).bind(identity).map(lambda images: dict(zip((name for name, _ in requests), images, strict=True)) if isinstance(passes, Mapping) else images)


def _slots(scope: ExitStack, owner: bpy.types.Object, uv: int | None, /) -> Outcome[tuple[bpy.types.MaterialSlot, ...]]:
    def assigned(data: bpy.types.Mesh | bpy.types.Curve | bpy.types.MetaBall, /) -> tuple[bpy.types.MaterialSlot, ...]:
        if not owner.material_slots:
            data.materials.append(None)
        scope.callback(setattr, owner, "active_material_index", owner.active_material_index)
        temporary(scope, owner, data=data)
        return chart(data)

    def chart(data: bpy.types.ID | None, /) -> tuple[bpy.types.MaterialSlot, ...]:
        if uv is not None and isinstance(data, bpy.types.Mesh):
            temporary(scope, data.uv_layers, active_index=uv)
        return tuple(owner.material_slots)

    data = owner.data
    changes_shared_chart = isinstance(data, bpy.types.Mesh) and uv is not None and data.uv_layers.active_index != uv and (data.users > 1 or data.library is not None)
    if isinstance(data, bpy.types.Mesh | bpy.types.Curve | bpy.types.MetaBall) and (not owner.material_slots or changes_shared_chart):
        return kept_block(copied_block(data), Ok, Some(scope)).map(assigned)
    return Ok(chart(data))


def _mounted[T](
    scope: ExitStack, objects: tuple[bpy.types.Object, ...], describe: Callable[[bpy.types.ShaderNodeTree], Outcome[T]], uv: int | None = None, /
) -> Outcome[dict[bpy.types.Material | None, T]]:
    @cache
    def copied(material: bpy.types.Material | None, /) -> Outcome[tuple[bpy.types.Material, T]]:
        made = Ok(bpy.data.materials.new(objects[0].name)) if material is None else copied_block(material)
        return kept_block(made, lambda block: tree_of(block).bind(describe).map(lambda value: (block, value)), Some(scope))

    def mount(slot: bpy.types.MaterialSlot, /) -> Outcome[tuple[bpy.types.Material | None, T]]:
        original = slot.material

        def installed(copy: tuple[bpy.types.Material, T], /) -> tuple[bpy.types.Material | None, T]:
            block, value = copy
            temporary(scope, slot, link="OBJECT", material=block)
            return original, value

        return copied(original).map(installed)

    return completed(_slots(scope, obj, uv) for obj in objects).bind(lambda slots: completed(map(mount, chain.from_iterable(slots)))).map(dict)


def _group_ports(groups: Mapping[bpy.types.Material, bpy.types.ShaderNodeGroup], identity: Identity | None, material: bpy.types.Material | None, /) -> dict[str | int, bpy.types.NodeSocket]:
    def indexed(node: bpy.types.ShaderNodeGroup, /) -> dict[str | int, bpy.types.NodeSocket]:
        keys = InterfaceKeys.of(node.node_tree, identity).directed_sockets[True] if node.node_tree is not None and identity is not None else {}
        return socket_index(node.outputs, keys)

    tree = material.node_tree if material is not None else None
    if material is None or tree is None:
        return {}
    preferred = groups.get(material, tree.nodes.active)
    if isinstance(preferred, bpy.types.ShaderNodeGroup):
        return indexed(preferred)
    candidates = tuple(indexed(node) for node in tree.nodes if isinstance(node, bpy.types.ShaderNodeGroup))
    counts = Counter(chain.from_iterable(candidates))
    return {key: socket for ports in candidates for key, socket in ports.items() if counts[key] == 1}


def _image_for(context: bpy.types.Context, scope: ExitStack, name: str, item: Bake, tiles: tuple[int, ...], /) -> Outcome[bpy.types.Image]:
    if isinstance(item.image, bpy.types.Image):
        return Ok(item.image)
    width, height = item.image

    def tiled(image: bpy.types.Image, /) -> Outcome[bpy.types.Image]:
        first = image.tiles.active
        with context.temp_override(edit_image=image):
            added = completed(called(bpy.ops.image.tile_add, {"number": number, "width": width, "height": height, "float": True, "alpha": False}) for number in sorted(set(tiles) - {first.number}))
        if isinstance(added, Error):
            return added
        if first.number not in tiles:
            image.tiles.remove(first)
        image.tiles.active_index = 0
        return Ok(image)

    return kept_block(Ok(bpy.data.images.new(name, width, height, float_buffer=True, is_data=item.is_data, tiled=bool(tiles))), tiled if tiles else Ok, Some(scope))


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
            route = _field_tree(scope, source) if isinstance(source, Field) else Ok(source)
            routed = route.bind(lambda binding: completed(_routed(scope, tree, material, binding, ports, name) for material, tree in sampled.items()))
            if isinstance(routed, Error):
                return routed
        for tree, node in targets:
            node.image = image
            node.select = True
            tree.nodes.active = node
        return called(bpy.ops.object.bake, settings, accept=frozenset({"FINISHED"})).map(lambda _: image)


def _field_tree(scope: ExitStack, field: Field, /) -> Outcome[bpy.types.ShaderNodeTree]:
    def installed(group: NodeGroup, tree: bpy.types.ShaderNodeTree) -> Outcome[bpy.types.ShaderNodeTree]:
        identity = msgspec.structs.replace(field.identity, manifest=msgspec.structs.replace(field.identity.manifest, id=f"_bake_{tree.session_uid}"))
        return reconciled(group, tree, identity, scope=Some(scope)).map(lambda _: tree)

    interface = Interface(outputs=(Socket(key=RESULT, kind=widest(field.value)),))
    return built("bake_field", interface, {RESULT: field.value}, bpy.types.ShaderNodeTree).bind(
        lambda group: tracked(scope, bpy.data.node_groups.remove, new_group(bpy.types.ShaderNodeTree, group.name)).bind(partial(installed, group))
    )


def _routed(
    scope: ExitStack,
    tree: bpy.types.ShaderNodeTree,
    material: bpy.types.Material | None,
    route: bpy.types.ShaderNodeTree | Normals | Mapping[bpy.types.Material, Signal] | None,
    ports: Callable[[bpy.types.Material | None], Mapping[str | int, bpy.types.NodeSocket]],
    name: str,
    /,
) -> Outcome[None]:
    def node[N: bpy.types.Node](kind: type[N], /) -> Outcome[N]:
        return tracked(scope, tree.nodes.remove, created(tree, kind))

    def wired[N: bpy.types.Node](added: N, signals: Iterable[tuple[str | int, bpy.types.NodeSocket]], /) -> Outcome[N]:
        return completed(linked_sockets(tree, source, added.inputs[key]) for key, source in signals).map(lambda _: added)

    def copied(socket: bpy.types.NodeSocket, /) -> Outcome[bpy.types.NodeSocket]:
        return (
            Some(socket)
            .filter(lambda live: material is not None and live.is_output and live.id_data == material.node_tree)
            .bind(id_path)
            .bind(lambda path: struct_at(tree, path, bpy.types.NodeSocket))
            .to_result_with(lambda: Fault.of(Reason.ABSENT, tree, member=socket))
        )

    def encoded(channel: Channel, added: bpy.types.ShaderNodeMath, /) -> Outcome[bpy.types.NodeSocket]:
        added.operation = "MULTIPLY_ADD"
        return completed(written(added, ("inputs", index, "default_value"), value) for index, value in enumerate((channel.scale, channel.offset), 1)).bind(
            lambda _: copied(channel.socket).bind(lambda socket: wired(added, ((0, socket),))).map(lambda ready: ready.outputs[0])
        )

    def emitted(binding: Signal, /) -> Outcome[bpy.types.NodeSocket]:
        match binding:
            case bpy.types.NodeSocket():
                return copied(binding)
            case Channel(socket=live, scale=1.0, offset=0.0):
                return copied(live)
            case Channel():
                return node(bpy.types.ShaderNodeMath).bind(partial(encoded, binding))
            case _:
                return (
                    completed(map(emitted, binding))
                    .bind(lambda channels: node(bpy.types.ShaderNodeCombineColor).bind(lambda added: wired(added, enumerate(channels))))
                    .map(lambda ready: ready.outputs[0])
                )

    def connected(signal: bpy.types.NodeSocket, /) -> Outcome[None]:
        prior = tree.get_output_node("CYCLES")
        displacement = ()
        if isinstance(prior, bpy.types.ShaderNodeOutputMaterial):
            scope.callback(setattr, prior, "is_active_output", prior.is_active_output)
            displacement = tuple(("Displacement", link.from_socket) for link in links_of(prior.inputs["Displacement"]) if not link.is_muted and link.is_valid and link.from_socket is not None)

        def output(added: bpy.types.ShaderNodeOutputMaterial, /) -> Outcome[None]:
            added.target = "CYCLES"
            added.is_active_output = True
            return wired(added, (("Surface", signal), *displacement)).map(lambda _: None)

        return node(bpy.types.ShaderNodeOutputMaterial).bind(output)

    def selected(bindings: Mapping[bpy.types.Material, Signal] | None) -> Signal | None:
        if bindings is not None:
            return bindings.get(material) if material is not None else None
        indexed = ports(material)
        return indexed.get(name) or indexed.get(bpy.path.display_name(name))

    signal = (
        node(bpy.types.ShaderNodeGroup).bind(lambda added: group_set(added, route).map(lambda _: added.outputs[0]))
        if isinstance(route, bpy.types.ShaderNodeTree)
        else option.of_optional(selected(route.sockets if isinstance(route, Normals) else route)).to_result_with(lambda: Fault.of(Reason.ABSENT, material or tree, member=name)).bind(emitted)
    )
    kind, inlet = (bpy.types.ShaderNodeBsdfDiffuse, "Normal") if isinstance(route, Normals) else (bpy.types.ShaderNodeEmission, "Color")
    return signal.bind(lambda socket: node(kind).bind(lambda added: wired(added, ((inlet, socket),)))).bind(lambda ready: connected(ready.outputs[0]))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Bake", "Channel", "Field", "Normals", "Projection", "baked_maps"]
