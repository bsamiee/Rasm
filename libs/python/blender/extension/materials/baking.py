"""Ordered Cycles texture bakes on a shared UV chart and projection."""

from collections.abc import Iterable, Mapping
from contextlib import ExitStack
from functools import partial, reduce
from typing import TYPE_CHECKING

import bpy
from expression import Error, identity, Ok, option, Some
from expression.collections import seq
import msgspec
import msgspec.structs

from rasm.records.faults import accumulated, Fault, Outcome, Reason

from ..commands.native import called, Setting
from ..data.ids.ownership import copied_block, kept_block, tracked
from ..data.lifecycle.identity import Identity
from ..data.rna.paths import id_data, id_path, struct_at
from ..data.rna.restoration import temporary
from ..errors import attempt
from ..nodes.graph import RESULT
from ..nodes.groups import built
from ..nodes.interface import Interface, Socket
from ..nodes.reconcile import NodeGroup, reconciled
from ..nodes.sockets import new_group
from ..nodes.terms import broadcast_term, Expr, Term
from ..nodes.trees import created, group_set, linked_sockets, links_of, tree_of

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [MODELS] ---------------------------------------------------------------------------


class Channel(msgspec.Struct, frozen=True, kw_only=True):
    """Live scalar encoded as socket times scale plus offset before baking."""

    socket: bpy.types.NodeSocket
    scale: float = 1.0
    offset: float = 0.0


type Bindings = Mapping[bpy.types.Material, bpy.types.NodeSocket | Channel | tuple[Channel, Channel, Channel]]
type MaterialTrees = dict[tuple[bpy.types.Material | None, bool], bpy.types.ShaderNodeTree]
type Destination = tuple[bpy.types.ShaderNodeTree, bpy.types.ShaderNodeTexImage]


class Normals(msgspec.Struct, frozen=True, kw_only=True):
    """Live shading normals sampled independently of the original closure."""

    sockets: Mapping[bpy.types.Material, bpy.types.NodeSocket]


class Field(msgspec.Struct, frozen=True, kw_only=True):
    """A shader term evaluated on each sampled material slot."""

    identity: Identity
    value: Term


class Projection(msgspec.Struct, frozen=True, kw_only=True):
    """Native selected-to-active bake with donor objects in the receiver's view layer.

    An object cage shares the receiver's face and corner order. A numeric cage
    offsets the receiver by that distance. A zero ray distance leaves rays unbounded.
    """

    sources: tuple[bpy.types.Object, ...]
    cage: bpy.types.Object | float | None = None
    max_ray_distance: float = 0.0


class Bake(msgspec.Struct, frozen=True, kw_only=True):
    """One native pass, shader field, or set of live material outputs.

    A tuple of three channels maps to RGB. Use float Non-Color images for
    numeric data. Encode signed data into a nonnegative range for Cycles
    emission and invert the channel transform after baking. Unset margin
    and pass filter settings inherit the scene's bake settings. Cycles uses
    Extend margins for tangent normals and UV passes. Clearing applies to
    every tile in the destination image.
    """

    image: bpy.types.Image
    source: "rna_enums.BakePassTypeItems | Field | Normals | Bindings"
    normal_space: "rna_enums.NormalSpaceItems" = "TANGENT"
    normal_swizzle: "tuple[rna_enums.NormalSwizzleItems, rna_enums.NormalSwizzleItems, rna_enums.NormalSwizzleItems]" = ("POS_X", "POS_Y", "POS_Z")
    clear: bool = False
    margin: int | None = None
    margin_type: "rna_enums.BakeMarginTypeItems | None" = None
    pass_filter: "frozenset[rna_enums.BakePassFilterTypeItems] | None" = None

    @property
    def kind(self) -> "rna_enums.BakePassTypeItems":
        """Native Cycles pass that samples the source."""
        source = self.source
        match source:
            case Normals():
                return "NORMAL"
            case Field() | Mapping():
                return "EMIT"
            case _:
                return source


# --- [OPERATIONS] -----------------------------------------------------------------------


