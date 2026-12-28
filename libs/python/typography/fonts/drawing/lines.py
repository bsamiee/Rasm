"""Letters of a face set beside each other at their joints or their kerned distance, and which places of a shape beside them are clear."""

from dataclasses import dataclass
from functools import cached_property, reduce
lazy from collections.abc import Container, Iterable, Iterator, Mapping
lazy import copy
lazy from itertools import permutations, product
lazy import unicodedata

lazy from fontTools.otlLib.builder import LOOKUP_FLAG_IGNORE_MARKS
lazy import numpy
lazy from numpy.typing import NDArray
lazy import shapely

lazy from rasm.fonts.drawing import measures
lazy from rasm.fonts.faces import Face
lazy from rasm.fonts.sources.glyphs import Glyph, Role, Source
lazy from rasm.fonts.sources.lookups import Adjustment, ChainedSubstitution, members, Substitution
lazy from rasm.records.iterables import grouped

# --- [TYPES] ----------------------------------------------------------------------------


@dataclass(frozen=True, kw_only=True)
class Line:
    """Letters of a face that take marks, set beside each other at their joints or their kerned distance, and the height they join at."""

    glyphs: tuple[Glyph, ...]
    kerns: Mapping[bool, Mapping[tuple[str, ...], int]]
    upem: int
    clearance: float
    level: float

    @cached_property
    def names(self) -> tuple[str, ...]:
        """Name of each letter."""
        return tuple(glyph.name.text for glyph in self.glyphs)

    @cached_property
    def grown(self) -> NDArray[numpy.object_]:
        """Area around each letter that a mark of another keeps out of."""
        return grown([glyph.outline.region for glyph in self.glyphs], self.clearance)

    def beside(self, owner: int, /, *, after: bool) -> tuple[NDArray[numpy.intp], Mapping[bool, NDArray[numpy.float64]]]:
        """Letters that can stand on one side of a marked letter by their joining forms, with the place of each from the letter's own origin where it is marked itself and where it is bare."""
        glyph = self.glyphs[owner]
        letters = tuple(index for index, other in enumerate(self.glyphs) for first, second in ((glyph, other) if after else (other, glyph),) if second.name.form.right == first.name.form.left)

        def step(first: Glyph, second: Glyph, kerns: Mapping[tuple[str, ...], int], /) -> tuple[float, float]:
            """Way from the origin of a letter to that of the one after it."""
            (left, foot), (right, top) = measures.joint(first, self.level, after=True), measures.joint(second, self.level, after=False)
            return (left - right, foot - top) if first.name.form.left else (-second.advance - kerns.get((first.name.text, second.name.text), 0), 0.0)

        def places(kerns: Mapping[tuple[str, ...], int], /) -> NDArray[numpy.float64]:
            held = (step(glyph, other, kerns) if after else tuple(-way for way in step(other, glyph, kerns)) for other in (self.glyphs[index] for index in letters))
            return numpy.array(tuple(held), dtype=numpy.float64).reshape(-1, 2)

        return numpy.array(letters, dtype=numpy.intp), {marked: places(self.kerns[marked or after]) for marked in (False, True)}


# --- [OPERATIONS] -----------------------------------------------------------------------


def lined(source: Source, face: Face, level: float, /) -> Line:
    """Letters, the ligatures a lookup forms from them, and the spaces a pause mark stands on, without the `calt` forms that take the moves of the letter they stand for."""
    letters = (glyph for glyph in source.by_role(Role.LETTER) if source.bounds(glyph.name.text))
    spaces = (source.named[name] for code in face.script.spaces if (name := source.key(code)) in source.named and source.named[name].anchors)
    glyphs = tuple(source.drawn(glyph.name.text) for glyph in (*letters, *ligatures(source), *spaces) if not alternate(glyph))
    names = frozenset(glyph.name.text for glyph in glyphs)
    return Line(glyphs=glyphs, kerns={marked: _kerns(source, names, marked=marked) for marked in (False, True)}, upem=source.upem, clearance=face.proportions.clearance * source.upem, level=level)


def _kerns(source: Source, names: Container[str], /, *, marked: bool) -> dict[tuple[str, ...], int]:
    """Distance `kern` adds after the first of each pair of some letters, the lookups that see marks left out where one follows it."""
    held = (lookup.rules for lookup in source.lookups if isinstance(lookup, Adjustment) and "kern" in lookup.features and (not marked or lookup.flags & LOOKUP_FLAG_IGNORE_MARKS))
    rows = ((pair, value.x_advance) for rules in held for parts, value in rules.items() if len(parts) > 1 for pair in product(*(filter(names.__contains__, members(part)) for part in parts)))
    return {pair: sum(values) for pair, values in grouped(rows).items()}


def base(glyph: Glyph, /) -> str:
    """Name of the letter a glyph is a `calt` form of, its own where it is none."""
    return copy.replace(glyph.name, suffixes=tuple(suffix for suffix in glyph.name.suffixes if not suffix.startswith("calt"))).text


def ligatures(source: Source, /) -> tuple[Glyph, ...]:
    """Ligatures of letters a lookup of the source forms."""
    formed = {
        target
        for lookup in source.lookups
        for applied in ((lookup,) if isinstance(lookup, Substitution) else lookup.substitutions if isinstance(lookup, ChainedSubstitution) else ())
        for targets in applied.rules.values()
        for target in targets
    }
    return tuple(glyph for glyph in source.by_role(Role.LIGATURE) if glyph.name.text in formed and all(unicodedata.category(chr(code)) == "Lo" for code in glyph.name.codes))


def alternate(glyph: Glyph, /) -> bool:
    return any(suffix.startswith("calt") for suffix in glyph.name.suffixes)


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


def _overlaps(area: shapely.Geometry, blocked: NDArray[numpy.object_], places: NDArray[numpy.float64], moves: NDArray[numpy.float64], /) -> NDArray[numpy.bool]:
    """Whether the extents of an area and of each blocked one share ground at each move."""
    (least, most), bounds = numpy.reshape(shapely.bounds(area), (2, 2)), shapely.bounds(blocked).reshape(-1, 2, 2) + places[:, None]
    across, up = ((least[axis] + moves[:, axis] < bounds[:, 1, axis][:, None]) & (most[axis] + moves[:, axis] > bounds[:, 0, axis][:, None]) for axis in (0, 1))
    met: NDArray[numpy.bool] = numpy.logical_and(across, up)
    return met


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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
