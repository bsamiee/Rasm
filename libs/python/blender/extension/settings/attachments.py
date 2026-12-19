"""Registration and access for Blender form pointer properties."""

from collections.abc import Callable, Generator, Mapping
from contextlib import AbstractContextManager, contextmanager, ExitStack
from dataclasses import dataclass
import datetime
from functools import partial
import inspect
from itertools import pairwise
from types import MappingProxyType
from typing import ClassVar, Final, Generic, Never, TYPE_CHECKING, TypeVar

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
import msgspec

from rasm.records.faults import accumulated, Fault, joined, Outcome, paired, Reason
from rasm.records.fields import Dated, History, Retention

from ..data.ids.references import embedded_tree
from ..data.lifecycle.acquisitions import Tier
from ..data.lifecycle.identity import Identity, Key
from ..data.lifecycle.registration import Acquisitions, Startup
from ..data.rna.descriptors import Descriptor, stored
from ..data.rna.paths import RnaPath, Struct
from ..data.rna.properties import annotated, Callbacks, Changed, declaring, pointed
from ..data.rna.snapshots import collection_rows, Snapshot
from ..errors import HostReason
from .storage import Host, Stored

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [MODELS] ---------------------------------------------------------------------------


G_co = TypeVar("G_co", bound=bpy.types.PropertyGroup, covariant=True, default=bpy.types.PropertyGroup)