def baked_maps(context: bpy.types.Context, receiver: bpy.types.Object, passes: Iterable[Bake], /, *, uv_map: str, projection: Projection | None = None) -> Outcome[tuple[bpy.types.Image, ...]]:
    """Bake with one temporary Cycles material setup.

    Returns:
        Images in request order, or the first failed pass or setup fault.
        Earlier image writes remain available on failure.
    """
    requests = tuple(passes)
    scene, layer, mesh = context.scene, context.view_layer, receiver.data
    if not requests:
        return Ok(())
    if scene is None or layer is None or not isinstance(mesh, bpy.types.Mesh) or receiver.mode != "OBJECT":
        return Error(Fault.of(Reason.UNMET, receiver, member="a mesh in Object Mode in a scene view layer"))
    uv = mesh.uv_layers.find(uv_map)
    if uv < 0:
        return Error(Fault.of(Reason.ABSENT, mesh, member=uv_map))

    projecting = projection is not None
    project = projection or Projection(sources=())
    cage = project.cage
    donors = tuple(obj for obj in dict.fromkeys(project.sources) if obj not in {receiver, cage})
    selected = (receiver, *donors)
    edited = selected if any(not isinstance(item.source, str) for item in requests) else (receiver,)
    properties: dict[str, Setting] = {
        "target": "IMAGE_TEXTURES",
        "save_mode": "INTERNAL",
        "uv_layer": uv_map,
        "use_selected_to_active": projecting,
        "use_cage": cage is not None,
        "cage_object": cage.name if isinstance(cage, bpy.types.Object) else "",
        "cage_extrusion": cage if isinstance(cage, float | int) else 0.0,
        "max_ray_distance": project.max_ray_distance,
    }

    def run(trees: MaterialTrees, /) -> Outcome[tuple[bpy.types.Image, ...]]:
        sampled = {original: tree for (original, target), tree in trees.items() if target != projecting}

        def execute(destinations: tuple[Destination, ...], /) -> Outcome[tuple[bpy.types.Image, ...]]:
            render = partial(rendered, receiver, properties, sampled, destinations)
            return reduce(lambda previous, item: previous.bind(lambda _: render(item)), requests, Ok(None)).map(lambda _: tuple(item.image for item in requests))

        destinations = (tree for (_, target), tree in trees.items() if target)
        return accumulated(created(tree, bpy.types.ShaderNodeTexImage).map(lambda node: (tree, node)) for tree in destinations).bind(execute)

    def scoped() -> Outcome[tuple[bpy.types.Image, ...]]:
        with ExitStack() as scope:
            temporary(scope, scene.render, engine="CYCLES")
            temporary(scope, mesh.uv_layers, active_index=uv)
            temporary(scope, layer, material_override=None)
            scope.enter_context(context.temp_override(area=None, region=None, active_object=receiver, object=receiver, selected_objects=list(selected)))
            return mounted(scope, receiver, edited).bind(run)

    return attempt(receiver, scoped).bind(identity)


def rendered(
    receiver: bpy.types.Object, properties: Mapping[str, Setting], sampled: Mapping[bpy.types.Material | None, bpy.types.ShaderNodeTree], destinations: tuple[Destination, ...], item: Bake, /
) -> Outcome[None]:
    def bake(_: tuple[None, ...]) -> Outcome[None]:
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
            node.image = item.image
            node.select = True
            tree.nodes.active = node
        return called(bpy.ops.object.bake, settings, accept=frozenset({"FINISHED"})).map(lambda _: None)

    with ExitStack() as scope:
        if not properties["use_selected_to_active"] and item.kind == "NORMAL" and item.normal_space == "TANGENT":
            for modifier in (mod for mod in receiver.modifiers if isinstance(mod, bpy.types.MultiresModifier)):
                scope.callback(setattr, modifier, "uv_smooth", modifier.uv_smooth)
        source = item.source
        if isinstance(source, str):
            return bake(())

        def apply(held: bpy.types.ShaderNodeTree | Normals | Bindings, /) -> Outcome[tuple[None, ...]]:
            return accumulated(surface(scope, tree, original, held) for original, tree in sampled.items())

        return (shader(scope, source).bind(apply) if isinstance(source, Field) else apply(source)).bind(bake)


