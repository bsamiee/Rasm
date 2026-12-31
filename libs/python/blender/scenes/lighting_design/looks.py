"""Looks native code lists of a lighting rig and its parts, by name and in full."""

from collections.abc import Callable, Mapping
from importlib.resources import files
from types import MappingProxyType
from typing import Final, TypeIs

import msgspec

from rasm.records.names import label

# --- [VALUES] ---------------------------------------------------------------------------

LOOKS: Final = msgspec.json.decode(files().joinpath("rigs.json").read_bytes(), type=dict[str, dict[str, dict[str, object]]])

_PARTS: Final[Mapping[str, str]] = MappingProxyType(
    {
        "areas": "shading_light_rig_area",
        "blinds": "shading_light_blinds",
        "cards": "shading_light_rig_card",
        "dapples": "shading_light_dapples",
        "lamps": "shading_light_rig_lamp",
        "rim": "shading_light_rim",
        "sky": "shading_light_sky",
    }
    | dict.fromkeys(("gel", "gels", "tints"), "shading_light_gel")
)
"""Record a part of a look is a look of."""

# --- [OPERATIONS] -----------------------------------------------------------------------


def named_looks[T](kind: str, make: Callable[[dict[str, object]], T], /, *, defaults: Mapping[str, object] = MappingProxyType({})) -> Mapping[str, T]:
    """Returns the stock looks of a native record by title, each made from what it states in full."""
    return MappingProxyType({str(look.get("title", label(name))): make({**defaults, **laid(kind, look)}) for name, look in LOOKS[kind].items()})


def laid(kind: str, stated: object, under: Mapping[str, object] = MappingProxyType({}), /) -> dict[str, object]:
    """Lays a look of a native record over the one it stands on, each part in full. A name alone stands for the look of that name."""
    own = stated if is_look(stated) else {"base": stated}
    held = laid(kind, LOOKS[kind][str(own["base"])]) if "base" in own else under
    changes = {key: value for key, value in own.items() if key not in {"base", "family", "source", "synonyms", "title"}}
    return {**held, **changes, **{key: _part(part, changes[key], held.get(key)) for key, part in _PARTS.items() if key in changes}}


def is_look(value: object, /) -> TypeIs[dict[str, object]]:
    """Returns whether a decoded value states fields, as a look does."""
    return isinstance(value, dict)


def _part(kind: str, stated: object, under: object, /) -> object:
    """Lays a part of a look over the one under it, the entries of a list by their names."""
    if isinstance(stated, list):
        return [_part(kind, entry, None) for entry in stated]
    if isinstance(under, list) and is_look(stated):
        return [laid(kind, stated.get(name, {}), entry) for entry in under if is_look(entry) and stated.get(name := str(entry["name"]), entry) is not None]
    return laid(kind, stated, under if is_look(under) else MappingProxyType({})) if isinstance(stated, str | dict) else stated


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LOOKS", "is_look", "laid", "named_looks"]
