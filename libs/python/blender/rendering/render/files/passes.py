"""Files the view layers of a scene write their passes to."""

from collections import Counter
from collections.abc import Mapping
from contextlib import ExitStack
from enum import auto, Enum
from functools import partial, reduce
from operator import add
from types import MappingProxyType
from typing import Final, Literal

import bpy
from expression import Error, Ok
import msgspec

from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.nodes.expressions.values import combine_color, combine_xyz, Expr, set_alpha
from rasm.nodes.groups.definitions import group_input, NodeGroup
from rasm.nodes.groups.graphs import Graph, Node
from rasm.nodes.interfaces.panels import Interface
from rasm.nodes.interfaces.socket_types import base_socket, DATA_TYPES
from rasm.nodes.trees.keys import KeyedTree
from rasm.nodes.trees.reconciliation import reconcile_tree
from rasm.records.faults import accumulated, combined, Fault, Outcome, present, Reason
from rasm.records.fields import Identifier
from rasm.records.hashes import content_hash
from rasm.records.transactions import commit
from rasm.render.compositor_effects import add_effect, COLOR_INPUT, COLOR_RESULT, Enabled
from rasm.render.files.nodes import FileItem, FileItems, FileLabels, render_layer, render_layers
from rasm.render.formats import OutputFormat
from rasm.render.paths.templates import OutputPath
from rasm.render.view_layers.passes import add_used_passes, CryptomatteKind, Derived, enable_passes, Family, named_entities, PassFlags
from rasm.render.view_layers.selection import layer_of
from rasm.render_jobs.outputs import Output, TextKey

# --- [VALUES] ---------------------------------------------------------------------------

NUKE_LAYERS: Final = MappingProxyType({"Image": "rgba", "Position": "Pworld", PassFlags.depth.prop.name: "z"})
NUKE_CHANNELS: Final = MappingProxyType({PassFlags.depth.prop.name: "Z"})
PASS_FILES: Final = Ownership(kind=bpy.types.CompositorNodeTree, key="passes", persistence=Persistence.USED)

# --- [TYPES] ----------------------------------------------------------------------------

type Axis = Literal[-3, -2, -1, 1, 2, 3]


class VectorSpace(Enum):
    """Space of a spatial vector pass."""

    WORLD = auto()
    CAMERA = auto()


NUKE_AXES: Final[Mapping[VectorSpace, tuple[Axis, Axis, Axis]]] = MappingProxyType({VectorSpace.WORLD: (1, 3, -2), VectorSpace.CAMERA: (1, 2, -3)})


class FileSplit(Enum):
    """Split of layer passes into files."""

    ONE = auto()
    CLASSES = auto()
    PASSES = auto()


class PassFiles(msgspec.Struct, frozen=True, kw_only=True):
    """Files a view layer writes its passes to.

    Attributes:
        split: One file for the layer, one for each output class, or one for each pass.
        nuke: Whether layers take the names and axes Nuke reads.
        normals: Space the Normal pass is written in.
        world_vectors: Shader AOVs that hold a direction or place in the world, turned to Nuke's axes with the Position pass.
        totals: Light families summed into a layer each.
        derived: Light sums and depth layers built from passes.
        ids: Cryptomatte kinds drawn as one color for each name.
        data: Whether the color passes of the layer are data, as from one that renders utility passes.
        outputs: Output class of a pass by its name, `None` to leave the pass out. The others go by what they hold.
        color: sRGB color of the layer's frame in the node editor.
    """

    split: FileSplit = FileSplit.ONE
    nuke: bool = False
    normals: VectorSpace = VectorSpace.WORLD
    world_vectors: tuple[str, ...] = ("position", "reference")
    totals: Family = Family(0)
    derived: Derived = Derived(0)
    ids: CryptomatteKind = CryptomatteKind(0)
    data: bool = False
    outputs: Mapping[str, Output | None] = MappingProxyType({})
    color: tuple[float, float, float] | None = None


