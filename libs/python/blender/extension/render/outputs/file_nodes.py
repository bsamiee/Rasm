"""File Output node items and persistent links between semantic keys and native sockets."""

from collections.abc import Mapping
from contextlib import ExitStack
from functools import partial
from itertools import count, starmap
from typing import ClassVar, NotRequired, override, TYPE_CHECKING, TypedDict

import bpy
from expression import Error, NOTHING, Ok, Option, option, try_downcast
from idprop.types import IDPropertyGroup
import msgspec

from rasm.records.faults import accumulated, combined, Fault, Outcome, paired, Reason
from rasm.rendering.outputs import Output

from ...data.ids.ownership import retained
from ...data.lifecycle.identity import Identity, Key
from ...data.rna.descriptors import converted_value, differing, Value
from ...data.rna.paths import RnaPath
from ...data.rna.snapshots import assigned, Snapshot
from ...errors import HostReason
from ...nodes.content import ItemContent
from ...nodes.graph import member_paths
from ...nodes.items import ordered_items
from ...nodes.trees import links_of
from .formats import OutputFormat, Settings

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [RECORDS] --------------------------------------------------------------------------


class ItemBinding(TypedDict):
    """Native socket identifier and actual item name alongside the requested name."""

    identifier: str
    name: str
    request: str
    label: NotRequired[str]


class FileLabels(msgspec.Struct, frozen=True, kw_only=True):
    """Render layer, output class, and channel labels carried by a producing File Output node."""

    layer: str
    output: Output
    channels: Mapping[str, str]


class FileItem(Settings, frozen=True, kw_only=True):
    """`NodeCompositorFileOutputItem` members, `format` overriding the node's when `override_node_format` is set."""

    name: str
    socket_type: "rna_enums.NodeSocketDataTypeItems"
    vector_socket_dimensions: int | msgspec.UnsetType = msgspec.UNSET
    override_node_format: bool | msgspec.UnsetType = msgspec.UNSET
    save_as_render: bool | msgspec.UnsetType = msgspec.UNSET
    format: OutputFormat | msgspec.UnsetType = msgspec.UNSET
    label: str | None = None


class FileItems(ItemContent, frozen=True, kw_only=True):
    """Ordered File Output items, addressed independently of the names Blender makes unique."""

    items: Mapping[str, FileItem]
    labels: FileLabels | None = None
    binding_key: ClassVar[Key] = "file_items"
    labels_key: ClassVar[Key] = "file_labels"

    @staticmethod
    def read(live: bpy.types.CompositorNodeOutputFile, identity: Identity, /) -> Outcome[tuple[FileLabels | None, tuple[tuple[bpy.types.NodeCompositorFileOutputItem, str], ...]]]:
        """Reads a producing node's labels and native items in socket order."""
        layered = live.format.file_format == "OPEN_EXR_MULTILAYER"
        outputs = {socket.identifier: item for item, socket in zip(live.file_output_items, _inputs(live)) if layered or any(link.is_valid and not link.is_muted for link in links_of(socket))}

        def named(saved: Mapping[str, ItemBinding]) -> tuple[tuple[bpy.types.NodeCompositorFileOutputItem, str], ...]:
            by_id = {row["identifier"]: row["label"] for row in saved.values() if "label" in row}
            return tuple((item, by_id.get(identifier, item.name)) for identifier, item in outputs.items())

        return paired(_read_labels(live, identity), _bindings(live, identity).map(named))

    @override
    def holds(self, live: bpy.types.Node, identity: Identity, /) -> Outcome[bool]:
        def held(output: bpy.types.CompositorNodeOutputFile, labels: FileLabels | None, saved: Mapping[str, ItemBinding]) -> bool:
            native = _socket_items(output)
            return (
                labels == self.labels
                and len(native) == len(self.items)
                and all(
                    saved.get(key) == _binding(identifier, wanted, item) and not differing(item, _members(wanted))
                    for (identifier, item), (key, wanted) in zip(native.items(), self.items.items(), strict=True)
                )
            )

        return _file_node(live).bind(lambda output: combined(partial(held, output), _read_labels(output, identity), _bindings(output, identity)))

    @override
    def sockets(self, live: bpy.types.Node, identity: Identity, /) -> Mapping[str, str]:
        match live:
            case bpy.types.CompositorNodeOutputFile() as output:
                native = _socket_items(output)
                return _bindings(output, identity).map(lambda held: {key: row["identifier"] for key, row in held.items() if row["identifier"] in native}).default_value({})
            case _:
                return {}

    @override
    def write(self, live: bpy.types.Node, identity: Identity, /, *, scope: Option[ExitStack] = NOTHING) -> Outcome[None]:
        def reconcile(output: bpy.types.CompositorNodeOutputFile, saved: Mapping[str, ItemBinding]) -> Outcome[None]:
            initial = _socket_items(output)
            items = output.file_output_items
            positions = {identifier: index for index, identifier in enumerate(initial)}
            tree = output.id_data

            incoming = tuple(
                (target.identifier, source, link.is_muted)
                for link in (tree.links if isinstance(tree, bpy.types.NodeTree) else ())
                if link.to_node == output and (source := link.from_socket) is not None and (target := link.to_socket) is not None
            )

            def relinked() -> None:
                if isinstance(tree, bpy.types.NodeTree):
                    sockets = {socket.identifier: socket for socket in _inputs(output)}
                    for identifier, source, muted in incoming:
                        socket = sockets.get(identifier)
                        if socket is not None and all(link.from_socket != source for link in links_of(socket)):
                            link = tree.links.new(source, socket, verify_limits=False)
                            if link is not None:
                                link.is_muted = muted

            try:
                with ExitStack() as rollback:
                    rollback.callback(relinked)

                    def prepared(key: str, wanted: FileItem) -> Outcome[tuple[str, FileItem, str]]:
                        prior = saved.get(key)
                        identifier = prior["identifier"] if prior is not None else ""
                        paths = _members(wanted)
                        match positions.get(identifier):
                            case None:
                                position = len(items)
                                item = items.new(wanted.socket_type, wanted.name)
                                rollback.callback(lambda: items.remove(items[position]))
                                identifier = _inputs(output)[position].identifier
                                return assigned(item, paths).map(lambda _: (key, wanted, identifier))
                            case position:
                                item = items[position]
                                changed = differing(item, paths)
                                return (
                                    Snapshot
                                    .capture(item, inactive=True)
                                    .map(lambda held: rollback.callback(lambda: held.apply(items[position])))
                                    .bind(lambda _: assigned(item, paths))
                                    .map(lambda _: (key, wanted, identifier))
                                    if changed
                                    else Ok((key, wanted, identifier))
                                )

                    def stored(rows: tuple[tuple[str, FileItem, str], ...]) -> Outcome[None]:
                        desired = tuple(identifier for _, _, identifier in rows)
                        current = _socket_items(output)
                        obsolete = tuple(identifier for identifier in initial if identifier not in desired)
                        rollback.callback(lambda: ordered_items(_socket_items(output), initial, items.move))
                        ordered_items(current, (*desired, *obsolete), items.move)
                        current = _socket_items(output)
                        before = {identifier: item.name for identifier, item in current.items()}
                        rollback.callback(lambda: _renamed(_socket_items(output), before))
                        requested = {
                            identifier: wanted.name
                            for key, wanted, identifier in rows
                            if (prior := saved.get(key)) is None or prior["request"] != wanted.name or prior["name"] != current[identifier].name
                        }
                        _renamed(current, requested, obsolete)
                        for field, value in (
                            (self.binding_key, {key: _binding(identifier, wanted, current[identifier]) for key, wanted, identifier in rows}),
                            (self.labels_key, None if self.labels is None else msgspec.to_builtins(self.labels)),
                        ):
                            key = identity.identifier(field)
                            previous = _builtins(output.get(key))
                            rollback.callback(_set_property, output, key, previous)
                            _set_property(output, key, value)

                        relinked()
                        for position in range(len(items) - 1, len(desired) - 1, -1):
                            items.remove(items[position])
                        return Ok(None)

                    return retained(accumulated(starmap(prepared, self.items.items())).bind(stored), rollback)
            except (KeyError, ReferenceError, RuntimeError, TypeError, ValueError) as error:
                return Error(Fault.of(HostReason.REFUSED, output, error))

        return _file_node(live).bind(lambda output: _bindings(output, identity).bind(lambda saved: reconcile(output, saved)))


