"""Registration bands, typed handler union, callback lifetimes, manual maps, preset paths, and extension registries."""

from abc import abstractmethod
from collections.abc import Callable, Generator, Iterable, Mapping
from contextlib import AbstractContextManager, contextmanager, ExitStack
from dataclasses import dataclass, field
from functools import partial
import graphlib
from inspect import getattr_static
from itertools import chain
from threading import Event
from types import MappingProxyType
from typing import ClassVar, Final, NoReturn, override, Protocol, runtime_checkable, TypeIs

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import Block, seq
from expression.extra.result import catch
import msgspec

from rasm.records.faults import Fault, Faults, Outcome, Reason

from ...errors import HostReason, rendered
from ..rna.paths import root_in, Struct
from ..rna.properties import annotated, group_target, hosted_annotations, needs_hosting, scoped_group_name, subclass
from .acquisitions import Acquisition, Classes, Handlers, Tier
from .events import runtime
from .identity import Identity
from .registries import ManualMap, mapped

# --- [TYPES] ----------------------------------------------------------------------------


type RegistrableStruct = (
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
)
type RegistrableClass = type[RegistrableStruct]
type Declaration = Registrable | AppHandler | Subscription | Timer
type Acquisitions = tuple[Declaration | type | tuple[Tier, Acquisition], ...]
type Declarations = tuple[Declaration | Gathering | type | tuple[Tier, Acquisition], ...]
type Answer = Acquisitions | Outcome[Acquisitions] | AbstractContextManager[Acquisitions | Outcome[Acquisitions]]


@runtime_checkable
class Registrable(Protocol):
    """Row building its acquisitions under extension identity."""

    def acquisitions(self, identity: Identity, /) -> Answer:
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

    def gathered(self, identity: Identity, declared: "tuple[Declaration | Gathering, ...]", /) -> Answer:
        """Builds acquisitions over the declarations of every other row, in build order."""


# --- [CONSTANTS] ------------------------------------------------------------------------

EAGER: Final = (Tier.GROUPS, Tier.ATTACHMENTS, Tier.RESOURCES)
BANDS: Final[Mapping[type, Tier]] = MappingProxyType({
    bpy.types.PropertyGroup: Tier.GROUPS,
    bpy.types.AddonPreferences: Tier.PREFERENCES,
    bpy.types.KeyConfigPreferences: Tier.PREFERENCES,
    bpy.types.Operator: Tier.OPERATORS,
    bpy.types.Macro: Tier.OPERATORS,
    bpy.types.bpy_struct: Tier.INTERFACE,
})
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

        def called(*arguments: object) -> None:
            identity.telemetry.faulted(
                catch(self._called, exception=Exception)(identity, arguments).map_error(
                    lambda error: Fault.of(HostReason.REFUSED, type(self).__name__, error) if isinstance(error, Exception) else error
                )
            )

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

        def notified() -> None:
            identity.telemetry.faulted(self.body())

        def subscribed() -> Outcome[None]:
            bpy.msgbus.subscribe_rna(key=(self.owner, self.setting.identifier), owner=owner, args=(), notify=notified)  # ty: ignore[invalid-argument-type]
            return Ok(None)

        with ExitStack() as stack:
            stack.callback(bpy.msgbus.clear_by_owner, owner)
            identity.telemetry.faulted(subscribed())
            yield stack.enter_context(UnitHandler(handlers=bpy.app.handlers.load_post, body=subscribed).held(identity))


class Timer(msgspec.Struct, frozen=True, kw_only=True):
    """Main-loop work returning next interval, Nothing to stop, idle in background mode."""

    tier: ClassVar[Tier] = Tier.TIMERS
    body: Callable[[], Outcome[Option[float]]]
    first_interval: float = 0.0

    @contextmanager
    def held(self, identity: Identity, /) -> Generator[Outcome[None]]:
        """Holds the persistent timer until it stops or scope exits."""
        body = identity.telemetry.reported(self.body)

        def ticked() -> float | None:
            return body().bind(lambda interval: interval).to_optional()

        def stopped() -> None:
            seq.iter(bpy.app.timers.unregister)(Some(ticked).filter(bpy.app.timers.is_registered).to_list())

        with ExitStack() as stack:
            bpy.app.timers.register(ticked, first_interval=self.first_interval, persistent=True)
            stack.callback(stopped)
            yield Ok(None)


