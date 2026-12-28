"""Marks moved off the letters beside theirs and off the marks before them, each in turn to the nearest place that is clear."""

from functools import cache, reduce
lazy from collections.abc import Iterable, Iterator
lazy import copy
lazy from itertools import product
lazy import math

import msgspec
lazy from expression import Ok
lazy import numpy
lazy from numpy.typing import NDArray
lazy import shapely

lazy from rasm.fonts.drawing import measures, neighbors
lazy from rasm.fonts.drawing.lines import cells, Line, lined
lazy from rasm.fonts.drawing.runs import MarkGlyphs, MarkRuns, Names, Place, ruled, Tail
lazy from rasm.fonts.faces import Face
lazy from rasm.fonts.sources.glyphs import Side, Source
lazy from rasm.fonts.sources.lookups import Applied, ChainedSubstitution, Context, Substitution
lazy from rasm.records.faults import Outcome
lazy from rasm.records.iterables import grouped

# --- [VALUES] ---------------------------------------------------------------------------

_NUDGE = 2
"""Steps a raised run moves aside, away from the run before."""

# --- [TYPES] ----------------------------------------------------------------------------


class _Turn(msgspec.Struct, frozen=True, kw_only=True):
    """Marks that start runs on a letter beside another, that one before it bare, before it with marks between, or after it, and the places it sends them from and to. A letter beside none, at -1, sends them off its own drawing.

    Attributes:
        owner: Letter the marks stand on.
        beside: Letter beside it, by the numbers of `LettersBeside`.
        between: Ways that letter stands beside it, as `LettersBeside` names them.
        tail: Marks the runs go on with.
        names: Marks that start the runs.
        held: Places the runs leave.
        target: Place they go to.
    """

    owner: int
    beside: int = -1
    between: Names = ("",)
    tail: Tail = ()
    names: Names
    held: tuple[Place, ...] = ((0, 0),)
    target: Place = (0, 0)


# --- [OPERATIONS] -----------------------------------------------------------------------


def cleared(source: Source, face: Face, /) -> Outcome[Source]:
    """Moves marks off the letters beside theirs and off the marks before them, at the distances kerning sets. Letters that join on several lines keep their marks where they are drawn.

    From the first letter on, each run of marks takes the nearest place clear of the letters on either side and of the run before it where that one now stands, aside before up. A mark moved is a glyph of its own under `calt`, so the rules for the next read it.

    Returns:
        Ok(source with the moved marks, the heights its letters anchor them at, and the lookups of each side that needs them).
    """
    level = measures.line(source)
    if level is None:
        return Ok(source)
    line = lined(source, face, level)
    return Ok(reduce(lambda held, side: _cleared(held, face, line, side), Side, source))


def _cleared(source: Source, face: Face, line: Line, side: Side, /) -> Source:
    """Adds the glyphs, anchors and lookups that move the marks of a side: one lookup that tells stacked marks from those that start a run, one that takes runs off the letters beside theirs, and one that takes them off the runs before them."""
    runs = MarkRuns.of(source, face, line, side)
    if not runs.runs or not runs.feet:
        return source
    unseated, rising = tuple(_unseated(runs)), tuple(_rising(runs))
    resting = tuple(turn for turn in unseated if turn.held == ((0, 0),))
    raised = frozenset(turn.target[1] for turn in rising)
    places = {(0, 0), *((step, 0) for step in runs.steps), *((aside, height) for aside, height in product((0, -_NUDGE), raised)), *((0, height) for height in runs.reached(raised | {1}))}
    glyphs = MarkGlyphs(runs=runs, places=tuple(sorted(places)))
    moved = (
        *(turn for turn in unseated if turn.held != ((0, 0),)),
        *(
            copy.replace(turn, held=held)
            for turn in rising
            for ((aside, _), *_) in (turn.held,)
            if (held := tuple((aside, height) for at, height in glyphs.places if at == aside and 0 < height < turn.target[1]))
        ),
    )

    def turned(turns: tuple[_Turn, ...], /, *, second: bool) -> tuple[ChainedSubstitution, ...]:
        """Lookups that move the first or the second run on a letter off the letter before it, the one after it, and its own."""
        sides = (("bare", "marked"), ("after",), ("",))
        lookups = (glyphs.leading(_beside(glyphs, turns, ways, second=second)) for ways in sides)
        return tuple(lookup for lookup in lookups if lookup.rules)

    def parted(off: tuple[ChainedSubstitution, ...], /, *, second: bool) -> tuple[ChainedSubstitution, ...]:
        """Lookups that tell which runs stand too near to the one before, move those over it, and those then beside a letter off that."""
        return glyphs.leading(neighbors.near(glyphs, second=second), passed=runs.passed if second else ()), glyphs.reading(neighbors.raised(glyphs, second=second)), *off * 3

    first, later = (turned(moved, second=second) for second in (False, True))
    order = max((lookup.order for lookup in source.lookups), default=0) + 1
    lookups = (
        glyphs.reading(_stacked(glyphs)),
        glyphs.leading(_dispatched(glyphs, (*turned(resting, second=False), *first * 3), (*turned(resting, second=True), *later * 2))),
        glyphs.leading(_dispatched(glyphs, parted(first, second=False) * 2, parted(later, second=True))),
    )
    return glyphs.applied(source, (copy.replace(lookup, order=order + at) for at, lookup in enumerate(lookups)))


