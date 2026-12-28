"""Files the view layers of a scene write their passes to."""

from collections import Counter
from collections.abc import Mapping
from contextlib import ExitStack
from enum import auto, Enum
import functools
from types import MappingProxyType
from typing import Final, Literal

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec

from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.values import Value
from rasm.nodes.expressions.values import combine_color, combine_xyz, Expr, set_alpha
from rasm.nodes.groups.definitions import group_input, NodeGroup
from rasm.nodes.groups.graphs import Graph, Node
from rasm.nodes.interfaces.panels import Interface
from rasm.nodes.interfaces.socket_types import base_socket, DATA_TYPES
from rasm.nodes.trees.keys import KeyedTree
from rasm.nodes.trees.reconciliation import reconcile_tree
from rasm.records.faults import accumulated, combined, Fault, Faults, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.hashes import content_hash
from rasm.records.transactions import commit
from rasm.render.compositor_effects import add_effect, COLOR_INPUT, COLOR_RESULT, Enabled
from rasm.render.files.nodes import FileItem, FileItems, FileLabels, render_layer, render_layers
from rasm.render.formats import OutputFormat
from rasm.render.paths.templates import OutputPath
from rasm.render.view_layers.passes import add_used_passes, CryptomatteKind, Derived, enable_passes, Family, named_entities, PassFlags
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
    dimensions: Option[int]
    output: Output


# --- [OPERATIONS] -----------------------------------------------------------------------


def turned(vector: Expr, axes: tuple[Axis, Axis, Axis], camera: Option[bpy.types.Object]) -> Expr:
    """Converts vector to reader axes, in camera space when given a camera."""
    rotated = camera.map(
        lambda held: Expr(
            kind=bpy.types.FunctionNodeRotateVector,
            inputs=(
                ("Vector", vector),
                (
                    "Rotation",
                    Expr(
                        kind=bpy.types.FunctionNodeInvertRotation,
                        inputs=(("Rotation", Expr(kind=bpy.types.GeometryNodeObjectInfo, inputs=(("Object", IdName.of(held)),), socket="Rotation")),),
                        socket="Rotation",
                    ),
                ),
            ),
            socket="Vector",
            socket_type=bpy.types.NodeSocketVector,
        )
    ).default_value(vector)
    names: Mapping[int, Literal["X", "Y", "Z"]] = {1: "X", 2: "Y", 3: "Z"}
    return rotated if axes == (1, 2, 3) else combine_xyz(*(-rotated[names[-axis]] if axis < 0 else rotated[names[axis]] for axis in axes))


