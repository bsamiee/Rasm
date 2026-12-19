"""Registration bands, typed handler union, callback lifetimes, manual maps, preset paths, and extension registries."""

from abc import abstractmethod
from base64 import b64decode
from collections import deque
from collections.abc import Callable, Generator, Iterable, Mapping
from contextlib import AbstractContextManager, contextmanager, ExitStack, nullcontext
from dataclasses import dataclass, field
from enum import auto, Enum
from functools import partial, reduce
import graphlib
from itertools import chain, starmap
from pathlib import Path
import sys
from threading import Event
from types import MappingProxyType
from typing import ClassVar, Final, NoReturn, override, Protocol, runtime_checkable, TypeIs

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import Block, seq
from expression.extra.result import catch
import msgspec

from rasm.records import Fault, Faults, Outcome, Reason

from ...errors import HostReason, rendered
from ..ids.ids import invalidate_handles
from ..rna.paths import rna_definition, root_in, Struct
from ..rna.properties import annotated, hosted_annotations, needs_hosting, scoped_group_name, subclass
from .events import runtime
from .identity import Identity, Key

# --- [TYPES] ----------------------------------------------------------------------------


class Tier(Enum):
    """Acquisition order, with resources released in reverse."""

    GROUPS = auto()
    ATTACHMENTS = auto()
    RESOURCES = auto()
    PREFERENCES = auto()
    OPERATORS = auto()
    INTERFACE = auto()
    APPENDS = auto()
    KEYMAP_ITEMS = auto()
    DRAW_HANDLERS = auto()
    APP_HANDLERS = auto()
    SUBSCRIPTIONS = auto()
    TIMERS = auto()
    REGISTRIES = auto()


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
type Handler = SceneHandler | DepsgraphHandler | FileHandlerHook | ImportHandler | UnitHandler
type Acquisition = type | AbstractContextManager[Outcome[None]] | Classes
type Declaration = Registrable | Handler | Subscription | Timer
type Acquisitions = tuple[Declaration | type | tuple[Tier, Acquisition], ...]
type Declarations = tuple[Declaration | Gathering | type | tuple[Tier, Acquisition], ...]
type Answer = Acquisitions | Outcome[Acquisitions] | AbstractContextManager[Acquisitions | Outcome[Acquisitions]]


class Dispatcher(Protocol):
    """Receives the full argument list of its Blender handler."""

    def __call__(self, *arguments: object) -> None:
        """Dispatches the host event."""


class Handlers(Protocol):
    """`bpy.app.handlers` list a dispatcher accepting every host argument joins and leaves."""

    def append(self, dispatcher: Dispatcher, /) -> None:
        """Joins the dispatcher to the host's calls."""

    def remove(self, dispatcher: Dispatcher, /) -> None:
        """Drops the dispatcher from the host's calls."""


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
REGISTRABLE_BASES: Final = (
    bpy.types.Panel,
    bpy.types.UIList,
    bpy.types.Menu,
    bpy.types.Header,
    bpy.types.Operator,
    bpy.types.KeyingSetInfo,
    bpy.types.RenderEngine,
    bpy.types.AssetShelf,
    bpy.types.FileHandler,
    bpy.types.PropertyGroup,
    bpy.types.AddonPreferences,
    bpy.types.NodeTree,
    bpy.types.Node,
    bpy.types.NodeSocket,
    bpy.types.Gizmo,
    bpy.types.GizmoGroup,
    bpy.types.Macro,
    bpy.types.KeyConfigPreferences,
)

# --- [MODELS] ---------------------------------------------------------------------------


@dataclass(frozen=True, slots=True, kw_only=True)
class Classes:
    """Deferred native classes, invoked in their acquisition band even when their factory also implements a context manager."""

    build: Callable[[], Outcome[tuple[type, ...]]]


