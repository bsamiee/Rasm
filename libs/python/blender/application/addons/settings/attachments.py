"""Settings kept on data-blocks or on the whole session, with their locks, presets and history."""

from collections.abc import Callable, Generator, Iterable, Mapping
from contextlib import AbstractContextManager, contextmanager, ExitStack
import datetime
from functools import partial
import inspect
from types import MappingProxyType
from typing import Annotated, ClassVar, Final, Never, TYPE_CHECKING, TypeIs

import bpy
from expression import Error, fst, NOTHING, Ok, Option, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.callbacks import Handler, Startup, Timer
from rasm.addons.registration.declarations import Declarations, declared_by
from rasm.addons.settings.definitions import hosted, property_definitions, PropertyCallbacks, scoped_form, Update
from rasm.addons.settings.presets import skipped_paths
from rasm.datablocks.errors import BlenderReason, bpy_call
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.ids.references import node_trees
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import prefixes
from rasm.datablocks.rna.structs import BpyStruct, context_member, rna_definition
from rasm.datablocks.rna.values import is_stored
from rasm.datablocks.snapshots.records import Snapshot
from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.records.faults import accumulated, combined, Fault, Outcome, present, Reason
from rasm.records.fields import Identifier
from rasm.records.history import Dated, History, Retention, Step
from rasm.records.names import label

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

    from rasm.addons.layout.items import Content


# --- [TYPES] ----------------------------------------------------------------------------

type PropertyOwner = bpy.types.ID | bpy.types.Node | bpy.types.ViewLayer | bpy.types.AddonPreferences


