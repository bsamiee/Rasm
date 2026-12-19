"""Form group attachments, cached MsgPack record storage, OTLP collector config, locks, histories, recovery, and text records."""

from collections import defaultdict
from collections.abc import Callable, Generator, Mapping
from contextlib import AbstractContextManager, contextmanager, ExitStack
from dataclasses import dataclass
import datetime
from functools import lru_cache, partial
import inspect
from types import MappingProxyType
from typing import Annotated, ClassVar, Generic, Never, TYPE_CHECKING, TypeVar

import bpy
from expression import Error, fst, NOTHING, Ok, Option, option, Result, Some, try_downcast
from expression.collections import Block, seq
from expression.extra.result import catch
from idprop.types import IDPropertyGroup
import msgspec
from opentelemetry.exporter.otlp.proto.http import Compression, trace_exporter
from structlog.stdlib import LEVEL_TO_NAME

from rasm.records import accumulated, Dated, Fault, History, joined, label, merge, Outcome, paired, Reason, Retention, transfer, Tree, typed
from rasm.telemetry import LogSettings

from ..data.ids.ids import embedded_tree
from ..data.ids.ownership import Ownership, Saved
from ..data.lifecycle.identity import Identity, Key
from ..data.lifecycle.registration import Acquisitions, Startup, Tier, Timer, UnitHandler
from ..data.rna.descriptors import custom_read, Descriptor, stored
from ..data.rna.paths import Native, RnaPath, rooted, Struct
from ..data.rna.properties import annotated, Callbacks, Changed, choices, declaring, pointed
from ..data.rna.restoration import BeforeAfter, native, NativeTree, NativeValue, persisted
from ..data.rna.snapshots import Applied, Snapshot
from ..errors import HostReason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type Host = bpy.types.ID | bpy.types.Node | bpy.types.ViewLayer
type Holder = Host | bpy.types.PropertyGroup
G_co = TypeVar("G_co", bound=bpy.types.PropertyGroup, covariant=True, default=bpy.types.PropertyGroup)

# --- [MODELS] ---------------------------------------------------------------------------


class Collector(msgspec.Struct, frozen=True, kw_only=True):
    """OTLP HTTP trace collector configuration constructing `OTLPSpanExporter` directly."""

    endpoint: str | None = None
    headers: Mapping[str, str] | None = None
    timeout: float | None = None
    compression: Compression | None = None

    def exporter(self) -> trace_exporter.OTLPSpanExporter:
        """Returns a new OTLP HTTP span exporter configured by this collector."""
        return trace_exporter.OTLPSpanExporter(endpoint=self.endpoint, headers=self.headers, timeout=self.timeout, compression=self.compression)