class AppHandler(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Shared lifecycle of a persistent `bpy.app.handlers` listener."""

    tier: ClassVar[Tier] = Tier.APP_HANDLERS
    handlers: Handlers

    @abstractmethod
    def _dispatch(self, identity: Identity, arguments: tuple[object, ...], /) -> None:
        """Invokes the typed handler callback over host arguments."""

    @contextmanager
    def held(self, identity: Identity, /) -> Generator[Outcome[None]]:
        """Joins the persistent dispatcher until scope exit."""

        def called(*arguments: object) -> None:
            self._dispatch(identity, arguments)

        lists, key = DISPATCHERS[identity], id(self.handlers)

        def joined_calls() -> tuple[Dispatcher, list[Dispatcher]]:
            joined = list[Dispatcher]()

            def dispatcher(*arguments: object) -> None:
                """Runs each joined call in join order, skipping calls removed mid-pass."""
                seq.iter(lambda each: each(*arguments))(each for each in tuple(joined) if each in joined)

            bpy.app.handlers.persistent(dispatcher)
            self.handlers.append(dispatcher)
            return dispatcher, joined

        dispatched, calls = option.of_optional(lists.get(key)).default_with(joined_calls)
        lists[key] = (dispatched, calls)

        def left() -> None:
            """Drops the call, and removes the host dispatcher with the last call."""
            calls.remove(called)
            if not calls:
                self.handlers.remove(dispatched)
                del lists[key]

        with ExitStack() as stack:
            calls.append(called)
            stack.callback(left)
            yield Ok(None)


class SceneHandler(AppHandler, frozen=True, kw_only=True, eq=False):
    """Typed handler receiving `(bpy.types.Scene,)` subject to the scene policy."""

    body: Callable[[bpy.types.Scene], Outcome[None]]
    scenes: Callable[[Identity, bpy.types.Scene], bool] = lambda identity, scene: not runtime(identity, scene)

    @override
    def _dispatch(self, identity: Identity, arguments: tuple[object, ...], /) -> None:
        match arguments:
            case (bpy.types.Scene() as scene, *_) if self.scenes(identity, scene):
                identity.telemetry.faulted(self.body(scene))
            case _:
                pass


class DepsgraphHandler(AppHandler, frozen=True, kw_only=True, eq=False):
    """Typed handler receiving `(bpy.types.Scene, bpy.types.Depsgraph)` subject to the scene policy."""

    body: Callable[[bpy.types.Scene, bpy.types.Depsgraph], Outcome[None]]
    scenes: Callable[[Identity, bpy.types.Scene], bool] = lambda identity, scene: not runtime(identity, scene)

    @override
    def _dispatch(self, identity: Identity, arguments: tuple[object, ...], /) -> None:
        match arguments:
            case (bpy.types.Scene() as scene, bpy.types.Depsgraph() as depsgraph, *_) if self.scenes(identity, scene):
                identity.telemetry.faulted(self.body(scene, depsgraph))
            case _:
                pass


class FileHandlerHook(AppHandler, frozen=True, kw_only=True, eq=False):
    """Typed handler receiving `(str,)` file path or status string from load, save, or render-stats hooks."""

    body: Callable[[str], Outcome[None]]

    @override
    def _dispatch(self, identity: Identity, arguments: tuple[object, ...], /) -> None:
        match arguments:
            case (str(path), *_):
                identity.telemetry.faulted(self.body(path))
            case _:
                identity.telemetry.faulted(self.body(""))


class ImportHandler(AppHandler, frozen=True, kw_only=True, eq=False):
    """Typed handler receiving `(bpy.types.BlendImportContext,)` from blend import hooks."""

    body: Callable[[bpy.types.BlendImportContext], Outcome[None]]

    @override
    def _dispatch(self, identity: Identity, arguments: tuple[object, ...], /) -> None:
        match arguments:
            case (bpy.types.BlendImportContext() as context, *_):
                identity.telemetry.faulted(self.body(context))
            case _:
                pass


class UnitHandler(AppHandler, frozen=True, kw_only=True, eq=False):
    """Typed zero-argument handler discarding any host event arguments."""

    body: Callable[[], Outcome[None]]
    scenes: Callable[[Identity, bpy.types.Scene], bool] = lambda identity, scene: not runtime(identity, scene)

    @override
    def _dispatch(self, identity: Identity, arguments: tuple[object, ...], /) -> None:
        match arguments:
            case (bpy.types.Scene() as scene, *_) if not self.scenes(identity, scene):
                return
            case _:
                identity.telemetry.faulted(self.body())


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

    def acquisitions(self, _identity: Identity, /) -> tuple[Handler | Timer, ...]:
        """Builds the `load_post` handler and the one-shot timer sharing this registration's load mark."""
        loaded = Event()

        def reloaded() -> Outcome[None]:
            loaded.set()
            return self.body()

        def once() -> Outcome[Option[float]]:
            return (Ok(None) if loaded.is_set() else self.body()).map(lambda _: NOTHING)

        return UnitHandler(handlers=bpy.app.handlers.load_post, body=reloaded), Timer(body=once)


class Translations(msgspec.Struct, frozen=True, kw_only=True):
    """Interface text translations registered under extension package."""

    table: Mapping[str, Mapping[tuple[str, str], str]]

    def acquisitions(self, identity: Identity, /) -> Acquisitions:
        """Builds the registry acquisition holding the table under the extension package."""
        table = {locale: dict(entries) for locale, entries in self.table.items()}
        return ((Tier.REGISTRIES, scoped(identity.package, partial(bpy.app.translations.register, identity.package, table), lambda _: bpy.app.translations.unregister(identity.package))),)


class ManualMap(msgspec.Struct, frozen=True, kw_only=True):
    """Online manual URL mapping hook registered via `bpy.utils.register_manual_map`."""

    hook: Callable[[], tuple[str, list[tuple[str, str]]]]
    subject: str = "manual_map"

    def acquisitions(self, _identity: Identity, /) -> Acquisitions:
        """Builds the registry acquisition holding the manual map hook until scope exit."""
        return ((Tier.REGISTRIES, scoped(self.subject, partial(bpy.utils.register_manual_map, self.hook), lambda _: bpy.utils.unregister_manual_map(self.hook))),)


class PresetPath(msgspec.Struct, frozen=True, kw_only=True):
    """Preset directory root registered via `bpy.utils.register_preset_path`, defaulting to the extension's installed folder."""

    folder: Option[Path] = NOTHING

    def acquisitions(self, identity: Identity, /) -> Acquisitions:
        """Builds the registry acquisition holding the preset path until scope exit."""
        target = str(self.folder.default_with(lambda: identity.installed))
        return ((Tier.REGISTRIES, scoped(target, partial(bpy.utils.register_preset_path, target), lambda _: bpy.utils.unregister_preset_path(target))),)


class CliCommand[A](msgspec.Struct, frozen=True, kw_only=True):
    """Command-line command with base64 JSON first argument, exiting with the code its run returns, 1 after faults."""

    key: Key
    decoder: msgspec.json.Decoder[A]
    run: Callable[[A, tuple[str, ...]], Outcome[int]]

    def acquisitions(self, identity: Identity, /) -> Acquisitions:
        """Builds the prefixed command acquisition, stderr holding command faults."""
        command = identity.identifier(self.key)
        return ((Tier.REGISTRIES, scoped(command, partial(bpy.utils.register_cli_command, command, partial(self.traced, identity, command)), bpy.utils.unregister_cli_command)),)

    def executed(self, command: str, arguments: list[str], /) -> Outcome[int]:
        """Runs over the decoded first argument and the rest unchanged, unreadable fault for corrupt payload, absent fault for none."""
        match arguments:
            case [document, *trailing]:
                return decoded_arg(self.decoder, command, document).bind(lambda value: self.run(value, tuple(trailing)))
            case _:
                return Error(Fault.of(Reason.ABSENT, command, member="arguments"))

    def traced(self, identity: Identity, command: str, arguments: list[str], /) -> int:
        """Runs the command instrumented as its own program, logging faults and returning its exit status."""
        with identity.telemetry.commanded(command):
            answer = identity.telemetry.spanned(command, partial(self.executed, command, arguments))
            identity.telemetry.faulted(answer)
            status = answer.default_with(refused)
            identity.telemetry.logger.info("Command ended", status=status)
            return status


# --- [SERVICES] -------------------------------------------------------------------------


@dataclass(eq=False, slots=True, kw_only=True)
class Resource[T]:
    """Value each extension holds while registered, made after its prerequisites and optionally renewed after every file load."""

    # --- [STATE]

    made: Callable[[Identity], AbstractContextManager[T]]
    renewed: Option[Callable[[T], T]] = NOTHING
    prerequisites: tuple[Declaration, ...] = ()
    _values: dict[Identity, T] = field(default_factory=dict, init=False)

    # --- [VALUES]

    def __getitem__(self, identity: Identity, /) -> T:
        """Returns the value held by this registration."""
        return self._values[identity]

    def get(self, identity: Identity, /) -> Option[T]:
        """Returns the registration's value, Nothing outside its resource scope."""
        return Some(self._values[identity]) if identity in self._values else NOTHING

    # --- [LIFECYCLE]

    @contextmanager
    def held(self, identity: Identity, /) -> Generator[Outcome[None]]:
        """Holds the value made for this registration until scope exit."""
        with ExitStack() as stack:
            self._values[identity] = stack.enter_context(self.made(identity))
            stack.callback(self._values.pop, identity)
            yield Ok(None)

    def updated(self, identity: Identity, renew: Callable[[T], T], /) -> Outcome[None]:
        """Replaces the registration's value with its renewal after a file load."""
        self._values[identity] = renew(self[identity])
        return Ok(None)

    # --- [REGISTRATION]

    def acquisitions(self, identity: Identity, /) -> Acquisitions:
        """Builds the resource scope and native renewal handlers."""
        return ((Tier.RESOURCES, self.held(identity)), *(UnitHandler(handlers=bpy.app.handlers.load_post, body=partial(self.updated, identity, renew)) for renew in self.renewed.to_list()))


DISPATCHERS: Final = Resource[dict[int, tuple[Dispatcher, list[Dispatcher]]]](made=lambda _identity: nullcontext({}))


class Registration:
    """Register and unregister callbacks of one extension over its rows, rebuilt on each registration.

    Handler dispatcher and handle-cache invalidators build first, prerequisites precede their rows, resources are held once built, and gathering rows build last.
    Equal declarations build once, each class acquires in the band of its host base, and a manifest website registers a `ManualMap` over the extension.
    Host registration raises rendered faults after partial acquisitions release; scoped registration returns typed faults.
    """

    __slots__ = ("_held", "package", "rows", "unregister")

    def __init__(self, package: str, rows: Declarations, /) -> None:
        """Holds the package `Identity.read` reads and the rows, with nothing registered."""
        self.package, self.rows, self._held = package, rows, ExitStack()
        self.unregister: Callable[[], None] = self._held.close

    @contextmanager
    def opened(self) -> Generator[Outcome[Identity]]:
        """Yields the acquired identity or registration faults, releasing acquisitions in reverse at scope exit."""

        def merged() -> None:
            seq.iter(lambda manager: manager.keyconfigs.update(keep_properties=True))(root_in(bpy.types.WindowManager, bpy.context).to_list())

        def invalidate() -> Outcome[None]:
            invalidate_handles()
            return Ok(None)

        def registered(stack: ExitStack, identity: Identity) -> Outcome[None]:
            """Enters keymap merge, handle-cache invalidation, band stacks, optional manual map, and all rows."""
            scoped_groups: dict[type[bpy.types.PropertyGroup], type[bpy.types.PropertyGroup]] = {}

            def opened(band: Tier) -> Outcome[None]:
                fresh = tuple((kind, acquisition) for (kind, acquisition), done in pairs.items() if kind is band and not done)
                return entered(identity, stacks[band], tuple(acquisition for _, acquisition in fresh), scoped_groups=scoped_groups).map(lambda _: pairs.update(dict.fromkeys(fresh, True)))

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
                            .map(lambda band: pairs.setdefault((band, cls), False))
                            .map(lambda _: None)
                        )
                    case _ if row in declarations:
                        return Ok(None)
                    case SceneHandler() | DepsgraphHandler() | FileHandlerHook() | ImportHandler() | UnitHandler() | Subscription() | Timer() as event:
                        answer = lambda: ((event.tier, event.held(identity)),)
                    case Gathering() as gathering:
                        answer = lambda: gathering.gathered(identity, tuple(declarations))
                    case Registrable() as registrable:
                        answer = partial(registrable.acquisitions, identity)
                    case _:
                        pairs.setdefault(row, False)
                        return Ok(None)
                return each(built, prerequisites_of(row)).bind(lambda _: each(opened, EAGER)).bind(lambda _: declared(row, answer())).bind(partial(each, built)).bind(lambda _: each(opened, EAGER))

            stack.callback(merged)
            stacks = {band: stack.enter_context(ExitStack()) for band in Tier}
            declarations: list[Declaration | Gathering] = []
            pairs: dict[tuple[Tier, Acquisition], bool] = {}
            manual_rows: tuple[Declaration, ...] = tuple(ManualMap(hook=partial(mapped, identity, website), subject=website) for website in option.of_optional(identity.manifest.website).to_list())
            cache_hooks: tuple[Declaration, ...] = (
                UnitHandler(handlers=bpy.app.handlers.depsgraph_update_post, body=invalidate, scenes=lambda _identity, _scene: True),
                UnitHandler(handlers=bpy.app.handlers.load_post, body=invalidate),
                UnitHandler(handlers=bpy.app.handlers.undo_post, body=invalidate, scenes=lambda _identity, _scene: True),
                UnitHandler(handlers=bpy.app.handlers.redo_post, body=invalidate, scenes=lambda _identity, _scene: True),
            )
            prereqs = chain.from_iterable(map(prerequisites_of, self.rows))
            return each(built, (DISPATCHERS, *cache_hooks, *manual_rows, *prereqs, *sorted(self.rows, key=lambda row: isinstance(row, Gathering)))).bind(lambda _: each(opened, Tier))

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