class FileSocket(msgspec.Struct, frozen=True, kw_only=True):
    """Source identity, requested filename, term, socket type and storage class of a File Output item."""

    key: Identifier
    name: str
    term: Expr
    socket_type: type[bpy.types.NodeSocket]
    dimensions: int | msgspec.UnsetType
    output: Output


# --- [OPERATIONS] -----------------------------------------------------------------------


def turned(vector: Expr, axes: tuple[Axis, Axis, Axis], /) -> Expr:
    """Converts a vector to the axes of a reader."""
    names: Mapping[int, Literal["X", "Y", "Z"]] = {1: "X", 2: "Y", 3: "Z"}
    return combine_xyz(*(-vector[names[-axis]] if axis < 0 else vector[names[axis]] for axis in axes))


def seen_from(vector: Expr, camera: bpy.types.Object, /) -> Expr:
    """Turns a vector of the world into the space of a camera."""
    stand = Expr(kind=bpy.types.GeometryNodeObjectInfo, inputs=(("Object", IdName.of(camera)),), socket="Rotation")
    back = Expr(kind=bpy.types.FunctionNodeInvertRotation, inputs=(("Rotation", stand),), socket="Rotation")
    return Expr(kind=bpy.types.FunctionNodeRotateVector, inputs=(("Vector", vector), ("Rotation", back)), socket="Vector", socket_type=bpy.types.NodeSocketVector)