class Startup(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Work run after every file load, and on the first main-loop pass after registration unless a load ran it first."""

    body: Callable[[], Outcome[None]]

    def acquisitions(self, _identity: Identity, /) -> tuple[AppHandler | Timer, ...]:
        """Builds the `load_post` handler and the one-shot timer sharing this registration's load mark."""
        loaded = Event()

        def reloaded() -> Outcome[None]:
            loaded.set()
            return self.body()

        def once() -> Outcome[Option[float]]:
            return (Ok(None) if loaded.is_set() else self.body()).map(lambda _: NOTHING)

        return UnitHandler(handlers=bpy.app.handlers.load_post, body=reloaded), Timer(body=once)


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

        def releasing() -> Outcome[None]:
            nonlocal value, suspended
            suspended, value = True, NOTHING
            content.close()
            return Ok(None)

        def reopened() -> Outcome[None]:
            nonlocal suspended
            suspended = False
            opened()
            return Ok(None)

        def refreshed() -> Outcome[None]:
            nonlocal value
            value = value.bind(lambda held: self.renewed.map(lambda renew: renew(held))).or_else(value)
            return Ok(None)

        handlers = bpy.app.handlers
        hooks = (
            (
                *((listeners, releasing) for listeners in (handlers.load_pre, handlers.undo_pre, handlers.redo_pre)),
                *((listeners, reopened) for listeners in (handlers.load_post, handlers.load_post_fail, handlers.undo_post, handlers.redo_post)),
            )
            if self.file_scoped
            else ((handlers.load_post, refreshed),)
            if self.renewed.is_some()
            else ()
        )
        with ExitStack() as stack:
            content = stack.enter_context(ExitStack())
            opened()
            self._readers[identity] = read
            stack.callback(self._readers.pop, identity)
            yield each(lambda hook: stack.enter_context(UnitHandler(handlers=hook[0], body=hook[1], scenes=lambda _identity, _scene: True).held(identity)), hooks)

    # --- [REGISTRATION]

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

    def __init__(self, package: str, rows: Declarations, /) -> None:
        """Holds the package `Identity.read` reads and the rows, with nothing registered."""
        self.package, self.rows, self._held = package, rows, ExitStack()

    def unregister(self) -> None:
        """Releases this extension's native acquisitions."""
        self._held.close()

    @contextmanager
    def opened(self) -> Generator[Outcome[Identity]]:
        """Yields the acquired identity or registration faults, releasing acquisitions in reverse at scope exit."""

        def merged() -> None:
            seq.iter(lambda manager: manager.keyconfigs.update(keep_properties=True))(root_in(bpy.types.WindowManager, bpy.context).to_list())

        def registered(stack: ExitStack, identity: Identity) -> Outcome[None]:
            """Enters keymap merge, band stacks, optional manual map, and all rows."""
            scoped_groups: dict[type[bpy.types.PropertyGroup], type[bpy.types.PropertyGroup]] = {}

            def opened(band: Tier) -> Outcome[None]:
                pending = pairs[band]
                fresh = tuple(acquisition for acquisition, done in pending.items() if not done)
                return entered(identity, stacks[band], fresh, scoped_groups=scoped_groups).map(lambda _: pending.update(dict.fromkeys(fresh, True)))

            def managed(answer: Answer, /) -> TypeIs[AbstractContextManager[Acquisitions | Outcome[Acquisitions]]]:
                return isinstance(answer, AbstractContextManager)

            def declared(declaration: Declaration | Gathering, answer: Answer) -> Outcome[Acquisitions]:
                declarations.append(declaration)
                held = stack.enter_context(answer) if managed(answer) else answer
                return held if isinstance(held, Ok | Error) else Ok(held)

            def built(row: Declaration | Gathering | type | tuple[Tier, Acquisition]) -> Outcome[None]:
                answer: Callable[[], Answer]
                match row:
                    case type() as cls:
                        return (
                            Block
                            .of_seq(cls.__mro__)
                            .choose(lambda base: option.of_optional(BANDS.get(base)))
                            .try_head()
                            .to_result_with(partial(Fault.of, Reason.ABSENT, cls, member="registrable host base"))
                            .map(lambda band: pairs[band].setdefault(cls, False))
                            .map(lambda _: None)
                        )
                    case _ if row in declarations:
                        return Ok(None)
                    case AppHandler() | Subscription() | Timer() as event:
                        answer = lambda: ((event.tier, event.held(identity)),)
                    case Gathering() as gathering:
                        answer = lambda: gathering.gathered(identity, tuple(declarations))
                    case Registrable() as registrable:
                        answer = partial(registrable.acquisitions, identity)
                    case band, acquisition:
                        pairs[band].setdefault(acquisition, False)
                        return Ok(None)
                return each(built, prerequisites_of(row)).bind(lambda _: each(opened, EAGER)).bind(lambda _: declared(row, answer())).bind(partial(each, built)).bind(lambda _: each(opened, EAGER))

            stack.callback(merged)
            stacks = {band: stack.enter_context(ExitStack()) for band in Tier}
            declarations: list[Declaration | Gathering] = []
            pairs: dict[Tier, dict[Acquisition, bool]] = {band: {} for band in Tier}
            manual_rows: tuple[Declaration, ...] = tuple(ManualMap(hook=partial(mapped, identity, website), subject=website) for website in option.of_optional(identity.manifest.website).to_list())
            prereqs = chain.from_iterable(map(prerequisites_of, self.rows))
            return each(built, (*manual_rows, *prereqs, *sorted(self.rows, key=lambda row: isinstance(row, Gathering)))).bind(lambda _: each(opened, Tier))

        with ExitStack() as stack:
            yield Identity.read(self.package).bind(
                lambda identity: (
                    catch(stack.enter_context, exception=OSError)(identity.telemetry)
                    .map_error(partial(Fault.of, Reason.UNWRITABLE, identity.folder))
                    .map(lambda _: stack.enter_context(identity.scheduler))
                    .bind(lambda _: registered(stack, identity))
                    .map(lambda _: identity)
                )
            )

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


def is_registrable(cls: type, /) -> TypeIs[RegistrableClass]:
    """Narrows a class type to Blender's `register_class` union."""
    return issubclass(cls, (RegistrableStruct.__value__, bpy.types.Macro, bpy.types.KeyConfigPreferences))


def needs_remapping(cls: type, registry: Mapping[type[bpy.types.PropertyGroup], type[bpy.types.PropertyGroup]], /) -> bool:
    """Whether any pointer or collection property on `cls` names a property group mapped to a derived class in `registry`."""
    return any(registry.get(pointed, pointed) is not pointed for prop in annotated(cls).values() if (pointed := group_target(prop)) is not None)


def entered(
    identity: Identity, stack: ExitStack, acquisitions: tuple[Acquisition, ...], /, *, scoped_groups: dict[type[bpy.types.PropertyGroup], type[bpy.types.PropertyGroup]] | None = None
) -> Outcome[None]:
    """Registers a band's classes after the pointer targets and parent panels they name, then its managers and deferred builds."""
    registry = {} if scoped_groups is None else scoped_groups
    classes = tuple(acquisition for acquisition in acquisitions if isinstance(acquisition, type) and issubclass(acquisition, bpy.types.bpy_struct))
    panels = {getattr_static(panel, "bl_idname", panel.__name__): panel for panel in classes if issubclass(panel, bpy.types.Panel)}
    targets = {
        cls: {*(pointed for prop in annotated(cls).values() if (pointed := group_target(prop)) in classes), *(panels[name] for name in panels.keys() & {getattr_static(cls, "bl_parent_id", None)})}
        for cls in classes
    }
    return (
        catch(tuple, exception=graphlib.CycleError)(graphlib.TopologicalSorter({cls: held & targets.keys() for cls, held in targets.items()}).static_order())
        .map_error(partial(Fault.of, HostReason.UNREGISTERED, ", ".join(cls.__name__ for cls in classes)))
        .bind(lambda order: each(partial(registered_item, identity, stack, registry), (*order, *(acquisition for acquisition in acquisitions if acquisition not in classes))))
    )


def prepared_class(identity: Identity, cls: type, registry: dict[type[bpy.types.PropertyGroup], type[bpy.types.PropertyGroup]], /) -> Option[tuple[RegistrableClass, str]]:
    """Prepares a registrable class without mutating `__name__` or `__annotations__` in place, returning Nothing when already covered."""
    name = cls.__name__
    remapped = needs_remapping(cls, registry)
    match cls:
        case _ if issubclass(cls, bpy.types.PropertyGroup):
            if cls in registry:
                return NOTHING
            identity_prefix = identity.manifest.id.upper() + "_"
            scoped_name = name if name.startswith(identity_prefix) else scoped_group_name(identity, cls)
        case _:
            scoped_name = name
    prepared = subclass(cls, scoped_name, hosted_annotations(cls, remap=registry)) if scoped_name != name or remapped or (not issubclass(cls, bpy.types.PropertyGroup) and needs_hosting(cls)) else cls
    return Some((prepared, name)) if is_registrable(prepared) else NOTHING


def registered_item(identity: Identity, stack: ExitStack, registry: dict[type[bpy.types.PropertyGroup], type[bpy.types.PropertyGroup]], acquisition: Acquisition, /) -> Outcome[None]:
    """Registers a prepared class and pushes its release, enters a manager, or registers deferred classes."""
    match acquisition:
        case type() as cls:
            match prepared_class(identity, cls, registry):
                case Some((target, named)):
                    pass
                case _:
                    return Ok(None) if issubclass(cls, bpy.types.PropertyGroup) and cls in registry else Error(Fault.of(HostReason.UNREGISTERED, cls.__name__, member="registrable class"))

            def released() -> None:
                if "bl_rna" in vars(target):
                    bpy.utils.unregister_class(target)

            if "bl_rna" not in vars(target):
                stack.callback(released)
            try:
                bpy.utils.register_class(target)
            except (ValueError, RuntimeError, AttributeError) as error:
                return Error(Fault.of(HostReason.UNREGISTERED, named, error))
            if issubclass(cls, bpy.types.PropertyGroup) and issubclass(target, bpy.types.PropertyGroup):
                registry[cls] = target
                registry[target] = target
            return Ok(None)
        case Classes(build=build):
            return build().bind(lambda classes: entered(identity, stack, classes, scoped_groups=registry))
        case manager:
            return stack.enter_context(manager)


def each[T](step: Callable[[T], Outcome[None]], items: Iterable[T], /) -> Outcome[None]:
    """Runs step over items in order until the first refusal."""
    return next((result for item in items if (result := step(item)).is_error()), Ok(None))