# --- [ARGUMENTS]


def decoded_arg[T](decoder: msgspec.json.Decoder[T], subject: str, text: str, /) -> Outcome[T]:
    """Decodes a base64-encoded JSON command argument, returning an `UNREADABLE` fault on malformed input."""
    try:
        payload = b64decode(text, validate=True)
        return Ok(decoder.decode(payload))
    except (ValueError, msgspec.DecodeError) as error:
        return Error(Fault.of(Reason.UNREADABLE, subject, error))


# --- [HANDLERS]


def refused(faults: tuple[Fault, ...], /) -> int:
    """Writes command faults to stderr, returning the failing exit code."""
    sys.stderr.write("".join(f"{fault.message}\n" for fault in faults))
    return 1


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
    return issubclass(cls, REGISTRABLE_BASES)


def needs_remapping(cls: type, registry: Mapping[type[bpy.types.PropertyGroup], type[bpy.types.PropertyGroup]], /) -> bool:
    """Whether any pointer or collection property on `cls` names a property group mapped to a derived class in `registry`."""
    return any(
        prop.function in {bpy.props.PointerProperty, bpy.props.CollectionProperty}
        and isinstance(pointed := prop.keywords.get("type"), type)
        and issubclass(pointed, bpy.types.PropertyGroup)
        and pointed in registry
        and registry[pointed] is not pointed
        for prop in annotated(cls).values()
    )


