"""File Output nodes, pass selection, and storage formats."""

from collections.abc import Mapping
from enum import auto, Enum
import functools
import itertools
from types import MappingProxyType
from typing import Annotated, Final, Literal

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec

from rasm.records.faults import accumulated, combined, Fault, Faults, Outcome, Reason
from rasm.records.fields import label
from rasm.records.stores import content_hash
from rasm.rendering.outputs import Output

from ...data.ids.references import IdName
from ...data.lifecycle.identity import Key
from ...data.rna.descriptors import Descriptor, Value
from ...data.rna.enums import choices, enum_choices, flagged
from ...data.rna.paths import PropertyRows, RnaPath
from ...nodes.reconcile import NodeGroup
from ...nodes.sockets import base_socket, DATA_TYPES
from ...nodes.terms import Expr, rgba, xyz
from ...scene.materials import DataPass
from ...settings.attachments import Attachment
from ..compositor.color_ops import with_alpha
from ..outputs.file_nodes import FileItem, FileItems, FileLabels
from ..outputs.formats import OutputFormat
from ..outputs.paths import NodePaths, OutputPath, Pathed
from .mattes import named_entities
from .passes import CryptomatteKind, Derived, Family, LightSlot, PassFlags
from .recombination import lobed
from .view_layers import Role

type Axis = Literal[-3, -2, -1, 1, 2, 3]


class VectorSpace(Enum):
    """Space of a spatial vector pass."""

    WORLD = auto()
    CAMERA = auto()


class FileSplit(Enum):
    """Split of layer passes into files."""

    ONE = auto()
    CLASSES = auto()
    PASSES = auto()


NUKE_LAYERS: Final = MappingProxyType({"Image": "rgba", "Position": "Pworld", "Depth": "z"})


NUKE_CHANNELS: Final = MappingProxyType({"Depth": "Z"})


NUKE_AXES: Final[Mapping[VectorSpace, tuple[Axis, Axis, Axis]]] = MappingProxyType({VectorSpace.WORLD: (1, 3, -2), VectorSpace.CAMERA: (1, 2, -3)})


class PassFile(bpy.types.PropertyGroup):
    """File choice of the source the row names."""

    use_output: Annotated[bool, bpy.props.BoolProperty(name="File", description="Write the pass, skipped when off", default=True)]
    output: Annotated[
        str,
        bpy.props.EnumProperty(
            name="Output", description="Output class file holding pass", items=choices((member.name, label(member.name.lower()), "") for member in Output if member is not Output.PREVIEW)
        ),
    ]


class Routing(bpy.types.PropertyGroup):
    """Routing of view layer passes into files."""

    split: Annotated[str, bpy.props.EnumProperty(name="Files", description="One file, a file per output class, or a file per pass", items=enum_choices(FileSplit))]
    nuke: Annotated[bool, bpy.props.BoolProperty(name="Nuke", description="Write the layer names and axes Nuke reads, host names when off")]
    normals: Annotated[str, bpy.props.EnumProperty(name="Normals", description="Normal pass space", items=enum_choices(VectorSpace))]
    totals: Annotated[set[str], bpy.props.EnumProperty(name="Totals", description="Light families summed into one layer each", options={"ENUM_FLAG"}, items=enum_choices(Family))]
    derived: Annotated[set[str], bpy.props.EnumProperty(name="Derived", description="Light sums and depth layers built from passes", options={"ENUM_FLAG"}, items=enum_choices(Derived))]
    ids: Annotated[set[str], bpy.props.EnumProperty(name="ID Colors", description="Cryptomatte kinds drawn as one color per name", options={"ENUM_FLAG"}, items=enum_choices(CryptomatteKind))]
    files: Annotated[PropertyRows[PassFile], bpy.props.CollectionProperty(type=PassFile, name="Passes", description="File choice per pass")]


ROUTING: Final = Attachment(key="passes", form=Routing, owner=bpy.types.ViewLayer)


class FileSocket(msgspec.Struct, frozen=True, kw_only=True):
    """Source identity, requested filename, term, socket type and storage class of a File Output item."""

    key: Key
    name: str
    term: Expr
    socket_type: type[bpy.types.NodeSocket]
    dimensions: Option[int]
    output: Output


