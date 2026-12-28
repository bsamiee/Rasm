"""Seeded distributions reference pictures are drawn from."""

from typing import Annotated

import msgspec

from rasm.rasters.color.calibration import Colors
from rasm.records.fields import Finite, NonNegative, Unit

# --- [TYPES] ----------------------------------------------------------------------------

type Range = tuple[Finite, Finite]


class HighlightArea(msgspec.Struct, frozen=True, kw_only=True):
    """Part of the frame a highlight falls in, from -1 to 1 across and up, and the colors it takes."""

    across: Range
    up: Range
    colors: Colors


class Distribution(msgspec.Struct, frozen=True, kw_only=True):
    """Ranges a seed draws a reference picture from.

    Each group of `sets` is as likely as another, then each set in it. A set names the area of every highlight in the picture.
    """

    areas: tuple[HighlightArea, ...]
    sets: tuple[tuple[tuple[int, ...], ...], ...]
    sharpness: Range
    intensity: Range
    tints: Colors
    level: Range
    gradient: Range
    rim_chance: Unit = 0.0
    rim: Range = (0.0, 0.0)
    vignette_chance: Unit = 0.0
    vignette: Range = (0.0, 0.0)
    blinds: tuple[NonNegative, ...] = (0.0,)
    dapples: tuple[Annotated[int, msgspec.Meta(ge=0)], ...] = (0,)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Distribution", "HighlightArea"]
