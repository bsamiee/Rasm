"""Typed views of OpenType font header and metric tables."""

from typing import Self

import msgspec
lazy from fontTools.ttLib import TTFont

# --- [TYPES] ----------------------------------------------------------------------------


class Header(msgspec.Struct, frozen=True, kw_only=True):
    """Font revision, dimensions, and metadata from the native OpenType tables."""

    units_per_em: int
    created: int
    font_revision: float
    lowest_rec_ppem: int
    ascent: int
    descent: int
    line_gap: int
    caret_offset: int
    ach_vend_id: str
    us_win_ascent: int
    us_win_descent: int
    italic_angle: float

    @classmethod
    def read(cls, font: TTFont, /) -> Self:
        """Reads each field from its owning OpenType table."""
        head, hhea, os2, post = (vars(font[tag]) for tag in ("head", "hhea", "OS/2", "post"))
        return msgspec.convert(
            {
                "units_per_em": head["unitsPerEm"],
                "created": head["created"],
                "font_revision": head["fontRevision"],
                "lowest_rec_ppem": head["lowestRecPPEM"],
                "ascent": hhea["ascent"],
                "descent": hhea["descent"],
                "line_gap": hhea["lineGap"],
                "caret_offset": hhea["caretOffset"],
                "ach_vend_id": os2["achVendID"],
                "us_win_ascent": os2["usWinAscent"],
                "us_win_descent": os2["usWinDescent"],
                "italic_angle": post["italicAngle"],
            },
            type=cls,
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Header"]
