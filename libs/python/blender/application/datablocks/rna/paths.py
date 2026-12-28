"""Data path steps, their text, and cached parsing."""

from functools import lru_cache, partial
import re
from typing import Final

import bpy
from expression import Error
from expression.extra.result import catch

from rasm.records.faults import Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

TOKEN: Final = re.compile(r'(?:(?:\A|(?<=.)\.)(?P<attr>[^\W\d]\w*)|\[(?:(?P<index>[0-9]+)|"(?P<key>(?:\\.|[^"\\])*+)")\])')

# --- [TYPES] ----------------------------------------------------------------------------

type Step = str | int | tuple[str]
type RnaPath = tuple[Step, ...]

# --- [OPERATIONS] -----------------------------------------------------------------------


def rna(path: RnaPath) -> str:
    """Returns host path text."""

    def token(step: Step) -> str:
        match step:
            case str():
                return f".{step}"
            case int():
                return f"[{step:d}]"
            case (key,):
                return f'["{bpy.utils.escape_identifier(key)}"]'

    return "".join(map(token, path)).removeprefix(".")


@lru_cache(maxsize=2048)
def parsed_path(text: str) -> Outcome[RnaPath]:
    """Decodes a complete Blender RNA path into attribute, index, and key steps."""

    def step(found: re.Match[str]) -> Step:
        match found.group("attr", "index", "key"):
            case (str(attribute), _, _):
                return attribute
            case (_, str(index), _):
                return int(index)
            case _:
                return (bpy.utils.unescape_identifier(found.group("key")),)

    tokens = tuple(TOKEN.finditer(text))
    return (
        catch(tuple[Step, ...], exception=ValueError)(map(step, tokens)).map_error(partial(Fault.of, Reason.UNREADABLE, text))
        if sum(found.end() - found.start() for found in tokens) == len(text)
        else Error(Fault.of(Reason.UNREADABLE, text))
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RnaPath", "Step", "parsed_path", "rna"]
