"""Synchronous Cycles baking on a mesh or across authored surfaces."""

from collections.abc import Mapping
from contextlib import ExitStack
from functools import partial
from typing import TYPE_CHECKING

import bpy
from expression import Error, identity, Ok, option, Some
from expression.collections import seq
import msgspec
import msgspec.structs

from rasm.records.faults import accumulated, Fault, Outcome, paired, Reason

from ..commands.native import called, Setting
from ..data.ids.ownership import copied_block, kept_block, retained
from ..data.lifecycle.identity import Identity
from ..data.rna.descriptors import written
from ..data.rna.paths import id_data, id_path, struct_at
from ..data.rna.restoration import temporary
from ..errors import attempt
from ..nodes.graph import RESULT
from ..nodes.groups import built
from ..nodes.interface import Interface, Socket
from ..nodes.reconcile import NodeGroup, reconciled
from ..nodes.sockets import new_group, socket_at
from ..nodes.terms import broadcast_term, Expr, Term
from ..nodes.trees import created, group_set, linked_sockets, tree_of

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [MODELS] ---------------------------------------------------------------------------

type _Sockets = Mapping[bpy.types.Material, bpy.types.NodeSocket | tuple[Channel, Channel, Channel]]


class Channel(msgspec.Struct, frozen=True, kw_only=True):
    """Live scalar output multiplied by scale and shifted by offset in an RGB component."""

    socket: bpy.types.NodeSocket
    scale: float = 1.0
    offset: float = 0.0


class Normals(msgspec.Struct, frozen=True, kw_only=True):
    """Shading normal outputs sampled independently in the requested bake space."""

    sockets: Mapping[bpy.types.Material, bpy.types.NodeSocket]


class Field(msgspec.Struct, frozen=True, kw_only=True):
    """A shader term evaluated on each sampled material slot."""

    identity: Identity
    value: Term


class Projection(msgspec.Struct, frozen=True, kw_only=True):
    """Donor objects in the receiver's view layer, sampled by native Cycles bake rays.

    A cage object supplies matching face and corner order. A float inflates an
    implicit cage by that distance. With neither, rays start at the receiver.
    A zero maximum distance leaves the rays unbounded.
    """

    sources: tuple[bpy.types.Object, ...]
    cage: bpy.types.Object | float | None = None
    max_ray_distance: float = 0.0


# --- [OPERATIONS] -----------------------------------------------------------------------


def baked(
    context: bpy.types.Context,
    receiver: bpy.types.Object,
    image: bpy.types.Image,
    /,
    *,
    uv_map: str,
    source: "rna_enums.BakePassTypeItems | Field | Normals | _Sockets",
    projection: Projection | None = None,
    normal_space: "rna_enums.NormalSpaceItems" = "TANGENT",
    clear: bool = False,
) -> Outcome[bpy.types.Image]:
    """Bakes a native pass or emitted field into an image using the named receiver UV.

    Supply a native pass, a declared term, or a live output per sampled
    material. `Normals` selects a specific shading normal for the native
    normal pass. Three channels pack into RGB. For signed data, encode the
    intended range above zero for emission and decode after baking. The
    destination image controls storage and color interpretation. Use float
    Non-Color images for data channels. Clearing applies to every tile.

    Returns:
        The destination image, or the setup or bake failure.
    """
    scene, layer, mesh = context.scene, context.view_layer, receiver.data
    if scene is None or layer is None or not isinstance(mesh, bpy.types.Mesh) or receiver.mode != "OBJECT":
        return Error(Fault.of(Reason.UNMET, receiver, member="a mesh in Object Mode in a scene view layer"))
    uv = mesh.uv_layers.find(uv_map)
    if uv < 0:
        return Error(Fault.of(Reason.ABSENT, mesh, member=uv_map))
    project = projection or Projection(sources=())
    cage = project.cage
    donors = tuple(obj for obj in dict.fromkeys(project.sources) if obj not in {receiver, cage})
    properties: dict[str, Setting] = {
        "type": source if isinstance(source, str) else "NORMAL" if isinstance(source, Normals) else "EMIT",
        "target": "IMAGE_TEXTURES",
        "save_mode": "INTERNAL",
        "uv_layer": uv_map,
        "normal_space": normal_space,
        "use_clear": clear,
        "use_selected_to_active": projection is not None,
        "use_cage": cage is not None,
        "cage_object": cage.name if isinstance(cage, bpy.types.Object) else "",
        "cage_extrusion": cage if isinstance(cage, float | int) else 0.0,
        "max_ray_distance": project.max_ray_distance,
    }

    def scoped() -> Outcome[bpy.types.Image]:
        with ExitStack() as scope:
            temporary(scope, scene.render, engine="CYCLES")
            temporary(scope, mesh.uv_layers, active_index=uv)
            temporary(scope, layer, material_override=None)
            if projection is None and properties["type"] == "NORMAL" and normal_space == "TANGENT":
                for modifier in (item for item in receiver.modifiers if isinstance(item, bpy.types.MultiresModifier)):
                    scope.callback(setattr, modifier, "uv_smooth", modifier.uv_smooth)
            route = _shader(scope, source) if isinstance(source, Field) else Ok(None if isinstance(source, str) else source)
            return (
                route
                .bind(lambda held: _mounted(scope, receiver, image, None if projection is None else donors, held))
                .bind(
                    lambda _: called(
                        bpy.ops.object.bake,
                        properties,
                        override=Some(context.temp_override(active_object=receiver, object=receiver, selected_objects=[receiver, *donors])),
                        accept=frozenset({"FINISHED"}),
                    )
                )
                .map(lambda _: image)
            )

    return attempt(receiver, scoped).bind(identity)


