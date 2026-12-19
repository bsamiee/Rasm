"""Registration bands, typed handler union, callback lifetimes, manual maps, preset paths, and extension registries."""

from abc import abstractmethod
from collections.abc import Callable, Generator, Iterable
from contextlib import AbstractContextManager, contextmanager, ExitStack
from dataclasses import dataclass, field
from functools import partial
import graphlib
from inspect import getattr_static
from itertools import chain
from typing import ClassVar, NoReturn, override, Protocol, runtime_checkable, TypeIs

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec

from rasm.records.faults import Fault, Faults, Outcome, Reason

from ...commands.native import operator_type
from ...errors import attempt, HostReason, rendered
from ..rna.paths import root_in, Struct
from ..rna.properties import annotated, group_target, hosted_annotations, needs_hosting, scoped_group_name, subclass
from .acquisitions import Acquisition, Classes, FILE_CHANGED, FILE_CHANGING, Handlers, scoped, Tier, timed
from .events import runtime
from .identity import Identity
from .registries import ManualMap, mapped

# --- [TYPES] ----------------------------------------------------------------------------


type _RegistrableClass = type[
    bpy.types.Panel
    | bpy.types.UIList
    | bpy.types.Menu
    | bpy.types.Header
    | bpy.types.Operator
    | bpy.types.KeyingSetInfo
    | bpy.types.RenderEngine
    | bpy.types.AssetShelf
    | bpy.types.FileHandler
    | bpy.types.PropertyGroup
    | bpy.types.AddonPreferences
    | bpy.types.NodeTree
    | bpy.types.Node
    | bpy.types.NodeSocket
    | bpy.types.Gizmo
    | bpy.types.GizmoGroup
]
type Declaration = Registrable | AppHandler | Subscription | Timer
type Acquisitions = tuple[Declaration | type | tuple[Tier, Acquisition], ...]
type RegistrationRow = Declaration | Gathering | type | tuple[Tier, Acquisition]
type _Answer = Acquisitions | Outcome[Acquisitions] | AbstractContextManager[Acquisitions | Outcome[Acquisitions]]


@runtime_checkable
class Registrable(Protocol):
    """Row building its acquisitions under extension identity."""

    def acquisitions(self, identity: Identity, /) -> _Answer:
        """Builds acquisitions under the extension identity, directly or yielded by a construction scope."""


@runtime_checkable
class Dependent(Protocol):
    """Row whose build reads declarations the scope builds before every row."""

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Declarations built before dependent rows build."""


@runtime_checkable
class Gathering(Protocol):
    """Row building its acquisitions over every declaration the scope built before it."""

    def gathered(self, identity: Identity, declared: "tuple[Declaration | Gathering, ...]", /) -> _Answer:
        """Builds acquisitions over the declarations of every other row, in build order."""


# --- [CONSTANTS] ------------------------------------------------------------------------

_EAGER = (Tier.GROUPS, Tier.ATTACHMENTS, Tier.RESOURCES)
_BANDS: dict[type, Tier] = {
    bpy.types.PropertyGroup: Tier.GROUPS,
    bpy.types.AddonPreferences: Tier.PREFERENCES,
    bpy.types.KeyConfigPreferences: Tier.PREFERENCES,
    bpy.types.Operator: Tier.OPERATORS,
    bpy.types.Macro: Tier.OPERATORS,
    bpy.types.bpy_struct: Tier.INTERFACE,
}

# --- [MODELS] ---------------------------------------------------------------------------


class AppHandler(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Shared lifecycle of a persistent `bpy.app.handlers` listener."""

    tier: ClassVar[Tier] = Tier.APP_HANDLERS
    handlers: Handlers

    @abstractmethod
    def _called(self, identity: Identity, arguments: tuple[object, ...], /) -> Outcome[None] | None:
        """Invokes the typed handler callback over host arguments."""

    @contextmanager
    def held(self, identity: Identity, /) -> Generator[Outcome[None]]:
        """Joins the persistent dispatcher until scope exit."""
        called = _listener(identity, self, lambda *arguments: self._called(identity, arguments))
        with identity.listeners.joined(self.handlers, called):
            yield Ok(None)


class SceneHandler(AppHandler, frozen=True, kw_only=True, eq=False):
    """Typed handler receiving `(bpy.types.Scene,)` subject to the scene policy."""

    body: Callable[[bpy.types.Scene], Outcome[None]]
    scenes: Callable[[Identity, bpy.types.Scene], bool] = lambda identity, scene: not runtime(identity, scene)

    @override
    def _called(self, identity: Identity, arguments: tuple[object, ...], /) -> Outcome[None] | None:
        match arguments:
            case (bpy.types.Scene() as scene, *_) if self.scenes(identity, scene):
                return self.body(scene)
            case _:
                return None


