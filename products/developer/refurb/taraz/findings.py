"""Refurb findings and their resolved declarations and source spans."""

import linecache
from typing import override, Protocol

from mypy.nodes import Context, Expression, MemberExpr, MypyFile, RefExpr
from mypy.types import get_proper_type, Type
from refurb.checks.common import extract_typeinfo, get_mypy_type
from refurb.error import Error

# --- [TYPES] ----------------------------------------------------------------------------


class Declared(Protocol):
    """Runtime class or function a check names by its mypy fullname."""

    __module__: str
    __qualname__: str


# --- [ERRORS] ---------------------------------------------------------------------------


class Finding(Error):
    """Taraz diagnostic named for the rule module that declares it."""

    prefix = "TRZ"

    @override
    def __init_subclass__(cls) -> None:
        super().__init_subclass__()
        cls.name = cls.__module__.rpartition(".")[2].replace("_", "-")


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


def spelled(file: MypyFile, node: Context, *, multiline: bool = False) -> str:
    """Returns the source text a node spans in its file, using mypy's UTF-8 byte columns."""
    first = linecache.getline(file.path, node.line).encode()
    match node.end_line:
        case end if end == node.line:
            source = first[node.column : node.end_column]
        case end if end is not None and multiline:
            source = b"".join((
                first[node.column :],
                *(linecache.getline(file.path, line).encode() for line in range(node.line + 1, end)),
                linecache.getline(file.path, end).encode()[: node.end_column],
            ))
        case _:
            source = first[node.column :]
    return source.decode().rstrip()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("Finding", "called", "fullname", "spelled")
