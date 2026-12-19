"""File Output node items and persistent links between semantic keys and native sockets."""

from collections.abc import Mapping
from contextlib import ExitStack
from functools import partial
from itertools import count
from typing import ClassVar, NotRequired, override, TYPE_CHECKING, TypedDict

import bpy
from expression import Error, Ok, option, try_downcast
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
from ...nodes.graph import member_paths
from ...nodes.items import ordered_items
from ...nodes.trees import links_of
from ..color.spaces import Settings
from .formats import OutputFormat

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
        outputs = {socket.identifier: item for item, socket in zip(live.file_output_items, inputs(live)) if layered or any(link.is_valid and not link.is_muted for link in links_of(socket))}

        def named(saved: Mapping[str, ItemBinding]) -> tuple[tuple[bpy.types.NodeCompositorFileOutputItem, str], ...]:
            by_id = {row["identifier"]: row for row in saved.values()}
            return tuple((item, by_id[identifier].get("label", item.name)) for identifier, item in outputs.items() if identifier in by_id)

        return paired(read_labels(live, identity), bindings(live, identity).map(named))

    def retained(self, saved: Mapping[str, ItemBinding], native: Mapping[str, bpy.types.NodeCompositorFileOutputItem], /) -> tuple[str | None, ...]:
        """Keeps the socket owned by each semantic alias across renames and reorders."""
        keys = {row["identifier"]: key for key, row in saved.items()}
        live = {keys[identifier]: identifier for identifier in native if identifier in keys}
        return tuple(live.get(key) for key in self.items)

    @override
    def holds(self, live: bpy.types.Node, identity: Identity, /) -> Outcome[bool]:
        def held(output: bpy.types.CompositorNodeOutputFile, labels: FileLabels | None, saved: Mapping[str, ItemBinding]) -> bool:
            native = socket_items(output)
            return (
                labels == self.labels
                and len(native) == len(self.items)
                and all(
                    saved.get(key) == binding(identifier, wanted, item) and not differing(item, members(wanted))
                    for (identifier, item), (key, wanted) in zip(native.items(), self.items.items(), strict=True)
                )
            )

        return file_node(live).bind(lambda output: combined(partial(held, output), read_labels(output, identity), bindings(output, identity)))

    @override
    def sockets(self, live: bpy.types.Node, identity: Identity, /) -> Mapping[str, str]:
        match live:
            case bpy.types.CompositorNodeOutputFile() as output:
                native = socket_items(output)
                return bindings(output, identity).map(lambda held: {key: row["identifier"] for key, row in held.items() if row["identifier"] in native}).default_value({})
            case _:
                return {}

    @override
    def positions(self, live: bpy.types.Node, identity: Identity, /) -> Mapping[bool, Mapping[int, str]]:
        match live:
            case bpy.types.CompositorNodeOutputFile() as output:
                native = socket_items(output)
                saved = bindings(output, identity).default_value({})
                ordered = (*self.retained(saved, native), *(socket.identifier for socket in inputs(output) if socket.enabled and socket.identifier not in native))
                return {
                    False: {index: identifier for index, identifier in enumerate(ordered) if identifier is not None},
                    True: {index: socket.identifier for index, socket in enumerate(socket for socket in output.outputs if socket.enabled)},
                }
            case _:
                return {False: {}, True: {}}

    @override
    def write(self, live: bpy.types.Node, identity: Identity, /) -> Outcome[None]:
        def written(output: bpy.types.CompositorNodeOutputFile, saved: Mapping[str, ItemBinding]) -> Outcome[None]:
            native = socket_items(output)
            keep = self.retained(saved, native)
            existing = frozenset(identifier for identifier in keep if identifier is not None)
            positions = {identifier: position for position, identifier in enumerate(native)}
            items = output.file_output_items

            def stored(rows: tuple[tuple[str, FileItem, str], ...]) -> Outcome[None]:
                desired = tuple(identifier for _, _, identifier in rows)
                seq.iter(lambda index: items.remove(items[index]))(index for index, identifier in reversed(tuple(enumerate(native))) if identifier not in existing)
                ordered_items(socket_items(output), desired, items.move)
                current = socket_items(output)
                requested = tuple(
                    (identifier, wanted.name) for key, wanted, identifier in rows if (prior := saved.get(key)) is None or prior["request"] != wanted.name or prior["name"] != current[identifier].name
                )
                taken = {*(item.name for item in current.values()), *(wanted.name for _, wanted, _ in rows)}

                def renamed(row: tuple[str, str]) -> None:
                    identifier, name = row
                    current[identifier].name = name

                seq.iter(renamed)((identifier, next(f"{index}_{number}" for number in count() if f"{index}_{number}" not in taken)) for index, (identifier, _) in enumerate(requested))
                seq.iter(renamed)(requested)
                output[identity.identifier(self.binding_key)] = {key: binding(identifier, wanted, current[identifier]) for key, wanted, identifier in rows}
                key = identity.identifier(self.labels_key)
                if self.labels is not None:
                    output[key] = msgspec.to_builtins(self.labels)
                elif output.get(key) is not None:
                    del output[key]
                return Ok(None)

            try:
                with ExitStack() as rollback:

                    def prepared(key: str, wanted: FileItem, identifier: str | None) -> Outcome[tuple[str, FileItem, str]]:
                        requested = members(wanted)
                        if identifier is None:
                            position = len(items)
                            item = items.new(wanted.socket_type, wanted.name)
                            rollback.callback(lambda: items.remove(items[position]))
                            socket = inputs(output)[position].identifier
                            return assigned(item, requested).map(lambda _: (key, wanted, socket))

                        position = positions[identifier]
                        item = items[position]
                        if not differing(item, requested):
                            return Ok((key, wanted, identifier))

                        def staged(prior: Snapshot) -> Outcome[tuple[str, FileItem, str]]:
                            rollback.callback(lambda: prior.apply(items[position]))
                            return assigned(item, requested).map(lambda _: (key, wanted, identifier))

                        return Snapshot.capture(item, inactive=True).bind(staged)

                    return retained(accumulated(prepared(key, wanted, identifier) for (key, wanted), identifier in zip(self.items.items(), keep, strict=True)), rollback).bind(stored)
            except (KeyError, RuntimeError, TypeError, ValueError) as error:
                return Error(Fault.of(HostReason.REFUSED, output, error))

        return file_node(live).bind(lambda output: bindings(output, identity).bind(lambda saved: written(output, saved)))


