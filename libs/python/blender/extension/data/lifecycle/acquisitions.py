"""Ordered host acquisitions and their paired releases."""

from collections.abc import Callable, Generator
from contextlib import AbstractContextManager, contextmanager, ExitStack
from dataclasses import dataclass
from enum import auto, Enum
from functools import partial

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

# --- [OPERATIONS] -----------------------------------------------------------------------


@contextmanager
def scoped[H](subject: str, acquired: Callable[[], H], released: Callable[[H], object], /, *, exception: type[Exception] = ValueError) -> Generator[Outcome[None]]:
    """Runs a host acquisition and holds its handle's release until scope exit, yielding an `UNREGISTERED` fault on failure."""
    with ExitStack() as stack:
        yield catch(acquired, exception=exception)().map(lambda handle: stack.callback(released, handle)).map(lambda _: None).map_error(partial(Fault.of, HostReason.UNREGISTERED, subject))


# --- [EXPORTS] --------------------------------------------------------------------------


__all__ = ["Acquisition", "Classes", "Scope", "Tier", "scoped"]
