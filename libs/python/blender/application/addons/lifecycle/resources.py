"""State an add-on holds while it is enabled or while one file is open."""

from collections.abc import Callable, Generator, Hashable
from contextlib import AbstractContextManager, contextmanager, ExitStack, nullcontext
from dataclasses import dataclass, field
from typing import TYPE_CHECKING

import bpy
from cachetools import LRUCache
from expression import NOTHING, Ok, Option, Some

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.callbacks import reported_listener
from rasm.addons.registration.lifetimes import FILE_CHANGED, FILE_CHANGING
from rasm.records.faults import Outcome

if TYPE_CHECKING:
    from rasm.addons.registration.declarations import Declarations

# --- [TYPES] ----------------------------------------------------------------------------


@dataclass(eq=False, slots=True, kw_only=True)
class Resource[T]:
    """One value per enabled add-on, read as `resource[addon]` while it is registered.

    `renewed` replaces the value after each file load. `file_scoped` releases it before a file load, undo or redo and makes it again after.
    """

    made: Callable[[Addon], AbstractContextManager[T]]
    renewed: Callable[[T], T] | None = None
    file_scoped: bool = False
    prerequisites: "Declarations" = ()
    _readers: dict[Addon, Callable[[], Option[T]]] = field(default_factory=dict, init=False)

    # --- [ACCESS]

    def __getitem__(self, addon: Addon, /) -> T:
        """Return the current value or raise KeyError outside its lifetime."""
        match self.get(addon):
            case Some(value):
                return value
            case _:
                raise KeyError(addon)

    def get(self, addon: Addon, /) -> Option[T]:
        """Return the add-on's value, Nothing outside its lifetime."""
        read = self._readers.get(addon)
        return read() if read is not None else NOTHING

    # --- [LIFECYCLE]

    @contextmanager
    def held(self, addon: Addon, /) -> Generator[Outcome[None]]:
        """Make the value and release it when the add-on is disabled or, where file scoped, the file changes."""
        value: Option[T] = NOTHING

        def releasing(*_: object) -> None:
            nonlocal value
            self._readers.pop(addon, None)
            value = NOTHING
            content.close()

        def acquire(*_: object) -> None:
            nonlocal value
            self._readers.pop(addon, None)
            try:
                if value.is_none() and (not self.file_scoped or hasattr(bpy.data, "filepath")):
                    value = Some(content.enter_context(self.made(addon)))
            finally:
                self._readers[addon] = read

        def read() -> Option[T]:
            if value.is_none():
                acquire()
            return value

        with ExitStack() as stack:
            content = stack.enter_context(ExitStack())
            stack.callback(self._readers.pop, addon, None)
            acquire()
            if self.file_scoped:
                addon.listeners.attached(stack, reported_listener(addon, self, releasing), *FILE_CHANGING)
                addon.listeners.attached(stack, reported_listener(addon, self, acquire), *FILE_CHANGED)
            elif (renew := self.renewed) is not None:

                def refreshed(*_: object) -> None:
                    nonlocal value
                    value = value.map(renew)

                addon.listeners.attached(stack, reported_listener(addon, self, refreshed), bpy.app.handlers.load_post)
            yield Ok(None)

    def declarations(self, addon: Addon, /) -> "Declarations":
        """Hold the value for the registration."""
        return (self.held(addon),)


# --- [OPERATIONS] -----------------------------------------------------------------------


def bounded_cache[K: Hashable, V](limit: float, size: Callable[[V], float] | None = None, /) -> Resource[LRUCache[K, V]]:
    """Return a cache for values computed from the open file, dropping the least recently read once their sizes pass the limit.

    Each value counts as one unless `size` measures it. A value above the whole limit raises `ValueError` when stored.
    """
    return Resource(made=lambda _addon: nullcontext(LRUCache[K, V](limit, getsizeof=size)), file_scoped=True)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Resource", "bounded_cache"]
