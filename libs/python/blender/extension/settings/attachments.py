"""Registration and access for Blender form pointer properties."""

from collections.abc import Callable, Generator, Mapping
from contextlib import AbstractContextManager, contextmanager, ExitStack
from dataclasses import dataclass
import datetime
from functools import partial
import inspect
from types import MappingProxyType
from typing import ClassVar, Generic, Never, TYPE_CHECKING, TypeVar

import bpy
from expression import Error, fst, NOTHING, Ok, Option, option, Some, try_downcast
from expression.collections import Block, seq
import msgspec

from rasm.records.faults import accumulated, Fault, joined, Outcome, paired, Reason
from rasm.records.fields import Dated, History, Retention

from ..data.ids.ids import embedded_tree
from ..data.lifecycle.acquisitions import Tier
from ..data.lifecycle.identity import Identity, Key
from ..data.lifecycle.registration import Acquisitions, Startup
from ..data.rna.descriptors import Descriptor, stored
from ..data.rna.paths import RnaPath, rooted, Struct
from ..data.rna.properties import annotated, Callbacks, Changed, declaring, pointed
from ..data.rna.snapshots import Snapshot
from .storage import Host, Stored

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [MODELS] ---------------------------------------------------------------------------


G_co = TypeVar("G_co", bound=bpy.types.PropertyGroup, covariant=True, default=bpy.types.PropertyGroup)