def sources(scene: bpy.types.Scene, layer: bpy.types.ViewLayer, rendered: Expr, live: bpy.types.Node, files: PassFiles, flags: PassFlags) -> Outcome[tuple[FileSocket, ...]]:
    """Returns sources layer files write in socket order, derived layers and ID images after, those left out by name missing."""
    offered = {socket.name: socket for socket in live.outputs if socket.enabled and socket.name != "Alpha" and base_socket(type(socket)) in DATA_TYPES}
    outputs = {name: rendered.at(socket.identifier, type(socket)) for name, socket in offered.items()}
    spaces = {**dict.fromkeys(("Position", *files.world_vectors), VectorSpace.WORLD), "Normal": files.normals}

    def key(owner: type[object], member: str | None) -> Identifier:
        return f"i{content_hash(owner, member).hex()}"

    def enabled(name: str) -> bool:
        return name not in files.outputs or files.outputs[name] is not None

    def sourced(expr: Expr, socket_key: Identifier, name: str, socket_type: type[bpy.types.NodeSocket], output: Output, dimensions: int | msgspec.UnsetType = msgspec.UNSET) -> FileSocket:
        return FileSocket(key=socket_key, name=name, term=expr, socket_type=socket_type, dimensions=dimensions, output=files.outputs.get(name) or output)

    def oriented(name: str) -> Outcome[Expr]:
        read = outputs[name]
        match spaces.get(name), files.nuke:
            case VectorSpace.CAMERA, nuke:
                return present(scene, "camera", scene.camera).map(partial(seen_from, read)).map(lambda held: turned(held, NUKE_AXES[VectorSpace.CAMERA]) if nuke else held)
            case VectorSpace() as space, True:
                return Ok(turned(read, NUKE_AXES[space]))
            case None, True if name == "Vector":
                return Ok(combine_color(read["Blue"], read["Alpha"], read["Red"], read["Green"]))
            case _:
                return Ok(read)

    def passed(name: str, socket: bpy.types.NodeSocket) -> Outcome[FileSocket]:
        carrier = base_socket(type(socket))
        dimensions = Descriptor.resolve(socket, "default_value", bpy.types.FloatProperty).map(lambda member: member.prop.array_length) if carrier is bpy.types.NodeSocketVector else Ok(msgspec.UNSET)
        classed = Output.MATTE if _cryptomatte_rank(name) else Output.DATA if files.data or carrier is not bpy.types.NodeSocketColor else Output.BEAUTY
        return combined(oriented(name), dimensions).map(lambda expr, dim: sourced(expr, key(type(live), socket.identifier), name, carrier, classed, dim))

    def totaled(family: Family) -> Outcome[FileSocket]:
        return (
            flags
            .lobed(family, outputs)
            .bind(lambda found: present(live.outputs, family.total, found))
            .map(lambda summed: sourced(summed, key(type(family), family.name), family.total, bpy.types.NodeSocketColor, Output.BEAUTY))
        )

    def derived(kind: Derived) -> Outcome[FileSocket | None]:
        match kind:
            case Derived.DEPTH_MAP | Derived.INVERSE_DEPTH:
                return (
                    present(live.outputs, flags.depth.prop.name, outputs.get(flags.depth.prop.name))
                    .map(lambda read: Expr(kind=bpy.types.CompositorNodeNormalize, inputs=(("Value", read),)) if kind is Derived.DEPTH_MAP else 1.0 / read)
                    .map(lambda term: sourced(term, key(Derived, kind.name), kind.label, bpy.types.NodeSocketFloat, Output.DATA))
                )
            case _:
                lighting = kind.lighting
                return (
                    accumulated(flags.lobed(family, outputs, lighting=lighting) for family in Family)
                    .map(lambda found: tuple(light for held in found for light in held.to_list()))
                    .map(lambda lit: sourced(reduce(add, lit), key(Derived, kind.name), kind.label, bpy.types.NodeSocketColor, Output.BEAUTY) if lit else None)
                )

    def identified(entity: CryptomatteKind, name: str) -> Outcome[FileSocket | None]:
        source = f"{layer.name}.{entity.pass_name}"
        return accumulated(
            Ok((Expr(kind=bpy.types.CompositorNodeCryptomatteV2, members={"source": "RENDER", "scene": IdName.of(scene), "layer_name": source, "matte_id": name}, socket="Matte"), color))
            if "," not in name and name == name.strip()
            else Error(Fault.of(Reason.INVALID, name, f"{source} matte IDs split at commas and trim spaces"))
            for name, _, color in named_entities(layer, entity)
        ).map(
            lambda covers: (
                sourced(
                    set_alpha(reduce(add, (cover * (*color, 1.0) for cover, color in covers)), reduce(add, (cover for cover, _ in covers))),
                    key(type(entity), entity.name),
                    name,
                    bpy.types.NodeSocketColor,
                    Output.MATTE,
                )
                if covers
                else None
            )
        )

    return accumulated((
        *(passed(name, socket) for name, socket in offered.items() if enabled(name)),
        *(totaled(family) for family in files.totals if enabled(family.total)),
        *(derived(kind) for kind in files.derived if enabled(kind.label)),
        *(identified(entity, name) for entity in files.ids for name in (f"{entity.label} IDs",) if enabled(name)),
    )).map(lambda parts: tuple(source for source in parts if source is not None))


def _cryptomatte_rank(name: str) -> bool:
    return any(name.startswith(kind.pass_name) and name.removeprefix(kind.pass_name).isdigit() for kind in CryptomatteKind)


