"""OpenType fonts as built: their characters, records, metrics and drawings, and text shaped with them through HarfBuzz."""

from copy import copy, replace
from dataclasses import dataclass, fields
from datetime import datetime
from functools import cache, cached_property, partial, reduce
from typing import Annotated, Literal, override
lazy from collections.abc import Callable, Collection, Mapping, Sequence
lazy from datetime import UTC
lazy from io import BytesIO
lazy from itertools import accumulate, groupby, islice
lazy from math import fsum
lazy from pathlib import Path

import msgspec
lazy from expression import Error, Ok
lazy from fontTools.feaLib.error import FeatureLibError
lazy from fontTools.misc.roundTools import otRound
lazy from fontTools.misc.timeTools import epoch_diff
lazy from fontTools.ttLib import TTFont, TTLibError
lazy from fontTools.ttLib.woff2 import compress
lazy from fontTools.ufoLib.errors import UFOLibError
lazy import ufo2ft
lazy import ufo2ft.errors
lazy import ufoLib2
lazy from uharfbuzz import Buffer, Face, Font, OTLayoutGlyphClass, shape

lazy from rasm.fonts.sources.features import LayoutCompiler
lazy from rasm.fonts.sources.outlines import Box, Outline
lazy from rasm.records.faults import Fault, Outcome, Reason
lazy from rasm.records.files import read_bytes

# --- [VALUES] ---------------------------------------------------------------------------

INFO_NAMES = frozendict({
    0: "copyright",
    7: "trademark",
    8: "openTypeNameManufacturer",
    9: "openTypeNameDesigner",
    10: "openTypeNameDescription",
    11: "openTypeNameManufacturerURL",
    12: "openTypeNameDesignerURL",
    13: "openTypeNameLicense",
    14: "openTypeNameLicenseURL",
    19: "openTypeNameSampleText",
})

# --- [TYPES] ----------------------------------------------------------------------------


class FontInfo(msgspec.Struct, frozen=True, kw_only=True):
    """What a font states about itself.

    Attributes:
        created: When its first version was drawn.
        version: Major part and thousandths.
        vendor: Registered identifier of its foundry.
        embedding: Bits of `fsType` it sets, the uses its license permits in a document.
        names: Credits, trademark and license by OpenType name identifier (9 the designer, 13 the license), without the names its face gives it.
    """

    created: Annotated[datetime, msgspec.Meta(tz=True)]
    version: tuple[int, int]
    vendor: str | None = None
    embedding: tuple[int, ...] = ()
    names: frozendict[int, str] = frozendict()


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
    def line_height(self) -> int:
        """Distance between the baselines of two lines."""
        return self.ascender - self.descender + self.line_gap

    def scaled(self, factor: float, /) -> VerticalMetrics:
        """Returns the metrics in other units, the slant and the lowest readable size kept."""
        lengths = {name: otRound(value * factor) for name, value in msgspec.structs.asdict(self).items()}
        return replace(msgspec.structs.replace(self, **lengths), italic_angle=self.italic_angle, lowest_ppem=self.lowest_ppem)

    def aligned(self, family: Collection[VerticalMetrics], /) -> VerticalMetrics:
        """Returns these metrics at the line of the family's tallest font and the family's greatest Windows extents, the values every font of a family shares."""
        tallest = max(family, key=lambda metrics: metrics.ascender - metrics.descender, default=self)
        return replace(
            self,
            ascender=tallest.ascender,
            descender=tallest.descender,
            win_ascent=max((metrics.win_ascent for metrics in family), default=self.win_ascent),
            win_descent=max((metrics.win_descent for metrics in family), default=self.win_descent),
        )


class PositionedGlyph(msgspec.Struct, frozen=True, kw_only=True):
    """Glyph of a shaped run with the byte its cluster starts at, its origin on the line, and HarfBuzz's advances and offsets, in font units."""

    name: str
    cluster: int
    x: float
    y: float
    x_advance: int
    y_advance: int
    x_offset: int
    y_offset: int


class GlyphRun(msgspec.Struct, frozen=True, kw_only=True):
    """Text shaped under one language, its glyphs in visual order and the glyph list `hb-shape` prints between its brackets, the form Fontspector's shaping tests hold."""

    text: str
    language: str | None
    glyphs: tuple[PositionedGlyph, ...]
    serialized: str

    @property
    def width(self) -> float:
        """Sum of the glyph advances."""
        return fsum(glyph.x_advance for glyph in self.glyphs)

    @property
    def names(self) -> tuple[str, ...]:
        """Glyph names in visual order."""
        return tuple(glyph.name for glyph in self.glyphs)

    @property
    def clusters(self) -> tuple[tuple[PositionedGlyph, ...], ...]:
        """Glyphs by cluster in visual order, a base with the marks HarfBuzz merged into its cluster."""
        return tuple(tuple(group) for _, group in groupby(self.glyphs, key=lambda glyph: glyph.cluster))


