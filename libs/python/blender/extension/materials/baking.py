"""Bake native passes and authored shader outputs through Cycles."""

from collections.abc import Iterable, Mapping
from contextlib import ExitStack
from itertools import starmap
from typing import NotRequired, overload, TYPE_CHECKING, TypedDict, Unpack

import bpy
from expression import Error, identity, Ok, option, Some
import msgspec
import msgspec.structs

from rasm.records.faults import accumulated, completed, Fault, Outcome, paired, Reason

from ..commands.native import called, Setting
from ..data.ids.ownership import copied_block, kept_block, retained, tracked
from ..data.lifecycle.identity import Identity
from ..data.rna.descriptors import written
from ..data.rna.paths import id_path, struct_at
from ..data.rna.restoration import temporary
from ..errors import attempt
from ..nodes.addressing import InterfaceKeys
from ..nodes.graph import RESULT
from ..nodes.groups import built
from ..nodes.interface import Interface, Socket
from ..nodes.reconcile import NodeGroup, reconciled
from ..nodes.sockets import new_group, socket_index
from ..nodes.terms import Term, widest
from ..nodes.trees import created, group_set, linked_sockets, links_of, tree_of

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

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


type Signal = bpy.types.NodeSocket | Channel | tuple[Channel, Channel, Channel]
type Source = rna_enums.BakePassTypeItems | Field | Normals | Mapping[bpy.types.Material, Signal]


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
        match self.source:
            case str(kind):
                return kind
            case Normals():
                return "NORMAL"
            case _:
                return "EMIT"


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
    """Bake in request order on a receiving UV chart with optional projection.

    Named requests can select outputs on a material's active or supplied group
    node by identifier, display name, or declared key. Sized targets use the
    supplied UDIM inventory or a single image. Earlier writes to supplied images
    remain on failure and newly allocated images unwind.

    Returns:
        Images in request order, retaining the supplied map keys.
    """
    requests = tuple(passes.items()) if isinstance(passes, Mapping) else tuple((receiver.name, item) for item in passes)
    scene, layer, mesh = context.scene, context.view_layer, receiver.data
    if not requests:
        return Ok({} if isinstance(passes, Mapping) else ())
    if scene is None or layer is None or not isinstance(mesh, bpy.types.Mesh) or receiver.mode != "OBJECT":
        return Error(Fault.of(Reason.UNMET, receiver, member="a mesh in Object Mode in a scene view layer"))
    uv_map, projection = options["uv_map"], options.get("projection")
    uv = mesh.uv_layers.find(uv_map)
    if uv < 0:
        return Error(Fault.of(Reason.ABSENT, mesh, member=uv_map))

    project = projection or Projection(sources=())
    cage = project.cage
    donors = tuple(obj for obj in dict.fromkeys(project.sources) if obj not in {receiver, cage})
    owners = (receiver, *donors) if any(not isinstance(item.source, str) for _, item in requests) else (receiver,)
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

    def run() -> Outcome[dict[str, bpy.types.Image] | tuple[bpy.types.Image, ...]]:
        with ExitStack() as allocation, ExitStack() as scope:
            temporary(scope, scene.render, engine="CYCLES")
            temporary(scope, mesh.uv_layers, active_index=uv)
            temporary(scope, layer, material_override=None)
            scope.enter_context(context.temp_override(area=None, region=None, active_object=receiver, object=receiver, selected_objects=[receiver, *donors]))
            mounted_trees = mounted(scope, receiver, owners)
            if isinstance(mounted_trees, Error):
                return mounted_trees
            trees = mounted_trees.ok
            sampled = {material: tree for (material, target), tree in trees.items() if target == (projection is None)}
            supplied = options.get("groups", {})
            owner = options.get("identity")
            groups = {
                material: socket_index(node.outputs, InterfaceKeys.of(node.node_tree, owner).directed_sockets[True] if owner is not None and node.node_tree is not None else {})
                for material in sampled
                if material is not None and (original := material.node_tree) is not None
                if isinstance(node := supplied.get(material, original.nodes.active), bpy.types.ShaderNodeGroup)
            }
            targets = completed(paired(Ok(tree), created(tree, bpy.types.ShaderNodeTexImage)) for (_, target), tree in trees.items() if target)

            def execute(destinations: tuple[tuple[bpy.types.ShaderNodeTree, bpy.types.ShaderNodeTexImage], ...], /) -> Outcome[tuple[bpy.types.Image, ...]]:
                def bake(name: str, item: Bake) -> Outcome[bpy.types.Image]:
                    source = selected(item, name, groups)
                    return image_for(context, allocation, name, item, options.get("tiles", ())).bind(lambda image: rendered(scene, receiver, properties, sampled, destinations, item, source, image))

                return completed(starmap(bake, requests))

            result = targets.bind(execute)
            scope.close()
            return retained(result, allocation).map(lambda images: dict(zip((name for name, _ in requests), images, strict=True)) if isinstance(passes, Mapping) else images)

    return attempt(receiver, run).bind(identity)