def file_nodes(path: OutputPath, layer: str, found: tuple[FileSocket, ...], files: PassFiles, *, key: Identifier) -> Outcome[tuple[Expr, ...]]:
    """Routes layer sockets into native File Output nodes with independent lossless data storage."""
    layered = files.split is not FileSplit.PASSES
    groups = ((Output.BEAUTY, found),) if files.split is FileSplit.ONE else tuple((output, tuple(source for source in found if source.output is output)) for output in Output)

    def node(output: Output, selected: tuple[FileSocket, ...]) -> Outcome[Expr]:
        names = tuple(NUKE_LAYERS.get(source.name, source.name) if files.nuke else source.name for source in selected)
        plain = output is not Output.BEAUTY or all(source.output is Output.BEAUTY and source.socket_type is bpy.types.NodeSocketColor and not _cryptomatte_rank(source.name) for source in selected)
        storage = OutputFormat.exr(output if plain or not layered else Output.DATA, layered=layered)
        if layered:
            named = names if TextKey.LAYER in path.name.keys else tuple(f"{layer}.{name}" for name in names)
            return combined(path.template(layer, output), storage).map(
                lambda text, chosen: written(output, chosen, text, {source.key: item(source, name) for source, name in zip(selected, named, strict=True)}, selected)
            )
        return combined(accumulated(path.template(layer, output, name) for name in names), storage, OutputFormat.exr(Output.DATA, layered=False)).map(
            lambda texts, chosen, data: written(output, chosen, "", {source.key: item(source, name, data) for source, name in zip(selected, texts, strict=True)}, selected)
        )

    def item(source: FileSocket, name: str, data: OutputFormat | None = None) -> FileItem:
        """States a layer of a file, or with the format of data a file of its own, which data takes in place of the node's."""
        shared = FileItem(name=name, label=source.name, socket_type=DATA_TYPES[source.socket_type], vector_socket_dimensions=source.dimensions)
        if data is None:
            return shared
        color = source.socket_type is bpy.types.NodeSocketColor
        return msgspec.structs.replace(shared, override_node_format=not color, **({} if color else {"save_as_render": False, "format": data}))

    def written(output: Output, chosen: OutputFormat, file_name: str, items: dict[str, FileItem], selected: tuple[FileSocket, ...]) -> Expr:
        return Expr(
            kind=bpy.types.CompositorNodeOutputFile,
            inputs=tuple((source.key, source.term) for source in selected),
            members={"directory": path.root, "file_name": file_name, **chosen.members("format")},
            content=FileItems(items=items, labels=FileLabels(layer=layer, output=output, channels=NUKE_CHANNELS if files.nuke else {})),
            key=f"{key}_{output.name.lower()}_{'layered' if layered else 'exr'}",
        )

    return accumulated(node(output, selected) for output, selected in groups if selected)


def _pass_group(scene: bpy.types.Scene, files: Mapping[str, PassFiles], path: Outcome[OutputPath], tree: bpy.types.NodeTree | None, namespace: str, flags: PassFlags, /) -> Outcome[NodeGroup]:
    """Declares the group that reads each layer and holds its File Output nodes, and passes the picture on."""
    held = () if tree is None else KeyedTree.of(tree, namespace).nodes.values()
    keys = {layer.name: f"layer_{index}" for index, layer in enumerate(layer for layer in scene.view_layers if layer.name in files)}

    def frame(layer: bpy.types.ViewLayer, source: bpy.types.CompositorNodeRLayers) -> Outcome[Graph]:
        prefix, chosen = keys[layer.name], files[layer.name]
        rendered = render_layer(scene, layer.name).keyed(f"{prefix}_render")
        colored: dict[str, Value] = {} if chosen.color is None else {"use_custom_color": True, "color": chosen.color}

        def placed(found: tuple[FileSocket, ...]) -> Outcome[tuple[Expr, ...]]:
            return path.bind(lambda at: file_nodes(at, layer.name, found, chosen, key=prefix)) if found else Ok(())

        def framed(graph: Graph) -> Graph:
            border = Node(kind=bpy.types.NodeFrame, members={"label": layer.name, **colored})
            return msgspec.structs.replace(graph, nodes={prefix: border, **{name: msgspec.structs.replace(node, parent=prefix) for name, node in graph.nodes.items()}})

        return sources(scene, layer, rendered, source, chosen, flags).bind(placed).bind(lambda outputs: Graph.of(bpy.types.CompositorNodeTree, rendered, *outputs)).map(framed)

    def apart(frames: dict[str, Graph]) -> Outcome[None]:
        """Refuses a path that two files would share, as the later one would replace the other without a word."""
        paths = Counter(
            path
            for graph in frames.values()
            for node in graph.nodes.values()
            for held in (node.content,)
            if isinstance(held, FileItems)
            for name in (str(node.members["file_name"]),)
            for path in ((name,) if name else tuple(item.name for item in held.items.values()))
        )
        clashes = (Fault.of(BlenderReason.REQUIRED, f"{{layer}} or {{pass}} in output template to tell {count} files at {path} apart") for path, count in paths.items() if count > 1)
        return accumulated(map(Error, clashes)).map(lambda _: None)

    def grouped(frames: dict[str, Graph]) -> Outcome[NodeGroup]:
        passed = NodeGroup.of(PASS_FILES.key, Interface(outputs=(COLOR_RESULT,), inputs=(COLOR_INPUT,)), {COLOR_RESULT.key: group_input(COLOR_INPUT)}, bpy.types.CompositorNodeTree)
        return combined(passed, apart(frames)).bind(
            lambda group, _: Graph.merged(group.graph.kind, (group.graph, *(frames[name] for name in keys))).map(lambda graph: msgspec.structs.replace(group, graph=graph))
        )

    return render_layers(scene, keys, frame, held).bind(grouped)


