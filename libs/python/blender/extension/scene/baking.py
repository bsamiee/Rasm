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

from rasm.records.faults import accumulated, Fault, Outcome, Reason

from ..commands.native import called, Setting
from ..data.ids.ownership import copied_block, kept_block
from ..data.lifecycle.identity import Identity
from ..data.rna.paths import id_data, id_path, struct_at
from ..data.rna.restoration import temporary
from ..errors import attempt
from ..nodes.graph import RESULT
from ..nodes.groups import built
from ..nodes.interface import Interface, Socket
from ..nodes.reconcile import reconciled
from ..nodes.sockets import new_group, socket_at
from ..nodes.terms import broadcast_term, Expr, Term
from ..nodes.trees import created, group_set, linked_sockets, tree_of

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [MODELS] ---------------------------------------------------------------------------

type _Sockets = Mapping[bpy.types.Material, bpy.types.NodeSocket]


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
    source: "rna_enums.BakePassTypeItems | Field | _Sockets",
    projection: Projection | None = None,
    normal_space: "rna_enums.NormalSpaceItems" = "TANGENT",
    clear: bool = False,
) -> Outcome[bpy.types.Image]:
    """Bakes into an initialized image, including UDIM tiles, using the receiver's named UV.

    A native pass samples the existing material. A Field or material-to-output
    map routes the sampled material through emission. Use a float Non-Color image
    for numeric fields with an encoding for signed values. Cycles reads scene
    sampling, margin and normal swizzle. Clear applies to the entire destination
    when the native operator starts.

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
        "type": source if isinstance(source, str) else "EMIT",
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
            if projection is None and source == "NORMAL" and normal_space == "TANGENT":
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


def _mounted(scope: ExitStack, receiver: bpy.types.Object, image: bpy.types.Image, donors: tuple[bpy.types.Object, ...] | None, route: bpy.types.ShaderNodeTree | _Sockets | None, /) -> Outcome[None]:
    objects = (receiver, *(donors or ())) if route is not None else (receiver,)

    def prepare(groups: tuple[tuple[bpy.types.MaterialSlot, ...], ...], /) -> Outcome[None]:
        jobs = tuple((slot, (slot.material, destination)) for slots, destination in zip(groups, (image, *(None for _ in groups[1:])), strict=True) for slot in slots)
        materials = tuple(dict.fromkeys(key for _, key in jobs))

        def mount(copies: tuple[bpy.types.Material, ...], /) -> None:
            replacements = dict(zip(materials, copies, strict=True))
            seq.iter(lambda job: temporary(scope, job[0], link="OBJECT", material=replacements[job[1]]))(jobs)

        return accumulated(_material(scope, original, route if destination is None or donors is None else None, destination) for original, destination in materials).map(mount)

    return accumulated(_slots(scope, obj) for obj in objects).bind(prepare)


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

    def emitted(tree: bpy.types.ShaderNodeTree, /) -> Outcome[bpy.types.ShaderNodeTree]:
        isolated = msgspec.structs.replace(field.identity, manifest=msgspec.structs.replace(field.identity.manifest, id=f"_bake_{tree.session_uid}"))
        return reconciled(group, tree, isolated, scope=Some(scope)).map(lambda _: tree)

    match built("bake_field", Interface(outputs=(Socket(key=RESULT, kind=shader.socket_type),)), {RESULT: shader}, kind):
        case Ok(group):
            return kept_block(new_group(kind, group.name), emitted, Some(scope))
        case Error(fault):
            return Error(fault)


def _material(scope: ExitStack, original: bpy.types.Material | None, route: bpy.types.ShaderNodeTree | _Sockets | None, image: bpy.types.Image | None, /) -> Outcome[bpy.types.Material]:
    def prepare(copy: bpy.types.Material, /) -> Outcome[bpy.types.Material]:
        return tree_of(copy).bind(configure).map(lambda _: copy)

    def configure(tree: bpy.types.ShaderNodeTree, /) -> Outcome[None]:
        def attached(node: bpy.types.ShaderNodeTexImage, /) -> None:
            node.image = image
            node.select = True
            tree.nodes.active = node

        emitted = Ok(None) if route is None else _emitted(tree, route, original)
        return emitted if image is None else emitted.bind(lambda _: created(tree, bpy.types.ShaderNodeTexImage).map(attached))

    made = copied_block(original) if original is not None else Ok(bpy.data.materials.new("Bake"))
    return kept_block(made, prepare, Some(scope))


def _emitted(tree: bpy.types.ShaderNodeTree, route: bpy.types.ShaderNodeTree | _Sockets, source: bpy.types.Material | None, /) -> Outcome[None]:
    def linked(output: bpy.types.NodeSocket, /) -> Outcome[bpy.types.NodeLink]:
        active = tree.get_output_node("CYCLES")
        material_output = Ok(active) if active is not None else created(tree, bpy.types.ShaderNodeOutputMaterial)
        return material_output.bind(lambda node: socket_at(node.inputs, "Surface")).bind(lambda target: linked_sockets(tree, output, target))

    def emission(signal: bpy.types.NodeSocket, node: bpy.types.Node, /) -> Outcome[bpy.types.NodeSocket]:
        return socket_at(node.inputs, "Color").bind(lambda color: linked_sockets(tree, signal, color)).bind(lambda _: socket_at(node.outputs, 0))

    match route:
        case bpy.types.ShaderNodeTree():
            output = created(tree, bpy.types.ShaderNodeGroup).bind(lambda node: group_set(node, route).bind(lambda _: socket_at(node.outputs, 0)))
        case _:
            endpoint = option.of_optional(source).bind(
                lambda material: (
                    option.of_optional(route.get(material)).filter(lambda live: live.is_output).filter(lambda live: id_data(bpy.types.ShaderNodeTree, live) == option.of_optional(material.node_tree))
                )
            )
            output = (
                endpoint
                .to_result_with(lambda: Fault.of(Reason.UNMET, source, member="an output socket of the source material"))
                .bind(lambda live: id_path(live).bind(lambda path: struct_at(tree, path, bpy.types.NodeSocket)).to_result_with(lambda: Fault.of(Reason.ABSENT, tree, member=live)))
                .bind(lambda signal: created(tree, bpy.types.ShaderNodeEmission).bind(partial(emission, signal)))
            )

    return output.bind(linked).map(lambda _: None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Field", "Projection", "baked"]
