"""File Output node items and persistent links between semantic keys and native sockets."""

from collections.abc import Mapping
from contextlib import ExitStack
from functools import partial
from itertools import count
from typing import ClassVar, NotRequired, override, TYPE_CHECKING, TypedDict

import bpy
from expression import Error, Ok, Option, option, try_downcast
from expression.collections import seq
from idprop.types import IDPropertyGroup
import msgspec

from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.ownership import property_identifier
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import assigned, differing
from rasm.datablocks.snapshots.records import Snapshot
from rasm.nodes.graphs.content import ItemContent, SocketMap
from rasm.nodes.interfaces.collections import ordered_items
from rasm.nodes.trees.links import links_of, reconcile_links, SocketAddress, top_first
from rasm.records.faults import accumulated, combined, converted_value, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.transactions import commit, unwrap
from rasm.render_jobs.outputs import Output
from rasm.render_outputs.formats.images import OutputFormat, Settings

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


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
    binding_key: ClassVar[Identifier] = "file_items"
    labels_key: ClassVar[Identifier] = "file_labels"

    @staticmethod
    def read(live: bpy.types.CompositorNodeOutputFile, namespace: str, /) -> Outcome[tuple[FileLabels | None, tuple[tuple[bpy.types.NodeCompositorFileOutputItem, str], ...]]]:
        """Reads a producing node's labels and native items in socket order."""
        if live.mute:
            return Ok((None, ()))
        inputs = tuple(zip(live.file_output_items, _inputs(live)))
        connected = tuple((item, socket) for item, socket in inputs if socket.enabled and any(link.is_valid and not link.is_muted for link in links_of(socket)))
        if not connected:
            return Ok((None, ()))
        outputs = inputs if live.format.file_format == "OPEN_EXR_MULTILAYER" else connected

        def named(saved: Mapping[str, ItemBinding]) -> tuple[tuple[bpy.types.NodeCompositorFileOutputItem, str], ...]:
            by_id = {row["identifier"]: row["label"] for row in saved.values() if "label" in row}
            return tuple((item, by_id.get(socket.identifier, item.name)) for item, socket in outputs)

        return combined(_read_labels(live, namespace), _bindings(live, namespace).map(named)).outcome

    @override
    def holds(self, live: bpy.types.Node, namespace: str, /) -> Outcome[bool]:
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

        return _file_node(live).bind(lambda output: combined(_read_labels(output, namespace), _bindings(output, namespace)).map(partial(held, output)))

    @override
    def sockets(self, live: bpy.types.Node, namespace: str, /) -> SocketMap:
        match live:
            case bpy.types.CompositorNodeOutputFile() as output:
                native = _socket_items(output)
                return SocketMap(inputs=_bindings(output, namespace).map(lambda held: {key: row["identifier"] for key, row in held.items() if row["identifier"] in native}).default_value({}))
            case _:
                return SocketMap()

    @override
    def apply(self, live: bpy.types.Node, namespace: str, _scope: Option[ExitStack], _rollback: ExitStack, /) -> Outcome[None]:
        return _file_node(live).bind(lambda output: _bindings(output, namespace).bind(partial(self._reconcile, output, namespace)))

    def _reconcile(self, output: bpy.types.CompositorNodeOutputFile, namespace: str, saved: Mapping[str, ItemBinding]) -> Outcome[None]:
        initial = tuple(_socket_items(output))
        positions = {identifier: index for index, identifier in enumerate(initial)}
        tree = output.id_data
        matched = {key: positions[row["identifier"]] for key, row in saved.items() if row["identifier"] in positions}
        if not isinstance(tree, bpy.types.NodeTree):
            return Error(Fault.of(Reason.ABSENT, output, member="id_data"))

        items = output.file_output_items

        def relink() -> Outcome[None]:
            wanted = tuple((source, target, muted) for out, inlet, muted in before for source in out.socket().to_option().to_list() for target in inlet.socket().to_option().to_list())
            candidates = tuple(link for link in top_first(tree) if link.to_node == output)
            return reconcile_links(tree, wanted, candidates, lambda _: False, restore=True).map(lambda _: None)

        try:
            with ExitStack() as rollback:
                before = tuple(
                    (SocketAddress.of(source), SocketAddress.of(target), link.is_muted)
                    for link in top_first(tree)
                    if link.to_node == output and (source := link.from_socket) is not None and (target := link.to_socket) is not None
                )
                rollback.callback(lambda: unwrap(relink()))
                staged = accumulated(_prepared(output, rollback, matched.get(key), item) for key, item in self.items.items())
                return commit(
                    staged
                    .map(lambda identifiers: self._commit(output, namespace, saved, initial, rollback, dict(zip(self.items, identifiers, strict=True))))
                    .bind(lambda _: relink())
                    .map(lambda _: seq.iter(lambda index: items.remove(items[index]))(range(len(items) - 1, len(self.items) - 1, -1))),
                    rollback,
                )
        except (KeyError, ReferenceError, RuntimeError, TypeError, ValueError) as error:
            return Error(Fault.of(BlenderReason.REFUSED, output, error))

    def _commit(self, output: bpy.types.CompositorNodeOutputFile, namespace: str, saved: Mapping[str, ItemBinding], initial: tuple[str, ...], rollback: ExitStack, staged: Mapping[str, str]) -> None:
        items = output.file_output_items
        desired = tuple(staged.values())
        obsolete = tuple(identifier for identifier in initial if identifier not in desired)
        rollback.callback(lambda: ordered_items(_socket_items(output), initial, items.move))
        ordered_items(_socket_items(output), (*desired, *obsolete), items.move)
        current = _socket_items(output)
        before = {identifier: item.name for identifier, item in current.items()}
        requested = {
            native_id: self.items[key].name for key, native_id in staged.items() if (prior := saved.get(key)) is None or prior["request"] != self.items[key].name or prior["name"] != before[native_id]
        }
        rollback.callback(lambda: _renamed(_socket_items(output), before))
        _renamed(current, requested, obsolete)
        bindings = {key: _binding(native_id, self.items[key], current[native_id]) for key, native_id in staged.items()}
        metadata = {self.binding_key: bindings, self.labels_key: None if self.labels is None else msgspec.to_builtins(self.labels)}
        for field, value in metadata.items():
            key = property_identifier(namespace, field)
            rollback.callback(_set_property, output, key, _builtins(output.get(key)))
            _set_property(output, key, value)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _file_node(live: bpy.types.Node, /) -> Outcome[bpy.types.CompositorNodeOutputFile]:
    return option.of_optional(try_downcast(bpy.types.CompositorNodeOutputFile, live)).to_result_with(lambda: Fault.of(Reason.ABSENT, live, member="file_output_items"))