class Attached[G: bpy.types.PropertyGroup = bpy.types.PropertyGroup]:
    """Attached settings of the enabled add-on: each owner's group, its locks, presets and history."""

    __slots__ = ("form", "name", "owner")

    lock_store: ClassVar[RecordProperty[frozenset[str]]] = RecordProperty(name=".locks", decoder=msgspec.msgpack.Decoder(frozenset[str]))
    history_store: ClassVar[RecordProperty[History[Snapshot]]] = RecordProperty(name=".history", decoder=msgspec.msgpack.Decoder(History[Snapshot]))

    def __init__(self, *, form: type[G], name: str, owner: type[PropertyOwner]) -> None:
        """Binds the registered pointer name to its owner class and form."""
        self.form: Final = form
        self.name: Final = name
        self.owner: Final = owner

    def struct(self, host: PropertyOwner) -> G:
        """Returns attached form group of host, raising `TypeError` for any other class."""
        match host:
            case self.owner() if isinstance(group := getattr(host, self.name, None), self.form):
                return group
            case _:
                raise TypeError(host, self.owner, self.name)

    # --- [LOCKS]

    def locks(self, host: PropertyOwner) -> Outcome[frozenset[str]]:
        """Read the locked property paths for the host."""
        return self.lock_store.read(self.struct(host)).map(lambda found: frozenset(path for key in found.default_value(frozenset()) for path in self._lock_path(key).to_option().to_list()))

    def _lock_path(self, key: str, /) -> Outcome[str]:
        declared = Ok(key).filter_with(lambda path: not property_definitions(self.form).keys().isdisjoint(prefixes(path)[:1]), lambda path: Fault.of(Reason.ABSENT, self.form, member=path))
        return declared.bind(lambda path: Descriptor.resolve(self.form, path, bpy.types.Property)).map(lambda descriptor: descriptor.whole.path)

    def toggled(self, host: PropertyOwner, key: str) -> Outcome[None]:
        """Toggles a lock on an RNA member. Array and collection elements lock the member as a whole."""
        group = self.struct(host)
        return self._lock_path(key).bind(lambda path: self.locks(host).bind(lambda held: self.lock_store.write(group, held ^ {path})))

    # --- [PRESETS]

    def preset(self, host: PropertyOwner) -> Outcome[Snapshot]:
        """Captures the held group as a preset, omitting preset-skipped members."""
        group = self.struct(host)
        return Snapshot.capture(group).bind(lambda current: current.projected(group, current, skipped_paths(group)).map(fst))

    def excluded(self, host: PropertyOwner, *, incoming: tuple[Snapshot, ...] = ()) -> Outcome[frozenset[str]]:
        """Returns paths left untouched by presets, including RNA exclusions in incoming collection rows and live locks."""
        return self.locks(host).map(lambda held: skipped_paths(self.struct(host), incoming) | held)

    def applied(self, host: PropertyOwner, preset: Snapshot) -> Outcome[bool]:
        """Applies the changed, unlocked preset values and returns whether it wrote."""
        group = self.struct(host)

        def apply(current: Snapshot, excluded: frozenset[str]) -> Outcome[bool]:
            return preset.projected(group, current, excluded).bind(lambda pair: pair[0].apply(group).outcome.map(lambda _: True) if pair[1] != current else Ok(False))

        return combined(Snapshot.capture(group), self.excluded(host, incoming=(preset,))).bind(apply)

    # --- [HISTORY]

    def history(self, host: PropertyOwner) -> Outcome[History[Snapshot]]:
        """Returns the group's stored history, empty when none is stored."""
        return self.history_store.read(self.struct(host)).map(lambda found: found.default_with(History[Snapshot]))

    def recorded[V](self, host: PropertyOwner, write: Callable[[], Outcome[Option[V]]], moment: datetime.datetime, retention: Retention) -> Outcome[Option[V]]:
        """Runs edit, adding the group's prior snapshot when the edit reports a change."""
        group = self.struct(host)

        def kept(record: Snapshot, history: History[Snapshot], change: Option[V]) -> Outcome[Option[V]]:
            return self.history_store.write(group, history.add(Dated(moment=moment, value=record), retention)).map(lambda _: change) if change.is_some() else Ok(change)

        return combined(Snapshot.capture(group), self.history(host)).bind(lambda record, history: write().bind(partial(kept, record, history)))

    def stepped(self, host: PropertyOwner, offset: int, moment: datetime.datetime, retention: Retention) -> Outcome[Option[None]]:
        """Undoes for positive offset, redoes for negative, preserving both branches on refusal."""
        group = self.struct(host)

        def moved(step: Step[Snapshot]) -> Outcome[Option[None]]:
            answer = step.value.apply(group).outcome
            return combined(answer, self.history_store.write(group, step.applied if answer.is_ok() else step.refused)).map(lambda *_: Some(None))

        def navigated(record: Snapshot, history: History[Snapshot]) -> Outcome[Option[None]]:
            return history.step(offset, Dated(moment=moment, value=record), retention).map(moved).default_value(Ok(NOTHING))

        return combined(Snapshot.capture(group), self.history(host)).bind(navigated)

    def forgotten(self, host: PropertyOwner, offset: int) -> Outcome[Option[Snapshot]]:
        """Removes the snapshot at signed one-based offset, leaving the live group unchanged."""
        group = self.struct(host)

        def forget(history: History[Snapshot]) -> Outcome[Option[Snapshot]]:
            return history.at(offset).map(lambda entry: self.history_store.write(group, history.remove(entry.value)).map(lambda _: Some(entry.value))).default_value(Ok(NOTHING))

        return self.history(host).bind(forget)

    # --- [HOSTS]

    def hosts(self) -> tuple[PropertyOwner, ...]:
        """Returns every host of the owner class, embedded IDs, nodes, view layers and the extension's preferences included."""
        candidates: Iterable[PropertyOwner]
        match self.owner:
            case owner if issubclass(owner, bpy.types.AddonPreferences):
                candidates = context_member(bpy.context, owner).to_option().to_list()
            case owner if issubclass(owner, bpy.types.ViewLayer):
                candidates = (layer for scene in bpy.data.scenes for layer in scene.view_layers)
            case owner if issubclass(owner, bpy.types.Node):
                candidates = (node for tree in node_trees(bpy.data) for node in tree.nodes)
            case owner if issubclass(owner, bpy.types.NodeTree):
                candidates = node_trees(bpy.data)
            case owner if issubclass(bpy.types.NodeTree, owner):
                candidates = dict.fromkeys((*bpy.data.all_ids, *node_trees(bpy.data)))
            case owner:
                candidates = bpy.data.all_ids
        return tuple(item for item in candidates if isinstance(item, owner))

    # --- [PERSISTENCE]

    def stored(self, host: PropertyOwner) -> bool:
        """Determine whether the host stores a value for this group."""
        return is_stored(host, self.name)

    def seeded(self, seed: Snapshot) -> Outcome[None]:
        """Writes seed snapshot to hosts without stored attachment."""
        return accumulated(seed.apply(self.struct(host)).outcome for host in self.hosts() if not self.stored(host)).map(lambda _: None)

    def purged(self) -> int:
        """Unsets stored attachment on every host, returning host count."""
        hosts = tuple(host for host in self.hosts() if self.stored(host))
        seq.iter(lambda host: host.property_unset(self.name))(hosts)
        return len(hosts)