def sources(scene: bpy.types.Scene, layer: bpy.types.ViewLayer, rendered: Expr, live: bpy.types.Node, files: PassFiles, flags: PassFlags) -> Outcome[tuple[FileSocket, ...]]:
    """Returns sources layer files write in socket order, derived layers and ID images after, those left out by name missing."""
    offered = {socket.name: socket for socket in live.outputs if socket.enabled and socket.name != "Alpha" and base_socket(type(socket)) in DATA_TYPES}
    outputs = {name: rendered.at(socket.identifier, type(socket)) for name, socket in offered.items()}
    spaces = {**dict.fromkeys(("Position", *files.world_vectors), VectorSpace.WORLD), "Normal": files.normals}

    def key(owner: type[object], member: str | None) -> Identifier:
        return f"i{content_hash(owner, member).hex()}"

    def missing(name: str) -> Faults:
        return Fault.of(Reason.ABSENT, live.outputs, member=name)

    def enabled(name: str) -> bool:
        return name not in files.outputs or files.outputs[name] is not None

    def sourced(expr: Expr, socket_key: Identifier, name: str, socket_type: type[bpy.types.NodeSocket], output: Output, dimensions: Option[int] = NOTHING) -> FileSocket:
        return FileSocket(key=socket_key, name=name, term=expr, socket_type=socket_type, dimensions=dimensions, output=files.outputs.get(name) or output)

    def oriented(name: str) -> Outcome[Expr]:
        read = outputs[name]
        match spaces.get(name), files.nuke:
            case VectorSpace.CAMERA, nuke:
                return (
                    option
                    .of_optional(scene.camera)
                    .to_result_with(lambda: Fault.of(Reason.ABSENT, scene, member="camera"))
                    .map(lambda held: turned(read, NUKE_AXES[VectorSpace.CAMERA] if nuke else (1, 2, 3), Some(held)))
                )
            case VectorSpace() as space, True:
                return Ok(turned(read, NUKE_AXES[space], NOTHING))
            case None, True if name == "Vector":
                return Ok(combine_color(read["Blue"], read["Alpha"], read["Red"], read["Green"]))
            case _:
                return Ok(read)

    def passed(name: str, socket: bpy.types.NodeSocket) -> Outcome[FileSocket]:
        carrier = base_socket(type(socket))
        dimensions = Descriptor.resolve(socket, "default_value", bpy.types.FloatProperty).map(lambda member: Some(member.prop.array_length)) if carrier is bpy.types.NodeSocketVector else Ok(NOTHING)
        classed = Output.MATTE if _cryptomatte_rank(name) else Output.DATA if files.data or carrier is not bpy.types.NodeSocketColor else Output.BEAUTY
        return combined(oriented(name), dimensions).map(lambda expr, dim: sourced(expr, key(type(live), socket.identifier), name, carrier, classed, dim))

    def totaled(family: Family) -> Outcome[FileSocket]:
        return (
            flags
            .lobed(family, outputs)
            .bind(lambda found: found.to_result_with(lambda: missing(family.total)))
            .map(lambda summed: sourced(summed, key(type(family), family.name), family.total, bpy.types.NodeSocketColor, Output.BEAUTY))
        )

    def derived(kind: Derived) -> Outcome[FileSocket | None]:
        match kind:
            case Derived.DEPTH_MAP | Derived.INVERSE_DEPTH:
                return (
                    option
                    .of_optional(outputs.get(flags.depth.prop.name))
                    .to_result_with(functools.partial(missing, flags.depth.prop.name))
                    .map(lambda read: Expr(kind=bpy.types.CompositorNodeNormalize, inputs=(("Value", read),)) if kind is Derived.DEPTH_MAP else 1.0 / read)
                    .map(lambda term: sourced(term, key(Derived, kind.name), kind.label, bpy.types.NodeSocketFloat, Output.DATA))
                )
            case _:
                lighting = kind.lighting
                return (
                    accumulated(flags.lobed(family, outputs, lighting=lighting) for family in Family)
                    .map(lambda found: tuple(light for held in found for light in held.to_list()))
                    .map(lambda lit: sourced(sum(lit[1:], lit[0]), key(Derived, kind.name), kind.label, bpy.types.NodeSocketColor, Output.BEAUTY) if lit else None)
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
                    set_alpha(functools.reduce(Expr.__add__, (cover * (*color, 1.0) for cover, color in covers)), functools.reduce(Expr.__add__, (cover for cover, _ in covers))),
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


def node_paths(path: OutputPath, layer: str, output: Output, passes: tuple[str, ...], /, *, layered: bool) -> Outcome[tuple[str, tuple[str, ...]]]:
    """Returns the file name and the item names of a File Output node: layers of one file, or no name and the path of a file for each pass."""
    if layered:
        return path.template(layer, output).map(lambda text: (text, passes if TextKey.LAYER in path.name.keys else tuple(f"{layer}.{name}" for name in passes)))
    return accumulated(path.template(layer, output, name) for name in passes).map(lambda texts: ("", texts))


def file_nodes(path: OutputPath, layer: str, found: tuple[FileSocket, ...], split: FileSplit, *, key: Identifier, nuke: bool) -> Outcome[tuple[Expr, ...]]:
    """Routes layer sockets into native File Output nodes with independent lossless data storage."""
    layered = split is not FileSplit.PASSES
    classes = (Output.BEAUTY,) if split is FileSplit.ONE else tuple(member for member in Output if member is not Output.PREVIEW)

    def node(output: Output, sources: tuple[FileSocket, ...], paths: tuple[str, tuple[str, ...]], chosen: OutputFormat, data: OutputFormat) -> Expr:
        file_name, names = paths

        def item(source: FileSocket, name: str) -> FileItem:
            override = not layered and source.socket_type is not bpy.types.NodeSocketColor
            return FileItem(
                name=name,
                label=source.name,
                socket_type=DATA_TYPES[source.socket_type],
                vector_socket_dimensions=source.dimensions.default_value(msgspec.UNSET),
                override_node_format=override if not layered else msgspec.UNSET,
                save_as_render=False if override else msgspec.UNSET,
                format=data if override else msgspec.UNSET,
            )

        members: dict[str, Value] = {"directory": path.root, "file_name": file_name, **chosen.members("format")}
        return Expr(
            kind=bpy.types.CompositorNodeOutputFile,
            inputs=tuple((source.key, source.term) for source in sources),
            members=members,
            content=Some(
                FileItems(
                    items={source.key: item(source, name) for source, name in zip(sources, names, strict=True)}, labels=FileLabels(layer=layer, output=output, channels=NUKE_CHANNELS if nuke else {})
                )
            ),
            key=Some(f"{key}_{output.name.lower()}_{'layered' if layered else 'exr'}"),
        )

    data = OutputFormat.exr(Output.DATA, layered=False)
    return accumulated(
        combined(
            node_paths(path, layer, output, tuple(NUKE_LAYERS.get(source.name, source.name) if nuke else source.name for source in selected), layered=layered),
            OutputFormat.exr(storage, layered=layered),
            data,
        ).map(functools.partial(node, output, selected))
        for output in classes
        for selected in (found if split is FileSplit.ONE else tuple(source for source in found if source.output is output),)
        if selected
        for storage in (
            Output.DATA
            if layered
            and output is Output.BEAUTY
            and any(source.output is not Output.BEAUTY or source.socket_type is not bpy.types.NodeSocketColor or _cryptomatte_rank(source.name) for source in selected)
            else output,
        )
    )


def _pass_group(scene: bpy.types.Scene, files: Mapping[str, PassFiles], path: Outcome[OutputPath], tree: bpy.types.NodeTree | None, namespace: str, flags: PassFlags, /) -> Outcome[NodeGroup]:
    """Declares the group that reads each layer and holds its File Output nodes, and passes the picture on."""
    held = () if tree is None else KeyedTree.of(tree, namespace).nodes.values()
    keys = {layer.name: f"layer_{index}" for index, layer in enumerate(layer for layer in scene.view_layers if layer.name in files)}

    def frame(layer: bpy.types.ViewLayer, source: bpy.types.CompositorNodeRLayers) -> Outcome[Graph]:
        prefix, chosen = keys[layer.name], files[layer.name]
        rendered = render_layer(scene, layer.name).keyed(f"{prefix}_render")
        colored: dict[str, Value] = {} if chosen.color is None else {"use_custom_color": True, "color": chosen.color}

        def placed(found: tuple[FileSocket, ...]) -> Outcome[tuple[Expr, ...]]:
            return path.bind(lambda at: file_nodes(at, layer.name, found, chosen.split, key=prefix, nuke=chosen.nuke)) if found else Ok(())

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
            for held in node.content.to_list()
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
    flags = PassFlags.of()
    tree = PASS_FILES.find(namespace, source=scene).to_optional()
    layers = tuple(layer for layer in scene.view_layers if layer.name in files)
    unknown = accumulated(Error(Fault.of(Reason.ABSENT, scene.view_layers, member=name)) for name in files if name not in {layer.name for layer in layers})
    requests = tuple(msgspec.structs.replace(flags.request(chosen.totals, chosen.derived, chosen.ids), layer=name) for name, chosen in files.items())

    with ExitStack() as rollback:

        def installed(group: NodeGroup) -> Outcome[bool]:
            if tree is not None:
                return combined(reconcile_tree(group, tree, namespace, scope=rollback), run(tree)).map(lambda changed, added: changed or added)
            return group.install(namespace, of=Some(scene), scope=rollback).bind(run)

        def run(group: bpy.types.NodeTree) -> Outcome[bool]:
            if any(effect.node_group == group for effect in scene.compositor_effects):
                return Ok(False)
            return add_effect(scene, group, enables=frozenset({Enabled.RENDER}), scope=rollback).map(lambda _: True)

        return commit(
            unknown
            .bind(lambda _: enable_passes(scene, requests, scope=rollback))
            .bind(lambda _: add_used_passes(scene, layers=layers, scope=rollback))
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