class Stored[T](msgspec.Struct, frozen=True, kw_only=True):
    """MessagePack record with ID references under one ID property key, memoizing immutable reference-free decodes by `(owner.session_uid, raw_bytes)`."""

    reference_code: ClassVar[int] = 0
    data_key: ClassVar[str] = ".data"
    references_key: ClassVar[str] = ".references"
    name: str
    decoder: msgspec.msgpack.Decoder[T]
    enc_hook: Option[Callable[[object], object]] = NOTHING

    @staticmethod
    def keyed[V](identity: Identity, key: Key, decoder: msgspec.msgpack.Decoder[V], /, *, enc_hook: Option[Callable[[object], object]] = NOTHING) -> "Stored[V]":
        """Returns the store under the extension's identifier of key."""
        return Stored(name=identity.identifier(key), decoder=decoder, enc_hook=enc_hook)

    def read(self, host: Holder) -> Outcome[Option[T]]:
        """Returns decoded value, `Nothing` when absent, hitting the session-UID + raw-bytes cache for pure immutable records."""
        request = f"{host!r}[{self.name!r}]"
        uid = owner_uid(host)

        def decoded(kind: type, value: object) -> object:
            return value if isinstance(value, kind) else option.of_optional(self.decoder.dec_hook).map(lambda hook: hook(kind, value)).default_with(lambda: refused_type(kind))

        def extended(references: IDPropertyGroup, code: int, data: memoryview) -> object:
            hook = self.decoder.ext_hook
            return references.get(bytes(data).decode()) if code == self.reference_code else hook(code, data) if hook is not None else msgspec.msgpack.Ext(code, data)

        def unpacked(references: IDPropertyGroup, data: bytes) -> Outcome[T]:
            if next(iter(references.keys()), None) is None:
                return catch(decode_cached, exception=msgspec.DecodeError)(self.decoder, uid, data).map_error(partial(Fault.of, Reason.OUTSIDE, request, member=self.decoder.type))
            reading = msgspec.msgpack.Decoder(self.decoder.type, strict=self.decoder.strict, dec_hook=decoded, ext_hook=partial(extended, references))
            return catch(reading.decode, exception=msgspec.DecodeError)(data).map_error(partial(Fault.of, Reason.OUTSIDE, request, member=self.decoder.type))

        def found(held: IDPropertyGroup) -> Outcome[T]:
            return joined(unpacked, typed(IDPropertyGroup, request, held.get(self.references_key)), typed(bytes, request, held.get(self.data_key)))

        return (
            custom_read(host, self.name)
            .map_error(partial(Fault.of, HostReason.REFUSED, request))
            .bind(lambda held: option.of_optional(held).map(lambda value: typed(IDPropertyGroup, request, value).bind(found).map(Some)).default_value(Ok(NOTHING)))
        )

    def write(self, host: Holder, record: T) -> Outcome[None]:
        """Encodes record and replaces its stored group atomically."""
        refused = partial(Fault.of, HostReason.REFUSED, f"{host!r}[{self.name!r}]")
        references: dict[str, bpy.types.ID] = {}

        def encoded(value: object) -> object:
            match value:
                case bpy.types.ID():
                    references[key := str(len(references))] = value
                    return msgspec.msgpack.Ext(self.reference_code, key.encode())
                case _:
                    return self.enc_hook.map(lambda hook: hook(value)).default_with(lambda: refused_type(type(value)))

        return (
            catch(msgspec.msgpack.encode, exception=TypeError)(record, enc_hook=encoded, order="deterministic")
            .map_error(refused)
            .bind(lambda data: id_property(host, self.name, Some({self.data_key: data, self.references_key: references})).map_error(refused))
            .map(lambda _: None)
        )

    def removed(self, host: Holder) -> Outcome[bool]:
        """Removes stored record, returning whether host held one."""
        return id_property(host, self.name, NOTHING).map_error(partial(Fault.of, HostReason.REFUSED, f"{host!r}[{self.name!r}]")).map(lambda found: found is not None)


class Recovery[T](msgspec.Struct, frozen=True, kw_only=True):
    """Stored values the members an operation writes held before and after it, restored where live values still match after."""

    stored: Stored[T]
    before_after_of: Callable[[T], BeforeAfter]

    @staticmethod
    def before_after(identity: Identity, key: Key) -> "Recovery[BeforeAfter]":
        """Returns recovery holding unwrapped before and after records under the extension's identifier of key."""
        return Recovery(stored=Stored.keyed(identity, key, msgspec.msgpack.Decoder(BeforeAfter)), before_after_of=lambda ends: ends)

    def recorded(self, holder: Host, writes: tuple[tuple[Native, Snapshot], ...], held: Callable[[BeforeAfter], T]) -> Outcome[tuple[Applied, ...]]:
        """Stores the written members' live values, applies each snapshot, then stores both ends."""
        selections: defaultdict[Native, list[Descriptor]] = defaultdict(list)
        seq.iter(lambda row: selections[row[0]].extend(row[1].selection(row[0])))(writes)

        def prior() -> Outcome[Option[tuple[NativeTree, NativeTree]]]:
            return self.stored.read(holder).bind(lambda found: found.map(lambda kept: self.before_after_of(kept).decoded(holder, self.stored.name).map(Some)).default_value(Ok(NOTHING)))

        def captured() -> Outcome[NativeTree]:
            return accumulated(native(owner, Some(tuple(selection))) for owner, selection in selections.items()).map(Tree[NativeValue, RnaPath, RnaPath].joined)

        def written_ends(current: NativeTree, prior_ends: Option[tuple[NativeTree, NativeTree]]) -> Outcome[tuple[Applied, ...]]:
            before = prior_ends.map(lambda ends: current.merged(ends[0])).default_value(current)

            def finished(after: NativeTree) -> Outcome[None]:
                latest = prior_ends.map(lambda ends: ends[1].merged(merge(merge(current, transfer(current, ends[1])), transfer(current, after)))).default_value(after)
                return joined(lambda stored_before, stored_after: self.stored.write(holder, held(BeforeAfter(before=stored_before, after=stored_after))), persisted(before), persisted(latest))

            def changed(_: None) -> Outcome[tuple[Applied, ...]]:
                applied = tuple(snapshot.apply(owner) for owner, snapshot in writes)
                return paired(accumulated(outcome.outcome for outcome in applied), captured().bind(finished)).map(lambda _: applied)

            return persisted(before).bind(lambda kept: self.stored.write(holder, held(BeforeAfter(before=kept)))).bind(changed)

        return joined(written_ends, captured(), prior())

    def reverted(self, holder: Host) -> Outcome[bool]:
        """Restores members still at their after values, every before value of a record never completed, then removes the record."""

        def restored(kept: T) -> Outcome[bool]:
            return self.before_after_of(kept).restored().bind(lambda _: self.stored.removed(holder))

        return self.stored.read(holder).bind(lambda found: found.map(restored).default_value(Ok(False)))


