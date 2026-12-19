"""Ordered host acquisitions and their paired releases."""

from collections.abc import Callable, Generator
from contextlib import AbstractContextManager, contextmanager, ExitStack
from dataclasses import dataclass, field
from enum import auto, Enum
from functools import partial
from typing import Protocol

import bpy
from expression.collections import seq
from expression.extra.result import catch

from rasm.records.faults import Fault, Outcome

from ...errors import HostReason

# --- [MODELS] ---------------------------------------------------------------------------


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
    """Deferred native classes, invoked in their acquisition band even when their factory also implements a context manager."""

    build: Callable[[], Outcome[tuple[type, ...]]]


# --- [TYPES] ----------------------------------------------------------------------------


type Scope = tuple[Tier, AbstractContextManager[Outcome[None]]]
type Acquisition = type | AbstractContextManager[Outcome[None]] | Classes


type Listener = Callable[[*tuple[object, ...]], None]


class Handlers(Protocol):
    """Blender handler list that accepts a callback projecting its native arguments."""

    def append(self, listener: Listener, /) -> None:
        """Registers a Python handler with Blender."""

    def remove(self, listener: Listener, /) -> None:
        """Removes that callback by native identity."""


@dataclass(slots=True)
class EventListeners:
    """One persistent Blender callback per host event for an enabled extension."""

    _listeners: dict[int, tuple[Listener, dict[Listener, None]]] = field(default_factory=dict, init=False)

    @contextmanager
    def joined(self, handlers: Handlers, called: Listener, /) -> Generator[None]:
        """Dispatches joined callbacks in order and releases the native handler after the final listener."""
        key = id(handlers)
        match self._listeners.get(key):
            case dispatcher, joined:
                pass
            case _:
                joined = {}

                def dispatch(*arguments: object) -> None:
                    seq.iter(lambda listener: listener(*arguments))(listener for listener in tuple(joined) if listener in joined)

                bpy.app.handlers.persistent(dispatch)
                handlers.append(dispatch)
                dispatcher = dispatch
                self._listeners[key] = dispatch, joined
        try:
            joined[called] = None
            yield
        finally:
            del joined[called]
            if not joined:
                del self._listeners[key]
                handlers.remove(dispatcher)


# --- [OPERATIONS] -----------------------------------------------------------------------


def hook_draw[Owner](kind: type[Owner], draw: Callable[[Owner, "bpy.types.Context"], None], /, *, prepend: bool = False) -> Callable[[], None]:
    """Bind Blender's two-argument draw callback and return its native removal."""
    methods: tuple[Callable[[Callable[[Owner, bpy.types.Context], None]], None], ...] = tuple(getattr(kind, method) for method in ("prepend" if prepend else "append", "remove"))
    attach, remove = methods
    attach(draw)
    return partial(remove, draw)


@contextmanager
def scoped[H](subject: str, acquired: Callable[[], H], released: Callable[[H], object], /, *, exception: type[Exception] = ValueError) -> Generator[Outcome[None]]:
    """Runs a host acquisition and holds its handle's release until scope exit, yielding an `UNREGISTERED` fault on failure."""
    with ExitStack() as stack:
        yield catch(acquired, exception=exception)().map(lambda handle: stack.callback(released, handle)).map(lambda _: None).map_error(partial(Fault.of, HostReason.UNREGISTERED, subject))