def reconcile_passes(scene: bpy.types.Scene, files: Mapping[str, PassFiles], path: Outcome[OutputPath], namespace: str, /, *, scope: ExitStack | None = None) -> Outcome[bool]:
    """Does the work of `write_passes`, a refused path counting once a layer has a pass to write."""
    flags, tree = PassFlags.of(), PASS_FILES.find(namespace, source=scene).to_optional()
    requests = tuple(msgspec.structs.replace(flags.request(chosen.totals, chosen.derived, chosen.ids), layer=name) for name, chosen in files.items())

    with ExitStack() as rollback:

        def installed(group: NodeGroup) -> Outcome[bool]:
            if tree is not None:
                return combined(reconcile_tree(group, tree, namespace, scope=rollback), run(tree)).map(lambda changed, added: changed or added)
            return group.install(namespace, source=scene, scope=rollback).bind(run)

        def run(group: bpy.types.NodeTree) -> Outcome[bool]:
            """Runs the group. A copied scene runs that of the scene it is from, which would render that scene again over its files, so the effect takes the group of its own."""
            effects = tuple(effect for effect in scene.compositor_effects if effect.node_group is not None and PASS_FILES.tag(namespace, effect.node_group).is_some())
            if any(effect.node_group == group for effect in effects):
                return Ok(False)
            if effects:
                return write(effects[0], {"node_group": group}, scope=rollback).map(bool)
            return add_effect(scene, group, enables=frozenset({Enabled.RENDER}), scope=rollback).map(lambda _: True)

        return commit(
            accumulated(layer_of(scene, name) for name in files)
            .bind(lambda layers: enable_passes(scene, requests, scope=rollback).bind(lambda _: add_used_passes(scene, layers=layers, scope=rollback)))
            .bind(lambda _: _pass_group(scene, files, path, tree, namespace, flags))
            .bind(installed),
            rollback,
            scope,
        )


def write_passes(scene: bpy.types.Scene, files: Mapping[str, PassFiles], path: OutputPath, /, *, namespace: str, scope: ExitStack | None = None) -> Outcome[bool]:
    """Has a scene write passes of its view layers to files whenever it renders.

    The passes are turned on, and an effect at the end of the compositor holds a File Output node for each file. A second call changes what is different and keeps every node and link
    a person added. The picture itself goes through unchanged.

    Args:
        scene: Scene that renders the layers.
        files: What each view layer writes, by its name. A layer left out writes nothing.
        path: Where the files go.
        namespace: Owner of the nodes, an add-on's `manifest.id` or a script's own.
        scope: Scope that takes everything back when it closes.

    Returns:
        Whether anything changed, or the fault of a missing layer, a pass its engine does not write, or a path that cannot be composed or that two files would share.
    """
    return reconcile_passes(scene, files, Ok(path), namespace, scope=scope)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FileSplit", "PassFiles", "VectorSpace", "write_passes"]
