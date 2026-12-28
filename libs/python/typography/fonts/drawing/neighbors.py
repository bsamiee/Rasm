"""Rules for a run of marks beside the one before it: how near the two stand, the way aside that parts them, and else the height one goes to over the other."""

from functools import cache
lazy from collections.abc import Callable, Collection, Iterable, Iterator, Mapping
lazy import math

lazy import numpy
lazy from numpy.typing import NDArray
lazy import shapely

lazy from rasm.fonts.drawing.lines import cells
lazy from rasm.fonts.drawing.runs import MarkGlyphs, Names, Place, ruled, Tail
lazy from rasm.fonts.sources.lookups import Applied, ChainedSubstitution, Context, Substitution
lazy from rasm.records.iterables import grouped

# --- [VALUES] ---------------------------------------------------------------------------

_GRAIN = 4
"""Parts of a step the reach of a run toward another is told in."""

# --- [OPERATIONS] -----------------------------------------------------------------------


def near(glyphs: MarkGlyphs, /, *, second: bool) -> Iterator[Context[Applied]]:
    """Rules for the runs that come nearer to the one before than the clearance: which two letters stand together and how far apart, then how far both runs reach toward each other. Vowels are measured from their own seats, other marks from the nearest of a letter.

    Yields:
        Rules that move such a run aside where its letter leaves room, and set the glyph of one too near in place of any other.
    """
    runs, fine = glyphs.runs, glyphs.runs.step / _GRAIN
    everyone, tiers = frozenset(runs.starting), tuple(dict.fromkeys(runs.tiers.values()))
    spots = {name: held for held, name in glyphs.at.items()}
    meeting = Substitution(features=frozendict(), rules=frozendict({(glyphs.at[held],): (name,) for held, name in glyphs.meeting.items()}))
    zones = _zones(glyphs, second=second)

    def reach(run: Names, sign: int, /) -> int:
        """How far a run reaches to a side, in grains."""
        left, _, right, _ = runs.extents[run]
        return _filled(-left if sign < 0 else right, fine)

    tails = runs.tails(lambda run: tuple(min(_filled(reach(run, sign) - reach(run[:1], sign), 2 * _GRAIN), 2) for sign in (-1, 1)))

    @cache
    def goal(place: Place, steps: int, /) -> Place | None:
        """Nearest place at least some steps farther from the run before, `None` for a run moved toward it or without one."""
        return next((other for other in reversed(glyphs.places) if other[1] == place[1] and other[0] <= place[0] - steps), None) if place[0] <= 0 else None

    @cache
    def aside(steps: int, /) -> Substitution:
        """Change of every run to that place."""
        return Substitution(features=frozendict(), rules=frozendict({(name,): (glyphs.at[mark, target],) for name, (mark, place) in spots.items() if (target := goal(place, steps)) is not None}))

    @cache
    def reaches(names: frozenset[str], rests: frozenset[Names], sign: int, /) -> Mapping[int, Names]:
        """Marks by how far their runs with one of some tails reach to a side from each place, the run before counted where its letter seats it once it has moved away."""
        wide = grouped((run[0], reach(run, sign)) for run in runs.runs if run[1:] in rests and run[0] in names)
        return grouped((max(held) + _GRAIN * (step if sign > 0 else max(-step, 0)), glyphs.at[name, (step, height)]) for name, held in wide.items() for step, height in glyphs.places)

    @cache
    def parting(least: int, /) -> ChainedSubstitution:
        """Lookup that moves runs of a reach past the least one aside by as many steps as that takes, and marks those without room for it as too near."""

        def rules(tail: Tail, rests: frozenset[Names], /) -> Iterator[Context[Applied]]:
            past = grouped(
                ((None if (target := goal(spots[name][1], steps)) is None else target[0], steps), name)
                for far, names in reaches(everyone, rests, 1).items()
                if far > least
                for steps in (_filled(far - least, _GRAIN),)
                for name in names
                if spots[name][1] not in glyphs.nudged
            )
            return (
                Context[Applied](backtrack=(glyphs.named(letters), *first), input=((tuple(*held for held in names), (changed,)),), lookahead=glyphs.stacked(tail))
                for first in (glyphs.prefixes if second else ((),))
                for letters, free in zones
                for changed, names in grouped((aside(steps) if step in free else meeting, names) for (step, steps), names in past.items()).items()
            )

        return glyphs.reading(rule for tail, rests in tails for rule in rules(tail, rests))

    @cache
    def told(room: int, /) -> ChainedSubstitution:
        """Lookup that reads how far the run before reaches into the room two letters leave between their seats."""
        return glyphs.reading(
            (
                Context[Applied](backtrack=(names, *behind), input=((glyphs.starting, (own,)),))
                for tail, rests in tails
                for behind in glyphs.behind(tail)
                for far, names in sorted(reaches(everyone, rests, -1).items(), reverse=True)
                for own in (parting(room - far),)
                if own.rules
            ),
            letters=False,
        )

    def rules(held: frozenset[str], measured: Collection[str], /) -> Iterator[Context[Applied]]:
        """Rules for some marks beside each other, over the seats of some tiers."""
        sums = tuple(tuple(far for _, rests in tails for far in reaches(held, rests, sign)) for sign in (-1, 1))
        if not all(sums):
            return
        most, least = (sum(map(pick, sums)) for pick in (max, min))
        seats = {letter: found for letter in range(len(runs.spelled)) if (found := tuple(feet for tier in measured if (feet := runs.feet.get((letter, tier))) is not None))}
        placed = glyphs.placed(held, glyphs.places)

        def apart(before: Iterable[float], own: Iterable[float], across: float, /) -> float:
            """Room between two seats and the clearance, in grains, no less than any two runs leave none of."""
            return max((across + min(before) - max(own) - runs.line.clearance) / fine, least - 1)

        def met(rooms: Mapping[tuple[int, int], float], /) -> tuple[tuple[frozenset[int], frozenset[int], ChainedSubstitution], ...]:
            close = {pair: room for pair, room in _rounded(rooms, len(runs.spelled), most).items() if room < most}
            return tuple((owners, letters, told(room)) for owners, letters, room in cells(close))

        if second:
            for passing in (False, True) if runs.passed else (False,):
                inside = met({
                    (owner, 0): min(
                        apart((float(feet[at, 0]),), (float(feet[at + way, 0]),), 0.0) for feet in seats[owner] for way in (2 if passing and len(feet) > 2 else 1,) for at in range(len(feet) - way)
                    )
                    for owner in runs.several & seats.keys()
                })
                passed = (runs.passed,)
                yield from (
                    ruled(glyphs.named(owners), placed, (lookup,), first=(*ahead, placed, *(passed if passing else ())))
                    for ahead in ((), *((passed,) if runs.passed else ()))
                    for owners, _, lookup in inside
                )
        else:
            beside = met({
                (owner, letter): apart((float(feet[-1, 0]) for feet in seats[letter]), (float(feet[0, 0]) for feet in seats[owner]), across)
                for owner in seats
                for beside in runs.beside[owner]
                if "marked" in beside.between
                for number, (across, _) in zip(beside.letters.tolist(), beside.places.tolist(), strict=True)
                for letter in (runs.letter(number),)
                if letter in seats
            })
            yield from (
                ruled(glyphs.named(owners), placed, (lookup,), before=(glyphs.named(letters & runs.several if several else letters), *((glyphs.starting,) * several), placed))
                for several in (False, True)
                for owners, letters, lookup in beside
                if not several or letters & runs.several
            )

    yield from rules(frozenset(name for name in runs.starting if not runs.tiers[name]), ("",))
    yield from rules(everyone, tiers)


