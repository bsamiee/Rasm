"""Typed views of OpenType font header and metric tables."""

from typing import Self

import msgspec
lazy from fontTools.ttLib import TTFont

# --- [MODELS] ---------------------------------------------------------------------------


class Header(msgspec.Struct, frozen=True, kw_only=True, rename="camel"):
    """Font revision, dimensions, and metadata from the native OpenType tables."""

    units_per_em: int
    created: int
    font_revision: float
    lowest_rec_ppem: int = msgspec.field(name="lowestRecPPEM")
    ascent: int
    descent: int
    line_gap: int
    caret_offset: int
    ach_vend_id: str = msgspec.field(name="achVendID")
    us_win_ascent: int
    us_win_descent: int
    italic_angle: float

    @classmethod
    def read(cls, font: TTFont, /) -> Self:
        """Decodes the union of the header, horizontal metric, OS/2, and PostScript fields."""
        return msgspec.convert({key: value for tag in ("head", "hhea", "OS/2", "post") for key, value in vars(font[tag]).items()}, type=cls)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Header"]