class LogPreferences(bpy.types.PropertyGroup):
    """Extension log level, rotation, and direct OTLP HTTP collector preferences."""

    level: Annotated[
        str,
        bpy.props.EnumProperty(
            name="Level", description="Least severe entry logged", items=choices((name, name.title(), None) for _, name in sorted(LEVEL_TO_NAME.items())), default=LogSettings().level
        ),
    ]
    size: Annotated[int, bpy.props.IntProperty(name="Size", description="Megabytes log file reaches before rotating", min=1, max=1024, default=LogSettings().size >> 20)]
    age: Annotated[float, bpy.props.FloatProperty(name="Age", description="Days log file reaches before rotating", min=1.0 / 24.0, max=365.0, default=LogSettings().age / datetime.timedelta(days=1))]
    files: Annotated[int, bpy.props.IntProperty(name="Files", description="Rotated log files kept", min=1, max=100, default=LogSettings().files)]
    use_export: Annotated[bool, bpy.props.BoolProperty(name="Export", description="Send operator and command spans to OpenTelemetry collector while online access is allowed")]
    endpoint: Annotated[str, bpy.props.StringProperty(name="Collector", description="OTLP HTTP traces URL of collector, empty for the OTEL_EXPORTER_OTLP variables and their default")]
    timeout: Annotated[float, bpy.props.FloatProperty(name="Export Timeout", description="Seconds one export holds interface at most", unit="TIME_ABSOLUTE", min=0.1, max=60.0, default=1.0)]

    @property
    def settings(self) -> LogSettings:
        """Log settings record of the level, size, age, and count."""
        return LogSettings(level=self.level, size=self.size << 20, age=datetime.timedelta(days=self.age), files=self.files)

    @property
    def collector(self) -> Option[Collector]:
        """Collector record while export is on, `Nothing` while off."""
        return Some(Collector(endpoint=self.endpoint or None, timeout=self.timeout)).filter(lambda _: self.use_export)


class RetentionSettings(bpy.types.PropertyGroup):
    """History capacity and merge interval of extension preferences, read as the retention record."""

    capacity: Annotated[int, bpy.props.IntProperty(name="Capacity", description="Entries kept, newest first", min=1, max=100, default=Retention().capacity)]
    interval: Annotated[
        float,
        bpy.props.FloatProperty(
            name="Merge Interval", description="Seconds within which next entry replaces newest", unit="TIME_ABSOLUTE", min=0.0, max=600.0, default=Retention().interval.total_seconds()
        ),
    ]

    @property
    def retention(self) -> Retention:
        """Retention record of the settings."""
        return Retention(capacity=self.capacity, interval=datetime.timedelta(seconds=self.interval))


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