def entered(
    identity: Identity, stack: ExitStack, acquisitions: tuple[Acquisition, ...], /, *, scoped_groups: dict[type[bpy.types.PropertyGroup], type[bpy.types.PropertyGroup]] | None = None
) -> Outcome[None]:
    """Registers a band's classes after the pointer targets and parent panels they name, then its managers and deferred builds."""
    registry = {} if scoped_groups is None else scoped_groups
    classes = tuple(acquisition for acquisition in acquisitions if isinstance(acquisition, type) and issubclass(acquisition, bpy.types.bpy_struct))
    declared = {cls: {name: value for base in reversed(cls.__mro__) for name, value in vars(base).items()} for cls in classes}
    panels: dict[object, type[Struct]] = {declared[panel].get("bl_idname", panel.__name__): panel for panel in classes if issubclass(panel, bpy.types.Panel)}
    targets = {
        cls: {
            *(prop.keywords["type"] for prop in annotated(cls).values() if prop.function in {bpy.props.PointerProperty, bpy.props.CollectionProperty}),
            *(panels[name] for name in panels.keys() & {declared[cls].get("bl_parent_id")}),
        }
        for cls in classes
    }
    return (
        catch(tuple, exception=graphlib.CycleError)(graphlib.TopologicalSorter({cls: held & targets.keys() for cls, held in targets.items()}).static_order())
        .map_error(partial(Fault.of, HostReason.UNREGISTERED, ", ".join(cls.__name__ for cls in classes)))
        .bind(lambda order: each(partial(registered_item, identity, stack, registry), (*order, *(acquisition for acquisition in acquisitions if acquisition not in classes))))
    )