def _bindings(output: bpy.types.CompositorNodeOutputFile, namespace: str, /) -> Outcome[dict[str, ItemBinding]]:
    key = property_identifier(namespace, FileItems.binding_key)
    return converted_value(_builtins(output.get(key, {})), dict[str, ItemBinding], output)


def _read_labels(output: bpy.types.CompositorNodeOutputFile, namespace: str, /) -> Outcome[FileLabels | None]:
    return converted_value(_builtins(output.get(property_identifier(namespace, FileItems.labels_key))), FileLabels | None, output)


def _socket_items(output: bpy.types.CompositorNodeOutputFile, /) -> dict[str, bpy.types.NodeCompositorFileOutputItem]:
    return {socket.identifier: item for item, socket in zip(output.file_output_items, _inputs(output))}


def _inputs(node: bpy.types.Node, /) -> bpy.types.NodeInputs:
    return node.inputs


def _prepared(output: bpy.types.CompositorNodeOutputFile, rollback: ExitStack, position: int | None, wanted: FileItem) -> Outcome[str]:
    items, paths = output.file_output_items, _members(wanted)
    match position:
        case None:
            index = len(items)
            item = items.new(wanted.socket_type, wanted.name)
            identifier = _inputs(output)[index].identifier
            rollback.callback(lambda: items.remove(_socket_items(output)[identifier]))
            result = assigned(item, paths)
        case index:
            item = items[index]
            result = (
                Snapshot.capture(item, inactive=True).map(lambda prior: rollback.callback(lambda: prior.apply(items[index]))).bind(lambda _: assigned(item, paths))
                if differing(item, paths)
                else Ok(None)
            )
    return result.map(lambda _: _inputs(output)[index].identifier)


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
    for item_id, name in requests.items():
        native[item_id].name = name


def _binding(identifier: str, wanted: FileItem, item: bpy.types.NodeCompositorFileOutputItem, /) -> ItemBinding:
    return (
        {"request": wanted.name, "identifier": identifier, "name": item.name} if wanted.label is None else {"request": wanted.name, "identifier": identifier, "name": item.name, "label": wanted.label}
    )


def _members(item: FileItem, /) -> Mapping[RnaPath, Value]:
    return {path: value for path, value in item.members().items() if path not in {("name",), ("label",)}}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FileItem", "FileItems", "FileLabels"]