class Attachment[G: bpy.types.PropertyGroup = bpy.types.PropertyGroup]:
    """Settings of one form on every data-block, or other owner, of a Blender type.

    `bpy.types.WindowManager` holds them for the session and `bpy.types.AddonPreferences` for every file, where `PreferencesPage` shows them with `items` after them.
    `seed` supplies values for owners that hold none, `update` runs when any setting changes, and `callbacks` gives named settings their own.
    `text` saves settings of the window manager in a text block of the file.
    """

    __slots__ = ("_callbacks", "form", "items", "key", "owner", "seed", "text", "update")

    def __init__(
        self,
        *,
        key: Identifier,
        form: type[G],
        owner: type[PropertyOwner],
        seed: Callable[[Addon], Outcome[Snapshot]] | None = None,
        update: Callable[[Addon], AbstractContextManager[Update]] | None = None,
        callbacks: Mapping[str, PropertyCallbacks[G]] | Callable[[Addon], Mapping[str, PropertyCallbacks[G]] | AbstractContextManager[Mapping[str, PropertyCallbacks[G]]]] = MappingProxyType({}),
        text: bool = False,
        items: "tuple[Content, ...]" = (),
    ) -> None:
        """Attach a form to its owner type under a key."""
        self.key: Final = key
        self.form: Final = form
        self.owner: Final = owner
        self.seed: Final = seed
        self.update: Final = update
        self.text: Final = text
        self.items: Final = items
        self._callbacks: Final[Mapping[str, PropertyCallbacks[Never]] | Callable[[Addon], Mapping[str, PropertyCallbacks[Never]] | AbstractContextManager[Mapping[str, PropertyCallbacks[Never]]]]] = (
            callbacks
        )

    def bound(self, addon: Addon) -> Outcome[Attached[G]]:
        """Resolve the registered property, its form and its owner, the extension's own class for preferences."""
        name = addon.identifier(self.key)

        def attached(owner: type[PropertyOwner], member: Descriptor[bpy.types.PointerProperty]) -> Outcome[Attached[G]]:
            match member.prop.fixed_type:
                case None:
                    return Error(Fault.of(Reason.ABSENT, member.prop, member="fixed type"))
                case target:
                    form: object = bpy.types.PropertyGroup.bl_rna_get_subclass_py(target.identifier)
                    return (
                        Ok(Attached(name=name, owner=owner, form=form))
                        if isinstance(form, type) and issubclass(form, self.form)
                        else Error(Fault.of(Reason.ABSENT, self.form, member=target.identifier))
                    )

        stated: Outcome[type[PropertyOwner]] = present(addon.package, bpy.types.AddonPreferences, addon.preferences(bpy.types.AddonPreferences).map(type)) if self._preferred else Ok(self.owner)
        return stated.bind(lambda owner: Descriptor.resolve(owner, name, bpy.types.PointerProperty).bind(partial(attached, owner)))

    def read(self, addon: Addon, host: PropertyOwner | bpy.types.Context | None = None) -> Outcome[G]:
        """Return the settings an owner holds, or the owner of the type in a context, Blender's own unless stated."""

        def read(attached: Attached[G]) -> Outcome[G]:
            def held(owner: PropertyOwner) -> Outcome[G]:
                try:
                    return Ok(attached.struct(owner))
                except (TypeError, ReferenceError) as error:
                    return Error(Fault.of(BlenderReason.REFUSED, owner, error, member=attached.name))

            return (context_member(bpy.context if host is None else host, attached.owner) if host is None or isinstance(host, bpy.types.Context) else Ok(host)).bind(held)

        return self.bound(addon).bind(read)

    @property
    def _preferred(self) -> bool:
        return issubclass(self.owner, bpy.types.AddonPreferences)

    def scoped(self, addon: Addon, stack: ExitStack, notify: Update | None = None, /) -> tuple[tuple[type[bpy.types.PropertyGroup], ...], type[G]]:
        """Derive the form and its nested groups for one registration, their callbacks held until the stack closes. `notify` runs after `update`."""
        callbacks = self._callbacks(addon) if callable(self._callbacks) else self._callbacks
        updates = tuple(update for update in (stack.enter_context(self.update(addon)) if self.update is not None else None, notify) if update is not None)

        def updated(owner: BpyStruct, context: bpy.types.Context) -> None:
            seq.iter(lambda update: update(owner, context))(updates)

        return scoped_form(addon, self.form, stack.enter_context(callbacks) if _is_scope(callbacks) else callbacks, updated if updates else None, scope=f"{self.owner.__name__}_{self.key}")

    @contextmanager
    def declarations(self, addon: Addon) -> Generator[Declarations]:
        """Register the form under the add-on's names and the property holding it, which a preferences page does for preferences, then seed the owners of each file."""
        seed = self.seed
        after = (*((Startup(lambda: combined(self.bound(addon), seed(addon)).bind(lambda attached, values: attached.seeded(values))),) if seed is not None else ()), *declared_by(self.items))
        with ExitStack() as stack:
            if self._preferred:
                yield after
            else:
                groups, form = self.scoped(addon, stack)
                overridable: set[rna_enums.PropertyOverrideFlagItems] = {"LIBRARY_OVERRIDABLE"}
                pointer = bpy.props.PointerProperty(type=form, override=overridable, description=inspect.getdoc(self.form) or "")
                attached = Attached(name=addon.identifier(self.key), owner=self.owner, form=form)
                yield (*groups, attached_property(self.owner, attached.name, pointer), *after, *(self._kept(addon, attached) if self.text else ()))

    def _kept(self, addon: Addon, attached: Attached, /) -> Declarations:
        """Saves the settings into a text block with the file, and reads them back when one opens."""
        ownership, title = Ownership(kind=bpy.types.Text, key=self.key, persistence=Persistence.FAKE_USER), f"{addon.manifest.name} {label(self.key)}"

        def loaded(host: PropertyOwner) -> Outcome[None]:
            found = ownership.find(addon.manifest.id).map(lambda text: Snapshot.parsed(text, text.as_string()).bind(lambda held: held.apply(attached.struct(host)).outcome))
            return found.default_value(Ok(None))

        def saved(host: PropertyOwner) -> Outcome[None]:
            text = ownership.acquire(addon.manifest.id, lambda: bpy_call(title, bpy.data.texts.new, title))
            return combined(Snapshot.capture(attached.struct(host)), text).map(lambda held, block: block.from_string(held.text))

        def started(host: PropertyOwner) -> Outcome[None]:
            return Ok(None) if attached.stored(host) else loaded(host)

        def run(step: Callable[[PropertyOwner], Outcome[None]]) -> Outcome[None]:
            return context_member(bpy.context, self.owner).bind(step)

        return (ownership, Handler(bpy.app.handlers.load_post, partial(run, loaded)), Handler(bpy.app.handlers.save_pre, partial(run, saved)), Timer(partial(run, started)))


