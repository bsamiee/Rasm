"""Settings kept on data-blocks or on the whole session, with their locks, presets and history."""

from collections.abc import Callable, Generator, Iterable, Mapping
from contextlib import AbstractContextManager, contextmanager, ExitStack
import datetime
from functools import partial
import inspect
from types import MappingProxyType
from typing import Annotated, ClassVar, Final, Never, TYPE_CHECKING

import bpy
from expression import Error, fst, Ok
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.callbacks import Handler, Startup
from rasm.addons.registration.declarations import Declarations, declared_by
from rasm.addons.settings.definitions import annotated_subclass, hosted, is_stated, property_definitions, PropertyCallbacks, scoped_fields, UpdateCallback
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


class GroupValues(msgspec.Struct, frozen=True):
    """Values of one property group, with the locks a preset leaves alone and the history of its edits, both stored in the group."""

    group: bpy.types.PropertyGroup
    lock_store: ClassVar[RecordProperty[frozenset[str]]] = RecordProperty(name=".locks", decoder=msgspec.msgpack.Decoder(frozenset[str]))
    history_store: ClassVar[RecordProperty[History[Snapshot]]] = RecordProperty(name=".history", decoder=msgspec.msgpack.Decoder(History[Snapshot]))

    # --- [LOCKS]

    @property
    def locks(self) -> Outcome[frozenset[str]]:
        """Paths of the locked properties."""
        return self.lock_store.read(self.group).map(lambda found: frozenset(path for key in found.default_value(frozenset()) for path in self._lockable(key).to_option().to_list()))

    def _lockable(self, key: str, /) -> Outcome[str]:
        """Finds the property a path reaches, the whole of one for an element of an array or a collection."""
        form = type(self.group)
        if property_definitions(form).keys().isdisjoint(prefixes(key)[:1]):
            return Error(Fault.of(Reason.ABSENT, form, member=key))
        return Descriptor.resolve(form, key, bpy.types.Property).map(lambda descriptor: descriptor.whole.path)

    def toggle_lock(self, key: str, /) -> Outcome[None]:
        """Locks a property or unlocks it, an array or a collection as a whole."""
        return combined(self._lockable(key), self.locks).bind(lambda path, held: self.lock_store.write(self.group, held ^ {path}))

    # --- [PRESETS]

    @property
    def preset(self) -> Outcome[Snapshot]:
        """The values a preset saves, without the properties Blender's presets skip."""
        return Snapshot.capture(self.group).bind(lambda current: current.projected(self.group, current, skipped_paths(self.group)).map(fst))

    def matches(self, presets: tuple[Snapshot, ...], /) -> Outcome[tuple[bool, ...]]:
        """Whether the group holds each preset where no lock keeps it from it."""
        return self._kept(presets).bind(lambda kept: accumulated(preset.matches(self.group, kept) for preset in presets))

    def apply(self, preset: Snapshot, /) -> Outcome[bool]:
        """Writes the values a preset changes outside locked and skipped properties, and answers whether any did."""

        def applied(current: Snapshot, kept: frozenset[str]) -> Outcome[bool]:
            return preset.projected(self.group, current, kept).bind(lambda pair: pair[0].apply(self.group).outcome.map(lambda _: True) if pair[1] != current else Ok(False))

        return combined(Snapshot.capture(self.group), self._kept((preset,))).bind(applied)

    def _kept(self, presets: tuple[Snapshot, ...], /) -> Outcome[frozenset[str]]:
        return self.locks.map(lambda held: skipped_paths(self.group, presets) | held)

    # --- [HISTORY]

    @property
    def history(self) -> Outcome[History[Snapshot]]:
        """Values before earlier edits, and after those taken back."""
        return self.history_store.read(self.group).map(lambda found: found.default_with(History[Snapshot]))

    def edit(self, write: Callable[[], Outcome[bool]], retention: Retention, /) -> Outcome[bool]:
        """Runs an edit, and keeps the values before it where it answers that it changed one."""

        def edited(prior: Dated[Snapshot], history: History[Snapshot]) -> Outcome[bool]:
            return write().bind(lambda changed: self.history_store.write(self.group, history.add(prior, retention)).map(lambda _: True) if changed else Ok(False))

        return combined(self._now(), self.history).bind(edited)

    def step(self, offset: int, retention: Retention, /) -> Outcome[bool]:
        """Goes back to earlier values for a positive offset and forward for a negative one, a refusal keeping both, and answers whether there were any."""

        def moved(step: Step[Snapshot]) -> Outcome[bool]:
            answer = step.value.apply(self.group).outcome
            return combined(answer, self.history_store.write(self.group, step.applied if answer.is_ok() else step.refused)).map(lambda *_: True)

        return combined(self._now(), self.history).bind(lambda current, history: history.step(offset, current, retention).map(moved).default_value(Ok(False)))

    def forget(self, offset: int, /) -> Outcome[bool]:
        """Removes the values at an offset from the history, and answers whether there were any."""

        def removed(history: History[Snapshot], entry: Dated[Snapshot]) -> Outcome[bool]:
            return self.history_store.write(self.group, history.remove(entry.value)).map(lambda _: True)

        return self.history.bind(lambda history: history.at(offset).map(partial(removed, history)).default_value(Ok(False)))

    def _now(self) -> Outcome[Dated[Snapshot]]:
        return Snapshot.capture(self.group).map(lambda values: Dated(moment=datetime.datetime.now(datetime.UTC), value=values))


