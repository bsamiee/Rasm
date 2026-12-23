"""Native entry input addressing, editing, and snapshots by declared socket key."""

from collections.abc import Callable, Iterable, Mapping
from contextlib import ExitStack
from functools import partial
from itertools import groupby

import bpy
from expression import NOTHING, Ok, Option, option, Some
import msgspec
from typing_extensions import TypeForm

from rasm.addons.lifecycle.identity import Identity
from rasm.datablocks.ids.blocks import retained
from rasm.datablocks.ids.marks import Key
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import Native, rna, rna_definition, RnaPath, Struct
from rasm.datablocks.rna.values import converted_value, Value
from rasm.datablocks.snapshots.records import Snapshot
from rasm.nodes.interfaces.declarations import InterfacePanel
from rasm.nodes.interfaces.keys import InterfaceKeys
from rasm.nodes.interfaces.menus import Choice, MenuItem
from rasm.nodes.interfaces.ports import Socket
from rasm.nodes.interfaces.records import item_key
from rasm.nodes.interfaces.runtime import runtime_properties, runtime_socket
from rasm.nodes.trees.writes import written_member
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.trees import Owner, Tree

# --- [TYPES] ----------------------------------------------------------------------------

type Step = Key | int | Socket | InterfacePanel
type CompositorOwner = bpy.types.SceneCompositorEffect | bpy.types.CompositorStrip | bpy.types.SequencerCompositorModifierData


class DerivedInputs(msgspec.Struct, frozen=True, kw_only=True):
    """Hidden sockets written from scene values by key, rewritten when one of `reads` changes."""

    of: Callable[[Identity, bpy.types.Scene, CompositorOwner], Outcome[Mapping[Key, Value]]]
    sockets: tuple[Socket, ...] = ()
    reads: tuple[tuple[type[Struct], bpy.types.Property], ...] = ()


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [ADDRESSES]


def path_key(*path: Step) -> Key:
    """Joins a declaration path into the item key its group input sits at, sockets and panels by their keys."""
    return item_key(*(part.key if isinstance(part, Socket | InterfacePanel) else part for part in path))


def under(prefix: Key, key: Key) -> bool:
    """Whether an item key sits under a prefix, every key under the empty prefix."""
    return not prefix or key == prefix or key.startswith(f"{prefix}_")


def grouped(entry: CompositorOwner) -> Outcome[bpy.types.NodeTree]:
    """Returns the entry's group, absent before one is set."""
    return option.of_optional(entry.node_group).to_result_with(partial(Fault.of, Reason.ABSENT, entry, member="node_group"))


def input_sockets(keys: InterfaceKeys) -> dict[Key, bpy.types.NodeTreeInterfaceSocket]:
    """Returns live input sockets by declared key, including panel toggles."""
    return {key: socket for key, identifier in keys.sockets.items() if isinstance(socket := keys.live.get(identifier), bpy.types.NodeTreeInterfaceSocket) and socket.in_out == "INPUT"}


def inputs_of(entry: CompositorOwner) -> Outcome[Struct]:
    """Resolves the entry's generated `properties.inputs`, absent without a group."""
    return runtime_properties(entry, "inputs")


def interface_input(entry: CompositorOwner, identifier: str) -> Outcome[Struct]:
    """Resolves live entry input by interface socket identifier."""
    return runtime_socket(entry, identifier)


def entry_input(identity: Identity, entry: CompositorOwner, *path: Step) -> Outcome[Struct]:
    """Resolves the live entry input a declaration path ends at after interface rebuilds."""
    return InterfaceKeys.of_owner(entry, identity.manifest.id).bind(lambda keys: keys.bound(entry, path_key(*path)))


# --- [READS]


def entry_value(identity: Identity, entry: CompositorOwner, *path: Step) -> Outcome[Value]:
    """Reads the entry input value a declaration path ends at."""
    return entry_input(identity, entry, *path).bind(read_value)


def read_value(owner: Struct, /) -> Outcome[Value]:
    """Read the native value of one compositor input."""
    return Descriptor.resolve(owner, ("value",), bpy.types.Property).map(lambda descriptor: descriptor.read(owner))


def entry_values[T](identity: Identity, entry: CompositorOwner, keys: Iterable[Key], read: Callable[[Key, Value], Outcome[T]]) -> Outcome[Mapping[Key, T]]:
    """Reads and decodes requested keys in one interface pass, accumulating each key's faults in request order."""
    requested = tuple(keys)
    return (
        Ok(dict[Key, T]())
        if not requested
        else InterfaceKeys.of_owner(entry, identity.manifest.id).bind(
            lambda keys: accumulated(keys.bound(entry, key).bind(read_value).bind(lambda value: read(key, value)).map(lambda value: (key, value)) for key in requested).map(dict[Key, T])
        )
    )


def value[T](values: Mapping[Key, Value], form: TypeForm[T], /, *path: Step) -> Outcome[T]:
    """Reads the input value a declaration path ends at from values by item key, converted to form."""
    key = path_key(*path)
    return option.of_optional(values.get(key)).to_result_with(partial(Fault.of, Reason.ABSENT, "input values", member=key)).bind(lambda held: converted_value(held, form, key))


def toggled[T](values: Mapping[Key, Value], read: Callable[[], Outcome[T]], /, *path: Step) -> Outcome[Option[T]]:
    """Reads what the panel toggle a declaration path ends at gates: the read's value under an enabled toggle, `Nothing` under a disabled one."""
    return value(values, bool, *path).bind(lambda enabled: read().map(Some) if enabled else Ok(NOTHING))


