"""Ranges a seed draws a setup from, alike in every host."""

from bisect import bisect
from itertools import accumulate
from typing import Annotated

import msgspec

from rasm.lighting_design.references.document import usual
from rasm.lighting_design.references.setups import Blinds, Dapples, drawn_words, Gel, Highlight, ReferenceLighting, Rim
from rasm.records.fields import Finite, NonNegative, Unit

# --- [TYPES] ----------------------------------------------------------------------------

type Range = tuple[Finite, Finite]


class HighlightArea(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """Part of the frame a lamp falls in, from -1 to 1 across and up, its gels as likely as one another."""

    across: Range
    up: Range
    gels: Annotated[tuple[Gel, ...], msgspec.Meta(min_length=1)]


class HighlightSet(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """Areas that hold a lamp in one picture, counted from 1, and the chance of this set against the others."""

    share: NonNegative
    areas: tuple[Annotated[int, msgspec.Meta(ge=1)], ...]


class ReferenceDistribution(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """Ranges a seed draws a setup from, each a least and a most, and the chance of each part."""

    areas: tuple[HighlightArea, ...]
    sets: Annotated[tuple[HighlightSet, ...], msgspec.Meta(min_length=1)]
    tints: Annotated[tuple[Gel, ...], msgspec.Meta(min_length=1)]
    sharpness: Range
    intensity: Range
    level: Range
    gradient: Range
    rim: Range = (0.0, 0.0)
    vignette: Range = (0.0, 0.0)
    blinds: tuple[Blinds, ...] = ()
    dapples: tuple[Dapples, ...] = ()
    rim_chance: Unit = 0.0
    vignette_chance: Unit = 0.0
    blinds_chance: Unit = 0.0
    dapples_chance: Unit = 0.0

    def drawn(self, seed: int, /) -> ReferenceLighting:
        """Returns the setup of a seed. Each choice has a draw of its own, so a changed range leaves the others as they fell."""
        words = tuple(map(int, drawn_words(seed, 16 + 8 * max(len(row.areas) for row in self.sets))))

        def unit(place: int) -> float:
            return (words[place] >> 8) * 2.0**-24

        def within(limits: Range, place: int) -> float:
            return limits[0] + (limits[1] - limits[0]) * unit(place)

        def chosen[T](items: tuple[T, ...], place: int) -> T:
            return items[words[place] * len(items) >> 32]

        def lamp(area: HighlightArea, place: int) -> Highlight:
            return Highlight(
                center=(within(area.across, place), within(area.up, place + 1)),
                sharpness=within(self.sharpness, place + 2),
                intensity=within(self.intensity, place + 3),
                gel=chosen(area.gels, place + 4),
            )

        shares = tuple(accumulate(row.share for row in self.sets))
        areas = self.sets[min(bisect(shares, unit(0) * shares[-1]), len(shares) - 1)].areas
        return ReferenceLighting(
            tint=chosen(self.tints, 1),
            level=within(self.level, 2),
            gradient=(within(self.gradient, 3), within(self.gradient, 4)),
            rim=msgspec.structs.replace(usual(Rim), amount=within(self.rim, 6)) if unit(5) < self.rim_chance else None,
            vignette=within(self.vignette, 8) if unit(7) < self.vignette_chance else 0.0,
            blinds=chosen(self.blinds, 10) if unit(9) < self.blinds_chance else None,
            dapples=msgspec.structs.replace(chosen(self.dapples, 12), seed=seed) if unit(11) < self.dapples_chance else None,
            highlights=tuple(lamp(self.areas[area - 1], 16 + 8 * index) for index, area in enumerate(areas)),
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["HighlightArea", "HighlightSet", "ReferenceDistribution"]