class DepsgraphHandler(AppHandler, frozen=True, kw_only=True, eq=False):
    """Typed handler receiving `(bpy.types.Scene, bpy.types.Depsgraph)` subject to the scene policy."""

    body: Callable[[bpy.types.Scene, bpy.types.Depsgraph], Outcome[None]]
    scenes: Callable[[Identity, bpy.types.Scene], bool] = lambda identity, scene: not runtime(identity, scene)

    @override
    def _called(self, identity: Identity, arguments: tuple[object, ...], /) -> Outcome[None] | None:
        match arguments:
            case (bpy.types.Scene() as scene, bpy.types.Depsgraph() as depsgraph, *_) if self.scenes(identity, scene):
                return self.body(scene, depsgraph)
            case _:
                return None


class FileHandlerHook(AppHandler, frozen=True, kw_only=True, eq=False):
    """Typed handler receiving `(str,)` file path or status string from load, save, or render-stats hooks."""

    body: Callable[[str], Outcome[None]]

    @override
    def _called(self, _identity: Identity, arguments: tuple[object, ...], /) -> Outcome[None] | None:
        match arguments:
            case (str(path), *_):
                return self.body(path)
            case _:
                return self.body("")


class ImportHandler(AppHandler, frozen=True, kw_only=True, eq=False):
    """Typed handler receiving `(bpy.types.BlendImportContext,)` from blend import hooks."""

    body: Callable[[bpy.types.BlendImportContext], Outcome[None]]

    @override
    def _called(self, _identity: Identity, arguments: tuple[object, ...], /) -> Outcome[None] | None:
        match arguments:
            case (bpy.types.BlendImportContext() as context, *_):
                return self.body(context)
            case _:
                return None


class UnitHandler(AppHandler, frozen=True, kw_only=True, eq=False):
    """Typed zero-argument handler discarding any host event arguments."""

    body: Callable[[], Outcome[None]]
    scenes: Callable[[Identity, bpy.types.Scene], bool] = lambda identity, scene: not runtime(identity, scene)

    @override
    def _called(self, identity: Identity, arguments: tuple[object, ...], /) -> Outcome[None] | None:
        match arguments:
            case (bpy.types.Scene() as scene, *_) if not self.scenes(identity, scene):
                return None
            case _:
                return self.body()


class ExitHandler(AppHandler, frozen=True, kw_only=True, eq=False):
    """Runs before Blender closes jobs and file data, receiving its save-on-exit mode."""

    handlers: Handlers = msgspec.field(default_factory=lambda: bpy.app.handlers.exit_pre)
    body: Callable[[bool], Outcome[None]]

    @override
    def _called(self, _identity: Identity, arguments: tuple[object, ...], /) -> Outcome[None] | None:
        match arguments:
            case (bool(save), *_):
                return self.body(save)
            case _:
                return None


class Subscription(msgspec.Struct, frozen=True, kw_only=True):
    """Msgbus callback on one owner type property, subscribed again after every file load clears the bus."""

    tier: ClassVar[Tier] = Tier.SUBSCRIPTIONS
    owner: type[Struct]
    setting: bpy.types.Property
    body: Callable[[], Outcome[None]]

    @contextmanager
    def held(self, identity: Identity, /) -> Generator[Outcome[None]]:
        """Holds the subscription under its own msgbus owner until scope exit."""
        owner = object()
        notified = _listener(identity, self, self.body)

        def subscribed() -> None:
            bpy.msgbus.subscribe_rna(key=(self.owner, self.setting.identifier), owner=owner, args=(), notify=notified)  # ty: ignore[invalid-argument-type]

        def renewed(*_: object) -> None:
            bpy.msgbus.clear_by_owner(owner)
            subscribed()

        with ExitStack() as stack:
            held = stack.enter_context(scoped(self.setting.identifier, subscribed, lambda _: bpy.msgbus.clear_by_owner(owner), exception=TypeError))
            yield held.map(lambda _: identity.listeners.attached(stack, _listener(identity, self, renewed), bpy.app.handlers.load_post))


class Timer(msgspec.Struct, frozen=True, kw_only=True):
    """Main-loop work returning next interval, Nothing to stop, idle in background mode."""

    tier: ClassVar[Tier] = Tier.TIMERS
    body: Callable[[], Outcome[Option[float]]]
    first_interval: float = 0.0

    @contextmanager
    def held(self, identity: Identity, /) -> Generator[Outcome[None]]:
        """Holds the persistent timer until it stops or scope exits."""
        with ExitStack() as stack:
            timed(stack, lambda: identity.telemetry.settled(attempt(type(self).__name__, self.body).bind(lambda result: result)).bind(lambda interval: interval).to_optional(), self.first_interval)
            yield Ok(None)


