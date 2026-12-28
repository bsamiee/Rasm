"""Named gels, reference pictures and distributions, stated once beside the native scene they fill."""

from collections.abc import Mapping
from enum import auto, StrEnum
from importlib.resources import files
from itertools import starmap
from types import MappingProxyType
from typing import Final

import msgspec

from rasm.lighting_design.references.distributions import Distribution
from rasm.lighting_design.references.images import ReferenceImage
from rasm.rasters.color.colorimetry import Rgb
from rasm.records.names import label

# --- [TYPES] ----------------------------------------------------------------------------


class ReferenceFamily(StrEnum):
    """Lighting reference family."""

    STUDIO = auto()
    SKY = auto()
    PORTRAIT = auto()
    CINEMATIC = auto()
    ENVIRONMENT = auto()


class _Document(msgspec.Struct, frozen=True, kw_only=True):
    gels: Mapping[str, Rgb]
    scenes: Mapping[str, Mapping[str, object]] = msgspec.field(name="Reference_scene")
    distributions: Mapping[str, Mapping[str, object]]


# --- [OPERATIONS] -----------------------------------------------------------------------


def _stated(gels: Mapping[str, Rgb], row: Mapping[str, object], /) -> dict[str, object]:
    """Returns a row with each gel as its light and each number that sizes a rim, blinds or dapples as that part."""

    def field(key: str, value: object) -> tuple[str, object]:
        match key, value:
            case (("tint" | "color"), str(gel)):
                return key, gels[gel]
            case (("tints" | "colors"), [*lights]):
                return key, [field("color", light)[1] for light in lights]
            case (("highlights" | "areas"), [*rows]):
                return key, [_stated(gels, held) for held in rows]
            case "rim", int() | float():
                return key, {"amount": value}
            case "blinds", int() | float():
                return key, {"cycles": value}
            case "dapples", int():
                return "dapple", {"count": value}
            case _:
                return key, value

    return dict(starmap(field, row.items()))


# --- [VALUES] ---------------------------------------------------------------------------

_DOCUMENT: Final = msgspec.json.decode(files().joinpath("lighting.json").read_bytes(), type=_Document)

GELS: Final[Mapping[str, Rgb]] = MappingProxyType({label(name): color for name, color in _DOCUMENT.gels.items()})
REFERENCES: Final[Mapping[str, tuple[ReferenceFamily, ReferenceImage]]] = MappingProxyType({
    str(row.get("title", label(name))): (msgspec.convert(row["family"], ReferenceFamily), msgspec.convert(_stated(_DOCUMENT.gels, row), ReferenceImage)) for name, row in _DOCUMENT.scenes.items()
})
DISTRIBUTIONS: Final[Mapping[str, Distribution]] = MappingProxyType({label(name): msgspec.convert(_stated(_DOCUMENT.gels, row), Distribution) for name, row in _DOCUMENT.distributions.items()})

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["DISTRIBUTIONS", "GELS", "REFERENCES", "ReferenceFamily"]