def mounted(scope: ExitStack, receiver: bpy.types.Object, owners: tuple[bpy.types.Object, ...], /) -> Outcome[MaterialTrees]:
    def assign(groups: tuple[tuple[bpy.types.MaterialSlot, ...], ...], /) -> Outcome[MaterialTrees]:
        rows = tuple((slot, (slot.material, obj == receiver)) for obj, slots in zip(owners, groups, strict=True) for slot in slots)
        originals = tuple(dict.fromkeys(key for _, key in rows))

        def bind(copies: tuple[bpy.types.Material, ...], /) -> Outcome[MaterialTrees]:
            replacements = dict(zip(originals, copies, strict=True))
            seq.iter(lambda row: temporary(scope, row[0], link="OBJECT", material=replacements[row[1]]))(rows)
            return accumulated(tree_of(copy) for copy in copies).map(lambda trees: dict(zip(originals, trees, strict=True)))

        return accumulated(kept_block(Ok(bpy.data.materials.new(receiver.name)) if original is None else copied_block(original), Ok, Some(scope)) for original, _ in originals).bind(bind)

    return accumulated(slots_on(scope, obj) for obj in owners).bind(assign)


def slots_on(scope: ExitStack, owner: bpy.types.Object, /) -> Outcome[tuple[bpy.types.MaterialSlot, ...]]:
    def assigned(data: bpy.types.Mesh | bpy.types.Curve | bpy.types.MetaBall, /) -> tuple[bpy.types.MaterialSlot, ...]:
        data.materials.append(None)
        temporary(scope, owner, data=data)
        return tuple(owner.material_slots)

    match owner.data:
        case bpy.types.Mesh() | bpy.types.Curve() | bpy.types.MetaBall() as original if not owner.material_slots:
            return kept_block(copied_block(original), Ok, Some(scope)).map(assigned)
        case _:
            return Ok(tuple(owner.material_slots))


def shader(scope: ExitStack, field: Field, /) -> Outcome[bpy.types.ShaderNodeTree]:
    kind = bpy.types.ShaderNodeTree
    emission = Expr.of(bpy.types.ShaderNodeEmission, broadcast_term(field.value, bpy.types.NodeSocketColor), 1.0, socket_type=bpy.types.NodeSocketShader)

    def populated(group: NodeGroup) -> Outcome[bpy.types.ShaderNodeTree]:
        def lower(tree: bpy.types.ShaderNodeTree, /) -> Outcome[bpy.types.ShaderNodeTree]:
            isolated = msgspec.structs.replace(field.identity, manifest=msgspec.structs.replace(field.identity.manifest, id=f"_bake_{tree.session_uid}"))
            return reconciled(group, tree, isolated, scope=Some(scope)).map(lambda _: tree)

        return tracked(scope, bpy.data.node_groups.remove, new_group(kind, group.name)).bind(lower)

    return built("bake_field", Interface(outputs=(Socket(key=RESULT, kind=emission.socket_type),)), {RESULT: emission}, kind).bind(populated)


