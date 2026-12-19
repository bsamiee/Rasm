"""File Output node items and persistent links between semantic keys and native sockets."""

from collections.abc import Mapping
from contextlib import ExitStack
from functools import partial
from itertools import count
from typing import ClassVar, NotRequired, override, TYPE_CHECKING, TypedDict

import bpy
from expression import Error, NOTHING, Ok, Option, option, try_downcast
from expression.collections import seq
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
        outputs = tuple((socket.identifier, item) for item, socket in zip(live.file_output_items, _inputs(live)) if layered or any(link.is_valid and not link.is_muted for link in links_of(socket)))

        def named(saved: Mapping[str, ItemBinding]) -> tuple[tuple[bpy.types.NodeCompositorFileOutputItem, str], ...]:
            by_id = {row["identifier"]: row["label"] for row in saved.values() if "label" in row}
            return tuple((item, by_id.get(identifier, item.name)) for identifier, item in outputs)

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
        return _file_node(live).bind(lambda output: _bindings(output, identity).bind(partial(self._reconcile, output, identity)))

    def _reconcile(self, output: bpy.types.CompositorNodeOutputFile, identity: Identity, saved: Mapping[str, ItemBinding]) -> Outcome[None]:
        initial = tuple(_socket_items(output))
        positions = {identifier: index for index, identifier in enumerate(initial)}
        tree = output.id_data
        incoming = tuple(
            (target.identifier, source, link.is_muted)
            for link in (tree.links if isinstance(tree, bpy.types.NodeTree) else ())
            if link.to_node == output and (source := link.from_socket) is not None and (target := link.to_socket) is not None
        )
        matched = {key: positions[row["identifier"]] for key, row in saved.items() if row["identifier"] in positions}

        try:
            with ExitStack() as rollback:
                rollback.callback(_relinked, output, incoming)
                staged = accumulated(_prepared(output, rollback, matched.get(key), item) for key, item in self.items.items())
                bindings = staged.map(lambda identifiers: dict(zip(self.items, identifiers, strict=True)))
                return retained(bindings.map(partial(self._commit, output, identity, saved, incoming, initial, rollback)), rollback)
        except (KeyError, ReferenceError, RuntimeError, TypeError, ValueError) as error:
            return Error(Fault.of(HostReason.REFUSED, output, error))

    def _commit(
        self,
        output: bpy.types.CompositorNodeOutputFile,
        identity: Identity,
        saved: Mapping[str, ItemBinding],
        incoming: tuple[tuple[str, bpy.types.NodeSocket, bool], ...],
        initial: tuple[str, ...],
        rollback: ExitStack,
        staged: Mapping[str, str],
    ) -> None:
        items = output.file_output_items
        desired = tuple(staged.values())
        obsolete = tuple(identifier for identifier in initial if identifier not in desired)
        rollback.callback(lambda: ordered_items(_socket_items(output), initial, items.move))
        ordered_items(_socket_items(output), (*desired, *obsolete), items.move)
        current = _socket_items(output)
        before = {identifier: item.name for identifier, item in current.items()}
        requested = {
            identifier: self.items[key].name
            for key, identifier in staged.items()
            if (prior := saved.get(key)) is None or prior["request"] != self.items[key].name or prior["name"] != before[identifier]
        }
        rollback.callback(lambda: _renamed(_socket_items(output), before))
        _renamed(current, requested, obsolete)
        bindings = {key: _binding(identifier, self.items[key], current[identifier]) for key, identifier in staged.items()}
        metadata = {self.binding_key: bindings, self.labels_key: None if self.labels is None else msgspec.to_builtins(self.labels)}
        for field, value in metadata.items():
            key = identity.identifier(field)
            rollback.callback(_set_property, output, key, _builtins(output.get(key)))
            _set_property(output, key, value)
        _relinked(output, incoming)
        seq.iter(lambda position: items.remove(items[position]))(range(len(items) - 1, len(desired) - 1, -1))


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
    return node.inputs


def _prepared(output: bpy.types.CompositorNodeOutputFile, rollback: ExitStack, position: int | None, wanted: FileItem) -> Outcome[str]:
    items, paths = output.file_output_items, _members(wanted)
    match position:
        case None:
            index = len(items)
            item = items.new(wanted.socket_type, wanted.name)
            rollback.callback(lambda: items.remove(items[index]))
            result = assigned(item, paths)
        case index:
            item = items[index]
            result = (
                Snapshot.capture(item, inactive=True).map(lambda prior: rollback.callback(lambda: prior.apply(items[index]))).bind(lambda _: assigned(item, paths))
                if differing(item, paths)
                else Ok(None)
            )
    return result.map(lambda _: _inputs(output)[index].identifier)


def _relinked(output: bpy.types.CompositorNodeOutputFile, incoming: tuple[tuple[str, bpy.types.NodeSocket, bool], ...]) -> None:
    tree = output.id_data
    if not isinstance(tree, bpy.types.NodeTree):
        return
    sockets = {socket.identifier: socket for socket in _inputs(output)}
    restored = (
        (link, muted)
        for identifier, source, muted in incoming
        if (socket := sockets.get(identifier)) is not None and all(found.from_socket != source for found in links_of(socket))
        if (link := tree.links.new(source, socket, verify_limits=False)) is not None
    )
    seq.iter(lambda row: setattr(row[0], "is_muted", row[1]))(restored)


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
    return {path: value for path, value in item.members().items() if path not in {("name",), ("label",)}}