class TextRecord[G: bpy.types.PropertyGroup](msgspec.Struct, frozen=True, kw_only=True):
    """Window manager form group saved as a snapshot in an owned fake-user text block."""

    # --- [STATE]

    key: Key
    form: type[G]

    # --- [STORAGE]

    @property
    def attachment(self) -> Attachment[G]:
        """Window manager attachment."""
        return Attachment(key=self.key, form=self.form, owner=bpy.types.WindowManager)

    @property
    def ownership(self) -> Ownership[bpy.types.Text]:
        """Text block holding the snapshot, kept by fake user."""
        return Ownership(kind=bpy.types.Text, key=self.key, saved=Saved.ALWAYS)

    def loaded(self, identity: Identity, attached: Attached[G], manager: bpy.types.WindowManager) -> Outcome[None]:
        """Applies the snapshot of the owned text block, defaults kept when absent."""
        return self.ownership.found(identity).map(lambda text: Snapshot.parsed(text, text.as_string()).bind(lambda snapshot: snapshot.apply(attached.struct(manager)).outcome)).default_value(Ok(None))

    def saved(self, identity: Identity, attached: Attached[G], manager: bpy.types.WindowManager) -> Outcome[None]:
        """Saves the window manager group snapshot into the owned text block, created on first save."""
        title = f"{identity.manifest.name} {label(self.key)}"

        def stored_text(snapshot: Snapshot) -> Outcome[None]:
            return self.ownership.made(identity, lambda: catch(bpy.data.texts.new, exception=RuntimeError)(title).map_error(partial(Fault.of, HostReason.REFUSED, title))).map(
                lambda text: text.from_string(snapshot.text)
            )

        return Snapshot.capture(attached.struct(manager)).bind(stored_text)

    # --- [REGISTRATION]

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Returns attachment, text ownership, load and save handlers, and a startup load."""

        def session() -> Outcome[tuple[Attached[G], bpy.types.WindowManager]]:
            return paired(self.attachment.bound(identity), rooted(bpy.types.WindowManager, bpy.context))

        def started() -> Outcome[Option[float]]:
            return session().bind(lambda pair: Ok(None) if pair[0].stored(pair[1]) else self.loaded(identity, *pair)).map(lambda _: NOTHING)

        return (
            self.attachment,
            self.ownership,
            UnitHandler(handlers=bpy.app.handlers.load_post, body=lambda: session().bind(lambda pair: self.loaded(identity, *pair))),
            UnitHandler(handlers=bpy.app.handlers.save_pre, body=lambda: session().bind(lambda pair: self.saved(identity, *pair))),
            Timer(body=started),
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def owner_uid(host: Holder, /) -> int:
    """Returns the owning data-block's `session_uid` for cache keying without `as_pointer()`."""
    match host:
        case bpy.types.ID():
            return host.session_uid
        case bpy.types.bpy_struct(id_data=bpy.types.ID() as owner):
            return owner.session_uid
        case _:
            return 0


@lru_cache(maxsize=512)
def decode_cached[T](decoder: msgspec.msgpack.Decoder[T], _owner_uid_key: int, data: bytes) -> T:
    """Decodes an immutable reference-free MessagePack record once per `(decoder, owner_uid, raw_bytes)`."""
    return decoder.decode(data)


def refused_type(kind: type) -> object:
    """Raises the type error msgspec reports as a validation error at decode and an unsupported type at encode."""
    raise TypeError(kind)


def id_property(host: Holder, name: str, value: Option[Mapping[str, object]]) -> Result[object, TypeError | ReferenceError]:
    """Sets or pops one ID property under a single `try/except (TypeError, ReferenceError)` boundary."""
    try:
        match value:
            case Some(held):
                host[name] = held
                return Ok(held)
            case _:
                return Ok(host.pop(name, None))
    except (TypeError, ReferenceError) as error:
        return Error(error)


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

__all__ = ["Attached", "Attachment", "Collector", "Holder", "Host", "LogPreferences", "Recovery", "RetentionSettings", "Stored", "TextRecord"]
