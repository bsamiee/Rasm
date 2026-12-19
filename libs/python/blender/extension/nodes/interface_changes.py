"""Native changes to a keyed node tree interface."""

from collections.abc import Mapping
from functools import partial, reduce
from typing import Literal

import bpy
from expression import Error, Ok, Option
from expression.collections import seq
from expression.extra.result import catch

from rasm.records.faults import accumulated, Fault, joined, Outcome

from ..data.lifecycle.identity import Identity, Key
from ..data.rna.descriptors import Value, written
from ..data.rna.paths import rna_definition, RnaPath
from ..data.rna.snapshots import assigned
from ..errors import HostReason
from .addressing import InterfaceItem, InterfaceKeys, OwnedNodes
from .interface import DesiredItem, InterfacePanel
from .sockets import base_socket, interface_of

# --- [OPERATIONS] ---------------------------------------------------------------------------


def withdrawn(identity: Identity, key: Key, keyed: OwnedNodes, /) -> Outcome[None]:
    """Removes an item, its native panel toggle, and its stored key."""
    live = InterfaceKeys.of(keyed.interface.tree, identity)
    interface = interface_of(live.tree)

    def remove(item: bpy.types.NodeTreeInterfaceItem) -> None:
        seq.iter(interface.remove)(live.toggle(item).to_list())
        interface.remove(item)
        live.store({name: identifier for name, identifier in live.stored.items() if name != key})

    return live.item(key, bpy.types.NodeTreeInterfaceItem).map(remove)


def declared(identity: Identity, key: Key, entry: DesiredItem, keyed: OwnedNodes, /) -> Outcome[None]:
    """Creates an interface item with its optional panel toggle, retaining its native identifier."""
    live = InterfaceKeys.of(keyed.interface.tree, identity)
    interface = interface_of(live.tree)
    refused = partial(Fault.of, HostReason.REFUSED, interface)

    def socket(
        name: str, kind: type[bpy.types.NodeSocket], /, *, description: str = "", side: Literal["INPUT", "OUTPUT"] = "INPUT", parent: bpy.types.NodeTreeInterfacePanel | None = None
    ) -> Outcome[bpy.types.NodeTreeInterfaceSocket]:
        try:
            return Ok(interface.new_socket(name, description=description, in_out=side, socket_type=rna_definition(kind).identifier, parent=parent))  # ty: ignore[invalid-argument-type]
        except (TypeError, RuntimeError) as error:
            return Error(refused(error))

    def toggle(panel: bpy.types.NodeTreeInterfacePanel, /, *, value: bool) -> Outcome[None]:
        return socket(panel.name, bpy.types.NodeSocketBool, parent=panel).bind(lambda created: assigned(created, {("is_panel_toggle",): True, ("default_value",): value}))

    def panel(entry: InterfacePanel, /) -> Outcome[InterfaceItem]:
        return (
            catch(interface.new_panel, exception=TypeError)(entry.title, description=entry.description, default_closed=entry.closed)
            .map_error(refused)
            .bind(lambda created: entry.toggle.map(lambda value: toggle(created, value=value)).default_value(Ok(None)).map(lambda _: created))
        )

    match entry:
        case InterfacePanel():
            created = panel(entry)
        case descriptor, side:
            created = socket(descriptor.title, descriptor.base, description=descriptor.description, side=side)

    return created.map(lambda item: live.store({**live.stored, key: item.identifier}))


def positioned(identity: Identity, key: Key, kind: Option[type[bpy.types.NodeSocket]], place: Option[tuple[Option[Key], int]], keyed: OwnedNodes, /) -> Outcome[None]:
    """Applies a native retype before moving the freshly resolved item to its panel."""
    tree = keyed.interface.tree
    interface = interface_of(tree)

    def move(parent: Option[Key], position: int, /) -> Outcome[None]:
        live = InterfaceKeys.of(tree, identity)
        return joined(
            lambda item, panel: catch(interface.move_to_parent, exception=TypeError)(item, panel, position).map_error(partial(Fault.of, HostReason.REFUSED, interface)),
            live.item(key, bpy.types.NodeTreeInterfaceItem),
            parent.map(lambda name: live.item(name, bpy.types.NodeTreeInterfacePanel)).default_value(Ok(None)),
        )

    return (
        kind
        .map(lambda socket: keyed.interface.item(key, bpy.types.NodeTreeInterfaceItem).bind(lambda held: written(held, ("socket_type",), rna_definition(base_socket(socket)).identifier)))
        .default_value(Ok(None))
        .bind(lambda _: place.map(lambda target: move(*target)).default_value(Ok(None)))
    )


def restated(identity: Identity, key: Key, members: Mapping[RnaPath, Value], toggle: Option[bool], keyed: OwnedNodes, /) -> Outcome[None]:
    """Restates native interface members, resolving an item anew between refining writes."""
    refinements: tuple[RnaPath, ...] = (("dimensions",), ("subtype",), ("min_value",), ("max_value",))
    simple = {path: value for path, value in members.items() if path not in refinements}

    def item() -> Outcome[bpy.types.NodeTreeInterfaceItem]:
        return InterfaceKeys.of(keyed.interface.tree, identity).item(key, bpy.types.NodeTreeInterfaceItem)

    def write(held: bpy.types.NodeTreeInterfaceItem) -> Outcome[None]:
        return accumulated((assigned(held, simple), *(written(socket, ("default_value",), value) for value in toggle.to_list() for socket in InterfaceKeys.toggle(held).to_list()))).map(lambda _: None)

    return reduce(
        lambda ready, path: ready.bind(lambda _: item().bind(lambda held: written(held, path, members[path])).map(lambda _: None)), (path for path in refinements if path in members), Ok(None)
    ).bind(lambda _: item().bind(write))


__all__ = ["declared", "positioned", "restated", "withdrawn"]
