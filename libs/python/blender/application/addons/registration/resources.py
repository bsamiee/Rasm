"""Resources owned per enabled extension or per open Blender file."""

from collections.abc import Callable, Generator, Hashable
from contextlib import AbstractContextManager, contextmanager, ExitStack, nullcontext
from dataclasses import dataclass, field
from typing import TYPE_CHECKING

import bpy
from cachetools import LRUCache
from expression import NOTHING, Ok, Option, Some

from rasm.addons.lifecycle.callbacks import reported_listener
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.acquisitions import FILE_CHANGED, FILE_CHANGING, Tier
from rasm.records.faults import Outcome

if TYPE_CHECKING:
    from rasm.addons.registration.declarations import Acquisitions, Declaration

# --- [TYPES] ----------------------------------------------------------------------------


@dataclass(eq=False, slots=True, kw_only=True)
class Resource[T]:
    """One resource per enabled extension, with optional file ownership."""

    made: Callable[[Identity], AbstractContextManager[T]]
    renewed: Option[Callable[[T], T]] = NOTHING
    file_scoped: bool = False
    prerequisites: "tuple[Declaration, ...]" = ()
    _readers: dict[Identity, Callable[[], Option[T]]] = field(default_factory=dict, init=False)

    # --- [ACCESS]

    def __getitem__(self, identity: Identity, /) -> T:
        """Return the current value or raise KeyError outside its lifetime."""
        match self.get(identity):
            case Some(value):
                return value
            case _:
                raise KeyError(identity)

    def get(self, identity: Identity, /) -> Option[T]:
        """Returns the registration's value, Nothing outside its resource scope."""
        read = self._readers.get(identity)
        return read() if read is not None else NOTHING

    # --- [LIFECYCLE]

    @contextmanager
    def held(self, identity: Identity, /) -> Generator[Outcome[None]]:
        """Owns acquisition and release through disable or a native file transition."""
        value: Option[T] = NOTHING

        def releasing(*_: object) -> None:
            nonlocal value
            self._readers.pop(identity, None)
            value = NOTHING
            content.close()

        def acquire(*_: object) -> None:
            nonlocal value
            self._readers.pop(identity, None)
            try:
                if value.is_none() and (not self.file_scoped or hasattr(bpy.data, "filepath")):
                    value = Some(content.enter_context(self.made(identity)))
            finally:
                self._readers[identity] = read

        def read() -> Option[T]:
            if value.is_none():
                acquire()
            return value

        with ExitStack() as stack:
            content = stack.enter_context(ExitStack())
            stack.callback(self._readers.pop, identity, None)
            acquire()
            if self.file_scoped:
                identity.listeners.attached(stack, reported_listener(identity, self, releasing), *FILE_CHANGING)
                identity.listeners.attached(stack, reported_listener(identity, self, acquire), *FILE_CHANGED)
            elif isinstance(self.renewed, Some):
                renew = self.renewed.value

                def refreshed(*_: object) -> None:
                    nonlocal value
                    value = value.map(renew)

                identity.listeners.attached(stack, reported_listener(identity, self, refreshed), bpy.app.handlers.load_post)
            yield Ok(None)

    def acquisitions(self, identity: Identity, /) -> "Acquisitions":
        """Bind the resource lifetime to the owning registration."""
        return ((Tier.RESOURCES, self.held(identity)),)


# --- [OPERATIONS] -----------------------------------------------------------------------


def bounded_cache[K: Hashable, V](limit: float, size: Callable[[V], float] | None = None, /) -> Resource[LRUCache[K, V]]:
    """Return a cache for values computed from the open file, dropping the least recently read once their sizes pass the limit.

    Each value counts as one unless `size` measures it. A value above the whole limit raises `ValueError` when stored.
    """
    return Resource(made=lambda _identity: nullcontext(LRUCache[K, V](limit, getsizeof=size)), file_scoped=True)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Resource", "bounded_cache"]