def surface(scope: ExitStack, tree: bpy.types.ShaderNodeTree, original: bpy.types.Material | None, route: bpy.types.ShaderNodeTree | Normals | Bindings, /) -> Outcome[None]:
    owner = option.of_optional(original).bind(lambda mat: option.of_optional(mat.node_tree))

    def add[N: bpy.types.Node](kind: type[N], signals: Iterable[tuple[str | int, bpy.types.NodeSocket]] = (), /) -> Outcome[N]:
        return tracked(scope, tree.nodes.remove, created(tree, kind)).bind(lambda node: accumulated(linked_sockets(tree, signal, node.inputs[key]) for key, signal in signals).map(lambda _: node))

    def copied(live: bpy.types.NodeSocket, /) -> Outcome[bpy.types.NodeSocket]:
        return (
            Some(live)
            .filter(lambda socket: socket.is_output and owner.is_some() and owner == id_data(bpy.types.ShaderNodeTree, socket))
            .to_result_with(lambda: Fault.of(Reason.UNMET, original, member=live))
            .bind(lambda socket: id_path(socket).bind(lambda path: struct_at(tree, path, bpy.types.NodeSocket)).to_result_with(lambda: Fault.of(Reason.ABSENT, tree, member=socket)))
        )

    def encode(binding: Channel, /) -> Outcome[bpy.types.NodeSocket]:
        def scaled(socket: bpy.types.NodeSocket, /) -> Outcome[bpy.types.NodeSocket]:
            def configured(node: bpy.types.ShaderNodeMath, /) -> Outcome[bpy.types.NodeSocket]:
                node.operation = "MULTIPLY_ADD"
                inputs, outputs = node.inputs, node.outputs
                if inputs is None or outputs is None:
                    return Error(Fault.of(Reason.ABSENT, node, member="sockets"))
                inputs[1].default_value = binding.scale
                inputs[2].default_value = binding.offset
                return linked_sockets(tree, socket, inputs[0]).map(lambda _: outputs[0])

            return Ok(socket) if (binding.scale, binding.offset) == (1.0, 0.0) else add(bpy.types.ShaderNodeMath).bind(configured)

        return copied(binding.socket).bind(scaled)

    def emitted(binding: bpy.types.NodeSocket | Channel | tuple[Channel, Channel, Channel], /) -> Outcome[bpy.types.NodeSocket]:
        match binding:
            case bpy.types.NodeSocket():
                return copied(binding)
            case Channel():
                return encode(binding)
            case _:
                return accumulated(encode(channel) for channel in binding).bind(lambda values: add(bpy.types.ShaderNodeCombineColor, enumerate(values))).map(lambda node: node.outputs[0])

    def bound[T](bindings: Mapping[bpy.types.Material, T], /) -> Outcome[T]:
        return option.of_optional(original).bind(lambda material: option.of_optional(bindings.get(material))).to_result_with(lambda: Fault.of(Reason.ABSENT, original, member="bake channel binding"))

    def closure[N: bpy.types.ShaderNode](kind: type[N], port: str, signal: bpy.types.NodeSocket, /) -> Outcome[bpy.types.NodeSocket]:
        return add(kind, ((port, signal),)).map(lambda node: node.outputs[0])

    def connect(signal: bpy.types.NodeSocket, /) -> Outcome[None]:
        def routed(node: bpy.types.ShaderNode, /) -> Outcome[None]:
            target = node.inputs["Surface"]
            for link in links_of(target):
                if (source := link.from_socket) is not None:
                    scope.callback(restore, source, target, muted=link.is_muted)
            return linked_sockets(tree, signal, target).map(lambda _: None)

        output = option.of_optional(tree.get_output_node("CYCLES")).map(Ok).default_with(partial(add, bpy.types.ShaderNodeOutputMaterial))
        return output.bind(routed)

    def restore(source: bpy.types.NodeSocket, target: bpy.types.NodeSocket, /, *, muted: bool) -> None:
        match linked_sockets(tree, source, target):
            case Ok(link):
                link.is_muted = muted
            case Error(faults):
                raise RuntimeError(faults)

    match route:
        case bpy.types.ShaderNodeTree():
            output = add(bpy.types.ShaderNodeGroup).bind(lambda node: group_set(node, route).map(lambda _: node.outputs[0]))
        case Normals(sockets=sockets):
            output = bound(sockets).bind(copied).bind(partial(closure, bpy.types.ShaderNodeBsdfDiffuse, "Normal"))
        case _:
            output = bound(route).bind(emitted).bind(partial(closure, bpy.types.ShaderNodeEmission, "Color"))
    return output.bind(connect)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Bake", "Channel", "Field", "Normals", "Projection", "baked_maps"]