class Attached[G: bpy.types.PropertyGroup = bpy.types.PropertyGroup]:
    """Registered pointer property over its target class and the form group it holds, with locks and snapshot history."""

    # --- [STATE]

    __slots__ = ("form", "name", "owner")

    lock_store: ClassVar[Stored[frozenset[str]]] = Stored(name=".locks", decoder=msgspec.msgpack.Decoder(frozenset[str]))
    history_store: ClassVar[Stored[History[Snapshot]]] = Stored(name=".history", decoder=msgspec.msgpack.Decoder(History[Snapshot]))

    def __init__(self, *, name: str, owner: type[Host], form: type[G]) -> None:
        """Keeps the registered member and classes together for the lifetime of the binding."""
        self.name: Final = name
        self.owner: Final = owner
        self.form: Final = form

    # --- [VALUES]

    def struct(self, host: Host) -> G:
        """Returns attached form group of host, raising `TypeError` for any other class."""
        match host:
            case self.owner() if isinstance(group := getattr(host, self.name, None), self.form):
                return group
            case _:
                raise TypeError(host, self.owner, self.name)

    # --- [LOCKS]

    def locks(self, host: Host) -> Outcome[frozenset[str]]:
        """Returns stored locks on current form members."""
        return self._locks(self.struct(host), annotated(self.form))

    def _locks(self, group: bpy.types.PropertyGroup, declared: Mapping[str, object], /) -> Outcome[frozenset[str]]:
        return self.lock_store.read(group).map(lambda found: found.default_value(frozenset()).intersection(declared))

    def toggled(self, host: Host, key: str) -> Outcome[None]:
        """Toggles lock of one member in group storage."""
        group, declared = self.struct(host), annotated(self.form)
        return self._locks(group, declared).bind(lambda held: self.lock_store.write(group, held ^ {key})) if key in declared else Error(Fault.of(Reason.ABSENT, self.form, member=key))

    # --- [PRESETS]

    def preset(self, host: Host) -> Outcome[Snapshot]:
        """Captures the held group as a preset, omitting preset-skipped members."""
        group = self.struct(host)
        return Snapshot.capture(group).bind(lambda current: current.projected(group, current, skipped_paths(group)).map(lambda pair: pair[0]))

    def excluded(self, host: Host) -> Outcome[frozenset[RnaPath]]:
        """Returns paths an incoming preset leaves untouched, including locks and RNA preset exclusions."""
        return self._excluded(self.struct(host))

    def _excluded(self, group: bpy.types.PropertyGroup, /) -> Outcome[frozenset[RnaPath]]:
        return self._locks(group, annotated(self.form)).map(lambda held: skipped_paths(group).union((key,) for key in held))

    def applied(self, host: Host, preset: Snapshot) -> Outcome[bool]:
        """Applies the changed, unlocked preset values and returns whether it wrote."""
        group = self.struct(host)

        def apply(current: Snapshot, excluded: frozenset[RnaPath]) -> Outcome[bool]:
            return preset.projected(group, current, excluded).bind(lambda pair: pair[0].apply(group).outcome.map(lambda _: True) if pair[1] != current else Ok(False))

        return joined(apply, Snapshot.capture(group), self._excluded(group).map(lambda excluded: excluded | skipped_paths(group, preset)))

    # --- [HISTORY]

    def history(self, host: Host) -> Outcome[History[Snapshot]]:
        """Returns the group's stored history, empty when none is stored."""
        return self._history(self.struct(host))

    def _history(self, group: bpy.types.PropertyGroup, /) -> Outcome[History[Snapshot]]:
        return self.history_store.read(group).map(lambda found: found.default_with(History[Snapshot]))

    def recorded[V](self, host: Host, write: Callable[[], Outcome[Option[V]]], moment: datetime.datetime, retention: Retention) -> Outcome[Option[V]]:
        """Runs edit, adding the group's prior snapshot when the edit reports a change."""
        group = self.struct(host)

        def recorded_entry(record: Snapshot, history: History[Snapshot]) -> Outcome[Option[V]]:
            def kept(change: Option[V]) -> Outcome[Option[V]]:
                return self.history_store.write(group, history.add(Dated(moment=moment, value=record), retention)).map(lambda _: change) if change.is_some() else Ok(change)

            return write().bind(kept)

        return joined(recorded_entry, Snapshot.capture(group), self._history(group))

    def stepped(self, host: Host, offset: int, moment: datetime.datetime, retention: Retention) -> Outcome[Option[None]]:
        """Undoes for positive offset, redoes for negative, preserving both branches on refusal."""
        group = self.struct(host)

        def navigated(record: Snapshot, history: History[Snapshot]) -> Outcome[Option[None]]:
            def moved(target: Snapshot, arrived: History[Snapshot], kept: History[Snapshot]) -> Outcome[Option[None]]:
                answer = target.apply(group).outcome
                return paired(answer, self.history_store.write(group, answer.map(lambda _: arrived).default_value(kept))).map(lambda _: Some(None))

            return history.step(offset, Dated(moment=moment, value=record), retention).map(lambda found: moved(*found)).default_value(Ok(NOTHING))

        return joined(navigated, Snapshot.capture(group), self._history(group))

    def forgotten(self, host: Host, offset: int) -> Outcome[Option[Snapshot]]:
        """Removes the snapshot at signed one-based offset, leaving the live group unchanged."""
        group = self.struct(host)
        return self._history(group).bind(
            lambda history: history.at(offset).map(lambda entry: self.history_store.write(group, history.remove(entry.value)).map(lambda _: Some(entry.value))).default_value(Ok(NOTHING))
        )

    # --- [HOSTS]

    def host(self, group: bpy.types.PropertyGroup) -> Option[Host]:
        """Returns host of attached root group, `Nothing` for a group no owner holds."""
        ancestors = (*group.rna_ancestors(), group)
        return option.of_optional(
            next((parent for child, parent in pairwise(reversed(ancestors)) if isinstance(parent, self.owner) and isinstance(child, self.form) and getattr(parent, self.name, None) == child), None)
        )

    def hosts(self) -> tuple[Host, ...]:
        """Returns file hosts of owner class, embedded IDs, nodes, and view layers included."""
        match self.owner:
            case owner if issubclass(owner, bpy.types.ViewLayer):
                return tuple(layer for scene in bpy.data.scenes for layer in scene.view_layers if isinstance(layer, owner))
            case owner if issubclass(owner, bpy.types.Node):
                return tuple(node for tree in node_trees() for node in tree.nodes if isinstance(node, owner))
            case owner if issubclass(owner, bpy.types.NodeTree):
                return tuple(tree for tree in node_trees() if isinstance(tree, owner))
            case owner if issubclass(bpy.types.NodeTree, owner):
                return tuple(dict.fromkeys((*filter(lambda block: isinstance(block, owner), bpy.data.all_ids), *node_trees())))
            case owner:
                return tuple(block for block in bpy.data.all_ids if isinstance(block, owner))

    # --- [PERSISTENCE]

    def stored(self, host: Host) -> bool:
        """Returns whether a write left values in host's attachment."""
        return stored(host, self.name)

    def seeded(self, seed: Snapshot) -> Outcome[None]:
        """Writes seed snapshot to hosts without stored attachment."""
        return accumulated(seed.apply(self.struct(host)).outcome for host in self.hosts() if not self.stored(host)).map(lambda _: None)

    def purged(self) -> int:
        """Unsets stored attachment on every host, returning host count."""
        hosts = tuple(host for host in self.hosts() if self.stored(host))
        seq.iter(lambda host: host.property_unset(self.name))(hosts)
        return len(hosts)


