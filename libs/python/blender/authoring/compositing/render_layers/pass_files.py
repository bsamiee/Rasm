"""File Output nodes, pass selection, and storage formats."""

from collections.abc import Mapping
from enum import auto, Enum
import functools
from types import MappingProxyType
from typing import Annotated, Final, Literal

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec

from rasm.addons.settings.attachments import Attachment
from rasm.compositing.color.transforms import with_alpha
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_flag, enum_items
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.structs import PropertyCollection
from rasm.datablocks.rna.values import Value
from rasm.nodes.expressions.terms import Expr, rgba, xyz
from rasm.nodes.graphs.topology import NodeGroup
from rasm.nodes.interfaces.sockets import base_socket, DATA_TYPES
from rasm.records.faults import accumulated, combined, Fault, Faults, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.hashes import content_hash
from rasm.records.names import label
from rasm.render_jobs.outputs import Output
from rasm.render_outputs.files.nodes import FileItem, FileItems, FileLabels
from rasm.render_outputs.formats.images import OutputFormat
from rasm.render_outputs.paths.templates import NodePaths, OutputPath, Pathed
from rasm.render_outputs.view_layers.cryptomatte import named_entities
from rasm.render_outputs.view_layers.passes import CryptomatteKind, DEPTH, Derived, Family, lobed, PassFlags
from rasm.render_outputs.view_layers.tags import Role

# --- [VALUES] ---------------------------------------------------------------------------

NUKE_LAYERS: Final = MappingProxyType({"Image": "rgba", "Position": "Pworld", DEPTH.prop.name: "z"})
NUKE_CHANNELS: Final = MappingProxyType({DEPTH.prop.name: "Z"})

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


class PassFile(bpy.types.PropertyGroup):
    """File choice of the source the row names."""

    use_output: Annotated[bool, bpy.props.BoolProperty(name="File", description="Write the pass, skipped when off", default=True)]
    output: Annotated[
        str,
        bpy.props.EnumProperty(
            name="Output", description="Output class file holding pass", items=enum_items((member.name, label(member.name.lower()), "") for member in Output if member is not Output.PREVIEW)
        ),
    ]


class Routing(bpy.types.PropertyGroup):
    """Routing of view layer passes into files."""

    split: Annotated[str, bpy.props.EnumProperty(name="Files", description="One file, a file per output class, or a file per pass", items=enum_items(FileSplit))]
    nuke: Annotated[bool, bpy.props.BoolProperty(name="Nuke", description="Write the layer names and axes Nuke reads, host names when off")]
    normals: Annotated[str, bpy.props.EnumProperty(name="Normals", description="Normal pass space", items=enum_items(VectorSpace))]
    world_vectors: Annotated[
        str,
        bpy.props.StringProperty(
            name="World Vectors", description="Shader AOVs holding a world-space vector, separated by commas and turned to Nuke's axes with the Position pass", default="position, reference"
        ),
    ]
    totals: Annotated[set[str], bpy.props.EnumProperty(name="Totals", description="Light families summed into one layer each", options={"ENUM_FLAG"}, items=enum_items(Family))]
    derived: Annotated[set[str], bpy.props.EnumProperty(name="Derived", description="Light sums and depth layers built from passes", options={"ENUM_FLAG"}, items=enum_items(Derived))]
    ids: Annotated[set[str], bpy.props.EnumProperty(name="ID Colors", description="Cryptomatte kinds drawn as one color per name", options={"ENUM_FLAG"}, items=enum_items(CryptomatteKind))]
    files: Annotated[PropertyCollection[PassFile], bpy.props.CollectionProperty(type=PassFile, name="Passes", description="File choice per pass")]


ROUTING: Final = Attachment(key="passes", form=Routing, owner=bpy.types.ViewLayer)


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
    return rotated if axes == (1, 2, 3) else xyz(*(-rotated[names[-axis]] if axis < 0 else rotated[names[axis]] for axis in axes))


