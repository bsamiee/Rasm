"""Refurb's rule and expression rewrite contracts."""

from collections.abc import Callable, Iterable, Mapping
from dataclasses import dataclass
from functools import lru_cache
import sys
from typing import ClassVar, override, Self

import msgspec
from mypy.nodes import Context, Expression, MypyFile
from refurb.error import Error
from refurb.settings import Settings

from refurb_taraz.edits import Edit, rendered
from refurb_taraz.modules import Module

# --- [TYPES] ----------------------------------------------------------------------------


class Form(msgspec.Struct, frozen=True):
    """One expression replaced by another, both in Python: a name the first leaves unbound captures any expression, and a builtin or a dotted standard library name is the declaration it resolves to.

    `holds` reads the captures by name, and `since` is the first Python version whose syntax and behavior the second form needs.
    """

    before: str
    after: str
    message: str
    holds: Callable[[Module, Expression, Mapping[str, Expression]], bool] = lambda _file, _found, _held: True
    since: tuple[int, int] = (3, 0)

    def found(self, file: Module, /) -> Iterable[tuple[Expression, str]]:
        """Expressions the first form matches, each with the second form over its captures."""
        return (
            (found, rendered(self.after, {name: file.text(part) for name, part in held.items()}))
            for found, held in (file.matches(self.before) if file.version >= self.since else ())
            if self.holds(file, found, held)
        )


@dataclass
class Rule(Error):
    """Defect one module declares: the docstring documents it, `code` and `categories` select it, and `found` or its `forms` state where it holds and what replaces it.

    Refurb loads one error class and one `check` from each module, and both derive from the class.
    """

    prefix: ClassVar[str] = "TRZ"
    forms: ClassVar[tuple[Form, ...]] = ()
    edits: tuple[Edit, ...] = ()

    @override
    def __init_subclass__(cls) -> None:
        super().__init_subclass__()
        cls.name = cls.__module__.rpartition(".")[2].replace("_", "-")
        vars(sys.modules[cls.__module__])["check"] = cls.check

    @classmethod
    def at(cls, node: Context, message: str, edits: Iterable[Edit] = (), /) -> Self:
        """Finding over a node, with the edits that remove it."""
        return cls(node.line, node.column, message, line_end=node.end_line, column_end=node.end_column, edits=tuple(edits))

    @classmethod
    def found(cls, file: Module, /) -> Iterable[Self]:
        """Findings of a file."""
        return (cls.at(node, form.message.format(after), (Edit.of(node, after),)) for form in cls.forms for node, after in form.found(file))

    @classmethod
    def check(cls, node: MypyFile, errors: list[Error], settings: Settings) -> None:
        """Reports the findings of a file to Refurb."""
        errors.extend(cls.found(_opened(node, settings.get_python_version(), tuple(settings.files), tuple(settings.mypy_args))))


# --- [OPERATIONS] -----------------------------------------------------------------------


@lru_cache(maxsize=1)
def _opened(tree: MypyFile, version: tuple[int, int], roots: tuple[str, ...], options: tuple[str, ...], /) -> Module:
    return Module(tree, version, roots, options)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("Form", "Rule")