def selected(item: Bake, name: str, groups: Mapping[bpy.types.Material, Mapping[str | int, bpy.types.NodeSocket]], /) -> Source:
    display = bpy.path.display_name(name)
    match item.source:
        case None | Normals(sockets=None):
            sockets = {material: output for material, ports in groups.items() if (output := ports.get(name) or ports.get(display)) is not None}
            return Normals(sockets=sockets) if isinstance(item.source, Normals) else sockets
        case source:
            return source


def image_for(context: bpy.types.Context, scope: ExitStack, name: str, item: Bake, tiles: tuple[int, ...], /) -> Outcome[bpy.types.Image]:
    if isinstance(item.image, bpy.types.Image):
        return Ok(item.image)
    width, height = item.image
    made = bpy.data.images.new(name, width, height, float_buffer=True, is_data=item.is_data, tiled=bool(tiles))

    def tiled(image: bpy.types.Image, /) -> Outcome[bpy.types.Image]:
        if not tiles:
            return Ok(image)
        first = image.tiles.active

        def finished(_: object) -> bpy.types.Image:
            if first.number not in tiles:
                image.tiles.remove(first)
            image.tiles.active_index = 0
            return image

        with context.temp_override(edit_image=image):
            return accumulated(
                called(bpy.ops.image.tile_add, {"number": number, "width": width, "height": height, "float": True, "alpha": False}) for number in sorted(set(tiles) - {first.number})
            ).map(finished)

    return kept_block(Ok(made), tiled, Some(scope))


def rendered(
    scene: bpy.types.Scene,
    receiver: bpy.types.Object,
    properties: Mapping[str, Setting],
    sampled: Mapping[bpy.types.Material | None, bpy.types.ShaderNodeTree],
    destinations: tuple[tuple[bpy.types.ShaderNodeTree, bpy.types.ShaderNodeTexImage], ...],
    item: Bake,
    source: Source,
    image: bpy.types.Image,
    /,
) -> Outcome[bpy.types.Image]:
    def bake(_: object) -> Outcome[bpy.types.Image]:
        optional: dict[str, Setting | set[str] | None] = {"margin": item.margin, "margin_type": item.margin_type, "pass_filter": option.of_optional(item.pass_filter).map(set[str]).to_optional()}
        settings: dict[str, Setting | set[str]] = {
            **properties,
            **dict(zip(("normal_r", "normal_g", "normal_b"), item.normal_swizzle, strict=True)),
            **{key: value for key, value in optional.items() if value is not None},
            "type": item.kind,
            "normal_space": item.normal_space,
            "use_clear": item.clear,
        }
        for tree, node in destinations:
            node.image = image
            node.select = True
            tree.nodes.active = node
        return called(bpy.ops.object.bake, settings, accept=frozenset({"FINISHED"})).map(lambda _: image)

    with ExitStack() as scope:
        if item.kind == "NORMAL" and item.normal_space == "TANGENT" and not properties["use_selected_to_active"]:
            for modifier in (mod for mod in receiver.modifiers if isinstance(mod, bpy.types.MultiresModifier)):
                scope.callback(setattr, modifier, "uv_smooth", modifier.uv_smooth)
        if isinstance(source, str):
            return bake(None)
        if item.kind == "EMIT":
            for cycles in struct_at(scene, ("cycles",), bpy.types.PropertyGroup).to_list():
                temporary(scope, cycles, samples=item.field_samples, film_exposure=1.0, sample_clamp_direct=0.0, sample_clamp_indirect=0.0)

        def routes(route: bpy.types.ShaderNodeTree | Normals | Mapping[bpy.types.Material, Signal], /) -> Outcome[bpy.types.Image]:
            return accumulated(surface(scope, tree, material, route) for material, tree in sampled.items()).bind(bake)

        return (field_tree(scope, source) if isinstance(source, Field) else Ok(source)).bind(routes)