def sources(
    scene: bpy.types.Scene, layer: bpy.types.ViewLayer, rendered: Expr, live: bpy.types.Node, routing: Routing, role: Role, group: NodeGroup, flags: PassFlags
) -> Outcome[tuple[FileSocket, ...]]:
    """Returns sources layer files write in socket order, derived layers and ID images after, each kept by its file row's `use_output`."""
    families = flags.families
    offered = {socket.name: socket for socket in live.outputs if socket.enabled and socket.name != "Alpha" and base_socket(type(socket)) in DATA_TYPES}
    outputs = {name: rendered.at(socket.identifier, type(socket)) for name, socket in offered.items()}
    spaces = {**dict.fromkeys(("Position", *map(str.strip, routing.world_vectors.split(","))), VectorSpace.WORLD), "Normal": VectorSpace[routing.normals]}
    rows = {row.name: row for row in routing.files}

    def key(owner: type[object], member: str | None) -> Identifier:
        return f"i{content_hash(owner, member).hex()}"

    def missing(name: str) -> Faults:
        return Fault.of(Reason.ABSENT, live.outputs, member=name)

    def enabled(name: str) -> bool:
        row = rows.get(name)
        return row is None or row.use_output

    def sourced(expr: Expr, socket_key: Identifier, name: str, socket_type: type[bpy.types.NodeSocket], output: Output, dimensions: Option[int] = NOTHING) -> FileSocket:
        row = rows.get(name)
        return FileSocket(key=socket_key, name=name, term=expr, socket_type=socket_type, dimensions=dimensions, output=output if row is None else Output[row.output])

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

    def passed(name: str, socket: bpy.types.NodeSocket) -> Outcome[FileSocket]:
        carrier = base_socket(type(socket))
        dimensions = (
            Descriptor.resolve(socket, ("default_value",), bpy.types.FloatProperty).map(lambda member: Some(member.prop.array_length)) if carrier is bpy.types.NodeSocketVector else Ok(NOTHING)
        )
        classed = Output.MATTE if _cryptomatte_rank(name) else Output.DATA if role is Role.DATA or carrier is not bpy.types.NodeSocketColor else Output.BEAUTY
        return combined(oriented(name), dimensions).map(lambda expr, dim: sourced(expr, key(type(live), socket.identifier), name, carrier, classed, dim))

    def totaled(family: Family) -> Outcome[FileSocket]:
        return (
            lobed(families[family], outputs, group)
            .to_result_with(lambda: missing(family.total))
            .map(lambda summed: sourced(summed, key(type(family), family.name), family.total, bpy.types.NodeSocketColor, Output.BEAUTY))
        )

    def derived(kind: Derived) -> Outcome[FileSocket | None]:
        match kind:
            case Derived.DEPTH_MAP | Derived.INVERSE_DEPTH:
                return (
                    option
                    .of_optional(outputs.get(DEPTH.prop.name))
                    .to_result_with(functools.partial(missing, DEPTH.prop.name))
                    .map(lambda read: Expr(kind=bpy.types.CompositorNodeNormalize, inputs=(("Value", read),)) if kind is Derived.DEPTH_MAP else 1.0 / read)
                    .map(lambda term: sourced(term, key(Derived, kind.name), kind.label, bpy.types.NodeSocketFloat, Output.DATA))
                )
            case _:
                lighting = kind.lighting
                lit = tuple(found for family in families.values() for found in lobed(family, outputs, group, lighting=lighting).to_list())
                return Ok(sourced(sum(lit[1:], lit[0]), key(Derived, kind.name), kind.label, bpy.types.NodeSocketColor, Output.BEAUTY) if lit else None)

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
                    with_alpha(functools.reduce(Expr.__add__, (cover * (*color, 1.0) for cover, color in covers)), functools.reduce(Expr.__add__, (cover for cover, _ in covers))),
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
        *(totaled(family) for family in enum_flag(Family, routing.totals) if enabled(family.total)),
        *(derived(kind) for kind in enum_flag(Derived, routing.derived) if enabled(kind.label)),
        *(identified(entity, name) for entity in enum_flag(CryptomatteKind, routing.ids) for name in (f"{entity.label} IDs",) if enabled(name)),
    )).map(lambda parts: tuple(source for source in parts if source is not None))


def _cryptomatte_rank(name: str) -> bool:
    return any(name.startswith(kind.pass_name) and name.removeprefix(kind.pass_name).isdigit() for kind in CryptomatteKind)


def file_nodes(path: OutputPath, layer: str, found: tuple[FileSocket, ...], split: FileSplit, *, key: Identifier, nuke: bool) -> Outcome[tuple[Expr, ...]]:
    """Routes layer sockets into native File Output nodes with independent lossless data storage."""
    layered = split is not FileSplit.PASSES
    classes = (Output.BEAUTY,) if split is FileSplit.ONE else tuple(member for member in Output if member is not Output.PREVIEW)

    def node(output: Output, sources: tuple[FileSocket, ...], paths: NodePaths, chosen: OutputFormat, data: OutputFormat) -> Expr:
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

        members: dict[str | RnaPath, Value] = {**{member.path: held for member, held in paths.members.items()}, **chosen.members(("format",))}
        return Expr(
            kind=bpy.types.CompositorNodeOutputFile,
            inputs=tuple((source.key, source.term) for source in sources),
            members=members,
            content=Some(
                FileItems(
                    items={source.key: item(source, name) for source, name in zip(sources, paths.items, strict=True)},
                    labels=FileLabels(layer=layer, output=output, channels=NUKE_CHANNELS if nuke else {}),
                )
            ),
            key=Some(f"{key}_{output.name.lower()}_{'layered' if layered else 'exr'}"),
        )

    data = OutputFormat.exr(Output.DATA, layered=False)
    return accumulated(
        combined(
            Pathed.node(path, layer, output, tuple(NUKE_LAYERS.get(source.name, source.name) if nuke else source.name for source in selected), layered=layered),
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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ROUTING", "Axis", "FileSocket", "FileSplit", "PassFile", "Routing", "VectorSpace", "file_nodes", "sources", "turned"]
