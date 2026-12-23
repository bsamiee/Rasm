"""Persistent Blender app handlers, message-bus subscriptions, and timers."""

from abc import abstractmethod
from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack
from functools import partial
from typing import ClassVar, override, Self

import bpy
import expression
from expression import NOTHING, Ok, Option, Some
import msgspec

from rasm.addons.lifecycle.events import runtime
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.acquisitions import Handlers, scoped, Tier, timed
from rasm.datablocks.errors import attempt
from rasm.datablocks.rna.paths import rna_definition, Struct
from rasm.datablocks.rna.properties import annotated, group_targets
from rasm.records.faults import Outcome
from rasm.records.trees import reached

# --- [TYPES] ----------------------------------------------------------------------------


class AppHandler(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Shared lifecycle of a persistent `bpy.app.handlers` listener."""

    tier: ClassVar[Tier] = Tier.APP_HANDLERS
    handlers: Handlers

    @abstractmethod
    def _called(self, identity: Identity, arguments: tuple[object, ...], /) -> Outcome[None]: ...

    @contextmanager
    def held(self, identity: Identity, /) -> Generator[Outcome[None]]:
        """Keep the handler attached for the registration lifetime."""
        called = reported_listener(identity, self, lambda *arguments: self._called(identity, arguments))
        with identity.listeners.joined(self.handlers, called):
            yield Ok(None)


class SceneHandler(AppHandler, frozen=True, kw_only=True, eq=False):
    """Typed handler receiving `(bpy.types.Scene,)` subject to the scene policy."""

    body: Callable[[bpy.types.Scene], Outcome[None]]
    scenes: Callable[[Identity, bpy.types.Scene], bool] = lambda identity, scene: not runtime(identity, scene)

    @override
    def _called(self, identity: Identity, arguments: tuple[object, ...], /) -> Outcome[None]:
        return _first(bpy.types.Scene, arguments).filter(partial(self.scenes, identity)).map(self.body).default_value(Ok(None))


class DepsgraphHandler(AppHandler, frozen=True, kw_only=True, eq=False):
    """Typed handler receiving `(bpy.types.Scene, bpy.types.Depsgraph)` subject to the scene policy."""

    body: Callable[[bpy.types.Scene, bpy.types.Depsgraph], Outcome[None]]
    scenes: Callable[[Identity, bpy.types.Scene], bool] = lambda identity, scene: not runtime(identity, scene)

    @override
    def _called(self, identity: Identity, arguments: tuple[object, ...], /) -> Outcome[None]:
        match arguments:
            case (bpy.types.Scene() as scene, bpy.types.Depsgraph() as depsgraph, *_) if self.scenes(identity, scene):
                return self.body(scene, depsgraph)
            case _:
                return Ok(None)


class DataHandler[T: bpy.types.ID](AppHandler, frozen=True, kw_only=True, eq=False):
    """Receives a native data-block and the optional dependency graph reported by Blender."""

    kind: type[T]
    body: Callable[[T, bpy.types.Depsgraph | None], Outcome[None]]

    @override
    def _called(self, _identity: Identity, arguments: tuple[object, ...], /) -> Outcome[None]:
        return _first(self.kind, arguments).map(lambda data: self.body(data, _first(bpy.types.Depsgraph, arguments[1:]).to_optional())).default_value(Ok(None))


class FileHandlerHook(AppHandler, frozen=True, kw_only=True, eq=False):
    """Typed handler receiving `(str,)` file path or status string from load, save, or render-stats hooks."""

    body: Callable[[str], Outcome[None]]

    @override
    def _called(self, _identity: Identity, arguments: tuple[object, ...], /) -> Outcome[None]:
        return self.body(_first(str, arguments).default_value(""))


class ImportHandler(AppHandler, frozen=True, kw_only=True, eq=False):
    """Typed handler receiving `(bpy.types.BlendImportContext,)` from blend import hooks."""

    body: Callable[[bpy.types.BlendImportContext], Outcome[None]]

    @override
    def _called(self, _identity: Identity, arguments: tuple[object, ...], /) -> Outcome[None]:
        return _first(bpy.types.BlendImportContext, arguments).map(self.body).default_value(Ok(None))


class UnitHandler(AppHandler, frozen=True, kw_only=True, eq=False):
    """Typed zero-argument handler discarding any host event arguments."""

    body: Callable[[], Outcome[None]]
    scenes: Callable[[Identity, bpy.types.Scene], bool] = lambda identity, scene: not runtime(identity, scene)

    @override
    def _called(self, identity: Identity, arguments: tuple[object, ...], /) -> Outcome[None]:
        allowed = _first(bpy.types.Scene, arguments).map(partial(self.scenes, identity)).default_value(value=True)
        return self.body() if allowed else Ok(None)


class ExitHandler(AppHandler, frozen=True, kw_only=True, eq=False):
    """Runs before Blender closes jobs and file data, receiving its save-on-exit mode."""

    handlers: Handlers = msgspec.field(default_factory=lambda: bpy.app.handlers.exit_pre)
    body: Callable[[bool], Outcome[None]]

    @override
    def _called(self, _identity: Identity, arguments: tuple[object, ...], /) -> Outcome[None]:
        return _first(bool, arguments).map(self.body).default_value(Ok(None))


class Subscription(msgspec.Struct, frozen=True, kw_only=True):
    """Msgbus callback on one owner type property, subscribed again after every file load clears the bus."""

    tier: ClassVar[Tier] = Tier.SUBSCRIPTIONS
    owner: type[Struct]
    setting: bpy.types.Property
    body: Callable[[], Outcome[None]]
    persistent: bool = False

    @classmethod
    def on(cls, owner: type[Struct], *names: str, body: Callable[[], Outcome[None]], persistent: bool = False) -> tuple[Self, ...]:
        """Subscribe to each named RNA property on the owner."""
        properties = owner.bl_rna.properties
        return tuple(cls(owner=owner, setting=properties[name], body=body, persistent=persistent) for name in names)

    @classmethod
    def group(cls, form: type[bpy.types.PropertyGroup], body: Callable[[], Outcome[None]], /, *, persistent: bool = False) -> tuple[Self, ...]:
        """Observes each declared setting of the registered form and its nested groups once."""
        return tuple(subscription for group in reached((form,), group_targets) for subscription in cls.on(group, *annotated(group), body=body, persistent=persistent))

    @contextmanager
    def held(self, identity: Identity, /) -> Generator[Outcome[None]]:
        """Remove all message bus subscriptions when the owner leaves scope."""
        owner = object()
        notified = reported_listener(identity, self, self.body)

        def subscribed() -> object:
            registered = getattr(bpy.types, rna_definition(self.owner).identifier, self.owner)
            bpy.msgbus.subscribe_rna(key=(registered, self.setting.identifier), owner=owner, args=(), notify=notified, options={"PERSISTENT"} if self.persistent else set())
            return owner

        def renewed(*_: object) -> None:
            bpy.msgbus.clear_by_owner(owner)
            subscribed()

        with ExitStack() as stack:
            held = stack.enter_context(scoped(self.setting.identifier, subscribed, bpy.msgbus.clear_by_owner, exception=TypeError))
            yield held.map(lambda _: identity.listeners.attached(stack, reported_listener(identity, self, renewed), bpy.app.handlers.load_post))


class Timer(msgspec.Struct, frozen=True, kw_only=True):
    """Main-loop work returning its next interval or Nothing to stop."""

    tier: ClassVar[Tier] = Tier.TIMERS
    body: Callable[[], Outcome[Option[float]]]
    first_interval: float = 0.0
    persistent: bool = True

    @contextmanager
    def held(self, identity: Identity, /) -> Generator[Outcome[None]]:
        """Run the timer until completion or unregistration."""

        def tick() -> float | None:
            answer = attempt(type(self).__name__, self.body).bind(expression.identity)
            return identity.telemetry.settled(answer).bind(expression.identity).to_optional()

        with ExitStack() as stack:
            timed(stack, tick, self.first_interval, persistent=self.persistent)
            yield Ok(None)


class Startup(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Work run after every file load, and on the first main-loop pass after registration unless a load ran it first."""

    body: Callable[[], Outcome[None]]

    def acquisitions(self, _identity: Identity, /) -> tuple[AppHandler | Timer, ...]:
        """Builds the `load_post` handler and the one-shot timer sharing this registration's load mark."""
        pending = iter((self.body,))

        def reloaded() -> Outcome[None]:
            next(pending, None)
            return self.body()

        return UnitHandler(handlers=bpy.app.handlers.load_post, body=reloaded), Timer(body=lambda: next((body() for body in pending), Ok(None)).map(lambda _: NOTHING))


# --- [OPERATIONS] -----------------------------------------------------------------------


def reported_listener[**P](identity: Identity, subject: object, body: Callable[P, Outcome[None] | None], /) -> Callable[P, None]:
    """Report callback failures through the active add-on's telemetry."""

    def called(*args: P.args, **kwargs: P.kwargs) -> None:
        identity.telemetry.faulted(attempt(type(subject).__name__, body, *args, **kwargs).bind(lambda answer: Ok(None) if answer is None else answer))

    return called


def _first[T](kind: type[T], arguments: tuple[object, ...], /) -> Option[T]:
    argument = next(iter(arguments), None)
    return Some(argument) if isinstance(argument, kind) else NOTHING


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["AppHandler", "DataHandler", "DepsgraphHandler", "ExitHandler", "FileHandlerHook", "ImportHandler", "SceneHandler", "Startup", "Subscription", "Timer", "UnitHandler"]
