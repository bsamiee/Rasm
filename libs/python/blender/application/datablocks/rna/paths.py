"""Blender data path text: its steps, and paths built from an owner and a member."""

from functools import lru_cache, partial
import re
from typing import Final

import bpy
from expression import Error, NOTHING, Option, Some
from expression.extra.result import catch

from rasm.records.faults import Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

TOKEN: Final = re.compile(r'(?:(?:\A|(?<=.)\.)(?P<attr>[^\W\d]\w*)|\[(?:(?P<index>[0-9]+)|"(?P<key>(?:\\.|[^"\\])*+)")\])')

# --- [TYPES] ----------------------------------------------------------------------------

type Step = str | int | tuple[str]

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [STEPS]


@lru_cache(maxsize=4096)
def steps(path: str, /) -> Outcome[tuple[Step, ...]]:
    """Reads a complete data path into attribute, index, and key steps."""

    def step(found: re.Match[str]) -> Step:
        match found.group("attr", "index", "key"):
            case (str(attribute), _, _):
                return attribute
            case (_, str(index), _):
                return int(index)
            case _:
                return (bpy.utils.unescape_identifier(found.group("key")),)

    tokens = tuple(TOKEN.finditer(path))
    return (
        catch(tuple[Step, ...], exception=ValueError)(map(step, tokens)).map_error(partial(Fault.of, Reason.UNREADABLE, path))
        if sum(found.end() - found.start() for found in tokens) == len(path)
        else Error(Fault.of(Reason.UNREADABLE, path))
    )


@lru_cache(maxsize=4096)
def split(path: str, /) -> Option[tuple[str, str, tuple[int, ...]]]:
    """Splits a property path into owner path, identifier, and array coordinates, Nothing for a path naming no property."""
    held = steps(path).default_value(())
    at = next((index for index in reversed(range(len(held))) if not isinstance(held[index], int)), -1)
    coordinates = tuple(step for step in held[at + 1 :] if isinstance(step, int))
    match held[at] if at >= 0 else None:
        case str(identifier):
            return Some((path.removesuffix(indexed(identifier, coordinates)).removesuffix("."), identifier, coordinates))
        case _:
            return NOTHING


# --- [TEXT]


def joined(owner: str, path: str, /) -> str:
    """Returns a path relative to an owner as a path from where the owner's starts."""
    return f"{owner}.{path}" if owner and path and not path.startswith("[") else f"{owner}{path}"


def indexed(identifier: str, coordinates: tuple[int, ...], /) -> str:
    """Returns the path of an array element, or of the whole property without coordinates."""
    return f"{identifier}{''.join(f'[{coordinate}]' for coordinate in coordinates)}"


def item(key: str | int, /) -> str:
    """Returns the path of a collection item from its collection."""
    return f"[{key}]" if isinstance(key, int) else f'["{bpy.utils.escape_identifier(key)}"]'


def prefixes(path: str, /) -> tuple[str, ...]:
    """Returns the path of each property a data path passes through, shallow first, its own property last."""
    return tuple(path[: found.end()] for found in TOKEN.finditer(path) if found["attr"] is not None)


def beneath(path: str, root: str, /) -> bool:
    """Whether a path is the root or reaches through it."""
    return not root or path == root or path.startswith((f"{root}.", f"{root}["))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["beneath", "joined", "prefixes"]