# --- [NATIVE ITEMS] ----------------------------------------------------------------------


def file_node(live: bpy.types.Node, /) -> Outcome[bpy.types.CompositorNodeOutputFile]:
    return option.of_optional(try_downcast(bpy.types.CompositorNodeOutputFile, live)).to_result_with(lambda: Fault.of(Reason.ABSENT, live, member="file_output_items"))


def bindings(output: bpy.types.CompositorNodeOutputFile, identity: Identity, /) -> Outcome[dict[str, ItemBinding]]:
    key = identity.identifier(FileItems.binding_key)
    stored = output.get(key, {})
    return converted_value(stored.to_dict() if isinstance(stored, IDPropertyGroup) else stored, dict[str, ItemBinding], output)


def read_labels(output: bpy.types.CompositorNodeOutputFile, identity: Identity, /) -> Outcome[FileLabels | None]:
    stored = output.get(identity.identifier(FileItems.labels_key))
    return converted_value(stored.to_dict() if isinstance(stored, IDPropertyGroup) else stored, FileLabels | None, output)


def socket_items(output: bpy.types.CompositorNodeOutputFile, /) -> dict[str, bpy.types.NodeCompositorFileOutputItem]:
    return {socket.identifier: item for item, socket in zip(output.file_output_items, inputs(output))}


def inputs(node: bpy.types.Node, /) -> bpy.types.NodeInputs:
    return node.inputs


def binding(identifier: str, wanted: FileItem, item: bpy.types.NodeCompositorFileOutputItem, /) -> ItemBinding:
    return (
        {"request": wanted.name, "identifier": identifier, "name": item.name} if wanted.label is None else {"request": wanted.name, "identifier": identifier, "name": item.name, "label": wanted.label}
    )


def members(item: FileItem, /) -> Mapping[RnaPath, Value]:
    return member_paths({path: value for path, value in item.members().items() if path not in {("name",), ("label",)}})


# --- [EXPORTS] ---------------------------------------------------------------------------

__all__ = ["FileItem", "FileItems", "FileLabels"]
