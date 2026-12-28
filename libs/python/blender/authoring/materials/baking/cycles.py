"""Images Cycles bakes of an object: a bake type, an expression or sockets of its materials, each pass leaving the scene as it was."""

from collections import Counter
from collections.abc import Callable, Generator, Iterable, Mapping
from contextlib import ExitStack
from functools import cache, partial
from itertools import chain
from types import MappingProxyType
from typing import Literal, TYPE_CHECKING

import bpy
from expression import Error, identity, Ok, Some
import msgspec

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.evaluation.geometry import evaluated_mesh
from rasm.datablocks.ids.blocks import build_id, copy_id
from rasm.datablocks.operators import call_operator, OperatorValue
from rasm.datablocks.rna.structs import path_from_id, struct_at
from rasm.datablocks.rna.writes import write
from rasm.materials.baking.positions import evaluate_as_rendered, slot_materials, unfold
from rasm.materials.slots import replace_material
from rasm.nodes.expressions.values import Expr, Input, socket_type_of
from rasm.nodes.groups.definitions import NodeGroup
from rasm.nodes.groups.graphs import RESULT
from rasm.nodes.interfaces.panels import Interface
from rasm.nodes.interfaces.sockets import Socket
from rasm.nodes.trees.editing import new_group, new_node, set_group_tree, tree_of
from rasm.nodes.trees.keys import KeyedTree
from rasm.nodes.trees.links import links_of, new_link, socket_at, socket_index
from rasm.nodes.trees.reconciliation import reconcile_tree
from rasm.records.faults import combined, completed, Fault, Outcome, present, Reason, typed
from rasm.records.transactions import commit, remove_on_exit, unwrap

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type Signal = bpy.types.NodeSocket | tuple[bpy.types.NodeSocket, bpy.types.NodeSocket, bpy.types.NodeSocket]


