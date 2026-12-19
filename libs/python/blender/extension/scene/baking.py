"""Synchronous Cycles material and field baking to an explicit image."""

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

from ..commands.native import called
from ..data.ids.ownership import copied_block, kept_block
from ..data.lifecycle.identity import Identity
from ..data.rna.descriptors import written
from ..data.rna.paths import id_path, struct_at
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


class Field(msgspec.Struct, frozen=True, kw_only=True):
    """A shader term shared by every baked material slot."""

    identity: Identity
    value: Term


# --- [OPERATIONS] -----------------------------------------------------------------------


def baked(
    context: bpy.types.Context,
    target: bpy.types.Object,
    image: bpy.types.Image,
    /,
    *,
    uv_map: str,
    source: "rna_enums.BakePassTypeItems | Field | Mapping[bpy.types.Material, bpy.types.NodeSocket]",
    clear: bool = False,
) -> Outcome[bpy.types.Image]:
    """Bake one Cycles pass on a mesh into an initialized image, including UDIM tiles.

    Use NORMAL for tangent normals or AO for ambient occlusion. A Field or a
    map of original materials to live shader outputs bakes strength-one emission.
    Use a float data image for numeric fields and encode negative values before
    emission. Cycles reads sampling and margin settings from the current scene.
    The mesh needs material slots and the named UV map in Object Mode.
    Clear applies to the caller's entire image before baking.

    Returns:
        The destination image after the native bake, or the setup or bake fault.
    """
    scene, layer, mesh = context.scene, context.view_layer, target.data
    if scene is None or layer is None or not isinstance(mesh, bpy.types.Mesh) or target.mode != "OBJECT":
        return Error(Fault.of(Reason.UNMET, target, member="a mesh in Object Mode in a scene view layer"))
    layers = mesh.uv_layers
    uv = layers.find(uv_map)
    if uv < 0:
        return Error(Fault.of(Reason.ABSENT, mesh, member=uv_map))
    slots = tuple((slot, slot.material) for slot in target.material_slots)
    if not slots:
        return Error(Fault.of(Reason.ABSENT, target, member="material slots"))

    render = scene.render
    materials = tuple(dict.fromkeys(material for _, material in slots))

    def rendered(scope: ExitStack, copies: tuple[bpy.types.Material, ...], /) -> Outcome[bpy.types.Image]:
        replacements = dict(zip(materials, copies, strict=True))
        temporary(scope, render, engine="CYCLES")
        temporary(scope, layers, active_index=uv)
        temporary(scope, layer, material_override=None)
        seq.iter(lambda pair: temporary(scope, pair[0], link="OBJECT", material=replacements[pair[1]]))(slots)
        return called(
            bpy.ops.object.bake,
            {
                "type": source if isinstance(source, str) else "EMIT",
                "target": "IMAGE_TEXTURES",
                "save_mode": "INTERNAL",
                "uv_layer": uv_map,
                "normal_space": "TANGENT",
                "use_selected_to_active": False,
                "use_clear": clear,
            },
            override=Some(context.temp_override(active_object=target, object=target, selected_objects=[target])),
            accept=frozenset({"FINISHED"}),
        ).map(lambda _: image)

    def scoped() -> Outcome[bpy.types.Image]:
        with ExitStack() as scope:
            route = _shader(scope, source) if isinstance(source, Field) else Ok(source)
            return route.bind(lambda held: accumulated(_material(scope, image, held, material) for material in materials)).bind(lambda copies: rendered(scope, copies))

    return attempt(target, scoped).bind(identity)


def _shader(scope: ExitStack, field: Field, /) -> Outcome[bpy.types.ShaderNodeTree]:
    kind = bpy.types.ShaderNodeTree
    shader = Expr.of(bpy.types.ShaderNodeEmission, broadcast_term(field.value, bpy.types.NodeSocketColor), 1.0, socket_type=bpy.types.NodeSocketShader)
    interface = Interface(outputs=(Socket(key=RESULT, kind=shader.socket_type),))

    def filled(group: NodeGroup, tree: bpy.types.ShaderNodeTree, /) -> Outcome[bpy.types.ShaderNodeTree]:
        isolated = msgspec.structs.replace(field.identity, manifest=msgspec.structs.replace(field.identity.manifest, id=f"_bake_{tree.session_uid}"))
        return reconciled(group, tree, isolated, scope=Some(scope)).map(lambda _: tree)

    return built("bake_field", interface, {RESULT: shader}, kind).bind(lambda group: kept_block(new_group(kind, group.name), partial(filled, group), Some(scope)))


def _material(
    scope: ExitStack, image: bpy.types.Image, route: str | bpy.types.ShaderNodeTree | Mapping[bpy.types.Material, bpy.types.NodeSocket], source: bpy.types.Material | None, /
) -> Outcome[bpy.types.Material]:
    def target(tree: bpy.types.ShaderNodeTree, node: bpy.types.ShaderNodeTexImage, /) -> Outcome[None]:
        return written(node, ("image",), image).bind(lambda _: written(node, ("select",), value=True)).bind(lambda _: written(tree.nodes, ("active",), node)).map(lambda _: None)

    def routed(tree: bpy.types.ShaderNodeTree) -> Outcome[None]:
        surface = Ok(None) if isinstance(route, str) else _emitted(tree, route, source)
        return surface.bind(lambda _: created(tree, bpy.types.ShaderNodeTexImage)).bind(lambda node: target(tree, node))

    material = copied_block(source) if source is not None else attempt(image, bpy.data.materials.new, image.name)
    return kept_block(material, lambda copy: tree_of(copy).bind(routed).map(lambda _: copy), Some(scope))


def _emitted(tree: bpy.types.ShaderNodeTree, route: bpy.types.ShaderNodeTree | Mapping[bpy.types.Material, bpy.types.NodeSocket], source: bpy.types.Material | None, /) -> Outcome[bpy.types.NodeLink]:
    def linked(output: bpy.types.NodeSocket) -> Outcome[bpy.types.NodeLink]:
        active = tree.get_output_node("CYCLES")
        material_output = Ok(active) if active is not None else created(tree, bpy.types.ShaderNodeOutputMaterial)
        return material_output.bind(lambda node: socket_at(node.inputs, "Surface")).bind(lambda target: linked_sockets(tree, output, target))

    def emission(signal: bpy.types.NodeSocket, node: bpy.types.Node, /) -> Outcome[bpy.types.NodeSocket]:
        return socket_at(node.inputs, "Color").bind(lambda color: linked_sockets(tree, signal, color)).bind(lambda _: socket_at(node.outputs, 0))

    match route:
        case bpy.types.ShaderNodeTree():
            output = created(tree, bpy.types.ShaderNodeGroup).bind(lambda node: group_set(node, route).bind(lambda _: socket_at(node.outputs, 0)))
        case _:
            socket = route.get(source) if source is not None else None
            signal = option.of_optional(socket).filter(lambda live: live.is_output).filter(lambda live: source is not None and live.id_data == source.node_tree)
            output = (
                signal
                .to_result_with(lambda: Fault.of(Reason.UNMET, source, member="an output socket of the source material"))
                .bind(lambda live: id_path(live).bind(lambda path: struct_at(tree, path, bpy.types.NodeSocket)).to_result_with(lambda: Fault.of(Reason.ABSENT, tree, member=live)))
                .bind(lambda held: created(tree, bpy.types.ShaderNodeEmission).bind(lambda node: emission(held, node)))
            )

    return output.bind(linked)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Field", "baked"]
