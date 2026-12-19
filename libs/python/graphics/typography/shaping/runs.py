"""Shaped runs of a compiled font through HarfBuzz, their `hb-shape` text, and the outlines they place."""

from dataclasses import dataclass
from functools import cache, cached_property, partial, reduce
from typing import Literal, override
lazy from collections.abc import Callable, Iterable, Mapping, Sequence
lazy from graphlib import TopologicalSorter
lazy from io import BytesIO
lazy from itertools import accumulate, groupby, islice
lazy from math import fsum
lazy from time import perf_counter

import msgspec
lazy from expression import Ok
lazy from fontTools.misc.transform import Offset
lazy from fontTools.ttLib import getTableClass, TTFont
lazy from fontTools.ttLib.ttFont import GlyphOrder
lazy from uharfbuzz import Buffer, Face, Font, OTLayoutGlyphClass, shape

lazy from rasm.records.faults import Fault, Outcome, Reason

lazy from ..faces.glyphs import Point, traced
lazy from ..faces.tables import Header
lazy from ..outlines import paths

# --- [MODELS] ---------------------------------------------------------------------------


class Placed(msgspec.Struct, frozen=True, kw_only=True):
    """Glyph name and cluster with HarfBuzz advances, offsets, and placed origin in font units."""

    glyph: str
    cluster: int
    x: float
    y: float
    advance: float
    y_advance: float
    dx: int
    dy: int


class Shaped(msgspec.Struct, frozen=True, kw_only=True):
    """Text shaped under one language, its glyphs in visual order and the glyph list `hb-shape` prints between its brackets, the form fontspector expectations hold."""

    text: str
    language: str | None
    placed: tuple[Placed, ...]
    serialized: str

    @property
    def width(self) -> float:
        """Sum of glyph advances."""
        return fsum(placed.advance for placed in self.placed)

    @property
    def names(self) -> tuple[str, ...]:
        """Glyph keys in visual order."""
        return tuple(placed.glyph for placed in self.placed)

    @property
    def clusters(self) -> tuple[tuple[Placed, ...], ...]:
        """Glyphs grouped by cluster in visual order, a base with the marks HarfBuzz merged into its cluster."""
        return tuple(tuple(group) for _, group in groupby(self.placed, key=lambda placed: placed.cluster))


# --- [SERVICES] -------------------------------------------------------------------------


