"""Runs of marks over the letters of a line: what each covers, where letters seat it, the places it can move to, and the glyphs it is there."""

from dataclasses import dataclass
from functools import cache, cached_property, reduce
lazy from collections.abc import Callable, Collection, Iterable, Mapping
lazy import copy
lazy from itertools import accumulate
lazy import math
lazy import unicodedata

lazy from fontTools.otlLib.builder import LOOKUP_FLAG_IGNORE_BASE_GLYPHS, LOOKUP_FLAG_IGNORE_LIGATURES
lazy import numpy
lazy from numpy.typing import NDArray
lazy import shapely
lazy from ufo2ft.featureWriters.markFeatureWriter import LIGA_SEPARATOR, MARK_PREFIX

lazy from rasm.fonts.corpora import mark_runs
lazy from rasm.fonts.drawing import dots
lazy from rasm.fonts.drawing.lines import base, grown, Line, meets, moved, stands_clear
lazy from rasm.fonts.faces import Face
lazy from rasm.fonts.sources.glyphs import Anchor, Component, Glyph, Role, Side, Source
lazy from rasm.fonts.sources.lookups import Applied, ChainedAdjustment, ChainedSubstitution, Context, Substitution
lazy from rasm.fonts.sources.outlines import Outline
lazy from rasm.records.iterables import grouped

# --- [VALUES] ---------------------------------------------------------------------------

_SHADDA = "\N{ARABIC SHADDA}"

_STEPS = (1, 2, 3, 4, 5, 7, 10, 16, 26, 42)
"""Steps a run tries to either side."""

# --- [TYPES] ----------------------------------------------------------------------------

type Place = tuple[int, int]
"""Where a run stands: its steps aside, and the shared height it is raised to, 0 where its letter seats it."""

type Names = tuple[str, ...]

type Tail = tuple[Names, ...]
"""Marks that can stand on the first one of a run, by position."""


@dataclass(frozen=True, kw_only=True, eq=False)
class LettersBeside:
    """Letters that can stand beside a marked one.

    Attributes:
        between: Ways they stand at one place: `bare` before it, `marked` before it with marks of their own between, or `after` it.
        letters: Letters by their place in the line, or by the number of a variant where they can take more than one form there.
        places: Way from the marked letter's origin to each.
        areas: Area around each that a mark keeps out of.
    """

    between: Names
    letters: NDArray[numpy.intp]
    places: NDArray[numpy.float64]
    areas: NDArray[numpy.object_]

    def __getitem__(self, chosen: NDArray[numpy.intp], /) -> LettersBeside:
        """Returns some of them."""
        return LettersBeside(between=self.between, letters=self.letters[chosen], places=self.places[chosen], areas=self.areas[chosen])