class Bake(msgspec.Struct, frozen=True, kw_only=True):
    """One image Cycles bakes.

    - `image`: Image to write into, or the width and height of a new one in 32-bit floats
    - `source`: A bake type of Cycles, an expression evaluated on every material, or a socket of each material, three of them packed as red, green and blue.
      The faces of a material without one stay out of the image. Left out, the output of each material's shader group that has the name of the pass
    - `kind`: `NORMAL` where an expression or socket states a shading normal, which Cycles turns into `normal_space`
    - `normal_space`, `normal_swizzle`: Space of a normal, and the axis each channel stores
    - `samples`: Samples of an expression or socket. One is exact, except for nodes that draw at random such as Ambient Occlusion. A bake type takes the count of the scene
    - `displaced`: Keep the mesh as its materials displace it while an expression or socket is baked. Rays that measure the object itself need the shape before
    - `clear`: Empty every tile of the image first
    - `margin`, `margin_type`, `pass_filter`: Settings of the scene where unset. Tangent normals and UVs are always extended
    - `is_data`: Store a new image without a color space
    """

    image: bpy.types.Image | tuple[int, int]
    source: "rna_enums.BakePassTypeItems | Input[float | tuple[float, ...]] | Mapping[bpy.types.Material, Signal] | None" = None
    kind: Literal["EMIT", "NORMAL"] = "EMIT"
    normal_space: "rna_enums.NormalSpaceItems" = "TANGENT"
    normal_swizzle: "tuple[rna_enums.NormalSwizzleItems, rna_enums.NormalSwizzleItems, rna_enums.NormalSwizzleItems]" = ("POS_X", "POS_Y", "POS_Z")
    samples: int = 1
    displaced: bool = True
    clear: bool = False
    margin: int | None = None
    margin_type: "rna_enums.BakeMarginTypeItems | None" = None
    pass_filter: "frozenset[rna_enums.BakePassFilterTypeItems] | None" = None
    is_data: bool = True

    @property
    def bake_type(self) -> "rna_enums.BakePassTypeItems":
        """What Cycles samples."""
        match self.source:
            case None | float() | int() | tuple() | Expr() | Mapping():
                return self.kind
            case native:
                return native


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
    """Bakes named passes one after the other onto the UV map of an object, on copies that stand in its place and in that of the objects selected.

    At each yield the scene is as it was before. Closing the generator there removes the images it made.

    Args:
        context: Scene and view layer to bake in.
        receiver: Object the texels lie on.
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

    def dressed(scope: ExitStack, /) -> tuple[Mapping[bpy.types.Object, bpy.types.Object], Mapping[bpy.types.Material | None, tuple[bpy.types.ShaderNodeTree, bpy.types.ShaderNodeTexImage]]]:
        """Copies everything baked with what it wears, each copy of a material with the node of the image to write into."""
        worn = dict[bpy.types.Material | None, tuple[bpy.types.ShaderNodeTree, bpy.types.ShaderNodeTexImage]]()

        @cache
        def copied(material: bpy.types.Material | None, /) -> bpy.types.Material:
            block = unwrap(private(scope, bpy_call(receiver, bpy.data.materials.new, receiver.name) if material is None else copy_id(material)))
            tree = unwrap(tree_of(block))
            worn[material] = tree, unwrap(new_node(tree, bpy.types.ShaderNodeTexImage))
            return block

        return {item: stand_in(scope, context, item, uv_map, lambda _, material: copied(material)) for item in (receiver, *donors)}, worn

    def baked(
        images: ExitStack,
        copies: Mapping[bpy.types.Object, bpy.types.Object],
        worn: Mapping[bpy.types.Material | None, tuple[bpy.types.ShaderNodeTree, bpy.types.ShaderNodeTexImage]],
        name: str,
        item: Bake,
        /,
    ) -> Outcome[bpy.types.Image]:
        scene, layer = unwrap(present(context, "scene", context.scene)), unwrap(present(context, "view layer", context.view_layer))
        with ExitStack() as state:
            for original, copy in copies.items():
                put_in_place(state, scene, original, copy)
            measured = item.kind == "EMIT" and not isinstance(item.source, str)
            prepare_cycles(state, context, scene, layer, *copies.values(), samples=item.samples if measured else None)
            chosen = {material: held for material, held in worn.items() if not isinstance(item.source, Mapping) or material in item.source} or worn
            for _, node in worn.values():
                node.image = None
            routed = _routed(state, item, name, {material: tree for material, (tree, _) in chosen.items()}, partial(_group_outputs, groups, namespace))
            return combined(_target_image(context, images, name, item, tiles), routed).bind(lambda image, _: _rendered({**projection, "uv_layer": uv_map}, item, tuple(chosen.values()), image))

    with ExitStack() as images, ExitStack() as scope:
        prepared = bpy_call(receiver, dressed, scope)
        if isinstance(prepared, Error):
            return prepared
        copies, worn = prepared.ok
        charts, finished = unwrap(typed(bpy.types.Mesh, receiver, copies[receiver].data)).uv_layers, dict[str, bpy.types.Image]()
        if (chart := charts.find(uv_map)) < 0:
            return Error(Fault.of(Reason.ABSENT, receiver, member=uv_map))
        charts.active_index = chart
        for name, item in passes.items():
            match bpy_call(receiver, baked, images, copies, worn, name, item).bind(identity):
                case Ok(image):
                    finished[name] = image
                case Error(faults):
                    return Error(faults)
            yield len(finished) / len(passes)
        return commit(Ok(finished), images)


# --- [SCENE]


def private[B: bpy.types.ID](scope: ExitStack, made: Outcome[B], /) -> Outcome[B]:
    """Keeps a new data-block until the scope closes and out of any file saved meanwhile."""
    return build_id(made, lambda block: write(block, {"is_runtime_data": True}).map(lambda _: block), scope)


def stand_in(scope: ExitStack, context: bpy.types.Context, receiver: bpy.types.Object, uv_map: str, shown: Callable[[int, bpy.types.Material | None], bpy.types.Material], /) -> bpy.types.Object:
    """Copies an object to be baked in its place until the scope closes, wearing what `shown` answers for each slot and its material, those a modifier fills included.

    So one being edited, hidden, linked or overridden bakes as any other, and none is changed. A mesh keeps
    its modifiers, which Blender evaluates as for a render. A curve, a text, a metaball and a mesh whose
    faces its modifiers make, which Blender refuses to bake, stand there as the mesh they render as.

    Returns:
        The copy, linked nowhere.
    """
    data = receiver.data
    with ExitStack() as rendered:
        evaluate_as_rendered(rendered, context, receiver)
        if isinstance(data, bpy.types.Mesh) and data.polygons and data.override_library is None:
            mesh, copy = unwrap(private(scope, copy_id(data))), unwrap(private(scope, copy_id(receiver)))
            copy.data = mesh
            for modifier in copy.modifiers:
                if isinstance(modifier, bpy.types.SubsurfModifier) and modifier.use_adaptive_subdivision:
                    modifier.render_levels = modifier.levels
            unfold(scope, context, receiver, copy, uv_map)
        else:
            unfold(rendered, context, receiver, receiver, uv_map)
            graph = context.evaluated_depsgraph_get()
            evaluated = receiver.evaluated_get(graph)
            mesh = unwrap(private(scope, bpy_call(receiver, bpy.data.meshes.new_from_object, evaluated, preserve_all_data_layers=True, depsgraph=graph)))
            copy = unwrap(private(scope, bpy_call(receiver, bpy.data.objects.new, receiver.name, mesh)))
            copy.matrix_world, copy.color, copy.pass_index = evaluated.matrix_world, receiver.color, receiver.pass_index
            for name, value in receiver.items():
                copy[name] = value
            if isinstance(data, bpy.types.Mesh):
                unwrap(write(mesh, {"use_auto_texspace": False, "texspace_location": tuple(data.texspace_location), "texspace_size": tuple(data.texspace_size)}))
        graph = context.evaluated_depsgraph_get()
        materials = unwrap(rendered.enter_context(evaluated_mesh(receiver, graph)).map(partial(slot_materials, receiver.evaluated_get(graph))))
    copy.hide_render = copy.hide_viewport = False
    if not mesh.uv_layers:
        mesh.uv_layers.new(name=uv_map, do_init=False)
    if not copy.material_slots:
        mesh.materials.append(None)
    own = len(copy.material_slots)
    for index, slot in enumerate(copy.material_slots):
        unwrap(write(slot, {"link": "OBJECT", "material": shown(index, materials[index] if index < len(materials) else None)}))
    for index, material in enumerate(materials[own:], own):
        if material is not None:
            unwrap(replace_material(scope, copy, material, shown(index, material), "baked_copy"))
    return copy


def put_in_place(state: ExitStack, scene: bpy.types.Scene, receiver: bpy.types.Object, copy: bpy.types.Object, /) -> None:
    """Has a copy render in place of its object until the scope closes, among the same collections, as lamps choose by them what they light, and under its name, from which Object Info draws a random number."""
    unwrap(write(receiver, {"hide_render": True}, scope=state))
    for collection in dict.fromkeys((scene.collection, *(held for held in receiver.users_collection if held.library is None))):
        collection.objects.link(copy)
        state.callback(collection.objects.unlink, copy)
    lend_name(state, receiver, copy)


def lend_name(state: ExitStack, receiver: bpy.types.Object, copy: bpy.types.Object, /) -> None:
    """Gives a copy the name of its object until the scope closes."""
    name = receiver.name
    holder = bpy.data.objects.get((name, None))
    copy.rename(name, mode="ALWAYS")
    if holder is not None and holder != copy:
        state.callback(holder.rename, name, mode="ALWAYS")


def prepare_cycles(
    scope: ExitStack, context: bpy.types.Context, scene: bpy.types.Scene, layer: bpy.types.ViewLayer, receiver: bpy.types.Object, /, *selected: bpy.types.Object, samples: int | None = None
) -> None:
    """Hands an object to Cycles in what it wears until the scope closes, every value as its shader gives it off where a number of `samples` is stated."""
    exact = {"samples": samples, "use_adaptive_sampling": False, "time_limit": 0.0, "film_exposure": 1.0, "sample_clamp_direct": 0.0, "sample_clamp_indirect": 0.0}
    unwrap(write(scene.render, {"engine": "CYCLES"}, scope=scope))
    unwrap(write(layer, {"material_override": None, **({} if samples is None else {"samples": 0})}, scope=scope))
    for cycles in struct_at(scene, "cycles", bpy.types.PropertyGroup).to_list() if samples is not None else ():
        unwrap(write(cycles, exact, scope=scope))
    scope.enter_context(context.temp_override(screen=None, view_layer=layer, active_object=receiver, object=receiver, selected_objects=[receiver, *selected]))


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
    item: Bake,
    name: str,
    trees: Mapping[bpy.types.Material | None, bpy.types.ShaderNodeTree],
    ports: Callable[[bpy.types.Material | None], Mapping[str | int, bpy.types.NodeSocket]],
    /,
) -> Outcome[None]:
    """Puts what a pass samples in place of every surface, unshaded, until the scope closes."""

    def found(material: bpy.types.Material | None, tree: bpy.types.ShaderNodeTree, /) -> Outcome[Signal | bpy.types.ShaderNodeTree]:
        if isinstance(item.source, Mapping):
            stated = None if material is None else item.source.get(material)
        else:
            sockets = ports(material)
            stated = sockets.get(name) or sockets.get(bpy.path.display_name(name))
        return present(material or tree, name, stated)

    match item.source:
        case str():
            return Ok(None)
        case None | Mapping():
            shared = None
        case field:
            shared = field_tree(scope, {RESULT: field})
    return completed((shared or found(material, tree)).bind(partial(_route_signal, scope, item, tree, material)) for material, tree in trees.items()).map(lambda _: None)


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


# --- [SOURCES]


def field_tree(scope: ExitStack, outputs: Mapping[str, Input], inputs: tuple[Socket, ...] = (), /) -> Outcome[bpy.types.ShaderNodeTree]:
    """Builds a shader tree that evaluates expressions over its inputs, until the scope closes and in no file saved meanwhile."""

    def installed(group: NodeGroup, tree: bpy.types.ShaderNodeTree) -> Outcome[bpy.types.ShaderNodeTree]:
        return write(tree, {"is_runtime_data": True}).bind(lambda _: reconcile_tree(group, tree, f"_bake_{tree.session_uid}", scope=scope)).map(lambda _: tree)

    interface = Interface(inputs=inputs, outputs=tuple(Socket(key=key, kind=socket_type_of(value)) for key, value in outputs.items()))
    return NodeGroup.of("bake_field", interface, outputs, bpy.types.ShaderNodeTree).bind(
        lambda group: remove_on_exit(scope, bpy.data.node_groups.remove, new_group(bpy.types.ShaderNodeTree, group.name)).bind(partial(installed, group))
    )


def _group_outputs(groups: Mapping[bpy.types.Material, bpy.types.ShaderNodeGroup], namespace: str | None, material: bpy.types.Material | None, /) -> dict[str | int, bpy.types.NodeSocket]:
    """Finds the outputs of the shader group a material names, or those that one group of it alone has."""

    def indexed(node: bpy.types.ShaderNodeGroup, /) -> dict[str | int, bpy.types.NodeSocket]:
        keys = KeyedTree.of(node.node_tree, namespace).sockets.outputs if node.node_tree is not None and namespace is not None else {}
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


def _route_signal(scope: ExitStack, item: Bake, tree: bpy.types.ShaderNodeTree, material: bpy.types.Material | None, signal: Signal | bpy.types.ShaderNodeTree, /) -> Outcome[None]:
    """Shows a field or sockets in place of a surface, over the mesh as the material displaces it or before."""

    def node[N: bpy.types.Node](kind: type[N], /) -> Outcome[N]:
        return remove_on_exit(scope, tree.nodes.remove, new_node(tree, kind))

    def wired[N: bpy.types.Node](added: N, signals: Iterable[tuple[str | int, bpy.types.NodeSocket]], /) -> Outcome[N]:
        return completed(new_link(tree, source, added.inputs[key]) for key, source in signals).map(lambda _: added)

    def copied(socket: bpy.types.NodeSocket, /) -> Outcome[bpy.types.NodeSocket]:
        return present(
            tree,
            socket,
            Some(socket)
            .filter(lambda live: material is not None and material.node_tree is not None and live.is_output and live.id_data == material.node_tree)
            .bind(path_from_id)
            .bind(lambda path: struct_at(tree, path, bpy.types.NodeSocket)),
        )

    def connected(surface: bpy.types.NodeSocket, /) -> Outcome[None]:
        prior = tree.get_output_node("CYCLES")
        displacement: tuple[tuple[str, bpy.types.NodeSocket], ...] = ()
        if isinstance(prior, bpy.types.ShaderNodeOutputMaterial):
            scope.callback(setattr, prior, "is_active_output", prior.is_active_output)
            moved = links_of(inlet(prior, "Displacement")) if item.displaced else ()
            displacement = tuple(("Displacement", link.from_socket) for link in moved if not link.is_muted and link.is_valid and link.from_socket is not None)

        def output(added: bpy.types.ShaderNodeOutputMaterial, /) -> Outcome[None]:
            added.target = "CYCLES"
            added.is_active_output = True
            return wired(added, (("Surface", surface), *displacement)).map(lambda _: None)

        return node(bpy.types.ShaderNodeOutputMaterial).bind(output)

    match signal:
        case bpy.types.ShaderNodeTree():
            shown = node(bpy.types.ShaderNodeGroup).bind(lambda added: set_group_tree(added, signal).map(lambda _: added.outputs[0]))
        case bpy.types.NodeSocket():
            shown = copied(signal)
        case _:
            bands = completed(map(copied, signal)).bind(lambda held: node(bpy.types.ShaderNodeCombineColor).bind(lambda added: wired(added, enumerate(held))))
            shown = bands.map(lambda added: added.outputs[0])
    shader, lane = (bpy.types.ShaderNodeBsdfDiffuse, "Normal") if item.kind == "NORMAL" else (bpy.types.ShaderNodeEmission, "Color")
    return shown.bind(lambda socket: node(shader).bind(lambda added: wired(added, ((lane, socket),)))).bind(lambda ready: connected(ready.outputs[0]))


# --- [SOCKETS]


def inlet(node: bpy.types.Node, name: str | int, /) -> bpy.types.NodeSocket:
    """Input of a node by name, or by its place among the enabled ones."""
    return unwrap(socket_at(node.inputs, name))


def outlet(node: bpy.types.Node, name: str | int = 0, /) -> bpy.types.NodeSocket:
    """Output of a node by name, or by its place among the enabled ones."""
    return unwrap(socket_at(node.outputs, name))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Bake", "bake_maps"]
