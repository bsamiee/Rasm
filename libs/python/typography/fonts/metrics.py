"""Vertical metrics of a font, shared across a family and written to a compiled font and its UFO."""

lazy from collections.abc import Collection
lazy import copy

import msgspec
lazy from fontTools.ttLib import TTFont
lazy from ufoLib2.objects import Info

# --- [TYPES] ----------------------------------------------------------------------------


class VerticalMetrics(msgspec.Struct, frozen=True, kw_only=True):
    """Vertical metrics in font units, the descender negative and the Windows descent positive, with the slant, caret offset and lowest readable size a font states beside them."""

    ascender: int
    descender: int
    line_gap: int = 0
    win_ascent: int
    win_descent: int
    x_height: int = 0
    cap_height: int = 0
    caret_offset: int = 0
    italic_angle: float = 0.0
    lowest_ppem: int = 6

    @property
    def line_pitch(self) -> int:
        """Distance between the baselines of two lines."""
        return self.ascender - self.descender + self.line_gap

    def aligned(self, family: Collection[VerticalMetrics], /) -> VerticalMetrics:
        """Returns these metrics at the line of the family's tallest font and the family's greatest Windows extents, the values every font of a family shares."""
        tallest = max(family, key=lambda metrics: metrics.ascender - metrics.descender, default=self)
        return copy.replace(
            self,
            ascender=tallest.ascender,
            descender=tallest.descender,
            win_ascent=max((metrics.win_ascent for metrics in family), default=self.win_ascent),
            win_descent=max((metrics.win_descent for metrics in family), default=self.win_descent),
        )

    def write(self, tables: TTFont, info: Info, /) -> None:
        """Writes the line and Windows metrics into a font's `hhea` and `OS/2` tables and the UFO info beside it, so the two agree."""
        hhea, os2 = tables["hhea"], tables["OS/2"]
        info.ascender = hhea.ascent = self.ascender
        info.descender = hhea.descent = self.descender
        info.openTypeOS2WinAscent, info.openTypeOS2WinDescent = self.win_ascent, self.win_descent
        vars(os2).update(sTypoAscender=self.ascender, sTypoDescender=self.descender, usWinAscent=self.win_ascent, usWinDescent=self.win_descent)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["VerticalMetrics"]