def mounted(scope: ExitStack, receiver: bpy.types.Object, owners: tuple[bpy.types.Object, ...], /) -> Outcome[dict[tuple[bpy.types.Material | None, bool], bpy.types.ShaderNodeTree]]:
    def slots(owner: bpy.types.Object, /) -> Outcome[tuple[bpy.types.MaterialSlot, ...]]:
        def assigned(data: bpy.types.Mesh | bpy.types.Curve | bpy.types.MetaBall, /) -> tuple[bpy.types.MaterialSlot, ...]:
            data.materials.append(None)
            scope.callback(setattr, owner, "active_material_index", owner.active_material_index)
            temporary(scope, owner, data=data)
            return tuple(owner.material_slots)

        original = owner.data
        return (
            kept_block(copied_block(original), Ok, Some(scope)).map(assigned)
            if not owner.material_slots and isinstance(original, bpy.types.Mesh | bpy.types.Curve | bpy.types.MetaBall)
            else Ok(tuple(owner.material_slots))
        )

    def bind(slots: tuple[tuple[bpy.types.MaterialSlot, ...], ...], /) -> Outcome[dict[tuple[bpy.types.Material | None, bool], bpy.types.ShaderNodeTree]]:
        rows = tuple((slot, (slot.material, obj == receiver)) for obj, group in zip(owners, slots, strict=True) for slot in group)
        keys = tuple(dict.fromkeys(key for _, key in rows))

        def mount(blocks: tuple[bpy.types.Material, ...], /) -> Outcome[dict[tuple[bpy.types.Material | None, bool], bpy.types.ShaderNodeTree]]:
            copies = dict(zip(keys, blocks, strict=True))
            for slot, key in rows:
                temporary(scope, slot, link="OBJECT", material=copies[key])
            return accumulated(tree_of(block) for block in blocks).map(lambda trees: dict(zip(keys, trees, strict=True)))

        return accumulated(kept_block(Ok(bpy.data.materials.new(receiver.name)) if original is None else copied_block(original), Ok, Some(scope)) for original, _ in keys).bind(mount)

    return accumulated(map(slots, owners)).bind(bind)


def field_tree(scope: ExitStack, field: Field, /) -> Outcome[bpy.types.ShaderNodeTree]:
    interface = Interface(outputs=(Socket(key=RESULT, kind=widest(field.value)),))

    def populated(group: NodeGroup, /) -> Outcome[bpy.types.ShaderNodeTree]:
        def lower(tree: bpy.types.ShaderNodeTree, /) -> Outcome[bpy.types.ShaderNodeTree]:
            isolated = msgspec.structs.replace(field.identity, manifest=msgspec.structs.replace(field.identity.manifest, id=f"_bake_{tree.session_uid}"))
            return reconciled(group, tree, isolated, scope=Some(scope)).map(lambda _: tree)

        return tracked(scope, bpy.data.node_groups.remove, new_group(bpy.types.ShaderNodeTree, group.name)).bind(lower)

    return built("bake_field", interface, {RESULT: field.value}, bpy.types.ShaderNodeTree).bind(populated)