class FileOutput(msgspec.Struct, frozen=True, kw_only=True):
    """Sources, output class, and node format of one File Output node."""

    output: Output
    format: OutputFormat
    sources: tuple[FileSocket, ...]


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
    return rotated if axes == (1, 2, 3) else xyz(*(-rotated[names[-axis]] if axis < 0 else rotated[names[axis]] for axis in axes))


def sources(
    scene: bpy.types.Scene, layer: bpy.types.ViewLayer, rendered: Expr, live: bpy.types.Node, routing: Routing, role: Role, group: NodeGroup, flags: PassFlags
) -> Outcome[tuple[FileSocket, ...]]:
    """Returns sources layer files write in socket order, derived layers and ID images after, each kept by its file row's `use_output`."""
    families = flags.families
    offered = {socket.name: socket for socket in live.outputs if socket.enabled and socket.name != "Alpha" and base_socket(type(socket)) in DATA_TYPES}
    outputs = {name: msgspec.structs.replace(rendered, socket=socket.identifier, socket_type=type(socket)) for name, socket in offered.items()}
    spaces = {"Normal": VectorSpace[routing.normals], "Position": VectorSpace.WORLD, DataPass.POSITION.name.lower(): VectorSpace.WORLD, DataPass.REFERENCE.name.lower(): VectorSpace.WORLD}
    rows = {row.name: row for row in routing.files}

    def key(owner: type[object], member: str | None) -> Key:
        return f"i{content_hash(owner, member).hex()}"

    def missing(name: str) -> Faults:
        return Fault.of(Reason.ABSENT, live.outputs, member=name)

    def sourced(expr: Expr, socket_key: Key, name: str, socket_type: type[bpy.types.NodeSocket], output: Output, dimensions: Option[int] = NOTHING) -> tuple[FileSocket, ...]:
        listed = option.of_optional(rows.get(name))
        return (
            ()
            if listed.filter(lambda row: not row.use_output).is_some()
            else (FileSocket(key=socket_key, name=name, term=expr, socket_type=socket_type, dimensions=dimensions, output=listed.map(lambda row: Output[row.output]).default_value(output)),)
        )

    def oriented(name: str) -> Outcome[Expr]:
        read = outputs[name]
        match spaces.get(name), routing.nuke:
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
                return Ok(rgba(read["Blue"], read["Alpha"], read["Red"], read["Green"]))
            case _:
                return Ok(read)

    def passed(name: str, socket: bpy.types.NodeSocket) -> Outcome[tuple[FileSocket, ...]]:
        carrier = base_socket(type(socket))
        dimensions = (
            Descriptor.resolve(socket, ("default_value",), bpy.types.FloatProperty).map(lambda member: Some(member.prop.array_length)) if carrier is bpy.types.NodeSocketVector else Ok(NOTHING)
        )
        classed = (
            Output.MATTE
            if any(name.startswith(entity.pass_name) and name.removeprefix(entity.pass_name).isdigit() for entity in CryptomatteKind)
            else Output.DATA
            if role is Role.DATA or carrier is not bpy.types.NodeSocketColor
            else Output.BEAUTY
        )
        return combined(lambda expr, dim: sourced(expr, key(type(live), socket.identifier), name, carrier, classed, dim), oriented(name), dimensions)

    def totaled(family: Family) -> Outcome[tuple[FileSocket, ...]]:
        return (
            lobed(families[family], outputs, group)
            .to_result_with(lambda: missing(family.total))
            .map(lambda summed: sourced(summed, key(type(family), family.name), family.total, bpy.types.NodeSocketColor, Output.BEAUTY))
        )

    def derived(kind: Derived) -> Outcome[tuple[FileSocket, ...]]:
        match kind:
            case Derived.DEPTH_MAP | Derived.INVERSE_DEPTH:
                return (
                    option
                    .of_optional(outputs.get("Depth"))
                    .to_result_with(lambda: missing("Depth"))
                    .map(lambda read: Expr(kind=bpy.types.CompositorNodeNormalize, inputs=(("Value", read),)) if kind is Derived.DEPTH_MAP else 1.0 / read)
                    .map(lambda term: sourced(term, key(Derived, kind.name), kind.label, bpy.types.NodeSocketFloat, Output.DATA))
                )
            case _:
                lighting = frozenset({LightSlot.DIRECT if kind is Derived.DIRECT_LIGHT else LightSlot.INDIRECT})
                lit = tuple(found for family in families.values() for found in lobed(family, outputs, group, lighting=lighting).to_list())
                return Ok(sourced(sum(lit[1:], lit[0]), key(Derived, kind.name), kind.label, bpy.types.NodeSocketColor, Output.BEAUTY) if lit else ())

    def identified(entity: CryptomatteKind) -> Outcome[tuple[FileSocket, ...]]:
        source = f"{layer.name}.{entity.pass_name}"
        return accumulated(
            Ok((Expr(kind=bpy.types.CompositorNodeCryptomatteV2, members={"source": "RENDER", "scene": IdName.of(scene), "layer_name": source, "matte_id": name}, socket="Matte"), color))
            if "," not in name and name == name.strip()
            else Error(Fault.of(Reason.INVALID, name, f"{source} matte IDs split at commas and trim spaces"))
            for name, _, color in named_entities(layer, entity)
        ).map(
            lambda covers: (
                sourced(
                    with_alpha(functools.reduce(Expr.__add__, (cover * (*color, 1.0) for cover, color in covers)), functools.reduce(Expr.__add__, (cover for cover, _ in covers))),
                    key(type(entity), entity.name),
                    f"{entity.label} IDs",
                    bpy.types.NodeSocketColor,
                    Output.MATTE,
                )
                if covers
                else ()
            )
        )

    return accumulated((
        *itertools.starmap(passed, offered.items()),
        *map(totaled, flagged(Family, routing.totals)),
        *map(derived, flagged(Derived, routing.derived)),
        *map(identified, flagged(CryptomatteKind, routing.ids)),
    )).map(lambda parts: tuple(source for part in parts for source in part))


