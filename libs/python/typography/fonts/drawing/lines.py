"""Letters of a face set beside each other at their joints or their kerned distance, and which places of a shape beside them are clear."""

from functools import cached_property, reduce
lazy from collections.abc import Container, Iterable, Iterator, Mapping
lazy from itertools import permutations, product
lazy import math
lazy import unicodedata

import msgspec
lazy from fontTools.otlLib.builder import LOOKUP_FLAG_IGNORE_MARKS
lazy import numpy
lazy from numpy.typing import NDArray
lazy import shapely

lazy from rasm.fonts.drawing import measures
lazy from rasm.fonts.faces import Face
lazy from rasm.fonts.sources.glyphs import Glyph, Role, Source
lazy from rasm.fonts.sources.lookups import Adjustment, members
lazy from rasm.records.iterables import grouped

# --- [TYPES] ----------------------------------------------------------------------------


class Line(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Letters of a face that take marks, set beside each other at their joints or their kerned distance, and the height they join at."""

    glyphs: tuple[Glyph, ...]
    clearance: float
    level: float
    kerns: Mapping[bool, Mapping[tuple[str, ...], int]] | None = None

    @cached_property
    def names(self) -> tuple[str, ...]:
        """Name of each letter."""
        return tuple(glyph.name.text for glyph in self.glyphs)

    @cached_property
    def _neighbors(self) -> Mapping[tuple[bool, bool], NDArray[numpy.intp]]:
        """Letters on either side by whether they join toward the owner, in drawing order."""
        return {
            (after, joined): numpy.array([index for index, glyph in enumerate(self.glyphs) if (glyph.name.form.right if after else glyph.name.form.left) == joined], dtype=numpy.intp)
            for after, joined in product((False, True), repeat=2)
        }

    @cached_property
    def _joints(self) -> Mapping[bool, NDArray[numpy.float64]]:
        return {after: numpy.array([measures.joint(glyph, self.level, after=after) for glyph in self.glyphs], dtype=numpy.float64) for after in (False, True)}

    def neighbors(self, owner: int, /, *, after: bool) -> tuple[NDArray[numpy.intp], bool]:
        """Letters that can stand on one side of a letter, and whether they join it."""
        form = self.glyphs[owner].name.form
        joins = form.left if after else form.right
        return self._neighbors[after, joins], joins

    def beside(self, owner: int, /, *, after: bool) -> tuple[NDArray[numpy.intp], NDArray[numpy.float64], NDArray[numpy.float64]]:
        """Letters beside a marked letter and their origins where marked and bare. Without kerning tables only joined letters take part."""
        letters, joins = self.neighbors(owner, after=after)
        tables = self.kerns
        if joins or tables is None:
            held = letters if joins else letters[:0]
            places = self._joints[after][owner] - self._joints[not after][held]
            return held, places, places

        def kerned(kerns: Mapping[tuple[str, ...], int], /) -> NDArray[numpy.float64]:
            glyph = self.glyphs[owner]
            offsets = [
                -other.advance - kerns.get((glyph.name.text, other.name.text), 0) if after else glyph.advance + kerns.get((other.name.text, glyph.name.text), 0)
                for other in (self.glyphs[index] for index in letters)
            ]
            return numpy.column_stack((offsets, numpy.zeros(len(letters))))

        marked = kerned(tables[True])
        return letters, marked, marked if after else kerned(tables[False])

    @staticmethod
    def steps(reach: float, /) -> tuple[int, ...]:
        """Whole steps through a reach, one by one near the seat and at quarter intervals of each doubling farther away."""
        limit = math.floor(math.nextafter(reach, math.inf))
        intervals = (range(1 << power, min(limit, 2 << power), 1 << max(0, power - 2)) for power in range(limit.bit_length()))
        return (*(*interval for interval in intervals), limit) if limit else ()


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [LINES]


def lined(source: Source, face: Face, level: float, /) -> Line:
    """Letters, the ligatures a lookup forms from them, and the spaces a pause mark stands on, without the `calt` forms that take the moves of the letter they stand for."""
    letters = (glyph for glyph in source.by_role(Role.LETTER) if source.bounds(glyph.name.text))
    spaces = (source.named[name] for code in face.script.spaces if (name := source.key(code)) in source.named and source.named[name].anchors)
    glyphs = tuple(source.drawn(glyph.name.text) for glyph in (*letters, *ligatures(source), *spaces) if glyph.name.base == glyph.name.text)
    names = frozenset(glyph.name.text for glyph in glyphs)
    return Line(glyphs=glyphs, kerns={marked: _kerns(source, names, marked=marked) for marked in (False, True)}, clearance=face.proportions.clearance * source.upem, level=level)


def ligatures(source: Source, /) -> tuple[Glyph, ...]:
    """Ligatures of letters a lookup of the source forms."""
    formed = {target for lookup in source.substitutions for targets in lookup.rules.values() for target in targets}
    return tuple(glyph for glyph in source.by_role(Role.LIGATURE) if glyph.name.text in formed and all(unicodedata.category(chr(code)) == "Lo" for code in glyph.name.codes))


def _kerns(source: Source, names: Container[str], /, *, marked: bool) -> dict[tuple[str, ...], int]:
    """Distance `kern` adds after the first of each pair of some letters, the lookups that see marks left out where one follows it."""
    held = (lookup.rules for lookup in source.lookups if isinstance(lookup, Adjustment) and "kern" in lookup.features and (not marked or lookup.flags & LOOKUP_FLAG_IGNORE_MARKS))
    rows = ((pair, value.x_advance) for rules in held for parts, value in rules.items() if len(parts) > 1 for pair in product(*(filter(names.__contains__, members(part)) for part in parts)))
    return {pair: sum(values) for pair, values in grouped(rows).items()}


# --- [CLASSES]


def products(rows: Iterable[tuple[int, ...]], /) -> tuple[tuple[frozenset[int], ...], ...]:
    """Sets of letters whose combinations are exactly some rows, in the fewest any order of joining the columns gives."""
    single = tuple(tuple(frozenset((letter,)) for letter in row) for row in dict.fromkeys(rows))

    def joined(held: tuple[tuple[frozenset[int], ...], ...], column: int, /) -> tuple[tuple[frozenset[int], ...], ...]:
        alike = grouped(((row[:column], row[column + 1 :]), row[column]) for row in held)
        return tuple((*left, frozenset().union(*letters), *right) for (left, right), letters in alike.items())

    return min((reduce(joined, order, single) for order in permutations(range(len(single[0])))), key=len)


def cells[A](answers: Mapping[tuple[int, int], A], /) -> Iterator[tuple[frozenset[int], frozenset[int], A]]:
    """Returns the pairs of numbers by their answer, as classes of first ones that answer alike beside every second one, and the other way round."""

    def alike(at: int, /) -> tuple[frozenset[int], ...]:
        rows = grouped((pair[at], (pair[1 - at], answer)) for pair, answer in answers.items())
        return tuple(map(frozenset, grouped((frozenset(row), held) for held, row in rows.items()).values()))

    return ((ones, others, answers[pair]) for ones, others in product(alike(0), alike(1)) if (pair := (min(ones), min(others))) in answers)


# --- [GEOMETRY]


def grown(areas: Iterable[shapely.Geometry], distance: float, /) -> NDArray[numpy.object_]:
    """Areas grown by a distance to within a unit, prepared for repeated tests."""
    grown = shapely.simplify(shapely.buffer(numpy.array(list(areas), dtype=numpy.object_), distance), 1.0)
    shapely.prepare(grown)
    return numpy.atleast_1d(grown)


def moved(area: shapely.Geometry, shifts: NDArray[numpy.float64], /) -> list[shapely.Geometry]:
    """An area at each of several places."""
    size = int(shapely.get_num_coordinates(area))
    return list(shapely.transform(numpy.full(len(shifts), area, dtype=numpy.object_), lambda points: points + numpy.repeat(shifts, size, axis=0)))


def stands_clear(area: shapely.Geometry, blocked: NDArray[numpy.object_], places: NDArray[numpy.float64], moves: NDArray[numpy.float64], /) -> NDArray[numpy.bool]:
    """Whether an area keeps out of each blocked one at each move, the extents alone deciding it where they stand apart."""
    near = _overlaps(area, blocked, places, moves)
    rows, columns = near.nonzero()
    near[rows, columns] = shapely.intersects(blocked[rows], moved(area, moves[columns] - places[rows]))
    return ~near


def meets(area: shapely.Geometry, blocked: NDArray[numpy.object_], places: NDArray[numpy.float64], moves: NDArray[numpy.float64], /) -> NDArray[numpy.intp]:
    """Moves up to the last at which an area meets each blocked one, counted from the first."""
    near = _overlaps(area, blocked, places, moves)
    met = numpy.zeros(len(blocked), dtype=numpy.intp)
    while len(rows := numpy.flatnonzero(near.any(axis=1))):
        last = near.shape[1] - 1 - near[rows, ::-1].argmax(axis=1)
        touching = shapely.intersects(blocked[rows], moved(area, moves[last] - places[rows]))
        met[rows[touching]] = last[touching] + 1
        near[rows[touching]] = False
        near[rows, last] = False
    return met


def _overlaps(area: shapely.Geometry, blocked: NDArray[numpy.object_], places: NDArray[numpy.float64], moves: NDArray[numpy.float64], /) -> NDArray[numpy.bool]:
    """Whether the extents of an area and of each blocked one share ground at each move."""
    (least, most), bounds = numpy.reshape(shapely.bounds(area), (2, 2)), shapely.bounds(blocked).reshape(-1, 2, 2) + places[:, None]
    across, up = ((least[axis] + moves[:, axis] < bounds[:, 1, axis][:, None]) & (most[axis] + moves[:, axis] > bounds[:, 0, axis][:, None]) for axis in (0, 1))
    met: NDArray[numpy.bool] = numpy.logical_and(across, up)
    return met


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
