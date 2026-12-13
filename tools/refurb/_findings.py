"""Finding base every Rasm check derives, the mypy fullname of a runtime declaration or a callee, and the source text a node spans."""

from functools import cache
from pathlib import Path
from typing import override, Protocol

from mypy.nodes import Context, Expression, MemberExpr, MypyFile, RefExpr
from mypy.types import get_proper_type, Type

from rasm.records import words
from refurb.checks.common import extract_typeinfo, get_mypy_type
from refurb.error import Error

# --- [TYPES] ----------------------------------------------------------------------------


class Declared(Protocol):
    """Runtime class or function a check names by its mypy fullname."""

    __module__: str
    __name__: str
    __qualname__: str


# --- [ERRORS] ---------------------------------------------------------------------------


class RasmError(Error):
    """Finding a Rasm check reports under the `RASM` prefix, named by the words its class name spells after the `Error` prefix."""

    prefix = "RASM"

    @override
    def __init_subclass__(cls) -> None:
        super().__init_subclass__()
        cls.name = "-".join(word.lower() for word in words(cls.__name__.removeprefix("Error")))


# --- [OPERATIONS] -----------------------------------------------------------------------


def fullname(declared: Declared) -> str:
    """Returns the fullname mypy gives the runtime class or function."""
    return f"{declared.__module__}.{declared.__qualname__}"


def called(callee: Expression) -> str:
    """Returns the fullname of the declaration a callee resolves to: its reference's, or the member of the class declaring it on the receiver's type, empty where neither resolves."""
    found = get_mypy_type(callee.expr) if isinstance(callee, MemberExpr) and not callee.fullname else None
    match callee, extract_typeinfo(get_proper_type(found) if isinstance(found, Type) else found):
        case RefExpr(fullname=name), _ if name:
            return name
        case MemberExpr(name=name), info if info is not None and (owner := info.get_containing_type_info(name)) is not None:
            return f"{owner.fullname}.{name}"
        case _:
            return ""


@cache
def _lines(path: str) -> tuple[bytes, ...]:
    return tuple(Path(path).read_bytes().splitlines())


def spelled(file: MypyFile, node: Context) -> str:
    """Returns the source text a node spans in its file, through the end of its first line where it spans several."""
    return _lines(file.path)[node.line - 1][node.column : node.end_column if node.end_line == node.line else None].decode().rstrip()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("Declared", "RasmError", "called", "fullname", "spelled")