class Attached(msgspec.Struct, Generic[G_co], frozen=True, kw_only=True):  # ruff: ignore[non-pep695-generic-class]
    """Registered pointer property over its target class and the form group it holds, with locks and snapshot history."""

    # --- [STATE]

    lock_store: ClassVar[Stored[frozenset[str]]] = Stored(name=".locks", decoder=msgspec.msgpack.Decoder(frozenset[str]))
    history_store: ClassVar[Stored[History[Snapshot]]] = Stored(name=".history", decoder=msgspec.msgpack.Decoder(History[Snapshot]))
    name: str
    owner: type[Host]
    form: type[G_co]

    # --- [VALUES]

    def struct(self, host: Host) -> G_co:
        """Returns attached form group of host, raising `TypeError` for any other class."""
        match getattr(host, self.name):
            case self.form() as group:
                return group
            case other:
                raise TypeError(other)

    # --- [LOCKS]

    def locks(self, host: Host) -> Outcome[frozenset[str]]:
        """Returns stored locks on current form members."""
        return self.lock_store.read(self.struct(host)).map(lambda found: found.default_with(frozenset[str]) & frozenset(annotated(self.form)))

    def toggled(self, host: Host, key: str) -> Outcome[None]:
        """Toggles lock of one member in group storage."""
        return self.locks(host).bind(lambda held: self.lock_store.write(self.struct(host), held ^ {key}))

    # --- [PRESETS]

    def preset(self, host: Host) -> Outcome[Snapshot]:
        """Captures the held group as a preset, omitting preset-skipped members."""
        group = self.struct(host)
        return Snapshot.capture(group).bind(lambda current: current.projected(group, current, skipped_paths(group)).map(lambda pair: pair[0]))

    def projected(self, host: Host, preset: Snapshot) -> Outcome[tuple[Snapshot, Snapshot, Snapshot]]:
        """Returns the held group, the preset's unlocked members, and the resulting group state."""
        group = self.struct(host)
        return joined(
            lambda capture, locks: preset.projected(group, capture, frozenset((key,) for key in locks) | skipped_paths(group)).map(lambda ends: (capture, *ends)),
            Snapshot.capture(group),
            self.locks(host),
        )

    def applied(self, host: Host, preset: Snapshot) -> Outcome[bool]:
        """Writes the preset's unlocked members when they differ from the held group, returning whether it wrote."""
        return self.projected(host, preset).bind(lambda ends: Ok(False) if ends[2] == ends[0] else ends[1].apply(self.struct(host)).outcome.map(lambda _: True))

    # --- [HISTORY]

    def history(self, host: Host) -> Outcome[History[Snapshot]]:
        """Returns the group's stored history, empty when none is stored."""
        return self.history_store.read(self.struct(host)).map(lambda found: found.default_with(History[Snapshot]))

    def recorded[V](self, host: Host, write: Callable[[], Outcome[Option[V]]], moment: datetime.datetime, retention: Retention) -> Outcome[Option[V]]:
        """Runs edit, adding the group's prior snapshot when the edit reports a change."""

        def recorded_entry(record: Snapshot, history: History[Snapshot]) -> Outcome[Option[V]]:
            return write().bind(
                lambda change: change.map(lambda _: self.history_store.write(self.struct(host), history.add(Dated(moment=moment, value=record), retention)).map(lambda _: change)).default_value(
                    Ok(change)
                )
            )

        return joined(recorded_entry, Snapshot.capture(self.struct(host)), self.history(host))

    def stepped(self, host: Host, offset: int, moment: datetime.datetime, retention: Retention) -> Outcome[Option[None]]:
        """Undoes for positive offset, redoes for negative, preserving both branches on refusal."""

        def navigated(record: Snapshot, history: History[Snapshot]) -> Outcome[Option[None]]:
            def moved(target: Snapshot, arrived: History[Snapshot], kept: History[Snapshot]) -> Outcome[Option[None]]:
                answer = target.apply(self.struct(host)).outcome
                return paired(answer, self.history_store.write(self.struct(host), answer.map(lambda _: arrived).default_value(kept))).map(fst).map(Some)

            return history.step(offset, Dated(moment=moment, value=record), retention).map(lambda found: moved(*found)).default_value(Ok(NOTHING))

        return joined(navigated, Snapshot.capture(self.struct(host)), self.history(host))

    def forgotten(self, host: Host, offset: int) -> Outcome[Option[Snapshot]]:
        """Removes the snapshot at signed one-based offset, leaving the live group unchanged."""
        return self.history(host).bind(
            lambda history: history.at(offset).map(lambda entry: self.history_store.write(self.struct(host), history.remove(entry.value)).map(lambda _: Some(entry.value))).default_value(Ok(NOTHING))
        )

    # --- [HOSTS]

    def host(self, group: bpy.types.PropertyGroup) -> Option[Host]:
        """Returns host of attached root group, `Nothing` for a group no owner holds."""

        def hosting(parent: Struct) -> Option[Host]:
            return option.of_optional(try_downcast(self.owner, parent))

        return Block.of_seq(reversed(group.rna_ancestors())).choose(hosting).try_head()

    def hosts(self) -> tuple[Host, ...]:
        """Returns file hosts of owner class, embedded IDs, nodes, and view layers included."""
        match self.owner:
            case owner if issubclass(owner, bpy.types.ViewLayer):
                return tuple(layer for scene in bpy.data.scenes for layer in scene.view_layers if isinstance(layer, owner))
            case owner:
                originals = tuple(bpy.data.all_ids)
                blocks = (*originals, *(tree for block in originals for tree in embedded_tree(block).to_list()))
                return (
                    tuple(node for tree in blocks if isinstance(tree, bpy.types.NodeTree) for node in tree.nodes if isinstance(node, owner))
                    if issubclass(owner, bpy.types.Node)
                    else tuple(block for block in blocks if isinstance(block, owner))
                )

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
        return self.bound(identity).map(lambda attached: attached.struct(host))

    def fields(self, layout: bpy.types.UILayout, context: bpy.types.Context, _properties: object, identity: Identity) -> None:
        """Draws every form field of the group the context's owner holds."""
        match rooted(self.owner, context).bind(lambda host: self.read(identity, host)):
            case Ok(group):
                seq.iter(lambda name: layout.prop(group, name))(annotated(self.form))
            case Error():
                pass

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


def skipped_paths(struct: Struct) -> frozenset[RnaPath]:
    """Paths of members the host skips in presets, through nested property groups."""

    def paths(owner: Struct, path: RnaPath) -> Generator[RnaPath]:
        members = tuple((descriptor.prop, (*path, descriptor.prop.identifier)) for descriptor in Descriptor.saved(owner))
        yield from (slot for prop, slot in members if prop.is_skip_preset)
        yield from (
            nested
            for prop, slot in members
            if isinstance(prop, bpy.types.PointerProperty)
            for group in (getattr(owner, prop.identifier),)
            if isinstance(group, bpy.types.PropertyGroup)
            for nested in paths(group, slot)
        )

    return frozenset(paths(struct, ()))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Attached", "Attachment"]
