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
    _values: dict[Addon, T] = field(default_factory=dict, init=False)
    _makers: dict[Addon, Callable[[], None]] = field(default_factory=dict, init=False)

    @staticmethod
    def cache[K: Hashable, V](limit: float, size: Callable[[V], float] | None = None, /) -> "Resource[LRUCache[K, V]]":
        """Return a cache for values computed from the open file, dropping the least recently read once their sizes pass the limit.

        Each value counts as one unless `size` measures it. A value above the whole limit raises `ValueError` when stored.
        """
        return Resource(made=lambda _addon: nullcontext(LRUCache[K, V](limit, getsizeof=size)), file_scoped=True)

    # --- [ACCESS]

    def __getitem__(self, addon: Addon, /) -> T:
        """Return the current value or raise KeyError outside its lifetime."""
        if addon not in self._values and (make := self._makers.get(addon)) is not None:
            make()
        return self._values[addon]

    def get(self, addon: Addon, /) -> Option[T]:
        """Return the add-on's value, Nothing outside its lifetime."""
        return Some(self[addon]) if addon in self._makers else NOTHING

    # --- [LIFECYCLE]

    @contextmanager
    def held(self, addon: Addon, /) -> Generator[Outcome[None]]:
        """Make the value and release it when the add-on is disabled or, where file scoped, the file changes."""
        values = self._values
        with ExitStack() as stack:
            content = stack.enter_context(ExitStack())

            def released(*_: object) -> None:
                values.pop(addon, None)
                content.close()

            def make(*_: object) -> None:
                if addon not in values:
                    values[addon] = content.enter_context(self.made(addon))

            stack.callback(values.pop, addon, None)
            stack.callback(self._makers.pop, addon, None)
            if not self.file_scoped or hasattr(bpy.data, "filepath"):
                make()
            self._makers[addon] = make
            if self.file_scoped:
                addon.listeners.attached(stack, reported_listener(addon, self, released), *FILE_CHANGING)
                addon.listeners.attached(stack, reported_listener(addon, self, make), *FILE_CHANGED)
            elif (renew := self.renewed) is not None:
                addon.listeners.attached(stack, reported_listener(addon, self, lambda *_: values.update({addon: renew(values[addon])})), bpy.app.handlers.load_post)
            yield Ok(None)

    def declarations(self, addon: Addon, /) -> "Declarations":
        """Hold the value for the registration."""
        return (self.held(addon),)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Resource"]