@dataclass(frozen=True, kw_only=True, eq=False)
class Binary[T: bytes | TTFont = bytes]:
    """Font bytes or native tables with their HarfBuzz reader and geometry caches, released with the binary.

    Native tables compile once when opened; later edits enter shaping through a new reader.
    """

    # --- [IDENTITY]

    data: T
    font_number: int = 0

    @override
    def __eq__(self, other: object, /) -> bool:
        """Compares byte inputs by value and native table snapshots by reader identity."""
        return self is other or (isinstance(self.data, bytes) and isinstance(other, Binary) and (self.data, self.font_number) == (other.data, other.font_number))

    @override
    def __hash__(self) -> int:
        """Hashes the same byte value or native reader identity used by equality."""
        return hash((self.data, self.font_number)) if isinstance(self.data, bytes) else object.__hash__(self)

    # --- [READS]

    @cached_property
    def upem(self) -> int:
        """Units per em the native face states."""
        return int(self.face.upem)

    @cached_property
    def face(self) -> Face:  # type: ignore[no-any-unimported]
        """Opens one native face from supplied bytes or compiled native tables."""
        match self.data:
            case TTFont() as data:
                tables = {
                    tag: data.getTableData(tag)
                    for tag in TopologicalSorter({
                        tag: tuple(dependency for dependency in getTableClass(tag).dependencies if dependency in data)
                        for tag in data.keys()  # ruff: ignore[in-dict-keys]
                        if tag != GlyphOrder.__name__
                    }).static_order()
                }
                face = Face.create_for_tables(lambda _face, tag, _data: tables.get(tag), None)
                face.set_get_table_tags_func(lambda _face, _data: list(tables))
                return face
            case data:
                return Face(data, self.font_number)

    @cached_property
    def _font(self) -> Font:  # type: ignore[no-any-unimported]
        """Creates the private shaping font from its native face."""
        return Font(self.face)

    @staticmethod
    def of(data: bytes, /, *, font_number: int = 0) -> Outcome[Binary[bytes]]:
        """Opens font bytes through HarfBuzz.

        Args:
            data: TrueType, OpenType, or font collection file contents.
            font_number: Index of the face within a collection.

        Returns:
            Ok(binary), `UNREADABLE` fault for bytes HarfBuzz reads no glyph from.
        """
        return Ok(Binary(data=data, font_number=font_number)).filter_with(lambda binary: binary.face.glyph_count > 0, lambda _: Fault.of(Reason.UNREADABLE, "font binary", "HarfBuzz reads no glyph"))

    @cached_property
    def order(self) -> tuple[str, ...]:
        """Glyph names in the native face's glyph order."""
        return tuple(map(self._font.glyph_to_string, range(self.face.glyph_count)))

    @cached_property
    def tables(self) -> TTFont:
        """Native table reader sharing the binary's lifetime."""
        return data if isinstance(data := self.data, TTFont) else TTFont(BytesIO(data), fontNumber=self.font_number, lazy=True)

    @cached_property
    def header(self) -> Header:
        """Header table fields of the binary."""
        return Header.read(self.tables)

    @cached_property
    def encoded(self) -> frozendict[int, str]:
        """Code points the native cmap maps to glyph names."""
        return frozendict({code: self.order[self._font.get_nominal_glyph(code)] for code in self.face.unicodes})

    @cached_property
    def marks(self) -> frozenset[str]:
        """Glyph names the native GDEF classes as marks."""
        return frozenset(name for glyph, name in enumerate(self.order) if self.face.get_layout_glyph_class(glyph) == OTLayoutGlyphClass.MARK)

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
    ) -> Shaped:
        """Shapes text with explicit segment properties or HarfBuzz defaults.

        Args:
            text: Characters of the run.
            language: BCP 47 tag selecting the font's language system, `None` for its default system.
            features: Native feature selectors over the whole run or cluster ranges.
            shapers: Native shapers in fallback order, empty for the native default.
            direction: Run direction in place of the guessed one.
            script: ISO 15924 script in place of the guessed one.

        Returns:
            The run with each glyph at its accumulated pen position.

        Notes:
            Unavailable requested shapers raise the native RuntimeError.
        """
        if not text:
            return Shaped(text=text, language=language, placed=(), serialized="")
        font, buffer = self._font, Buffer()
        buffer.add_utf8(text.encode())
        if direction is not None:
            buffer.direction = direction
        if script is not None:
            buffer.script = script
        if language is not None:
            buffer.language = language
        buffer.guess_segment_properties()
        shape(font, buffer, dict(features), shapers=list(shapers) or None)
        positions = buffer.glyph_positions
        pens = islice(accumulate(positions, lambda pen, position: (pen[0] + position.x_advance, pen[1] + position.y_advance), initial=(0, 0)), len(positions))
        return Shaped(
            text=text,
            language=language,
            placed=tuple(
                Placed(
                    glyph=self.order[info.codepoint],
                    cluster=info.cluster,
                    x=x + position.x_offset,
                    y=y + position.y_offset,
                    advance=position.x_advance,
                    y_advance=position.y_advance,
                    dx=position.x_offset,
                    dy=position.y_offset,
                )
                for info, position, (x, y) in zip(buffer.glyph_infos, positions, pens, strict=True)
            ),
            serialized=buffer.serialize(font).removeprefix("[").removesuffix("]"),
        )

    def timed(self, texts: Iterable[str], /) -> float:
        """Measures seconds one pass of real shaping over the texts takes."""
        start = perf_counter()
        for text in texts:
            self.shaped(text)
        return perf_counter() - start

    # --- [GEOMETRY]

    @cached_property
    def outline(self) -> Callable[[str], tuple[tuple[Point, ...], ...]]:
        """Glyph drawings as quadratic contours, memoized for this binary."""
        font = self._font

        @cache
        def drawn(name: str, /) -> tuple[tuple[Point, ...], ...]:
            return traced(partial(font.draw_glyph_with_pen, font.glyph_from_string(name)))

        return drawn

    @cached_property
    def extent(self) -> Callable[[str], paths.Box | None]:
        """Curve extents of glyph drawings, memoized for this binary."""
        outlines = self.outline

        @cache
        def measured(glyph: str, /) -> paths.Box | None:
            return paths.bounds(outlines(glyph))

        return measured

    @cached_property
    def pieces(self) -> Callable[[str], tuple[tuple[float, tuple[tuple[Point, ...], ...]], ...]]:
        """Glyph drawings split into `paths.groups` with each group's filled area, largest first, memoized for this binary."""
        outlines = self.outline

        @cache
        def split(glyph: str, /) -> tuple[tuple[float, tuple[tuple[Point, ...], ...]], ...]:
            return tuple(sorted(((paths.area(group), group) for group in paths.groups(outlines(glyph))), key=lambda held: held[0], reverse=True))

        return split

    @cached_property
    def _placements(self) -> Callable[[str, str | None], tuple[Shaped, tuple[tuple[Placed, paths.Box], ...]]]:
        @cache
        def placed(text: str, language: str | None, /) -> tuple[Shaped, tuple[tuple[Placed, paths.Box], ...]]:
            run = self.shaped(text, language=language)
            return run, tuple((glyph, box.shifted(glyph.x, glyph.y)) for glyph in run.placed if (box := self.extent(glyph.glyph)))

        return placed

    def placed_extents(self, text: str, language: str | None, /) -> tuple[tuple[Placed, paths.Box], ...]:
        """Shaped glyphs with their curve extents at their positions."""
        return self._placements(text, language)[1]

    def run_extent(self, text: str, language: str | None, /) -> paths.Box | None:
        """Curve extent of a fully supported run, or `None` for missing glyphs or empty ink."""
        run, extents = self._placements(text, language)
        return reduce(paths.Box.__or__, (box for _, box in extents)) if extents and self.order[0] not in run.names else None

    def drawn(self, run: Shaped, /) -> tuple[tuple[tuple[Point, ...], ...], ...]:
        """Moves each glyph outline of a run to its placed position, in visual order."""
        return tuple(paths.transformed(self.outline(placed.glyph), Offset(placed.x, placed.y)) for placed in run.placed)