# --- [NATIVE ITEMS] ----------------------------------------------------------------------


def _file_node(live: bpy.types.Node, /) -> Outcome[bpy.types.CompositorNodeOutputFile]:
    return option.of_optional(try_downcast(bpy.types.CompositorNodeOutputFile, live)).to_result_with(lambda: Fault.of(Reason.ABSENT, live, member="file_output_items"))


def _bindings(output: bpy.types.CompositorNodeOutputFile, identity: Identity, /) -> Outcome[dict[str, ItemBinding]]:
    key = identity.identifier(FileItems.binding_key)
    return converted_value(_builtins(output.get(key, {})), dict[str, ItemBinding], output)


def _read_labels(output: bpy.types.CompositorNodeOutputFile, identity: Identity, /) -> Outcome[FileLabels | None]:
    return converted_value(_builtins(output.get(identity.identifier(FileItems.labels_key))), FileLabels | None, output)


def _socket_items(output: bpy.types.CompositorNodeOutputFile, /) -> dict[str, bpy.types.NodeCompositorFileOutputItem]:
    return {socket.identifier: item for item, socket in zip(output.file_output_items, _inputs(output))}


def _inputs(node: bpy.types.Node, /) -> bpy.types.NodeInputs:
    """Reads dynamic File Output sockets through the node's native collection."""
    return node.inputs


def _builtins(value: object, /) -> object:
    return value.to_dict() if isinstance(value, IDPropertyGroup) else value


def _set_property(node: bpy.types.Node, key: str, value: object, /) -> None:
    match value:
        case None if key in node:
            del node[key]
        case None:
            pass
        case _:
            node[key] = value


def _renamed(native: Mapping[str, bpy.types.NodeCompositorFileOutputItem], requests: Mapping[str, str], retiring: tuple[str, ...] = (), /) -> None:
    moved = {identifier: native[identifier] for identifier in (*requests, *retiring)}
    used = {*(item.name for item in native.values()), *requests.values()}
    temporary = (name for number in count() if (name := f"_{number}_") not in used)
    for item, name in zip(moved.values(), temporary):
        item.name = name
    for identifier, name in requests.items():
        native[identifier].name = name


def _binding(identifier: str, wanted: FileItem, item: bpy.types.NodeCompositorFileOutputItem, /) -> ItemBinding:
    return (
        {"request": wanted.name, "identifier": identifier, "name": item.name} if wanted.label is None else {"request": wanted.name, "identifier": identifier, "name": item.name, "label": wanted.label}
    )


def _members(item: FileItem, /) -> Mapping[RnaPath, Value]:
    return member_paths({path: value for path, value in item.members().items() if path not in {("name",), ("label",)}})