def chosen[C: Choice](values: Mapping[Key, Value], choices: Iterable[C], /, *path: Step) -> Outcome[C]:
    """Reads the menu value a declaration path ends at as the enum member or case class whose item names it."""
    held = tuple(choices)
    return value(values, str, *path).bind(
        lambda name: MenuItem.member(held, name).to_result_with(partial(Fault.of, Reason.OUTSIDE, path_key(*path), name, member=", ".join(MenuItem.of(choice).name for choice in held)))
    )


# --- [SNAPSHOTS]


def valued(snapshot_value: Snapshot) -> Mapping[Key, Value]:
    """Returns the input values of a capture by item key."""
    return {rna(key): held for key, owner in snapshot_value.tree.rows if key for name, held in owner.rows if name == ("value",)}


def snapshot(values: Mapping[Key, Value], /) -> Snapshot:
    """Returns the capture holding input values by item key, the inverse of `valued`."""
    return regrouped(
        Snapshot(struct="SceneCompositorEffectInterfaceInputs", tree=Tree(roots=(), rows=())), {(key,): Owner[Value, RnaPath, RnaPath](rows=((("value",), held),)) for key, held in values.items()}
    )


def projected(values: Snapshot, routes: Iterable[tuple[Key, Key]], /) -> Snapshot:
    """Copy the selected inputs and their nested members to the requested target keys."""
    targets = {key: tuple(target for _, target in related) for key, related in groupby(sorted(routes), lambda route: route[0])}
    return regrouped(
        values,
        {
            (target, *path[1:]): msgspec.structs.replace(owner, children=tuple((target, *child[1:]) for child in owner.children))
            for path, owner in values.tree.rows
            if path and isinstance(path[0], str)
            for target in targets.get(path[0], ())
        },
    )


def rebased(values: Snapshot, *routes: tuple[Key, Key]) -> Snapshot:
    """Projects selected input branches at their new prefixes, including multiple copies of one source branch."""
    return projected(
        values,
        (
            (key, item_key(target, key.removeprefix(source).removeprefix("_")))
            for key in dict.fromkeys(rna(path[:1]) for path, _ in values.tree.rows if path)
            for source, target in routes
            if under(source, key)
        ),
    )


def regrouped(snapshot_value: Snapshot, owners: Mapping[RnaPath, Owner[Value, RnaPath, RnaPath]]) -> Snapshot:
    """Returns snapshot holding owners in order as the children of its root owner."""
    nested = frozenset(child for owner in owners.values() for child in owner.children)
    return msgspec.structs.replace(snapshot_value, tree=Tree(roots=((),), rows=(((), Owner[Value, RnaPath, RnaPath](children=tuple(key for key in owners if key not in nested))), *owners.items())))


def captured(identity: Identity, entry: CompositorOwner, prefix: Key = "") -> Outcome[Snapshot]:
    """Captures the entry's input values at the item keys under a prefix, every key while empty."""
    return InterfaceKeys.of_owner(entry, identity.manifest.id).bind(
        lambda keys: (
            inputs_of(entry)
            .bind(lambda owner: Snapshot.capture(owner, inactive=True))
            .map(lambda values: projected(values, ((socket.identifier, key) for key, socket in input_sockets(keys).items() if under(prefix, key))))
        )
    )


def restored(identity: Identity, entry: CompositorOwner, values: Snapshot) -> Outcome[bool]:
    """Writes captured input values at the entry's item keys they name, answering whether any changed."""

    def placed(inputs: Native, keys: InterfaceKeys) -> Outcome[bool]:
        native = projected(values, ((key, socket.identifier) for key, socket in input_sockets(keys).items()))
        applied = msgspec.structs.replace(native, struct=rna_definition(inputs).identifier).apply(inputs)
        return applied.outcome.map(lambda _: bool(applied.written))

    return InterfaceKeys.of_owner(entry, identity.manifest.id).bind(lambda keys: inputs_of(entry).bind(lambda inputs: placed(inputs, keys)))


# --- [WRITES]


def entered(identity: Identity, entry: CompositorOwner, values: Mapping[Key, Value]) -> Outcome[bool]:
    """Writes entry input values by interface key over one addressing pass, answering whether any changed."""
    return InterfaceKeys.of_owner(entry, identity.manifest.id).bind(lambda keys: assigned(entry, keys, values))


def defaulted(identity: Identity, entry: CompositorOwner, prefix: Key = "", *, values: Mapping[Key, Value] | None = None, keep: frozenset[Key] = frozenset()) -> Outcome[bool]:
    """Writes supplied values and native defaults to input keys under a prefix, keeping excluded keys."""
    return InterfaceKeys.of_owner(entry, identity.manifest.id).bind(
        lambda keys: assigned(
            entry,
            keys,
            {
                key: values[key] if values is not None and key in values else descriptor.read(socket)
                for key, socket in input_sockets(keys).items()
                if key not in keep and under(prefix, key)
                for descriptor in Descriptor.resolve(socket, ("default_value",), bpy.types.Property).to_option().to_list()
            },
        )
    )


def assigned(entry: CompositorOwner, keys: InterfaceKeys, values: Mapping[Key, Value], /) -> Outcome[bool]:
    with ExitStack() as rollback:
        return retained(accumulated(written_member(rollback, partial(keys.bound, entry, key), ("value",), value) for key, value in values.items()).map(any), rollback)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "CompositorOwner",
    "DerivedInputs",
    "Step",
    "captured",
    "chosen",
    "entered",
    "entry_input",
    "entry_value",
    "entry_values",
    "grouped",
    "input_sockets",
    "inputs_of",
    "interface_input",
    "path_key",
    "projected",
    "read_value",
    "restored",
    "snapshot",
    "toggled",
    "value",
    "valued",
]