class Startup(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Work run after every file load, and on the first main-loop pass after registration unless a load ran it first."""

    body: Callable[[], Outcome[None]]

    def acquisitions(self, _identity: Identity, /) -> tuple[AppHandler | Timer, ...]:
        """Builds the `load_post` handler and the one-shot timer sharing this registration's load mark."""
        loaded = False

        def reloaded() -> Outcome[None]:
            nonlocal loaded
            loaded = True
            return self.body()

        return UnitHandler(handlers=bpy.app.handlers.load_post, body=reloaded), Timer(body=lambda: (Ok(None) if loaded else self.body()).map(lambda _: NOTHING))


# --- [SERVICES] -------------------------------------------------------------------------


@dataclass(eq=False, slots=True, kw_only=True)
class Resource[T]:
    """One resource per enabled extension, with optional file ownership."""

    # --- [STATE]

    made: Callable[[Identity], AbstractContextManager[T]]
    renewed: Option[Callable[[T], T]] = NOTHING
    file_scoped: bool = False
    prerequisites: tuple[Declaration, ...] = ()
    _readers: dict[Identity, Callable[[], Option[T]]] = field(default_factory=dict, init=False)

    # --- [VALUES]

    def __getitem__(self, identity: Identity, /) -> T:
        """Returns the value held by this registration."""
        match self.get(identity):
            case Some(value):
                return value
            case _:
                raise KeyError(identity)

    def get(self, identity: Identity, /) -> Option[T]:
        """Returns the registration's value, Nothing outside its resource scope."""
        return option.of_optional(self._readers.get(identity)).bind(lambda read: read())

    # --- [LIFECYCLE]

    @contextmanager
    def held(self, identity: Identity, /) -> Generator[Outcome[None]]:
        """Owns acquisition and release through disable or a native file transition."""
        value: Option[T] = NOTHING
        suspended = False

        def opened() -> None:
            nonlocal value
            if value.is_none() and (not self.file_scoped or (not suspended and hasattr(bpy.data, "filepath"))):
                value = Some(content.enter_context(self.made(identity)))

        def read() -> Option[T]:
            opened()
            return value

        def releasing(*_: object) -> None:
            nonlocal value, suspended
            suspended, value = True, NOTHING
            content.close()

        def reopening(*_: object) -> None:
            nonlocal suspended
            suspended = False
            opened()

        with ExitStack() as stack:
            content = stack.enter_context(ExitStack())
            opened()
            self._readers[identity] = read
            stack.callback(self._readers.pop, identity)
            if self.file_scoped:
                identity.listeners.attached(stack, _listener(identity, self, releasing), *FILE_CHANGING)
                identity.listeners.attached(stack, _listener(identity, self, reopening), *FILE_CHANGED)
            elif isinstance(self.renewed, Some):
                renew = self.renewed.value

                def refreshed(*_: object) -> None:
                    nonlocal value
                    value = value.map(renew)

                identity.listeners.attached(stack, _listener(identity, self, refreshed), bpy.app.handlers.load_post)
            yield Ok(None)

    def acquisitions(self, identity: Identity, /) -> Acquisitions:
        """Builds the resource scope."""
        return ((Tier.RESOURCES, self.held(identity)),)


class Registration:
    """Register and unregister callbacks of one extension over its rows, rebuilt on each registration.

    Prerequisites precede their rows, resources are held once built, and gathering rows build last.
    Equal declarations build once, each class acquires in the band of its host base, and a manifest website registers a `ManualMap` over the extension.
    Host registration raises rendered faults after partial acquisitions release; scoped registration returns typed faults.
    """

    __slots__ = ("_held", "package", "rows")

    def __init__(self, package: str, rows: tuple[RegistrationRow, ...], /) -> None:
        """Holds the package `Identity.read` reads and the rows, with nothing registered."""
        self.package, self.rows, self._held = package, rows, ExitStack()

    def unregister(self) -> None:
        """Releases this extension's native acquisitions."""
        self._held.close()

    @contextmanager
    def opened(self) -> Generator[Outcome[Identity]]:
        """Yields the acquired identity or registration faults, releasing acquisitions in reverse at scope exit."""
        with ExitStack() as stack:

            def acquired(identity: Identity) -> Outcome[Identity]:
                return (
                    catch(stack.enter_context, exception=OSError)(identity.telemetry)
                    .map_error(partial(Fault.of, Reason.UNWRITABLE, identity.folder))
                    .map(lambda _: stack.enter_context(identity.scheduler))
                    .bind(lambda _: self._installed(stack, identity))
                    .map(lambda _: identity)
                )

            result = Identity.read(self.package).bind(acquired)
            if result.is_error():
                stack.close()
            yield result

    def _installed(self, stack: ExitStack, identity: Identity, /) -> Outcome[None]:
        def merged() -> None:
            for manager in root_in(bpy.types.WindowManager, bpy.context).to_list():
                manager.keyconfigs.update(keep_properties=True)

        stack.callback(merged)
        scopes = {band: stack.enter_context(ExitStack()) for band in Tier}
        pending: dict[Tier, list[Acquisition]] = {band: [] for band in Tier}
        installed = dict.fromkeys(Tier, 0)
        groups: dict[type[bpy.types.PropertyGroup], type[bpy.types.PropertyGroup]] = {}
        declared: list[Declaration | Gathering] = []
        building: set[int] = set()

        def acquired(band: Tier) -> Outcome[None]:
            items = pending[band]
            limit = len(items)
            return entered(identity, scopes[band], tuple(items[installed[band] :]), scoped_groups=groups).map(lambda _: installed.update({band: limit}))

        def queued(band: Tier, item: Acquisition) -> Outcome[None]:
            items = pending[band]
            if item not in items:
                items.append(item)
            return Ok(None)

        def built(row: RegistrationRow) -> Outcome[None]:
            if _tiered(row):
                return queued(*row)
            match row:
                case type() as cls:
                    band = next((_BANDS[base] for base in cls.__mro__ if base in _BANDS), None)
                    return queued(band, cls) if band is not None else Error(Fault.of(Reason.ABSENT, cls, member="registrable host base"))
                case _ if row in declared:
                    return Ok(None)
                case _ if id(row) in building:
                    return Error(Fault.of(HostReason.UNREGISTERED, type(row).__name__, member="cyclic declaration prerequisites"))
                case _:
                    building.add(id(row))
                    try:
                        return each(built, prerequisites_of(row)).bind(lambda _: each(acquired, _EAGER)).bind(lambda _: expanded(row))
                    finally:
                        building.remove(id(row))

        def expanded(row: Declaration | Gathering) -> Outcome[None]:
            match row:
                case AppHandler() | Subscription() | Timer() as event:
                    answer: _Answer = ((event.tier, event.held(identity)),)
                case Gathering() as gathering:
                    answer = gathering.gathered(identity, tuple(declared))
                case Registrable() as registrable:
                    answer = registrable.acquisitions(identity)

            declared.append(row)
            held = stack.enter_context(answer) if _managed(answer) else answer
            rows: Outcome[Acquisitions] = Ok(held) if isinstance(held, tuple) else held
            return rows.bind(lambda items: each(built, items)).bind(lambda _: each(acquired, _EAGER))

        manual = option.of_optional(identity.manifest.website).map(lambda url: ManualMap(hook=partial(mapped, identity, url), subject=url))
        classes = tuple(row for row in self.rows if isinstance(row, type))
        rows = sorted((row for row in self.rows if not isinstance(row, type)), key=lambda row: isinstance(row, Gathering))
        prerequisites = chain.from_iterable(map(prerequisites_of, rows))
        return each(built, (*classes, *manual.to_list(), *prerequisites, *rows)).bind(lambda _: each(acquired, Tier))

    def register(self) -> None:
        """Holds the acquired scope until unregister, raising rendered registration faults after cleanup."""

        def refused(faults: Faults) -> NoReturn:
            raise RuntimeError("\n".join(text for _, text in rendered(faults)))

        with ExitStack() as stack:
            stack.enter_context(self.opened()).map(lambda _: self._held.push(stack.pop_all())).default_with(refused)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [ROWS]


def acquired_rows(rows: Iterable[object]) -> tuple[Declaration, ...]:
    """Returns prerequisites of rows that register nothing, then the rows that register."""
    held = tuple(rows)
    return (
        *(declaration for row in held if isinstance(row, Dependent) and not isinstance(row, Registrable) for declaration in row.prerequisites),
        *(row for row in held if isinstance(row, Registrable)),
    )


def prerequisites_of(row: object, /) -> tuple[Declaration, ...]:
    """Declarations a dependent row reads, none for any other row."""
    return row.prerequisites if isinstance(row, Dependent) else ()


# --- [CLASSES]


def _tiered(row: RegistrationRow, /) -> TypeIs[tuple[Tier, Acquisition]]:
    return isinstance(row, tuple)


def _managed(answer: _Answer, /) -> TypeIs[AbstractContextManager[Acquisitions | Outcome[Acquisitions]]]:
    return isinstance(answer, AbstractContextManager)


def _registrable(cls: type, /) -> TypeIs[_RegistrableClass]:
    return issubclass(cls, (_RegistrableClass.__value__.__args__[0], bpy.types.Macro, bpy.types.KeyConfigPreferences, bpy.types.USDHook, bpy.types.NodeTreeInterfaceSocket))


def entered(
    identity: Identity, stack: ExitStack, acquisitions: tuple[Acquisition, ...], /, *, scoped_groups: dict[type[bpy.types.PropertyGroup], type[bpy.types.PropertyGroup]] | None = None
) -> Outcome[None]:
    """Registers a band's classes after the pointer targets and parent panels they name, then its managers and deferred builds."""
    groups = {} if scoped_groups is None else scoped_groups
    classes = frozenset(item for item in acquisitions if isinstance(item, type))
    panels = {getattr_static(panel, "bl_idname", panel.__name__): panel for panel in acquisitions if isinstance(panel, type) and issubclass(panel, bpy.types.Panel)}

    def needs(cls: type) -> tuple[type, ...]:
        parent = panels.get(getattr_static(cls, "bl_parent_id", None))
        return (*(pointed for prop in annotated(cls).values() if (pointed := group_target(prop)) is not None and pointed in classes), *((parent,) if parent is not None else ()))

    def installed(item: Acquisition) -> Outcome[None]:
        match item:
            case type() as cls:
                return _registered_class(identity, stack, groups, cls)
            case Classes(build=build):
                return build().bind(lambda built: entered(identity, stack, built, scoped_groups=groups))
            case manager:
                return stack.enter_context(manager)

    graph = graphlib.TopologicalSorter({cls: needs(cls) for cls in acquisitions if isinstance(cls, type)})
    return (
        catch(tuple, exception=graphlib.CycleError)(graph.static_order())
        .map_error(lambda error: Fault.of(HostReason.UNREGISTERED, ", ".join(cls.__name__ for cls in acquisitions if isinstance(cls, type)), error))
        .bind(lambda order: each(installed, (*order, *(item for item in acquisitions if not isinstance(item, type)))))
    )


def _registered_class(identity: Identity, stack: ExitStack, groups: dict[type[bpy.types.PropertyGroup], type[bpy.types.PropertyGroup]], cls: type, /) -> Outcome[None]:
    name = cls.__name__
    if cls in groups:
        return Ok(None)
    scoped = scoped_group_name(identity, cls) if issubclass(cls, bpy.types.PropertyGroup) and not name.startswith(f"{identity.manifest.id.upper()}_") else name
    remapped = any(groups.get(pointed, pointed) is not pointed for prop in annotated(cls).values() if (pointed := group_target(prop)) is not None)
    target = subclass(cls, scoped, hosted_annotations(cls, remap=groups)) if scoped != name or remapped or (not issubclass(cls, bpy.types.PropertyGroup) and needs_hosting(cls)) else cls
    if not _registrable(target):
        return Error(Fault.of(HostReason.UNREGISTERED, name, member="registrable class"))

    def release() -> None:
        if "bl_rna" in vars(target):
            bpy.utils.unregister_class(target)

    try:
        if "bl_rna" not in vars(target):
            if issubclass(target, bpy.types.Operator | bpy.types.Macro) and operator_type(target.bl_idname).is_ok():
                return Error(Fault.of(HostReason.UNREGISTERED, name, member=target.bl_idname))
            stack.callback(release)
        bpy.utils.register_class(target)
    except (ValueError, RuntimeError, AttributeError) as error:
        return Error(Fault.of(HostReason.UNREGISTERED, name, error))

    if issubclass(cls, bpy.types.PropertyGroup) and issubclass(target, bpy.types.PropertyGroup):
        groups.update({cls: target, target: target})
    return Ok(None)


def _listener[**P](identity: Identity, subject: object, body: Callable[P, Outcome[None] | None], /) -> Callable[P, None]:
    def called(*args: P.args, **kwargs: P.kwargs) -> None:
        result = attempt(type(subject).__name__, partial(body, *args, **kwargs))
        identity.telemetry.faulted(result.bind(lambda answer: Ok(None) if answer is None else answer))

    return called


def each[T](step: Callable[[T], Outcome[None]], items: Iterable[T], /) -> Outcome[None]:
    """Runs step over items in order until the first refusal."""
    return next((result for item in items if (result := step(item)).is_error()), Ok(None))