@dataclass(frozen=True, kw_only=True, eq=False)
class MarkRuns:
    """Marks of a side over the letters of a line, heights counted away from the letters and lengths in units of the font.

    Attributes:
        line: Letters with the kerning between them.
        spelled: Every form of each letter.
        forms: Forms a letter can take beside another, whether it stands after that one or before it.
        drawing: Area of a form by name.
        side: Side the marks stand on.
        marks: Marks of the side by name.
        runs: Marks a letter carries together, in the order they stack.
        common: Marks of ordinary text, which are measured each alone.
        passed: Vowels of the other side, which tell that a letter stands between two runs.
        unvoweled: Characters that carry no vowel inside a ligature.
        shift: Farthest a run moves aside.
    """

    line: Line
    spelled: tuple[Names, ...]
    forms: Callable[[int, int, bool], Names]
    drawing: Callable[[str], shapely.Geometry]
    side: Side
    marks: Mapping[str, Glyph]
    runs: tuple[Names, ...]
    common: frozenset[str]
    passed: Names
    unvoweled: Collection[int]
    shift: float

    @classmethod
    def of(cls, source: Source, face: Face, line: Line, side: Side, /) -> MarkRuns:
        """Reads the runs a face's texts hold on a side of the letters of a line."""
        corpus, depth = face.coverage.corpus, face.proportions.mark_depth
        marks = {
            glyph.name.text: glyph
            for glyph in map(source.drawn, (held.name.text for held in source.by_role(Role.MARK)))
            if Side.of(glyph.name.codes[0]) is side and glyph.anchors and glyph.anchors[0].name.startswith(f"{MARK_PREFIX}{side}")
        }

        def stacked(run: str, /) -> Names:
            """Names of the marks of the side in a run, in the order HarfBuzz sets them, a shadda first and the others by combining class."""
            held = sorted(run, key=lambda character: (character != _SHADDA, unicodedata.combining(character)))
            return tuple(source.key(ord(character)) for character in held if Side.of(ord(character)) is side)

        forms = grouped((base(glyph), glyph.name.text) for glyph in source.glyphs)
        typed = tuple(run for text in (*corpus.vowels, *corpus.mark_stacks, *corpus.word_runs) for marked, run in mark_runs(text) if marked)
        runs = {(source.key(code),) for code in face.script.marks} | {stacked(run)[:depth] for run in typed}
        vowels = tuple(ord(vowel) for vowel in corpus.vowels if len(vowel) == 1 and vowel != _SHADDA)
        return cls(
            line=line,
            spelled=tuple(forms[name] for name in line.names),
            forms=dots.shown(source, line),
            drawing=lambda name: source.drawn(name).outline.region,
            side=side,
            marks=marks,
            runs=tuple(sorted(run for run in runs if run and all(name in marks for name in run))),
            common=frozenset(source.key(ord(character)) for text in (*corpus.vowels, *corpus.plain, *corpus.marked) for marked, run in mark_runs(text) if marked for character in run),
            passed=tuple(glyph.name.text for glyph in source.by_role(Role.MARK) if glyph.name.codes[0] in vowels and Side.of(glyph.name.codes[0]) is not side),
            unvoweled=face.script.unvoweled,
            shift=face.proportions.mark_shift * source.upem,
        )

    # --- [MEASURES]

    @property
    def unit(self) -> float:
        """Clearance, the measure of every place."""
        return self.line.clearance or 1.0

    @property
    def step(self) -> float:
        """Way between two places aside, half the clearance."""
        return self.unit / 2

    @cached_property
    def steps(self) -> tuple[int, ...]:
        """Steps a run can take aside, the shortest first."""
        return tuple(sign * step for step in _STEPS if step * self.step <= self.shift + 1e-6 for sign in (-1, 1))

    @property
    def upward(self) -> NDArray[numpy.float64]:
        """Factors that turn the marks and letters of the side to stand upright."""
        return numpy.array((1.0, 1.0 if self.side is Side.ABOVE else -1.0))

    # --- [MARKS]

    @cached_property
    def tiers(self) -> Mapping[str, str]:
        """Anchor tier of each mark."""
        return {name: glyph.anchors[0].name.removeprefix(f"{MARK_PREFIX}{self.side}") for name, glyph in self.marks.items()}

    @cached_property
    def starting(self) -> Names:
        """Marks that start a run."""
        return tuple(sorted({run[0] for run in self.runs}))

    @cached_property
    def following(self) -> Names:
        """Marks that stack on another."""
        return tuple(sorted({name for run in self.runs for name in run[1:]}))

    @cached_property
    def drawn(self) -> Mapping[Names, shapely.Geometry]:
        """Area each run covers about the foot of its first mark, and each mark that starts one alone."""

        def area(run: Names, /) -> shapely.Geometry:
            parts = tuple(self.marks[name] for name in run)
            heads = accumulate(parts, lambda at, glyph: (at[0] + glyph.anchors[-1].x - glyph.anchors[0].x, at[1] + glyph.anchors[-1].y - glyph.anchors[0].y), initial=(0.0, 0.0))
            regions = [glyph.outline.shifted(x - glyph.anchors[0].x, y - glyph.anchors[0].y).region for glyph, (x, y) in zip(parts, heads, strict=False)]
            return shapely.transform(shapely.union_all(regions), lambda points: points * self.upward)

        return {run: area(run) for run in dict.fromkeys((*self.runs, *((name,) for name in self.starting)))}

    @cached_property
    def extents(self) -> Mapping[Names, tuple[float, float, float, float]]:
        """Left, lowest, right and highest coordinate of the area each run covers."""
        return {run: shapely.bounds(area).tolist() for run, area in self.drawn.items()}

    def tails(self, measure: Callable[[Names], object], /) -> tuple[tuple[Tail, frozenset[Names]], ...]:
        """What can stand on the first mark of a run and changes a measure of it, with the rests of the runs those marks spell, the ones together that measure alike on every first mark. Longer ones come first, nothing last."""
        held = {run: measure(run) for run in self.runs}
        rests = grouped((run[1:], (run[0], value)) for run, value in held.items())

        def telling(kept: frozenset[Names], rest: Names, /) -> frozenset[Names]:
            """Rests kept so far, with one that measures otherwise than the longest of them it starts with."""
            within = next((rest[:count] for count in range(len(rest) - 1, 0, -1) if rest[:count] in kept), ())
            return kept if rest and all(held.get((name, *within)) == value for name, value in rests[rest]) else kept | {rest}

        def joined(classes: tuple[tuple[tuple[Names, ...], Mapping[str, object]], ...], rest: Names, /) -> tuple[tuple[tuple[Names, ...], Mapping[str, object]], ...]:
            measured = dict(rests[rest])
            at = next((place for place, (own, other) in enumerate(classes) if len(own[0]) == len(rest) and all(other.get(name, value) == value for name, value in measured.items())), len(classes))
            own, others = classes[at] if at < len(classes) else ((), {})
            return (*classes[:at], ((*own, rest), {**others, **measured}), *classes[at + 1 :])

        kept = reduce(telling, sorted(rests, key=lambda rest: (len(rest), rest)), frozenset[Names]())
        classes = reduce(joined, sorted(kept, key=lambda rest: (-len(rest), rest)), ())
        return tuple((tuple(tuple(sorted(set(column))) for column in zip(*own, strict=True)), frozenset(own)) for own, _ in classes)

    @cached_property
    def shapes(self) -> Mapping[tuple[str, Tail], tuple[tuple[Names, shapely.Geometry], ...]]:
        """Marks that start runs by their tier and what stands on them, with the area of all their runs, common ones together whose runs reach as far each way to within half a step, and others whose runs are as wide to within one and a half clearances."""

        def joined(held: tuple[tuple[Names, shapely.Geometry], ...], entry: tuple[str, shapely.Geometry], /) -> tuple[tuple[Names, shapely.Geometry], ...]:
            name, area = entry
            common, sides = name in self.common, shapely.bounds(area)
            apart = numpy.full(4, self.step / 2) if common else self.unit * numpy.array((1.5, math.inf, 1.5, math.inf))
            at = next((place for place, (names, other) in enumerate(held) if (names[0] in self.common) is common and (numpy.abs(shapely.bounds(other) - sides) <= apart).all()), len(held))
            names, whole = held[at] if at < len(held) else ((), shapely.Point())
            return (*held[:at], ((*names, name), shapely.union(whole, area)), *held[at + 1 :])

        start: tuple[tuple[Names, shapely.Geometry], ...] = ()
        tails = self.tails(lambda run: tuple(round(side / self.step) for side in self.extents[run]))
        areas = {(tail, name): shapely.union_all(held) for tail, rests in tails for name, held in grouped((run[0], self.drawn[run]) for run in self.runs if run[1:] in rests).items()}
        rows = grouped(((self.tiers[name], tail), (name, area)) for (tail, name), area in areas.items())
        return {key: tuple((names, shapely.simplify(area, 1.0)) for names, area in reduce(joined, held, start)) for key, held in rows.items()}

    # --- [LETTERS]

    @cached_property
    def letters(self) -> tuple[shapely.Geometry, ...]:
        """Area of each letter."""
        return tuple(shapely.transform(glyph.outline.region, lambda points: points * self.upward) for glyph in self.line.glyphs)

    def around(self, areas: Iterable[shapely.Geometry], /) -> NDArray[numpy.object_]:
        """Areas around some drawings that a mark keeps out of."""
        return grown(areas, self.line.clearance + 1)

    @cached_property
    def _obstacle(self) -> Callable[[str], shapely.Geometry]:
        """Area around a form of a letter that a mark of another keeps out of."""
        return cache(lambda name: self.around([shapely.transform(self.drawing(name), lambda points: points * self.upward)])[0])

    @cached_property
    def _kinds(self) -> Mapping[str, Names]:
        """Forms of a letter that are drawn as each one is, over the baseline or under it, on the side of the marks."""
        far = 1e6
        half = shapely.box(-far, 0.0, far, far) if self.side is Side.ABOVE else shapely.box(-far, -far, far, 0.0)

        def drawn(name: str, /) -> bytes:
            return shapely.to_wkb(shapely.normalize(shapely.intersection(self.drawing(name), half)))

        return {name: kind for names in self.spelled for kind in (grouped((drawn(name), name) for name in names).values() if len(names) > 1 else (names,)) for name in kind}

    @cached_property
    def variants(self) -> tuple[tuple[int, Names], ...]:
        """Letters in a drawing they take beside some others where they can take more than one, by its forms, counted on from the letters of the line."""
        beside = ((letter, owner, after) for owner in range(len(self.line.glyphs)) for after in (False, True) for letter in self.line.beside(owner, after=after)[0].tolist())
        return tuple(sorted({(letter, kind) for letter, owner, after in beside for kinds in (self.kinds(letter, owner, after),) if len(kinds) > 1 for kind in kinds}))

    def kinds(self, letter: int, beside: int, after: bool, /) -> tuple[Names, ...]:  # ruff: ignore[boolean-annotated-positional-parameter]
        """Forms a letter can take beside another, those drawn alike on the side of the marks together."""
        return tuple(dict.fromkeys(self._kinds[name] for name in self.forms(letter, beside, after)))

    def letter(self, held: int, /) -> int:
        """Letter a number stands for, in any form or in one of the variants."""
        return held if held < len(self.line.glyphs) else self.variants[held - len(self.line.glyphs)][0]

    @cached_property
    def feet(self) -> Mapping[tuple[int, str], NDArray[numpy.float64]]:
        """Points a run of a tier stands at on each letter, one for each letter of a ligature that carries a vowel: neither a silent alef nor the first of two alike, whose vowel the shadda of the second holds."""

        def points(glyph: Glyph, tier: str, /) -> tuple[tuple[float, float], ...]:
            held = tuple((anchor.x, anchor.y) for anchor in glyph.anchors if anchor.name.partition(LIGA_SEPARATOR)[0] == f"{self.side}{tier}")
            codes = glyph.name.codes
            carrying = tuple(foot for foot, code, after in zip(held, codes, (*codes[1:], None), strict=False) if code not in self.unvoweled and not (self.side is Side.ABOVE and code == after))
            return held if len(held) < 2 else carrying or held[:1]

        return {
            (owner, tier): numpy.array(found, dtype=numpy.float64) * self.upward
            for owner, glyph in enumerate(self.line.glyphs)
            for tier in dict.fromkeys(self.tiers.values())
            if (found := points(glyph, tier))
        }

    @cached_property
    def stands(self) -> Mapping[tuple[int, str, bool], NDArray[numpy.float64]]:
        """Points among those where the first run on a letter stands, and where those after it do."""
        return {(owner, tier, second): held for (owner, tier), feet in self.feet.items() for second, held in ((False, feet[:1]), (True, feet[1:])) if len(held)}

    @cached_property
    def several(self) -> frozenset[int]:
        """Ligatures that carry more than one run."""
        return frozenset(owner for (owner, _), feet in self.feet.items() if len(feet) > 1)

    @cached_property
    def beside(self) -> tuple[tuple[LettersBeside, ...], ...]:
        """Letters that can stand beside each marked one: before it, those together that stand at one place bare and marked, and after it."""
        numbers = {variant: number for number, variant in enumerate(self.variants, len(self.line.glyphs))}

        def standing(owner: int, between: Names, letters: NDArray[numpy.intp], places: NDArray[numpy.float64], /) -> LettersBeside:
            held = tuple(
                (letter if len(kinds) == 1 else numbers[letter, kind], row, self._obstacle(kind[0]))
                for row, letter in enumerate(letters.tolist())
                for kinds in (self.kinds(letter, owner, "after" in between),)
                for kind in kinds
            )
            areas = numpy.empty(len(held), dtype=numpy.object_)
            areas[:] = [area for _, _, area in held]
            rows = numpy.array([row for _, row, _ in held], dtype=numpy.intp)
            return LettersBeside(between=between, letters=numpy.array([number for number, _, _ in held], dtype=numpy.intp), places=places[rows] * self.upward, areas=areas)

        return tuple(
            (
                standing(owner, ("bare", "marked"), before[one], near[False][one]),
                standing(owner, ("bare",), before[~one], near[False][~one]),
                standing(owner, ("marked",), before[~one], near[True][~one]),
                standing(owner, ("after",), after, far[True]),
            )
            for owner in range(len(self.line.glyphs))
            for (before, near), (after, far) in ((self.line.beside(owner, after=False), self.line.beside(owner, after=True)),)
            for one in ((near[False] == near[True]).all(axis=1),)
        )

    def met(self, owner: int, /, *, second: bool) -> tuple[LettersBeside, ...]:
        """Letters beside a marked one that its first run comes near, or those the runs after that do, which stand after it."""
        return tuple(beside for beside in self.beside[owner] if not second or "after" in beside.between)

    def own(self, owner: int, /) -> LettersBeside:
        """A letter as its own marks meet it."""
        return LettersBeside(between=("",), letters=numpy.array((owner,)), places=numpy.zeros((1, 2)), areas=self.around((self.letters[owner],)))

    def distance(self, owner: int, tier: str, area: shapely.Geometry, /, *, second: bool, aside: float = 0.0) -> float:
        """Least distance of an area from its own letter over the feet a tier has for a run, endless from a letter without a drawing."""
        region = self.letters[owner]
        return math.inf if shapely.is_empty(region) else float(shapely.distance(region, moved(area, self.stands[owner, tier, second] + numpy.array((aside, 0.0)))).min())

    def seated(self, owner: int, names: Names, /, *, second: bool) -> float:
        """Distance runs keep from their own letter, the clearance or as much less as it seats one of their first marks at."""
        return min((self.unit, *(self.distance(owner, self.tiers[name], self.drawn[name,], second=second) for name in names))) - 1

    def aside(self, owner: int, names: Names, area: shapely.Geometry, /, *, second: bool) -> tuple[int, ...]:
        """Steps runs that cover an area can take aside, the shortest first, over the width of their letter and clear of its drawing. A second run can go a clearance past the letter."""
        tier, region, least = self.tiers[names[0]], self.letters[owner], self.seated(owner, names, second=second)
        start, _, end, _ = (0.0, 0.0, self.line.glyphs[owner].advance, 0.0) if shapely.is_empty(region) else shapely.bounds(region).tolist()
        left, _, right, _ = shapely.bounds(area).tolist()
        middle, past = self.stands[owner, tier, second][:, 0] + (left + right) / 2, self.unit if second else 0.0
        return tuple(
            step
            for step in self.steps
            for way in (step * self.step,)
            if ((start - past <= middle + way) & (middle + way <= end + past)).all() and self.distance(owner, tier, area, second=second, aside=way) >= least
        )

    def moves(self, steps: Collection[int], /) -> NDArray[numpy.float64]:
        """Ways some steps aside take a run."""
        return numpy.array([(step * self.step, 0.0) for step in steps], dtype=numpy.float64).reshape(-1, 2)

    @cached_property
    def _free(self) -> Callable[[bool, bool], Mapping[int, frozenset[int]]]:
        widest = {name: shapely.union_all([area for run, area in self.drawn.items() if run[0] == name]) for name in self.starting}

        def free(vowels: bool, second: bool, /) -> Mapping[int, frozenset[int]]:  # ruff: ignore[boolean-annotated-positional-parameter]
            marks = tuple((name, area) for name, area in widest.items() if (not self.tiers[name]) is vowels)
            held = grouped(
                (owner, frozenset(self.aside(owner, (name,), area, second=second))) for name, area in marks for owner in range(len(self.spelled)) if (owner, self.tiers[name], second) in self.stands
            )
            return {owner: frozenset(step for step in frozenset.intersection(*steps) if step < 0) for owner, steps in held.items()}

        return cache(free)

    def free(self, *, vowels: bool, second: bool) -> Mapping[int, frozenset[int]]:
        """Steps away from the run before that every vowel, or every other mark, which starts the first or the second run on a letter can take there."""
        return self._free(vowels, second)

    # --- [HEIGHTS]

    @cached_property
    def heights(self) -> NDArray[numpy.float64]:
        """Shared heights raised runs stand at, two clearances apart from the lowest foot to over the tallest marked letter."""
        feet = [float(point[1]) for points in self.feet.values() for point in points]
        top = max((*feet, *(high for _, _, _, high in shapely.bounds(numpy.array(self.letters)).tolist() if not math.isnan(high)), 0.0))
        tallest = max((high for _, _, _, high in self.extents.values()), default=0.0)
        rise = 2 * self.unit
        return rise * numpy.arange(math.floor(min(feet, default=0.0) / rise), math.ceil((top + 1.5 * tallest) / rise) + 3, dtype=numpy.float64)

    def level(self, foot: float, /) -> int:
        """Lowest shared height that is no lower than a foot."""
        return max(int(numpy.searchsorted(self.heights, foot - 1e-6)), 1)

    def reached(self, raised: Collection[int], /) -> frozenset[int]:
        """Heights runs can stand at: the ones letters send them to, and each over a run that rests or stands at one of those."""
        tall = {high for _, _, _, high in self.extents.values()}
        feet = {float(point[1]) for points in self.feet.values() for point in points}

        def over(held: frozenset[int], _: int, /) -> frozenset[int]:
            tops = numpy.array([foot + top + self.line.clearance for foot in (*feet, *(float(self.heights[at]) for at in held)) for top in tall])
            return held | {max(at, 1) for at in numpy.searchsorted(self.heights, tops - 1e-6).tolist() if at < len(self.heights)}

        return reduce(over, range(2), frozenset(raised))

    @staticmethod
    def clear(area: shapely.Geometry, beside: LettersBeside, feet: NDArray[numpy.float64], moves: NDArray[numpy.float64], /) -> NDArray[numpy.bool]:
        """Whether an area keeps out of each letter beside after each move from every one of some feet."""
        return numpy.stack([stands_clear(area, beside.areas, beside.places, moves + at) for at in feet]).all(axis=0)

    def blocked(self, area: shapely.Geometry, beside: LettersBeside, feet: NDArray[numpy.float64], /, *, aside: float = 0.0, least: int = 0) -> list[int]:
        """Shared heights up to the last at which an area over some feet comes near each letter beside, counted from the lowest, none for a letter it stands clear of from some height on."""
        heights = self.heights[least:]
        moves = numpy.column_stack((numpy.full_like(heights, aside), heights))
        met = numpy.stack([meets(area, beside.areas, beside.places, moves + at) for at in feet * (1.0, 0.0)]).max(axis=0)
        return [int(height) + least if height else 0 for height in met]