# --- [TURNS]


def _unseated(runs: MarkRuns, /) -> Iterator[_Turn]:
    """Turns of runs their letter seats too near to one beside it or to its own drawing, by the shortest step aside that clears it, and of runs aside of their seat that come too near to a letter beside.

    A run without such a step, and one aside, goes to the first shared height, from which `_rising` sends it on. Toward a letter every step past the first one too near to it counts as too near as well, and away from it every step up to the last.

    Returns:
        The turns of every letter, in the order of the line.
    """
    shapes = tuple((tier, tail, names, shapely.simplify(area, 1.0)) for (tier, tail), held in runs.shapes.items() for names, area in held)
    steps = (0, *runs.steps)
    moves = numpy.array([(step * runs.step, 0.0) for step in steps])

    def crowded(met: tuple[int, ...], toward: int, /) -> tuple[tuple[Place, ...], ...]:
        """Steps too near to a letter on one side, those toward it and those away from it."""
        nearest, last = min((step * toward for step in met if step * toward > 0), default=math.inf), min((step * toward for step in met), default=0)
        near = (tuple((step, 0) for step in sorted(runs.steps) if low <= step * toward <= high) for low, high in ((nearest, math.inf), (last, -1)))
        return tuple(held for held in near if held)

    def turns(rest: _Turn, feet: NDArray[numpy.float64], tier: str, area: shapely.Geometry, /) -> Iterator[_Turn]:
        if runs.distance(rest.owner, tier, area) < runs.seated(rest.owner, rest.names):
            yield copy.replace(rest, target=(0, 1))
        allowed = frozenset(runs.aside(rest.owner, rest.names, area))
        for beside in runs.beside[rest.owner]:
            clear = runs.clear(area, beside, feet, moves)
            rows = numpy.flatnonzero(~clear.all(axis=1))
            for letter, free in zip(beside.letters[rows].tolist(), clear[rows].tolist(), strict=True):
                turn, met = copy.replace(rest, beside=letter, between=beside.between), tuple(step for step, held in zip(steps, free, strict=True) if not held)
                if 0 in met:
                    step = next((step for step in runs.steps if step in allowed and step not in met), None)
                    yield copy.replace(turn, target=(0, 1) if step is None else (step, 0))
                yield from (copy.replace(turn, held=held, target=(0, 1)) for held in crowded(met, -1 if "after" in beside.between else 1))

    return (
        turn
        for owner in range(len(runs.line.glyphs))
        for tier, tail, names, area in shapes
        if (feet := runs.feet.get((owner, tier))) is not None
        for turn in turns(_Turn(owner=owner, tail=tail, names=names), feet, tier, area)
    )


def _rising(runs: MarkRuns, /) -> Iterator[_Turn]:
    """Turns of runs at a shared height to the lowest that stands no lower than their foot and clear of a letter, from any under it, their own letter and each beside it, and of runs aside of such a height off the letter they moved toward."""
    widths = grouped(((runs.tiers[name], *(round(side / runs.unit) for side in (left, right))), name) for name in runs.starting for left, _, right, _ in (runs.extents[name,],))
    columns = tuple((tier, names, shapely.simplify(shapely.union_all([runs.drawn[name,] for name in names]), 1.0)) for (tier, *_), names in widths.items())
    for owner, (tier, names, area) in product(range(len(runs.line.glyphs)), columns):
        if (feet := runs.feet.get((owner, tier))) is not None:
            turn = _Turn(owner=owner, names=names, held=((0, 1),))
            yield copy.replace(turn, target=(0, max(runs.level(float(feet[:, 1].max())), *runs.blocked(area, runs.own(owner), feet))))
            for beside in runs.beside[owner]:
                for aside in (0, *((-_NUDGE,) if "after" in beside.between else ())):
                    for letter, least in zip(beside.letters.tolist(), runs.blocked(area, beside, feet, aside=aside * runs.step), strict=True):
                        if least > 1:
                            yield copy.replace(turn, beside=letter, between=beside.between, held=((aside, 1),), target=(0, least))