def _mounted(
    scope: ExitStack, receiver: bpy.types.Object, image: bpy.types.Image, donors: tuple[bpy.types.Object, ...] | None, route: bpy.types.ShaderNodeTree | Normals | _Sockets | None, /
) -> Outcome[None]:
    placements = ((receiver, image), *((donor, None) for donor in donors or () if route is not None))

    def prepare(groups: tuple[tuple[bpy.types.MaterialSlot, ...], ...], /) -> Outcome[None]:
        rows = tuple((slot, (slot.material, target)) for slots, (_, target) in zip(groups, placements, strict=True) for slot in slots)
        materials = tuple(dict.fromkeys(key for _, key in rows))

        def mount(copies: tuple[bpy.types.Material, ...], /) -> None:
            replacements = dict(zip(materials, copies, strict=True))
            seq.iter(lambda row: temporary(scope, row[0], link="OBJECT", material=replacements[row[1]]))(rows)

        return accumulated(_material(scope, original, route if target is None or donors is None else None, target) for original, target in materials).map(mount)

    return accumulated(_slots(scope, obj) for obj, _ in placements).bind(prepare)


def _slots(scope: ExitStack, owner: bpy.types.Object, /) -> Outcome[tuple[bpy.types.MaterialSlot, ...]]:
    def assigned(data: bpy.types.Mesh | bpy.types.Curve | bpy.types.MetaBall, /) -> tuple[bpy.types.MaterialSlot, ...]:
        data.materials.append(None)
        temporary(scope, owner, data=data)
        return tuple(owner.material_slots)

    match owner.data:
        case bpy.types.Mesh() | bpy.types.Curve() | bpy.types.MetaBall() as original if not owner.material_slots:
            return kept_block(copied_block(original), Ok, Some(scope)).map(assigned)
        case _:
            return Ok(tuple(owner.material_slots))


def _shader(scope: ExitStack, field: Field, /) -> Outcome[bpy.types.ShaderNodeTree]:
    kind = bpy.types.ShaderNodeTree
    shader = Expr.of(bpy.types.ShaderNodeEmission, broadcast_term(field.value, bpy.types.NodeSocketColor), 1.0, socket_type=bpy.types.NodeSocketShader)

    def held(group: NodeGroup) -> Outcome[bpy.types.ShaderNodeTree]:
        with ExitStack() as edits:

            def emitted(tree: bpy.types.ShaderNodeTree, /) -> Outcome[bpy.types.ShaderNodeTree]:
                isolated = msgspec.structs.replace(field.identity, manifest=msgspec.structs.replace(field.identity.manifest, id=f"_bake_{tree.session_uid}"))
                return reconciled(group, tree, isolated, scope=Some(edits)).map(lambda _: tree)

            return retained(kept_block(new_group(kind, group.name), Ok, Some(edits)).bind(emitted), edits, Some(scope))

    return built("bake_field", Interface(outputs=(Socket(key=RESULT, kind=shader.socket_type),)), {RESULT: shader}, kind).bind(held)


def _material(scope: ExitStack, original: bpy.types.Material | None, route: bpy.types.ShaderNodeTree | Normals | _Sockets | None, image: bpy.types.Image | None, /) -> Outcome[bpy.types.Material]:
    def prepare(copy: bpy.types.Material, /) -> Outcome[bpy.types.Material]:
        return tree_of(copy).bind(configure).map(lambda _: copy)

    def configure(tree: bpy.types.ShaderNodeTree, /) -> Outcome[None]:
        def attached(node: bpy.types.ShaderNodeTexImage, /) -> None:
            node.image = image
            node.select = True
            tree.nodes.active = node

        emitted = Ok(None) if route is None else _surface(tree, route, original)
        return emitted if image is None else emitted.bind(lambda _: created(tree, bpy.types.ShaderNodeTexImage).map(attached))

    made = copied_block(original) if original is not None else Ok(bpy.data.materials.new("Bake"))
    return kept_block(made, prepare, Some(scope))


