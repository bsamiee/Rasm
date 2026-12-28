"""Module exports of names another module declares."""

from collections.abc import Iterable
from typing import override, Self

from refurb_taraz.modules import Module
from refurb_taraz.rules import Rule

# --- [ENTRY_POINTS] ---------------------------------------------------------------------


class ErrorReexport(Rule):
    """`__all__` of a module other than a package entry lists a name the module imports, which gives one declaration a second import path.

    A name the module imports in a `with` block passes, as the block holds for its load alone (`warnings.catch_warnings`) and its own module offers no such load.

    Bad:

    ```
    from geometry._shapes import Circle

    __all__ = ["Circle", "area"]
    ```

    Good:

    ```
    __all__ = ["area"]
    ```
    """

    code = 128
    categories = ("readability",)

    @override
    @classmethod
    def found(cls, file: Module, /) -> Iterable[Self]:
        """Reports each `__all__` item naming an imported module or a declaration whose full name lies outside the module."""
        return (
            cls.at(item, f"`__all__` exports `{item.value}`, a name the module imports, import it from its own module at each consumer and list only names the module declares")
            for item in (() if file.tree.is_package_init_file() else file.exports)
            if item in file.reexports
        )