@dataclass(frozen=True, kw_only=True, eq=False)
class MarkGlyphs:
    """Glyphs a rule reads: the letters of a line with their `calt` forms, the marks that start a run at every place they can stand, and the ones that stack on them."""

    runs: MarkRuns
    places: tuple[Place, ...]

    # --- [PLACES]

    @cached_property
    def rising(self) -> tuple[Place, ...]:
        """Places at a shared height, the lowest first."""
        return tuple(place for place in self.places if place[1] and not place[0])

    @cached_property
    def nudged(self) -> tuple[Place, ...]:
        """Places aside of a shared height."""
        return tuple(place for place in self.places if place[1] and place[0])

    @cached_property
    def level(self) -> tuple[Place, ...]:
        """Places where a run stands at the height its letter seats it."""
        return tuple(place for place in self.places if not place[1])

    # --- [NAMES]

    def _numbered(self, name: str, number: int, /) -> str:
        glyph = self.runs.marks[name].name
        return copy.replace(glyph, suffixes=(*glyph.suffixes, f"calt{number}")).text

    @cached_property
    def numbers(self) -> Mapping[Place, int]:
        """Number a mark's name takes at each place but the one its letter seats it at, after 0 for a mark stacked on another."""
        return {place: number for number, place in enumerate((place for place in self.places if place != (0, 0)), 1)}

    @cached_property
    def at(self) -> Mapping[tuple[str, Place], str]:
        """Name of each mark that starts a run at each place."""
        return {(name, place): self._numbered(name, self.numbers[place]) if place in self.numbers else name for name in self.runs.starting for place in self.places}

    @cached_property
    def meeting(self) -> Mapping[tuple[str, Place], str]:
        """Name of each mark at each place while the run it starts stands too near to the one before."""
        return {(name, place): self._numbered(name, number) for number, place in enumerate((*self.level, *self.rising), len(self.places)) for name in self.runs.starting}

    @cached_property
    def twins(self) -> Mapping[str, str]:
        """Name of each mark stacked on another."""
        return {name: self._numbered(name, 0) for name in self.runs.following}

    # --- [CLASSES]

    @cached_property
    def _forms(self) -> Callable[[frozenset[int]], Names]:
        return cache(lambda held: tuple(*(self.runs.spelled[number] if number < len(self.runs.spelled) else self.runs.variants[number - len(self.runs.spelled)][1]) for number in sorted(held)))

    @cached_property
    def _standing(self) -> Callable[[frozenset[str], frozenset[Place]], Names]:
        return cache(lambda names, places: tuple(self.at[name, place] for place in sorted(places) for name in sorted(names)))

    def named(self, owners: Iterable[int], /) -> Names:
        """Forms of some letters or variants, one tuple for the same ones."""
        return self._forms(frozenset(owners))

    @cached_property
    def everyone(self) -> Names:
        """Every form of every letter."""
        return self.named(range(len(self.runs.spelled)))

    def placed(self, names: Iterable[str], places: Iterable[Place], /) -> Names:
        """Some marks at some places, one tuple for the same ones."""
        return self._standing(frozenset(names), frozenset(places))

    @cached_property
    def starting(self) -> Names:
        """Every mark that starts a run, at every place."""
        return self.placed(self.runs.starting, self.places)

    def stacked(self, tail: Tail, /) -> Tail:
        """Marks at each position of a tail as they stand on another."""
        return tuple(tuple(self.twins[name] for name in names) for names in tail)

    @cached_property
    def following(self) -> Names:
        """Every mark stacked on another."""
        return tuple(self.twins.values())

    @cached_property
    def depth(self) -> int:
        """Marks of the longest run."""
        return max(map(len, self.runs.runs))

    def behind(self, tail: Tail, /) -> tuple[Tail, ...]:
        """What follows the first mark of a run read back from the next one: a tail, and what more can stand on it."""
        return tuple((*self.stacked(tail), *((self.following,) * more)) for more in range(self.depth - len(tail)))

    @cached_property
    def prefixes(self) -> tuple[tuple[Names, ...], ...]:
        """First runs of each length before the second one on a ligature."""
        return tuple((self.starting, *((self.following,) * more)) for more in reversed(range(self.depth)))

    # --- [CHANGES]

    def moved(self, names: Names, held: tuple[Place, ...], target: Place, /) -> Substitution:
        """Change of the runs some marks start from some places to another."""
        return Substitution(features=frozendict(), rules=frozendict({(self.at[name, place],): (self.at[name, target],) for name in names for place in held}))

    @cached_property
    def settled(self) -> Substitution:
        """Change of every run that counts as too near back to what it was."""
        return Substitution(features=frozendict(), rules=frozendict({(name,): (self.at[held],) for held, name in self.meeting.items()}))

    # --- [LOOKUPS]

    @cached_property
    def _first(self) -> frozenset[str]:
        return frozenset((*self.starting, *self.meeting.values()))

    def reading(self, rules: Iterable[Context[Applied]], /, *, letters: bool = True) -> ChainedSubstitution:
        """Lookup of rules that see every mark of the side, and the letters or none."""
        return _contextual(rules, self._first | frozenset((*self.runs.marks, *self.following)), 0 if letters else LOOKUP_FLAG_IGNORE_BASE_GLYPHS | LOOKUP_FLAG_IGNORE_LIGATURES)

    def leading(self, rules: Iterable[Context[Applied]], /, *, passed: Names = ()) -> ChainedSubstitution:
        """Lookup of rules that see the first mark of each run alone, and some marks of the other side."""
        return _contextual(rules, self._first | frozenset(passed))

    # --- [SOURCE]

    def applied(self, source: Source, lookups: Iterable[ChainedSubstitution], /) -> Source:
        """Adds the marks at their places, the heights they stand at to each letter, and the lookups that send them there."""
        side, runs, upward = self.runs.side, self.runs, float(self.runs.upward[1])

        def twin(name: str, number: int, place: Place, /) -> Glyph:
            glyph, (aside, height) = runs.marks[name], place
            foot, *rest = glyph.anchors
            return copy.replace(
                glyph,
                name=copy.replace(glyph.name, suffixes=(*glyph.name.suffixes, f"calt{number}")),
                codes=frozenset(),
                outline=Outline(),
                components=(Component(name=name),),
                anchors=(copy.replace(foot, name=f"{foot.name}{f'height{height}' if height else ''}", x=foot.x - aside * runs.step), *(rest[-1:] if number else rest)),
            )

        glyphs = (
            *(twin(name, 0, (0, 0)) for name in runs.following),
            *(twin(name, number, place) for name in runs.starting for place, number in self.numbers.items()),
            *(twin(name, number, place) for name in runs.starting for number, place in enumerate((*self.level, *self.rising), len(self.places))),
        )
        seats = {f"{side}{tier}" for tier in runs.tiers.values()}

        def anchored(glyph: Glyph, /) -> Glyph:
            found = tuple(
                Anchor(name=f"{stem}height{height}{mark}{part}", x=anchor.x, y=float(runs.heights[height]) * upward)
                for anchor in glyph.anchors
                for stem, mark, part in (anchor.name.partition(LIGA_SEPARATOR),)
                if stem in seats
                for _, height in self.rising
                if float(runs.heights[height]) > anchor.y * upward
            )
            return copy.replace(glyph, anchors=(*glyph.anchors, *found))

        forms = {name: (*(self.placed((name,), self.places) if name in runs.starting else (name,)), *((self.twins[name],) if name in self.twins else ())) for name in runs.marks}

        def widened(names: Names, /) -> Names:
            return tuple(dict.fromkeys(*forms.get(name, (name,)) for name in names))

        read = tuple(
            copy.replace(
                lookup,
                rules=tuple(
                    copy.replace(rule, backtrack=tuple(map(widened, rule.backtrack)), input=tuple((widened(names), held) for names, held in rule.input), lookahead=tuple(map(widened, rule.lookahead)))
                    for rule in lookup.rules
                ),
            )
            if isinstance(lookup, ChainedAdjustment)
            else lookup
            for lookup in source.lookups
        )
        done = source.replaced(*(anchored(source.named[name]) for names in self.runs.spelled for name in names), *glyphs)
        return copy.replace(done, lookups=(*read, *(lookup for lookup in lookups if lookup.rules)))


# --- [OPERATIONS] -----------------------------------------------------------------------


def _contextual(rules: Iterable[Context[Applied]], seen: frozenset[str], flags: int = 0, /) -> ChainedSubstitution:
    return ChainedSubstitution(features=frozendict(calt=frozendict()), flags=flags, mark_filtering=seen, rules=tuple(rules))


def ruled(letters: Names, marks: Names, applied: Applied, /, *, before: tuple[Names, ...] = (), first: tuple[Names, ...] = (), after: tuple[Names, ...] = ()) -> Context[Applied]:
    """Returns the rule for a run on some letters: the first one, read from its letter on, or the second, read from its own first mark behind the marks of the first."""
    return (
        Context[Applied](backtrack=(letters, *first), input=((marks, applied),), lookahead=after)
        if first
        else Context[Applied](backtrack=before, input=((letters, ()), (marks, applied)), lookahead=after)
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
