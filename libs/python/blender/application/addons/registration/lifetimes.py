"""Host handles entered and released in pairs."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack
from dataclasses import dataclass, field
from functools import partial
from inspect import getattr_static
from typing import Final, Protocol

import bpy
from expression import Error, Ok
from expression.collections import seq

from rasm.datablocks.errors import BlenderReason
from rasm.records.faults import Fault, Outcome

# --- [TYPES] ----------------------------------------------------------------------------

type Listener = Callable[[*tuple[object, ...]], None]


class Handlers(Protocol):
    """One event list of `bpy.app.handlers`."""

    def append(self, listener: Listener, /) -> None:
        """Add a listener to the event."""
        ...

    def remove(self, listener: Listener, /) -> None:
        """Detach a listener from the event."""
        ...


class _Named(Protocol):
    @property
    def __name__(self) -> str: ...


FILE_CHANGING: tuple[Handlers, ...] = (bpy.app.handlers.load_pre, bpy.app.handlers.undo_pre, bpy.app.handlers.redo_pre)
FILE_CHANGED: tuple[Handlers, ...] = (bpy.app.handlers.load_post, bpy.app.handlers.load_post_fail, bpy.app.handlers.undo_post, bpy.app.handlers.redo_post)
RELEASED: Final[list[Callable[[], None]]] = []
"""What modules of the package forget once the extension has unregistered, each adding its own as it loads."""


@dataclass(slots=True)
class EventListeners:
    """One persistent Blender function per event, calling every listener the add-on holds there."""

    _events: dict[int, tuple[Listener, dict[object, Listener]]] = field(default_factory=dict, init=False)

    @contextmanager
    def joined(self, event: Handlers, called: Listener, /) -> Generator[None]:
        """Hold a listener on the event until scope exit."""
        key = id(event)
        if key not in self._events:
            listeners: dict[object, Listener] = {}

            def dispatch(*arguments: object) -> None:
                seq.iter(lambda listener: listener(*arguments))(listener for token in tuple(listeners) if (listener := listeners.get(token)) is not None)

            bpy.app.handlers.persistent(dispatch)
            event.append(dispatch)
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
                event.remove(native)

    def attached(self, stack: ExitStack, called: Listener, /, *events: Handlers) -> None:
        """Keep the listener on each event until the stack closes."""
        seq.iter(lambda event: stack.enter_context(self.joined(event, called)))(events)


# --- [OPERATIONS] -----------------------------------------------------------------------


def class_name(kind: _Named, /) -> str:
    """Return the name Blender registers an interface class under, also once Reload Scripts has registered another in its place."""
    return str(getattr_static(kind, "bl_idname", kind.__name__))


def hook_draw[Owner](kind: type[Owner], draw: Callable[[Owner, bpy.types.Context], None], /, *, prepend: bool = False) -> Callable[[], None]:
    """Add a draw function to the menu, panel or header Blender now has under the class's name, and return its removal."""
    panel = bpy.types.Panel
    method = panel.prepend if prepend else panel.append
    live = getattr(bpy.types, class_name(kind), kind)
    install: Callable[[Callable[[Owner, bpy.types.Context], None]], None] = getattr(live, method.__name__)
    remove: Callable[[Callable[[Owner, bpy.types.Context], None]], None] = getattr(live, panel.remove.__name__)
    install(draw)
    return partial(remove, draw)


def timed(stack: ExitStack, tick: Callable[[], float | None], first_interval: float, /, *, persistent: bool = True) -> None:
    """Register a Blender timer until it stops or the stack closes."""
    timers = bpy.app.timers
    timers.register(tick, first_interval=first_interval, persistent=persistent)

    stack.callback(lambda: timers.unregister(tick) if timers.is_registered(tick) else None)


@contextmanager
def scoped[H](subject: object, acquired: Callable[[], H], released: Callable[[H], object], /, *, exception: type[Exception] = ValueError) -> Generator[Outcome[None]]:
    """Acquire a host handle and release it at scope exit."""
    try:
        handle = acquired()
    except exception as error:
        yield Error(Fault.of(BlenderReason.UNREGISTERED, subject, error))
    else:
        try:
            yield Ok(None)
        finally:
            released(handle)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
