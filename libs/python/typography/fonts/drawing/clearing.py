"""Marks moved off the letters beside theirs and off the marks before them, each in turn to the nearest place that is clear."""

from functools import cache, reduce
lazy from collections.abc import Iterable, Iterator
lazy import copy
lazy from itertools import product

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
        second: Whether the runs stand behind the first one on a ligature.
        tail: Marks the runs go on with.
        names: Marks that start the runs.
        held: Places the runs leave.
        target: Place they go to.
    """

    owner: int
    beside: int = -1
    between: Names = ("",)
    second: bool = False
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
    resting = tuple(_resting(runs))
    moving, rising = tuple(_moving(runs, resting)), tuple(_rising(runs))
    raised = frozenset(turn.target[1] for turn in rising)
    places = {(0, 0), *((step, 0) for step in runs.steps), *((aside, height) for aside, height in product((0, -_NUDGE), raised)), *((0, height) for height in runs.reached(raised | {1}))}
    glyphs = MarkGlyphs(runs=runs, places=tuple(sorted(places)))
    moved = (
        *moving,
        *(
            copy.replace(turn, held=held)
            for turn in rising
            for ((aside, _), *_) in (turn.held,)
            if (held := tuple((aside, height) for at, height in glyphs.places if at == aside and 0 < height < turn.target[1]))
        ),
    )

    def turned(turns: tuple[_Turn, ...], /, *, second: bool) -> tuple[ChainedSubstitution, ...]:
        """Lookups that move the first or the second run on a letter off its own letter, the one before it and the one after it."""
        sides = (("",), ("bare", "marked"), ("after",))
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


def _shapes(runs: MarkRuns, /) -> Iterator[tuple[_Turn, NDArray[numpy.float64], shapely.Geometry]]:
    """Every kind of run at rest on every letter that seats it, with its feet there and the area it covers about each."""
    return (
        (_Turn(owner=owner, second=second, tail=tail, names=names), feet, area)
        for (owner, stood, second), feet in runs.stands.items()
        for (tier, tail), held in runs.shapes.items()
        if tier == stood
        for names, area in held
    )


def _resting(runs: MarkRuns, /) -> Iterator[_Turn]:
    """Turns of runs their letter seats too near to one beside it or to its own drawing, by the shortest step aside that clears it, or to the first shared height, from which `_rising` sends them on."""
    seat = numpy.zeros((1, 2))
    for rest, feet, area in _shapes(runs):
        if runs.distance(rest.owner, runs.tiers[rest.names[0]], area, second=rest.second) < runs.seated(rest.owner, rest.names, second=rest.second):
            yield copy.replace(rest, target=(0, 1))
        near = tuple((beside, met) for beside in runs.met(rest.owner, second=rest.second) if len(met := numpy.flatnonzero(~runs.clear(area, beside, feet, seat)[:, 0])))
        steps = runs.aside(rest.owner, rest.names, area, second=rest.second) if near else ()
        for beside, met in near:
            clear = runs.clear(area, beside[met], feet, runs.moves(steps))
            for letter, free in zip(beside.letters[met].tolist(), clear.tolist(), strict=True):
                step = next((step for step, held in zip(steps, free, strict=True) if held), None)
                yield copy.replace(rest, beside=letter, between=beside.between, target=(0, 1) if step is None else (step, 0))


def _moving(runs: MarkRuns, resting: Iterable[_Turn], /) -> Iterator[_Turn]:
    """Turns of runs aside of their seat, by a turn of the letter on one side or off the run before, that come too near to the letter on the other, to the first shared height. Every step past the first such one counts as too near."""
    stood = grouped(((turn.owner, turn.second, name, turn.tail), turn.target[0]) for turn in resting if turn.target[0] for name in turn.names)
    steps = tuple(sorted(runs.steps))
    for rest, feet, area in _shapes(runs):
        nudged = runs.free(vowels=not runs.tiers[rest.names[0]], second=rest.second).get(rest.owner, frozenset())
        reached = nudged.union(*(stood.get((rest.owner, rest.second, name, tail), ()) for name in rest.names for tail in ((), rest.tail)))
        for beside in runs.met(rest.owner, second=rest.second):
            toward = -1 if "after" in beside.between else 1
            if taken := tuple(sorted((step for step in reached if step * toward > 0), key=abs)):
                clear = runs.clear(area, beside, feet, runs.moves(taken))
                for row in numpy.flatnonzero(~clear.all(axis=1)).tolist():
                    nearest = taken[int(clear[row].argmin())] * toward
                    yield copy.replace(rest, beside=int(beside.letters[row]), between=beside.between, held=tuple((step, 0) for step in steps if step * toward >= nearest), target=(0, 1))


def _rising(runs: MarkRuns, /) -> Iterator[_Turn]:
    """Turns of runs at a shared height to the lowest that stands no lower than their foot and clear of a letter, from any under it: first off their own letter, then off each beside it that reaches higher, and those aside of such a height off the letter they moved toward."""
    for rest, feet, area in _shapes(runs):
        if not rest.tail:
            turn = copy.replace(rest, held=((0, 1),))
            own = max(runs.level(float(feet[:, 1].max())), *runs.blocked(area, runs.own(rest.owner), feet))
            yield copy.replace(turn, target=(0, own))
            for beside in runs.met(rest.owner, second=rest.second):
                for aside in (0, *((-_NUDGE,) if "after" in beside.between else ())):
                    for letter, least in zip(beside.letters.tolist(), runs.blocked(area, beside, feet, aside=aside * runs.step, least=own), strict=True):
                        if least > own:
                            yield copy.replace(turn, beside=letter, between=beside.between, held=((aside, 1),), target=(0, least))


# --- [RULES]


def _beside(glyphs: MarkGlyphs, turns: tuple[_Turn, ...], ways: Names, /, *, second: bool) -> Iterator[Context[Applied]]:
    """Rules of the turns beside letters that stand some ways: which two stand together, with the changes of the marks that have one there. A second run turns off its own letter and the one after it."""
    runs = glyphs.runs

    @cache
    def change(tail: Tail, names: Names, held: tuple[Place, ...], target: Place, /) -> Substitution | ChainedSubstitution:
        """Change of the runs some marks start, or of those that go on with a tail."""
        followed = Context[Applied](input=((glyphs.placed(names, held), (glyphs.moved(runs.starting, held, target),)),), lookahead=glyphs.stacked(tail))
        return glyphs.reading((followed,)) if tail else glyphs.moved(names, held, target)

    tiers = tuple(grouped((runs.tiers[name], name) for name in runs.starting).values())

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

    pairs = grouped(((between, turn.beside < len(runs.line.glyphs), turn.owner, turn.beside), turn) for turn in turns for between in turn.between if turn.second is second and between in ways)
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