def raised(glyphs: MarkGlyphs, /, *, second: bool) -> Iterator[Context[Applied]]:
    """Rules for a run too near to the one before: what that one stands on, the second on a ligature behind the first, and how high it is say whether this one fits under it or stands over it already, and else the height it goes up to.

    Lengths are in quarters of the clearance, those the answers turn on in whole ones.

    Yields:
        Rules that set every glyph of a run too near back to one that is not.
    """
    runs, fine = glyphs.runs, glyphs.runs.unit / 4
    gap = round(runs.line.clearance / fine)
    heights = {height: round(float(runs.heights[height]) / fine) for _, height in glyphs.rising}
    meeting = tuple(glyphs.meeting.values())
    everyone = glyphs.named(runs.several) if second else glyphs.everyone
    first = glyphs.prefixes if second else ((),)

    type Ground = tuple[Mapping[str, tuple[int, int]], frozenset[int]]
    type Stand = tuple[str, int, Names]

    def grounds(at: int, /) -> tuple[Ground, ...]:
        """Letters by the height of the first or last foot of each tier, rounded both ways."""
        rows = grouped((owner, (tier, (math.floor(float(feet[at, 1]) / fine), _filled(float(feet[at, 1]), fine)))) for (owner, tier), feet in runs.feet.items() if not second or owner in runs.several)
        return tuple((dict(feet), frozenset(owners)) for feet, owners in grouped((tuple(feet), owner) for owner, feet in rows.items()).items())

    def standing(rests: frozenset[Names], /) -> tuple[Stand, ...]:
        """Marks at the height of their letter's seat, by tier and by the top of their runs."""
        tops = grouped((run[0], _filled(runs.extents[run][3], fine)) for run in runs.runs if run[1:] in rests)
        return tuple((tier, top, names) for (tier, top), names in grouped(((runs.tiers[name], max(found)), name) for name, found in tops.items()).items())

    before, own = grounds(0 if second else -1), grounds(-1 if second else 0)
    ends = tuple((tail, standing(rests)) for tail, rests in runs.tails(lambda run: _filled(runs.extents[run][3], runs.unit)))
    alone = tuple((tier, 0, names) for tier, names in grouped((runs.tiers[name], name) for name in runs.starting).items())

    def letters(held: Iterable[int], among: tuple[Ground, ...], /) -> frozenset[int]:
        return frozenset().union(*(among[at][1] for at in held))

    def settling(stands: Iterable[tuple[Tail, tuple[Stand, ...]]], fits: Callable[[tuple[int, int], int], bool], /) -> ChainedSubstitution:
        """Lookup that takes the runs whose feet and top fit as clear, a longer run told apart from the shorter one it starts as."""

        def rules(tail: Tail, held: tuple[Stand, ...], /) -> Iterator[Context[Applied]]:
            up = tuple(grouped((fits((at, at), top), glyphs.meeting[name, (0, height)]) for _, top, names in held for name in names for height, at in heights.items()).items())
            level = {(at, place): fits(feet[tier], top) for at, (feet, _) in enumerate(own) for place, (tier, top, _) in enumerate(held) if tier in feet}
            marks = (*(tuple(glyphs.meeting[name, place] for place in glyphs.level for name in names) for _, _, names in held), *(names for _, names in up))
            answers = level | {(at, len(held) + place): fit for at in range(len(own)) for place, (fit, _) in enumerate(up)}
            return (
                Context[Applied](
                    backtrack=(glyphs.named(letters(owners, own)), *prefix), input=((tuple(*marks[at] for at in sorted(places)), (glyphs.settled,) if fit else ()),), lookahead=glyphs.stacked(tail)
                )
                for prefix in first
                for owners, places, fit in cells(answers)
                if fit or tail
            )

        return glyphs.reading(rule for tail, held in stands for rule in rules(tail, held))

    @cache
    def under(ceiling: int, /) -> ChainedSubstitution:
        return settling(ends, lambda feet, top: feet[1] + top + gap <= 4 * ceiling)

    @cache
    def over(least: int, /) -> tuple[ChainedSubstitution, Substitution] | None:
        """Lookup that takes the runs over a height as clear, and the change that raises the others to the first shared one, `None` where none is."""
        target = next((height for height, at in heights.items() if at >= 4 * least), None)
        if target is None:
            return None
        up = Substitution(features=frozendict(), rules=frozendict({(name,): (glyphs.at[mark, (0, target)],) for (mark, _), name in glyphs.meeting.items()}))
        return settling((((), alone),), lambda feet, _: feet[0] >= 4 * least), up

    def sent(on: tuple[Names, ...], ceiling: int, least: int, marks: tuple[Names, ...], /) -> Iterator[Context[Applied]]:
        """Rule for a run beside marks on some letters or at a height, which it stays under or goes over."""
        if (found := over(least)) is not None:
            clear, up = found
            applied: Applied = (*(lookup for lookup in (under(ceiling), clear) if lookup.rules), up)
            yield ruled(on[0] if on else everyone, meeting, applied, first=marks) if second else ruled(everyone, meeting, applied, before=(*on, *marks))

    for behind, stands in ((behind, stands) for tail, stands in ends for behind in glyphs.behind(tail)):
        level = {(at, place): (feet[tier][0] // 8 * 2, _filled(feet[tier][1] + top + gap, 4)) for at, (feet, _) in enumerate(before) for place, (tier, top, _) in enumerate(stands) if tier in feet}
        for inside in ((), *(() if second else glyphs.prefixes)):
            for owners, places, (ceiling, least) in cells(level):
                if held := letters(owners, before) & (runs.several if inside else letters(owners, before)):
                    yield from sent((glyphs.named(held), *inside), ceiling, least, (glyphs.placed(tuple(*stands[at][2] for at in places), glyphs.level), *behind))
        up = grouped(
            ((at // 8 * 2, _filled(at + top + gap, 4)), name)
            for _, top, names in stands
            for height, at in heights.items()
            for name in glyphs.placed(names, tuple(place for place in glyphs.places if place[1] == height))
        )
        for (ceiling, least), names in up.items():
            yield from sent((), ceiling, least, (names, *behind))
    yield from (ruled(everyone, meeting, (glyphs.settled,), first=prefix) for prefix in first)


# --- [ROOM]


def _zones(glyphs: MarkGlyphs, /, *, second: bool) -> tuple[tuple[frozenset[int], frozenset[int]], ...]:
    """Letters by the steps every mark that starts their first or second run can take aside over them, away from the run before."""
    runs = glyphs.runs
    widest = {name: shapely.union_all([area for run, area in runs.drawn.items() if run[0] == name]) for name in runs.starting}
    held = grouped(
        (owner, frozenset(runs.aside(owner, (name,), area, second=second)))
        for name, area in widest.items()
        for owner in (sorted(runs.several) if second else range(len(runs.spelled)))
        if (owner, runs.tiers[name]) in runs.feet
    )
    free = grouped((frozenset(step for step in frozenset.intersection(*steps) if step < 0), owner) for owner, steps in held.items())
    return tuple((frozenset(owners), steps) for steps, owners in free.items())


def _rounded(rooms: Mapping[tuple[int, int], float], count: int, most: float, /) -> dict[tuple[int, int], int]:
    """Room between each two letters as the least of the letters that leave as much to within one, first those whose room is alike beside every other, then the other way round. Rooms of the most any two runs take make no difference."""

    def alike(table: NDArray[numpy.float64], /) -> NDArray[numpy.float64]:
        done, blank = table.copy(), numpy.isnan(table)
        groups: list[tuple[list[int], NDArray[numpy.float64], NDArray[numpy.float64]]] = []
        for row in numpy.flatnonzero(~blank.all(axis=1)).tolist():
            here = table[row]
            bounds = ((at, numpy.minimum(low, here), numpy.maximum(high, here)) for at, (rows, low, high) in enumerate(groups) if numpy.array_equal(blank[rows[0]], blank[row]))
            at, least, greatest = next((held for held in bounds if not ((held[1] < most) & (held[2] - held[1] > 1)).any()), (len(groups), here, here))
            groups[at : at + 1] = [([*(groups[at][0] if at < len(groups) else ()), row], least, greatest)]
        for rows, low, _ in groups:
            done[rows] = low
        return done

    table = numpy.full((count, count), numpy.nan)
    for (owner, letter), room in rooms.items():
        table[owner, letter] = room
    settled = alike(alike(table).T).T
    return {(owner, letter): math.floor(settled[owner, letter]) for owner, letter in rooms}


def _filled(length: float, part: float, /) -> int:
    """Parts a length takes, one it fills in part as a whole."""
    return math.ceil(length / part - 1e-6)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