# --- [RULES]


def _beside(glyphs: MarkGlyphs, turns: tuple[_Turn, ...], ways: Names, /, *, second: bool) -> Iterator[Context[Applied]]:
    """Rules of the turns beside letters that stand some ways: which two stand together, with the changes of the marks that have one there. A second run turns off its own letter and the one after it."""
    runs = glyphs.runs
    tiers = tuple(grouped((runs.tiers[name], name) for name in runs.starting).values())

    @cache
    def change(tail: Tail, names: Names, held: tuple[Place, ...], target: Place, /) -> Substitution | ChainedSubstitution:
        """Change of the runs some marks start, or of those that go on with a tail."""
        followed = Context[Applied](input=((glyphs.placed(names, held), (glyphs.moved(runs.starting, held, target),)),), lookahead=glyphs.stacked(tail))
        return glyphs.reading((followed,)) if tail else glyphs.moved(names, held, target)

    def shared(groups: Iterable[Names], /) -> tuple[Names, ...]:
        """Marks that turn alike, as one group where all do, as their tiers where those do, and as they are otherwise."""
        turning = frozenset(name for names in groups for name in names)
        whole = tuple(tier for tier in tiers if turning.issuperset(tier))
        return (*((runs.starting,) if len(whole) == len(tiers) else whole), *(names for names in groups if not any(names[0] in tier for tier in whole)))

    def changes(found: Iterable[_Turn], /) -> Applied:
        """Changes of a pair of letters, longer runs first, without those the first mark alone makes too."""
        rows = grouped((((-len(turn.tail), turn.tail), turn.held, turn.target), turn.names) for turn in found)
        alone = {(name, place): target for ((_, tail), held, target), groups in rows.items() if not tail for names in groups for name in names for place in held}
        return tuple(
            change(tail, names, held, target)
            for ((_, tail), held, target), groups in sorted(rows.items())
            for names in (sorted(groups) if tail else shared(sorted(groups)))
            if not tail or any(alone.get(one) != target for one in product(names, held))
        )

    pairs = grouped(
        ((between, turn.beside < len(runs.line.glyphs), turn.owner, turn.beside), turn)
        for turn in turns
        for between in turn.between
        if between in ways and (not second or (turn.owner in runs.several and between not in {"bare", "marked"}))
    )
    for (between, _), rows in sorted(grouped(((between, anyhow), ((owner, letter), changes(found))) for (between, anyhow, owner, letter), found in pairs.items()).items()):
        answers = tuple(cells(dict(rows)))
        for several in (False, True) if between == "marked" else (False,):
            stood = {"bare": (), "marked": (glyphs.starting,) * (1 + several)}.get(between)
            held = tuple((owners, frozenset(number for number in letters if not several or runs.letter(number) in runs.several), applied) for owners, letters, applied in answers)
            yield from (
                ruled(
                    glyphs.named(owners),
                    glyphs.starting,
                    applied,
                    before=() if stood is None else (glyphs.named(letters), *stood),
                    first=(glyphs.starting,) if second else (),
                    after=(glyphs.named(letters),) if between == "after" else (),
                )
                for owners, letters, applied in held
                if letters
            )


def _stacked(glyphs: MarkGlyphs, /) -> Iterator[Context[Applied]]:
    """Rules that tell a mark stacked on another from one that starts a run."""
    for held in dict.fromkeys(run[:count] for run in glyphs.runs.runs for count in range(len(run), 1, -1)):
        first, *between, last = held
        change = Substitution(features=frozendict(), rules=frozendict({(last,): (glyphs.twins[last],)}))
        yield Context[Applied](backtrack=((first,), *((glyphs.twins[name],) for name in between)), input=(((last,), (change,)),))


def _dispatched(glyphs: MarkGlyphs, one: tuple[ChainedSubstitution, ...], two: tuple[ChainedSubstitution, ...], /) -> Iterator[Context[Applied]]:
    """Rules that take each run in turn, the first on a letter and the second on a ligature that carries two."""
    first, second = (tuple(lookup for lookup in lookups if lookup.rules) for lookups in (one, two))
    if first:
        yield Context[Applied](input=((glyphs.everyone, first), (glyphs.starting, ())))
    if second and glyphs.runs.several:
        yield ruled(glyphs.named(glyphs.runs.several), glyphs.starting, second, first=(glyphs.starting,))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
