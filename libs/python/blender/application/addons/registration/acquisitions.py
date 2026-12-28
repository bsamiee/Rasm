"""Ordered host acquisitions and their paired releases."""

from collections.abc import Callable, Generator, Iterable
from contextlib import AbstractContextManager, contextmanager, ExitStack
from dataclasses import dataclass, field
from enum import auto, Enum
from functools import partial
from typing import Protocol

import bpy
from expression import Error, Ok
from expression.collections import seq

from rasm.datablocks.errors import BlenderReason
from rasm.records.faults import Fault, Outcome

# --- [TYPES] ----------------------------------------------------------------------------

type Listener = Callable[[*tuple[object, ...]], None]


class Handlers(Protocol):
    """Native callback list."""

    def append(self, listener: Listener, /) -> None:
        """Add a listener to the handler list."""
        ...

    def remove(self, listener: Listener, /) -> None:
        """Detach a listener from the handler list."""
        ...


FILE_CHANGING: tuple[Handlers, ...] = (bpy.app.handlers.load_pre, bpy.app.handlers.undo_pre, bpy.app.handlers.redo_pre)
FILE_CHANGED: tuple[Handlers, ...] = (bpy.app.handlers.load_post, bpy.app.handlers.load_post_fail, bpy.app.handlers.undo_post, bpy.app.handlers.redo_post)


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


@dataclass(frozen=True, slots=True, kw_only=True)
class Classes:
    """Builds native classes when their acquisition tier enters."""

    build: Callable[[], Outcome[tuple[type, ...]]]


type Acquisition = type | AbstractContextManager[Outcome[None]] | Classes


@dataclass(slots=True)
class EventListeners:
    """One persistent Blender dispatcher per event in this registration."""

    _events: dict[int, tuple[Listener, dict[object, Listener]]] = field(default_factory=dict, init=False)

    @contextmanager
    def joined(self, handlers: Handlers, called: Listener, /) -> Generator[None]:
        """Holds a listener in the event dispatcher until scope exit."""
        key = id(handlers)
        if key not in self._events:
            listeners: dict[object, Listener] = {}

            def dispatch(*arguments: object) -> None:
                seq.iter(lambda token: listeners[token](*arguments))(token for token in tuple(listeners) if token in listeners)

            bpy.app.handlers.persistent(dispatch)
            handlers.append(dispatch)
            self._events[key] = dispatch, listeners

        native, listeners = self._events[key]
        token = object()
        listeners[token] = called
        try:
            yield
        finally:
            del listeners[token]
            if not listeners:
                del self._events[key]
                handlers.remove(native)

    def attached(self, stack: ExitStack, called: Listener, /, *events: Handlers) -> None:
        """Keep the listener on each event until the stack closes."""
        seq.iter(lambda event: stack.enter_context(self.joined(event, called)))(events)


# --- [OPERATIONS] -----------------------------------------------------------------------


def hook_draw[Owner](kind: type[Owner], draw: Callable[[Owner, bpy.types.Context], None], /, *, prepend: bool = False) -> Callable[[], None]:
    """Binds Blender's draw callback and returns its native removal."""
    panel = bpy.types.Panel
    method = panel.prepend if prepend else panel.append
    install: Callable[[Callable[[Owner, bpy.types.Context], None]], None] = getattr(kind, method.__name__)
    remove: Callable[[Callable[[Owner, bpy.types.Context], None]], None] = getattr(kind, panel.remove.__name__)
    install(draw)
    return partial(remove, draw)


def timed(stack: ExitStack, tick: Callable[[], float | None], first_interval: float, /, *, persistent: bool = True) -> None:
    """Registers a Blender timer until it stops or the scope exits."""
    timers = bpy.app.timers
    timers.register(tick, first_interval=first_interval, persistent=persistent)

    stack.callback(lambda: timers.unregister(tick) if timers.is_registered(tick) else None)


@contextmanager
def scoped[H](subject: str, acquired: Callable[[], H], released: Callable[[H], object], /, *, exception: type[Exception] = ValueError) -> Generator[Outcome[None]]:
    """Acquires a host handle and releases it at scope exit."""
    try:
        handle = acquired()
    except exception as error:
        yield Error(Fault.of(BlenderReason.UNREGISTERED, subject, error))
    else:
        try:
            yield Ok(None)
        finally:
            released(handle)


def each[T](step: Callable[[T], Outcome[None]], items: Iterable[T], /) -> Outcome[None]:
    """Runs step over items in order until the first refusal."""
    return next((result for item in items if (result := step(item)).is_error()), Ok(None))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Acquisition", "Classes", "EventListeners", "Handlers", "Listener", "Tier", "each", "hook_draw", "scoped"]