@dataclass(frozen=True, kw_only=True)
class OpenTypeFont:
    """TrueType or OpenType file contents, or one font of a collection by its number, with what HarfBuzz and fontTools read from them cached for as long as the font is held."""

    data: bytes
    number: int = 0

    @override
    def __getstate__(self) -> dict[str, object]:
        """Returns the fields alone, as what HarfBuzz read stays in its process."""
        return {field.name: getattr(self, field.name) for field in fields(self)}

    # --- [CONSTRUCTION]

    @staticmethod
    def of(data: bytes, /, *, number: int = 0) -> Outcome[OpenTypeFont]:
        """Opens TrueType, OpenType, WOFF or WOFF2 contents, or one font of a collection by its number.

        Returns:
            Ok(font), `UNREADABLE` for contents HarfBuzz reads no glyph from.
        """
        try:
            font = OpenTypeFont.of_tables(TTFont(BytesIO(data), recalcBBoxes=False)) if data[:4] in {b"wOFF", b"wOF2"} else OpenTypeFont(data=data, number=number)
        except TTLibError as error:
            return Error(Fault.of(Reason.UNREADABLE, "font", error))
        return Ok(font).filter_with(lambda held: held.native.glyph_count > 0, lambda _: Fault.of(Reason.UNREADABLE, "font", "HarfBuzz reads no glyph"))

    @staticmethod
    def read(path: Path, /, *, number: int = 0) -> Outcome[OpenTypeFont]:
        """Reads a font file, or compiles the drawings of a UFO, dated 1970 where it states no date, so equal drawings give equal bytes.

        Returns:
            Ok(font), `UNREADABLE` for a missing file, contents that are no font, or a UFO that does not compile.
        """
        if path.suffix.casefold() not in {".ufo", ".ufoz"}:
            return read_bytes(path).bind(partial(OpenTypeFont.of, number=number))
        try:
            ufo = ufoLib2.Font.open(path)
            ufo.info.openTypeHeadCreated = ufo.info.openTypeHeadCreated or f"{datetime.fromtimestamp(0, UTC):%Y/%m/%d %H:%M:%S}"
            tables = ufo2ft.compileTTF(ufo, featureCompilerClass=LayoutCompiler, useProductionNames=False)
            tables["head"].modified = tables["head"].created
            return Ok(OpenTypeFont.of_tables(tables))
        except (UFOLibError, ufo2ft.errors.Error, FeatureLibError) as error:
            return Error(Fault.of(Reason.UNREADABLE, path, error))

    @staticmethod
    def of_tables(tables: TTFont, /) -> OpenTypeFont:
        """Returns the font open fontTools tables hold as they are now, their timestamp left as set."""
        saved = copy(tables)
        saved.flavor, saved.recalcTimestamp = None, False
        with BytesIO() as buffer:
            saved.save(buffer, reorderTables=None)
            return OpenTypeFont(data=buffer.getvalue())

    # --- [TABLES]

    @property
    def woff2(self) -> bytes:
        """WOFF2 file contents of the font."""
        with BytesIO() as buffer:
            compress(BytesIO(self.data), buffer)
            return buffer.getvalue()

    @cached_property
    def tables(self) -> TTFont:
        """The font's tables through fontTools."""
        return TTFont(BytesIO(self.data), fontNumber=self.number, lazy=True)

    @cached_property
    def native(self) -> Face:  # type: ignore[no-any-unimported]
        """The font through HarfBuzz."""
        return Face(self.data, self.number)

    @cached_property
    def _shaper(self) -> Font:  # type: ignore[no-any-unimported]
        return Font(self.native)

    @cached_property
    def upem(self) -> int:
        """Units per em."""
        return int(self.native.upem)

    @cached_property
    def order(self) -> tuple[str, ...]:
        """Glyph names in glyph order, the missing glyph first."""
        return tuple(map(self._shaper.glyph_to_string, range(self.native.glyph_count)))

    @cached_property
    def encoded(self) -> frozendict[int, str]:
        """Glyph names by the code point each is mapped at."""
        return frozendict({code: self.order[glyph] for code in self.native.unicodes if (glyph := self._shaper.get_nominal_glyph(code)) is not None})

    @cached_property
    def marks(self) -> frozenset[str]:
        """Names of the glyphs GDEF classes as marks."""
        return frozenset(name for glyph, name in enumerate(self.order) if self.native.get_layout_glyph_class(glyph) == OTLayoutGlyphClass.MARK)

    @cached_property
    def metrics(self) -> VerticalMetrics:
        """Vertical metrics the tables state."""
        head, hhea, os2, post = (vars(self.tables[tag]) for tag in ("head", "hhea", "OS/2", "post"))
        return msgspec.convert(
            {
                "ascender": hhea["ascent"],
                "descender": hhea["descent"],
                "line_gap": hhea["lineGap"],
                "win_ascent": os2["usWinAscent"],
                "win_descent": os2["usWinDescent"],
                "x_height": os2.get("sxHeight", 0),
                "cap_height": os2.get("sCapHeight", 0),
                "caret_offset": hhea["caretOffset"],
                "italic_angle": post["italicAngle"],
                "lowest_ppem": head["lowestRecPPEM"],
            },
            VerticalMetrics,
        )

    @cached_property
    def info(self) -> FontInfo:
        """What the tables state about the font."""
        head, os2, named = vars(self.tables["head"]), vars(self.tables["OS/2"]), self.tables["name"].getDebugName
        return msgspec.convert(
            {
                "created": datetime.fromtimestamp(head["created"] + epoch_diff, UTC),
                "version": divmod(round(head["fontRevision"] * 1000), 1000),
                "vendor": os2["achVendID"].strip() or None,
                "embedding": tuple(bit for bit in range(16) if os2["fsType"] >> bit & 1),
                "names": {number: text for number in INFO_NAMES if (text := (named(number) or "").strip())},
            },
            FontInfo,
        )

    @cached_property
    def outline(self) -> Callable[[str], Outline]:
        """Drawing of a glyph by its name."""
        shaper = self._shaper

        @cache
        def drawn(name: str, /) -> Outline:
            return Outline.of(partial(shaper.draw_glyph_with_pen, shaper.glyph_from_string(name)))

        return drawn

    # --- [SHAPING]

    def shaped(
        self,
        text: str,
        /,
        *,
        language: str | None = None,
        features: Mapping[str, int | bool | Sequence[tuple[int, int, int | bool]]] = frozendict(),
        shapers: tuple[str, ...] = ("ot",),
        direction: Literal["ltr", "rtl", "ttb", "btt"] | None = None,
        script: str | None = None,
    ) -> GlyphRun:
        """Shapes text with explicit segment properties or HarfBuzz defaults.

        Args:
            text: Characters of the run.
            language: BCP 47 tag selecting the font's language system, `None` for its default system.
            features: OpenType features by tag, over the whole run or over ranges of clusters.
            shapers: HarfBuzz shapers in fallback order, empty for its default.
            direction: Run direction in place of the guessed one.
            script: ISO 15924 script in place of the guessed one.

        Returns:
            The run with each glyph at its pen position.

        Notes:
            HarfBuzz raises `RuntimeError` for a shaper it was built without.
        """
        if not text:
            return GlyphRun(text=text, language=language, glyphs=(), serialized="")
        shaper, buffer = self._shaper, Buffer()
        buffer.add_utf8(text.encode())
        buffer.direction, buffer.script = direction or "", script or ""
        buffer.guess_segment_properties()
        buffer.language = language or ""
        shape(shaper, buffer, dict(features), shapers=list(shapers))
        positions = buffer.glyph_positions
        pens = islice(accumulate(positions, lambda pen, position: (pen[0] + position.x_advance, pen[1] + position.y_advance), initial=(0, 0)), len(positions))
        return GlyphRun(
            text=text,
            language=language,
            glyphs=tuple(
                PositionedGlyph(
                    name=shaper.glyph_to_string(info.codepoint),
                    cluster=info.cluster,
                    x=x + position.x_offset,
                    y=y + position.y_offset,
                    x_advance=position.x_advance,
                    y_advance=position.y_advance,
                    x_offset=position.x_offset,
                    y_offset=position.y_offset,
                )
                for info, position, (x, y) in zip(buffer.glyph_infos, positions, pens, strict=True)
            ),
            serialized=buffer.serialize(shaper).removeprefix("[").removesuffix("]"),
        )

    def outlines(self, run: GlyphRun, /) -> tuple[Outline, ...]:
        """Returns the drawing of each glyph of a run at its place on the line."""
        return tuple(self.outline(glyph.name).shifted(glyph.x, glyph.y) for glyph in run.glyphs)

    @cached_property
    def _placed(self) -> Callable[[str, str | None], tuple[bool, tuple[tuple[PositionedGlyph, Box], ...]]]:
        @cache
        def line(text: str, language: str | None, /) -> tuple[bool, tuple[tuple[PositionedGlyph, Box], ...]]:
            run = self.shaped(text, language=language)
            return self.order[0] not in run.names, tuple((glyph, box.shifted(glyph.x, glyph.y)) for glyph in run.glyphs if (box := self.outline(glyph.name).bounds))

        return line

    def inked(self, text: str, language: str | None = None, /) -> tuple[tuple[PositionedGlyph, Box], ...]:
        """Returns the glyphs of a text that draw anything, each with its extent on the line."""
        return self._placed(text, language)[1]

    def ink_bounds(self, text: str, language: str | None = None, /) -> Box | None:
        """Returns the extent of a text's drawing, `None` for a blank text or one holding a character the font lacks."""
        complete, held = self._placed(text, language)
        return reduce(Box.__or__, (box for _, box in held)) if held and complete else None


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FontInfo", "GlyphRun", "OpenTypeFont", "PositionedGlyph", "VerticalMetrics"]