@dataclass(frozen=True, slots=True, kw_only=True, init=False)
class Attachment(Generic[G_co]):  # ruff: ignore[non-pep695-generic-class]
    """Pointer property to a form group on its owner class, with startup seed, change callback, and property callbacks."""

    # --- [STATE]

    key: Key
    form: type[G_co]
    owner: type[Host]
    seed: Option[Callable[[Identity], Outcome[Snapshot]]] = NOTHING
    changed: Option[Callable[[Identity], AbstractContextManager[Changed]]] = NOTHING
    _callbacks: Option[Callable[[Identity], AbstractContextManager[Mapping[str, Callbacks[Never]]]]] = NOTHING

    def __init__(
        self,
        *,
        key: Key,
        form: type[G_co],
        owner: type[Host],
        seed: Option[Callable[[Identity], Outcome[Snapshot]]] = NOTHING,
        changed: Option[Callable[[Identity], AbstractContextManager[Changed]]] = NOTHING,
        callbacks: Option[Callable[[Identity], AbstractContextManager[Mapping[str, Callbacks[G_co]]]]] = NOTHING,
    ) -> None:
        """Binds callback owners to form and retains each supplied acquisition scope."""
        object.__setattr__(self, "key", key)
        object.__setattr__(self, "form", form)
        object.__setattr__(self, "owner", owner)
        object.__setattr__(self, "seed", seed)
        object.__setattr__(self, "changed", changed)
        object.__setattr__(self, "_callbacks", callbacks)

    # --- [BINDING]

    def bound(self, identity: Identity) -> Outcome[Attached[G_co]]:
        """Binds to registered pointer target."""
        name = identity.identifier(self.key)

        def registered(target: bpy.types.Struct) -> Outcome[Attached[G_co]]:
            form: object = bpy.types.PropertyGroup.bl_rna_get_subclass_py(target.identifier)
            match form:
                case type() if issubclass(form, self.form):
                    return Ok(Attached(name=name, owner=self.owner, form=form))
                case _:
                    return Error(Fault.of(Reason.ABSENT, self.form, member=target.identifier))

        def attached(member: Descriptor[bpy.types.PointerProperty]) -> Outcome[Attached[G_co]]:
            return option.of_optional(member.prop.fixed_type).to_result_with(lambda: Fault.of(Reason.ABSENT, member.prop, member="fixed type")).bind(registered)

        return Descriptor.resolve(self.owner, (name,), bpy.types.PointerProperty).bind(attached)

    def read(self, identity: Identity, host: Host) -> Outcome[G_co]:
        """Returns host form group through the registered binding."""

        def read(attached: Attached[G_co]) -> Outcome[G_co]:
            try:
                return Ok(attached.struct(host))
            except (TypeError, ReferenceError) as error:
                return Error(Fault.of(HostReason.REFUSED, host, error, member=attached.name))

        return self.bound(identity).bind(read)

    # --- [REGISTRATION]

    @contextmanager
    def acquisitions(self, identity: Identity) -> Generator[Acquisitions]:
        """Yields cleanly derived scoped group subclasses, pointer, and seed without mutating `self.form`."""
        with ExitStack() as stack:
            callbacks = self._callbacks.map(lambda build: stack.enter_context(build(identity))).default_value(MappingProxyType({}))
            change = self.changed.map(lambda build: stack.enter_context(build(identity)))
            groups, derived_form = declaring(identity, self.form, callbacks, change, scope=f"{self.owner.__name__}_{self.key}")
            overridable: set[rna_enums.PropertyOverrideFlagItems] = {"LIBRARY_OVERRIDABLE"}
            pointing = partial(bpy.props.PointerProperty, type=derived_form, override=overridable)
            pointer = option.of_optional(inspect.getdoc(self.form)).map(lambda doc: pointing(description=doc)).default_with(pointing)
            name = identity.identifier(self.key)
            yield (
                *groups,
                (Tier.ATTACHMENTS, pointed(self.owner, name, pointer)),
                *(Startup(body=lambda: seed(identity).bind(Attached(name=name, owner=self.owner, form=derived_form).seeded)) for seed in self.seed.to_list()),
            )


def node_trees() -> tuple[bpy.types.NodeTree, ...]:
    blocks = tuple(bpy.data.all_ids)
    return tuple(dict.fromkeys((*bpy.data.node_groups, *(tree for block in blocks for tree in embedded_tree(block).to_list()))))


def skipped_paths(struct: Struct, incoming: Snapshot | None = None) -> frozenset[RnaPath]:
    """Returns preset exclusions in live groups and collection rows declared by a preset."""
    if incoming is not None:
        prefixes: frozenset[RnaPath] = frozenset(
            full[:index]
            for owner, captured in incoming.tree.rows
            for full in (owner, *((*owner, *member) for member, _ in captured.rows))
            for index in range(1, len(full) + 1)
            if isinstance(full[index - 1], str)
        )
        return frozenset(path for path in prefixes for member in Descriptor.resolve(type(struct), path, bpy.types.Property).to_option().to_list() if member.prop.is_skip_preset)

    def paths(owner: Struct, path: RnaPath) -> Generator[RnaPath]:
        members = tuple((descriptor.prop, (*path, descriptor.prop.identifier)) for descriptor in Descriptor.saved(owner))
        yield from (slot for prop, slot in members if prop.is_skip_preset)
        yield from (
            nested
            for prop, slot in members
            if not prop.is_skip_preset
            if isinstance(prop, bpy.types.PointerProperty)
            for group in (getattr(owner, prop.identifier),)
            if isinstance(group, bpy.types.PropertyGroup)
            for nested in paths(group, slot)
        )
        yield from (
            nested
            for prop, slot in members
            if isinstance(prop, bpy.types.CollectionProperty) and not prop.is_skip_preset
            for step, group in collection_rows(owner, prop)
            if isinstance(group, bpy.types.PropertyGroup)
            for nested in paths(group, (*slot, step))
        )

    return frozenset(paths(struct, ()))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Attached", "Attachment"]