def file_outputs(found: tuple[FileSocket, ...], split: FileSplit) -> Outcome[tuple[FileOutput, ...]]:
    """Splits layer sources into File Output nodes, one multilayer file unless split, each node in its output class's EXR."""
    match split:
        case FileSplit.ONE:
            classed: tuple[tuple[Output, tuple[FileSocket, ...]], ...] = ((Output.BEAUTY, found),) if found else ()
        case FileSplit.CLASSES | FileSplit.PASSES:
            classed = tuple((output, held) for output in Output if output is not Output.PREVIEW for held in (tuple(source for source in found if source.output is output),) if held)
    return accumulated(OutputFormat.exr(output, layered=split is not FileSplit.PASSES).map(lambda chosen: FileOutput(output=output, format=chosen, sources=held)) for output, held in classed)


def file_node(pathed: Pathed, path: OutputPath, layer: str, file_output: FileOutput, key: Key, *, nuke: bool) -> Outcome[Expr]:
    """Builds File Output node under `key` in its node format, data items of a file per pass overriding it with full-float EXR, items under the names the host stores."""
    data = OutputFormat.exr(Output.DATA, layered=False).to_option().filter(lambda _: not file_output.format.layered)

    def item(source: FileSocket, requested: str) -> FileItem:
        overridden = data.filter(lambda _: source.socket_type is not bpy.types.NodeSocketColor)
        return FileItem(
            name=requested,
            label=source.name,
            socket_type=DATA_TYPES[source.socket_type],
            vector_socket_dimensions=source.dimensions.default_value(msgspec.UNSET),
            override_node_format=overridden.map(lambda _: True).default_value(msgspec.UNSET),
            save_as_render=overridden.map(lambda _: False).default_value(msgspec.UNSET),
            format=overridden.default_value(msgspec.UNSET),
        )

    def node(paths: NodePaths) -> Expr:
        content = FileItems(
            items={source.key: item(source, requested) for source, requested in zip(file_output.sources, paths.items, strict=True)},
            labels=FileLabels(layer=layer, output=file_output.output, channels=dict(NUKE_CHANNELS) if nuke else {}),
        )
        members = dict[str | RnaPath, Value](itertools.chain(((member.path, held) for member, held in paths.members.items()), file_output.format.members(("format",)).items()))
        return Expr(kind=bpy.types.CompositorNodeOutputFile, inputs=tuple((source.key, source.term) for source in file_output.sources), members=members, content=Some(content), key=Some(key))

    return pathed.node(
        path, layer, file_output.output, tuple(NUKE_LAYERS.get(source.name, source.name) if nuke else source.name for source in file_output.sources), layered=file_output.format.layered
    ).map(node)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["NUKE_CHANNELS", "ROUTING", "FileOutput", "FileSocket", "FileSplit", "Routing", "file_node", "file_outputs", "sources"]