class Attached[G: bpy.types.PropertyGroup = bpy.types.PropertyGroup](msgspec.Struct, frozen=True, kw_only=True):
    """Settings of the enabled add-on on the data-blocks, or other owners, of a type: the registered class and the property holding it."""

    form: Final[type[G]]
    name: str
    owner: type[PropertyOwner]

    def struct(self, host: PropertyOwner) -> G:
        """Returns the settings an owner holds, raising `TypeError` for any other class."""
        match host:
            case self.owner() if isinstance(group := getattr(host, self.name, None), self.form):
                return group
            case _:
                raise TypeError(host, self.owner, self.name)

    def stored(self, host: PropertyOwner) -> bool:
        """Whether an owner holds a value of its own."""
        return is_stored(host, self.name)

    def hosts(self) -> tuple[PropertyOwner, ...]:
        """Returns every owner in the file, embedded IDs, nodes, view layers and the extension's preferences included."""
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
            case owner:
                candidates = dict.fromkeys((*bpy.data.all_ids, *(node_trees(bpy.data) if issubclass(bpy.types.NodeTree, owner) else ())))
        return tuple(item for item in candidates if isinstance(item, owner))

    def seed(self, values: Snapshot) -> Outcome[None]:
        """Writes values to the owners that hold none."""
        return accumulated(values.apply(self.struct(host)).outcome for host in self.hosts() if not self.stored(host)).map(lambda _: None)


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
        update: Callable[[Addon], AbstractContextManager[UpdateCallback]] | None = None,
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
            target = member.prop.fixed_type
            form: object = None if target is None else bpy.types.PropertyGroup.bl_rna_get_subclass_py(target.identifier)
            return Ok(Attached(name=name, owner=owner, form=form)) if isinstance(form, type) and issubclass(form, self.form) else Error(Fault.of(Reason.ABSENT, self.form, member=name))

        stated: Outcome[type[PropertyOwner]] = (
            present(addon.package, bpy.types.AddonPreferences, addon.preferences(bpy.types.AddonPreferences).map(lambda held: held.__class__)) if self._preferred else Ok(self.owner)
        )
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

    def values(self, addon: Addon, host: PropertyOwner | bpy.types.Context | None = None) -> Outcome[GroupValues]:
        """Return the settings with the locks, presets and history a form's buttons work on, for a script that does as they do."""
        return self.read(addon, host).map(GroupValues)

    @property
    def _preferred(self) -> bool:
        return issubclass(self.owner, bpy.types.AddonPreferences)

    def scoped(self, addon: Addon, stack: ExitStack, notify: UpdateCallback | None = None, /) -> type[G]:
        """Derive the form and its nested groups for one registration, their callbacks held until the stack closes. `notify` runs after `update`."""
        callbacks = self._callbacks if is_stated(self._callbacks) else self._callbacks(addon)
        updates = tuple(update for update in (stack.enter_context(self.update(addon)) if self.update is not None else None, notify) if update is not None)

        def updated(owner: BpyStruct, context: bpy.types.Context) -> None:
            seq.iter(lambda update: update(owner, context))(updates)

        scope = f"{self.owner.__name__}_{self.key}"
        fields = scoped_fields(addon, self.form, callbacks if is_stated(callbacks) else stack.enter_context(callbacks), updated if updates else None, scope=scope)
        return annotated_subclass(self.form, addon.name(bpy.types.PropertyGroup, f"{scope}_{self.form.__name__}"), fields)

    @contextmanager
    def declarations(self, addon: Addon) -> Generator[Declarations]:
        """Register the form under the add-on's names and the property holding it, which a preferences page does for preferences, then seed the owners of each file."""
        seed = self.seed
        after = (*((Startup(lambda: combined(self.bound(addon), seed(addon)).bind(lambda attached, values: attached.seed(values))),) if seed is not None else ()), *declared_by(self.items))
        with ExitStack() as stack:
            if self._preferred:
                yield after
            else:
                form = self.scoped(addon, stack)
                overridable: set[rna_enums.PropertyOverrideFlagItems] = {"LIBRARY_OVERRIDABLE"}
                pointer = bpy.props.PointerProperty(type=form, override=overridable, description=inspect.getdoc(self.form) or "")
                attached = Attached(name=addon.identifier(self.key), owner=self.owner, form=form)
                yield (form, attached_property(self.owner, attached.name, pointer), *after, *(self._kept(addon, attached) if self.text else ()))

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

        addon.scheduler.repeat(partial(run, started))
        return (ownership, Handler(bpy.app.handlers.load_post, partial(run, loaded)), Handler(bpy.app.handlers.save_pre, partial(run, saved)))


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