def prepared_class(identity: Identity, cls: type, registry: dict[type[bpy.types.PropertyGroup], type[bpy.types.PropertyGroup]], /) -> Option[tuple[RegistrableClass, str]]:
    """Prepares a registrable class without mutating `__name__` or `__annotations__` in place, returning Nothing when already covered."""
    named = cls.__name__
    remapped = needs_remapping(cls, registry)
    if issubclass(cls, bpy.types.PropertyGroup):
        if cls in registry:
            return NOTHING
        prefix = f"{identity.manifest.id.upper()}_"
        if named.startswith(prefix) and not remapped:
            target: type = cls
        else:
            derived_name = named if named.startswith(prefix) else scoped_group_name(identity, cls)
            target = subclass(cls, derived_name, hosted_annotations(cls, remap=registry))
        return Some((target, named)) if is_registrable(target) else NOTHING
    target = subclass(cls, named, hosted_annotations(cls, remap=registry)) if issubclass(cls, bpy.types.bpy_struct) and (remapped or needs_hosting(cls)) else cls
    return Some((target, named)) if is_registrable(target) else NOTHING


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
    return reduce(lambda result, item: result.bind(lambda _: step(item)), items, Ok(None))


# --- [REGISTRIES]


@contextmanager
def scoped[H](subject: str, acquired: Callable[[], H], released: Callable[[H], object], /, *, exception: type[Exception] = ValueError) -> Generator[Outcome[None]]:
    """Runs a host acquisition and holds its handle's release until scope exit, yielding an `UNREGISTERED` fault on failure."""
    with ExitStack() as stack:
        yield catch(acquired, exception=exception)().map(lambda handle: stack.callback(released, handle)).map(lambda _: None).map_error(partial(Fault.of, HostReason.UNREGISTERED, subject))