def _surface(tree: bpy.types.ShaderNodeTree, route: bpy.types.ShaderNodeTree | Normals | _Sockets, source: bpy.types.Material | None, /) -> Outcome[None]:
    def linked(output: bpy.types.NodeSocket, /) -> Outcome[bpy.types.NodeLink]:
        active = tree.get_output_node("CYCLES")
        material_output = Ok(active) if active is not None else created(tree, bpy.types.ShaderNodeOutputMaterial)
        return material_output.bind(lambda node: socket_at(node.inputs, "Surface")).bind(lambda target: linked_sockets(tree, output, target))

    def closure(kind: type[bpy.types.ShaderNode], port: str, signal: bpy.types.NodeSocket, /) -> Outcome[bpy.types.NodeSocket]:
        return created(tree, kind).bind(lambda node: socket_at(node.inputs, port).bind(lambda target: linked_sockets(tree, signal, target)).bind(lambda _: socket_at(node.outputs, 0)))

    def bound[T](bindings: Mapping[bpy.types.Material, T], /) -> Outcome[T]:
        return option.of_optional(source).bind(lambda material: option.of_optional(bindings.get(material))).to_result_with(lambda: Fault.of(Reason.ABSENT, source, member="bake channel binding"))

    def copied(live: bpy.types.NodeSocket, /) -> Outcome[bpy.types.NodeSocket]:
        return (
            Some(live)
            .filter(lambda held: held.is_output and id_data(bpy.types.ShaderNodeTree, held) == option.of_optional(source.node_tree if source is not None else None))
            .to_result_with(lambda: Fault.of(Reason.UNMET, source, member=live))
            .bind(lambda held: id_path(held).bind(lambda path: struct_at(tree, path, bpy.types.NodeSocket)).to_result_with(lambda: Fault.of(Reason.ABSENT, tree, member=held)))
        )

    def packed(channels: tuple[Channel, Channel, Channel], /) -> Outcome[bpy.types.NodeSocket]:
        def channel(binding: Channel, target: bpy.types.NodeSocket, /) -> Outcome[bpy.types.NodeLink]:
            def encoded(signal: bpy.types.NodeSocket, /) -> Outcome[bpy.types.NodeSocket]:
                def configured(node: bpy.types.ShaderNodeMath, /) -> Outcome[bpy.types.NodeSocket]:
                    node.operation = "MULTIPLY_ADD"
                    inputs, outputs = node.inputs, node.outputs
                    if inputs is None or outputs is None:
                        return Error(Fault.of(Reason.ABSENT, node, member="sockets"))
                    return paired(
                        socket_at(inputs, 1).bind(lambda pin: written(pin, ("default_value",), binding.scale)),
                        socket_at(inputs, 2).bind(lambda pin: written(pin, ("default_value",), binding.offset)),
                        socket_at(inputs, 0).bind(lambda pin: linked_sockets(tree, signal, pin)),
                    ).bind(lambda _: socket_at(outputs, 0))

                return Ok(signal) if (binding.scale, binding.offset) == (1.0, 0.0) else created(tree, bpy.types.ShaderNodeMath).bind(configured)

            return copied(binding.socket).bind(encoded).bind(lambda signal: linked_sockets(tree, signal, target))

        def combined(node: bpy.types.ShaderNodeCombineColor, /) -> Outcome[bpy.types.NodeSocket]:
            inputs, outputs = node.inputs, node.outputs
            if inputs is None or outputs is None:
                return Error(Fault.of(Reason.ABSENT, node, member="sockets"))
            return accumulated(socket_at(inputs, index).bind(partial(channel, binding)) for index, binding in enumerate(channels)).bind(lambda _: socket_at(outputs, 0))

        return created(tree, bpy.types.ShaderNodeCombineColor).bind(combined)

    match route:
        case bpy.types.ShaderNodeTree():
            output = created(tree, bpy.types.ShaderNodeGroup).bind(lambda node: group_set(node, route).bind(lambda _: socket_at(node.outputs, 0)))
        case Normals(sockets=sockets):
            output = bound(sockets).bind(copied).bind(lambda signal: closure(bpy.types.ShaderNodeBsdfDiffuse, "Normal", signal))
        case _:
            output = bound(route).bind(lambda binding: packed(binding) if isinstance(binding, tuple) else copied(binding)).bind(lambda signal: closure(bpy.types.ShaderNodeEmission, "Color", signal))

    return output.bind(linked).map(lambda _: None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Channel", "Field", "Normals", "Projection", "baked"]
