"""Application handlers, message bus subscriptions and timers an add-on declares."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack
from functools import partial
import inspect
from typing import Never, Protocol, runtime_checkable, TypeGuard

import bpy
from expression import identity, Ok
from expression.extra.result import catch
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.registration.lifetimes import Handlers, timed
from rasm.addons.settings.definitions import group_targets, property_definitions
from rasm.datablocks.errors import BlenderReason, bpy_call
from rasm.datablocks.evaluation.updates import subscribe_rna
from rasm.datablocks.rna.structs import BpyStruct, rna_definition
from rasm.records.faults import Fault, Outcome
from rasm.records.iterables import reachable

# --- [TYPES] ----------------------------------------------------------------------------


class Handler(msgspec.Struct, frozen=True, eq=False):
    """Function called at one `bpy.app.handlers` event while the add-on is enabled, across file loads.

    The body takes as many of the event's arguments as it declares. An event supplying `None` for one it requires leaves it uncalled.
    `runtime` also calls it for scenes an extension keeps as runtime data, its own previews and those of others, which it otherwise passes over.
    """

    event: Handlers
    body: Callable[[], Outcome[None]] | Callable[[Never], Outcome[None]] | Callable[[Never, Never], Outcome[None]]
    runtime: bool = False

    @contextmanager
    def held(self, addon: Addon, /) -> Generator[Outcome[None]]:
        """Attach the function until scope exit."""
        body = self.body
        if not _takes_objects(body):
            raise TypeError(body)
        parameters = tuple(parameter for parameter in inspect.signature(body).parameters.values() if parameter.kind in {parameter.POSITIONAL_ONLY, parameter.POSITIONAL_OR_KEYWORD})
        taken = None if any(parameter.kind is parameter.VAR_POSITIONAL for parameter in inspect.signature(body).parameters.values()) else len(parameters)
        required = sum(parameter.default is parameter.empty for parameter in parameters)

        def called(*arguments: object) -> Outcome[None]:
            match arguments:
                case (bpy.types.Scene(is_runtime_data=True), *_) if not self.runtime:
                    return Ok(None)
                case _ if any(argument is None for argument in arguments[:required]):
                    return Ok(None)
                case _:
                    return body(*arguments[:taken])

        with addon.listeners.joined(self.event, reported_listener(addon, self, called)):
            yield Ok(None)


class _Form(Protocol):
    @property
    def form(self) -> type[bpy.types.PropertyGroup]: ...


@runtime_checkable
class Settings(Protocol):
    """Settings an add-on registers, whose form is known once they are. An `Attachment` is one."""

    def bound(self, addon: Addon, /) -> Outcome[_Form]:
        """Return the registered form."""
        ...


class Subscription(msgspec.Struct, frozen=True):
    """Function called after interface and operator edits of named properties, through Blender's message bus.

    The owner is a native class or the add-on's own settings. `None` names every property of it, those of nested groups included.
    A file load clears the bus, and the subscription renews itself.
    """

    owner: type[BpyStruct] | Settings
    names: tuple[str, ...] | None
    body: Callable[[], Outcome[None]]
    persistent: bool = False

    @property
    def prerequisites(self) -> tuple[Settings, ...]:
        """The settings, which register first."""
        return (self.owner,) if isinstance(self.owner, Settings) else ()

    def members(self, owner: type[BpyStruct], /) -> tuple[tuple[type[BpyStruct], str], ...]:
        """Return each watched property with the class declaring it."""
        if self.names is not None:
            return tuple((owner, name) for name in self.names)
        if issubclass(owner, bpy.types.PropertyGroup):
            return tuple((group, name) for group in reachable((owner,), group_targets) for name in property_definitions(group))
        return tuple((owner, prop.identifier) for prop in rna_definition(owner).properties if prop.identifier != "rna_type")

    @contextmanager
    def held(self, addon: Addon, /) -> Generator[Outcome[None]]:
        """Watch the properties until scope exit."""
        token = object()
        notified = reported_listener(addon, self, self.body)

        def subscribed(owner: type[BpyStruct]) -> None:
            bpy.msgbus.clear_by_owner(token)
            for member in self.members(owner):
                subscribe_rna(member, token, notified, persistent=self.persistent)

        def watched(owner: type[BpyStruct]) -> Outcome[None]:
            renewed = reported_listener(addon, self, lambda *_: subscribed(owner))
            return (
                catch(subscribed, exception=TypeError)(owner)
                .map_error(partial(Fault.of, BlenderReason.UNREGISTERED, owner))
                .map(lambda _: addon.listeners.attached(stack, renewed, bpy.app.handlers.load_post))
            )

        with ExitStack() as stack:
            stack.callback(bpy.msgbus.clear_by_owner, token)
            yield self.owner.bound(addon).bind(lambda held: watched(held.form)) if isinstance(self.owner, Settings) else watched(self.owner)


class Timer(msgspec.Struct, frozen=True):
    """Work on Blender's main loop, returning the seconds to its next call or `None` to stop."""

    body: Callable[[], Outcome[float | None]]
    first_interval: float = 0.0
    persistent: bool = True

    @contextmanager
    def held(self, addon: Addon, /) -> Generator[Outcome[None]]:
        """Run the timer until it stops or the scope exits."""

        def tick() -> float | None:
            return addon.log.to_option(bpy_call(type(self).__name__, self.body).bind(identity)).default_value(None)

        with ExitStack() as stack:
            timed(stack, tick, self.first_interval, persistent=self.persistent)
            yield Ok(None)


class Startup(msgspec.Struct, frozen=True, eq=False):
    """Work run once the add-on is enabled and again after every file load."""

    body: Callable[[], Outcome[None]]

    def declarations(self, _addon: Addon, /) -> tuple[Handler, Timer]:
        """Pair a `load_post` handler with a first pass of the main loop, which a load arriving earlier replaces."""
        pending = iter((self.body,))

        def reloaded() -> Outcome[None]:
            next(pending, None)
            return self.body()

        def started() -> Outcome[None]:
            return next((body() for body in pending), Ok(None))

        return Handler(bpy.app.handlers.load_post, reloaded), Timer(started)


# --- [OPERATIONS] -----------------------------------------------------------------------


def reported_listener[**P](addon: Addon, subject: object, body: Callable[P, Outcome[None] | None], /) -> Callable[P, None]:
    """Log what a callback raises or refuses, as Blender reads no result of it."""

    def called(*args: P.args, **kwargs: P.kwargs) -> None:
        addon.log.faults(bpy_call(type(subject).__name__, body, *args, **kwargs).bind(lambda answer: Ok(None) if answer is None else answer))

    return called


def _takes_objects(body: object, /) -> TypeGuard[Callable[[*tuple[object, ...]], Outcome[None]]]:
    return callable(body)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Handler", "Startup", "Subscription", "Timer"]