def mapped(identity: Identity, website: str, /) -> tuple[str, list[tuple[str, str]]]:
    """Returns website with extension operator, type, and property patterns for Blender's Online Manual."""
    category, prefix, group = identity.manifest.id.lower(), identity.manifest.prefix, rna_definition(bpy.types.PropertyGroup)

    def grouped(struct: bpy.types.Struct) -> bool:
        return struct.base == group

    attached = tuple(target for identifier, target in walked((rna_definition(bpy.types.BlendData),), lambda _: True) if identity.owns(identifier) and grouped(target))
    owned = identity.preferences(bpy.types.AddonPreferences).map(rna_definition).to_list()
    nested = tuple(target for _, target in walked((*attached, *owned), grouped) if grouped(target))
    return website, [
        *((f"bpy.ops.{category}.{key}", f"#{key}") for key in dir(getattr(bpy.ops, category))),
        (f"bpy.types.{prefix}*", ""),
        (f"bpy.types.*.{prefix}*", ""),
        *((f"bpy.types.{identifier.lower()}.*", "") for identifier in dict.fromkeys(struct.identifier for struct in (*owned, *attached, *nested))),
    ]


def walked(starts: tuple[bpy.types.Struct, ...], followed: Callable[[bpy.types.Struct], bool], /) -> tuple[tuple[str, bpy.types.Struct], ...]:
    """Returns identifier and fixed target of each pointer and collection property breadth-first."""
    seen, frontier = {start.identifier for start in starts}, deque(starts)

    def take() -> bpy.types.Struct | None:
        return frontier.popleft() if frontier else None

    def followed_edge(name: str, target: bpy.types.Struct, /) -> tuple[str, bpy.types.Struct]:
        if target.identifier not in seen and followed(target):
            seen.add(target.identifier)
            frontier.append(target)
        return name, target

    return tuple(
        starmap(
            followed_edge,
            (
                (prop.identifier, target)
                for held in iter(take, None)
                for prop in held.properties
                if isinstance(prop, bpy.types.PointerProperty | bpy.types.CollectionProperty)
                for target in option.of_optional(prop.fixed_type).to_list()
            ),
        )
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "DISPATCHERS",
    "Acquisitions",
    "Classes",
    "CliCommand",
    "Declaration",
    "Declarations",
    "DepsgraphHandler",
    "FileHandlerHook",
    "Gathering",
    "Handler",
    "Handlers",
    "ImportHandler",
    "ManualMap",
    "PresetPath",
    "Registrable",
    "RegistrableClass",
    "RegistrableStruct",
    "Registration",
    "Resource",
    "SceneHandler",
    "Startup",
    "Subscription",
    "Tier",
    "Timer",
    "Translations",
    "UnitHandler",
    "acquired_rows",
    "decoded_arg",
    "entered",
    "scoped",
]