def surface(scope: ExitStack, tree: bpy.types.ShaderNodeTree, material: bpy.types.Material | None, route: bpy.types.ShaderNodeTree | Normals | Mapping[bpy.types.Material, Signal], /) -> Outcome[None]:
    def add[N: bpy.types.Node](kind: type[N], /) -> Outcome[N]:
        return tracked(scope, tree.nodes.remove, created(tree, kind))

    def wired[N: bpy.types.Node](node: N, signals: Iterable[tuple[str | int, bpy.types.NodeSocket]], /) -> Outcome[N]:
        return accumulated(linked_sockets(tree, signal, node.inputs[key]) for key, signal in signals).map(lambda _: node)

    def copied(live: bpy.types.NodeSocket, /) -> Outcome[bpy.types.NodeSocket]:
        return (
            Some(live)
            .filter(lambda socket: material is not None and socket.is_output and socket.id_data == material.node_tree)
            .bind(id_path)
            .bind(lambda path: struct_at(tree, path, bpy.types.NodeSocket))
            .to_result_with(lambda: Fault.of(Reason.ABSENT, tree, member=live))
        )

    def bound[T](bindings: Mapping[bpy.types.Material, T], /) -> Outcome[T]:
        return option.of_optional(material).bind(lambda owner: option.of_optional(bindings.get(owner))).to_result_with(lambda: Fault.of(Reason.ABSENT, material, member="bake channel binding"))

    def encoded(socket: bpy.types.NodeSocket, scale: float, offset: float, /) -> Outcome[bpy.types.NodeSocket]:
        def configured(node: bpy.types.ShaderNodeMath, /) -> Outcome[bpy.types.NodeSocket]:
            node.operation = "MULTIPLY_ADD"
            return (
                accumulated(written(node, ("inputs", index, "default_value"), value) for index, value in enumerate((scale, offset), start=1))
                .bind(lambda _: wired(node, ((0, socket),)))
                .map(lambda ready: ready.outputs[0])
            )

        return add(bpy.types.ShaderNodeMath).bind(configured)

    def emitted(binding: Signal, /) -> Outcome[bpy.types.NodeSocket]:
        match binding:
            case bpy.types.NodeSocket():
                return copied(binding)
            case Channel(socket=live, scale=1.0, offset=0.0):
                return copied(live)
            case Channel(socket=live, scale=scale, offset=offset):
                return copied(live).bind(lambda socket: encoded(socket, scale, offset))
            case _:
                return (
                    accumulated(map(emitted, binding))
                    .bind(lambda channels: add(bpy.types.ShaderNodeCombineColor).bind(lambda node: wired(node, enumerate(channels))))
                    .map(lambda node: node.outputs[0])
                )

    def connected(signal: bpy.types.NodeSocket, /) -> Outcome[None]:
        prior = tree.get_output_node("CYCLES")
        displacement = ()
        if isinstance(prior, bpy.types.ShaderNodeOutputMaterial):
            scope.callback(setattr, prior, "is_active_output", prior.is_active_output)
            displacement = tuple(("Displacement", link.from_socket) for link in links_of(prior.inputs["Displacement"]) if not link.is_muted and link.is_valid and link.from_socket is not None)

        def output(node: bpy.types.ShaderNodeOutputMaterial, /) -> Outcome[None]:
            node.target = "CYCLES"
            node.is_active_output = True
            return wired(node, (("Surface", signal), *displacement)).map(lambda _: None)

        return add(bpy.types.ShaderNodeOutputMaterial).bind(output)

    match route:
        case bpy.types.ShaderNodeTree():
            signal = add(bpy.types.ShaderNodeGroup).bind(lambda node: group_set(node, route).map(lambda _: node.outputs[0]))
        case Normals(sockets=sockets):
            signal = bound(sockets or {}).bind(copied)
        case _:
            signal = bound(route).bind(emitted)

    kind, inlet = (bpy.types.ShaderNodeBsdfDiffuse, "Normal") if isinstance(route, Normals) else (bpy.types.ShaderNodeEmission, "Color")
    return signal.bind(lambda socket: add(kind).bind(lambda node: wired(node, ((inlet, socket),)))).bind(lambda node: connected(node.outputs[0]))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Bake", "Channel", "Field", "Normals", "Projection", "baked_maps"]