DEFAULTS = Retention()


class RetentionSettings(bpy.types.PropertyGroup):
    """Entries an edit history keeps, and the seconds within which two edits become one."""

    capacity: Annotated[int, bpy.props.IntProperty(name="Capacity", description="Entries kept, newest first. Zero disables history", min=0, soft_max=100, default=DEFAULTS.capacity)]
    interval: Annotated[
        float,
        bpy.props.FloatProperty(
            name="Merge Interval", description="Seconds within which next entry replaces newest", unit="TIME_ABSOLUTE", min=0.0, soft_max=600.0, default=DEFAULTS.interval.total_seconds()
        ),
    ]

    @property
    def retention(self) -> Retention:
        """Read the configured retention policy."""
        return Retention(capacity=self.capacity, interval=datetime.timedelta(seconds=self.interval))


# --- [OPERATIONS] -----------------------------------------------------------------------


def _is_scope(
    answer: Mapping[str, PropertyCallbacks[Never]] | AbstractContextManager[Mapping[str, PropertyCallbacks[Never]]], /
) -> TypeIs[AbstractContextManager[Mapping[str, PropertyCallbacks[Never]]]]:
    return isinstance(answer, AbstractContextManager)


@contextmanager
def attached_property(owner: type[BpyStruct], name: str, definition: bpy.props._PropertyDeferred) -> Generator[Outcome[None]]:
    """Register a property on a Blender type until scope exit, refusing a name the type already holds."""
    request = f"{owner.__name__}.{name}"
    native = rna_definition(owner)
    with ExitStack() as stack:
        yield (
            Ok(None)
            .filter_with(lambda _: not (name in native.properties or name in native.functions or hasattr(owner, name)), lambda _: Fault.of(BlenderReason.TAKEN, request, member=owner))
            .bind(lambda _: catch(setattr, exception=ValueError)(owner, name, hosted(definition)).map_error(partial(Fault.of, BlenderReason.REFUSED, request)))
            .map(lambda _: stack.callback(delattr, owner, name))
            .map(lambda _: None)
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Attached", "Attachment", "RetentionSettings"]
