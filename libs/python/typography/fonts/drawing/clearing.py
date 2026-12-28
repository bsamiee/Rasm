"""Marks moved off the letters beside theirs and off the marks on them, each run of marks by its shortest way that stays clear on both sides."""

from dataclasses import dataclass
from functools import cache, cached_property, reduce
lazy from collections.abc import Callable, Iterable, Iterator, Mapping
lazy import copy
lazy from itertools import accumulate, groupby, permutations, product
lazy import math
lazy import unicodedata

import msgspec
lazy from expression import Ok
lazy from fontTools.misc.roundTools import otRound
lazy from fontTools.otlLib.builder import LOOKUP_FLAG_IGNORE_MARKS
lazy import numpy
lazy from numpy.typing import NDArray
lazy import shapely
lazy from ufo2ft.featureWriters.markFeatureWriter import LIGA_SEPARATOR, MARK_PREFIX

lazy from rasm.fonts.faces import Face
lazy from rasm.fonts.sources.glyphs import Glyph, Role, Side, Source
lazy from rasm.fonts.sources.lookups import Adjustment, ChainedAdjustment, ChainedSubstitution, Context, Substitution, ValueRecord
lazy from rasm.records.faults import Outcome
lazy from rasm.records.iterables import grouped

# --- [TYPES] ----------------------------------------------------------------------------


@dataclass(frozen=True, kw_only=True)
class _Line:
    """Letters of a face that take marks, set beside each other at their kerned distance."""

    glyphs: tuple[Glyph, ...]
    kerns: Mapping[bool, Mapping[tuple[str, ...], int]]
    upem: int
    clearance: float

    @cached_property
    def names(self) -> tuple[str, ...]:
        """Name of each letter."""
        return tuple(glyph.name.text for glyph in self.glyphs)

    @cached_property
    def grown(self) -> NDArray[numpy.object_]:
        """Area around each letter that a mark of another keeps out of."""
        return _grown([glyph.outline.region for glyph in self.glyphs], self.clearance)

    def beside(self, owner: int, /, *, after: bool) -> tuple[NDArray[numpy.intp], Mapping[bool, NDArray[numpy.float64]]]:
        """Letters that can stand on one side of a marked letter by their joining forms, with the place of each from the letter's own origin where it is marked itself and where it is bare."""
        glyph, name = self.glyphs[owner], self.names[owner]
        letters = tuple(index for index, other in enumerate(self.glyphs) if (other.name.form.right == glyph.name.form.left if after else other.name.form.left == glyph.name.form.right))

        def places(kerns: Mapping[tuple[str, ...], int], /) -> NDArray[numpy.float64]:
            held = ((-self.glyphs[index].advance - kerns.get((name, self.names[index]), 0) if after else glyph.advance + kerns.get((self.names[index], name), 0), 0.0) for index in letters)
            return numpy.array(tuple(held), dtype=numpy.float64).reshape(-1, 2)

        return numpy.array(letters, dtype=numpy.intp), {marked: places(self.kerns[marked or after]) for marked in (False, True)}


@dataclass(frozen=True, kw_only=True, eq=False)
class _Seat:
    """Marks of one kind on one letter where they rest: their area toward either side, the moves open to them from none to the farthest, and the rise of each mark off its anchor, a stack's off its own letter and a second mark's off the one on the component before."""

    owner: int
    kind: tuple[str, ...]
    areas: Mapping[bool, shapely.Geometry]
    moves: NDArray[numpy.float64]
    rest: tuple[float, ...]


@dataclass(frozen=True, kw_only=True, eq=False)
class _Obstacle:
    """Neighbor a run of marks would come too near to, bare or for the marks of a kind on it, with the moves that clear it, the one taken, and the height its rule goes before."""

    letter: int
    marks: tuple[str, ...] | None
    clear: NDArray[numpy.bool]
    move: int = 0
    over: float = 0.0


# --- [OPERATIONS] -----------------------------------------------------------------------


def cleared(source: Source, face: Face, /) -> Outcome[Source]:
    """Moves marks off the letters beside theirs and off the marks on them, at the distances kerning sets.

    OpenType reaches a rule through ten bytes that all lie behind one 16-bit offset, so letters settle for fewer and longer moves where a face would take more rules than that.

    Returns:
        Ok(source with a lookup for each side that needs one).
    """
    line = _line(source, face)
    sides = tuple(_lifted(source, face, line, side) for side in Side)

    def fitted(slack: float, /, *longer: float) -> tuple[ChainedAdjustment, ...]:
        lookups = tuple(*lifted(slack) for lifted in sides)
        return fitted(*longer) if longer and 10 * sum(len(lookup.rules) for lookup in lookups) > 0xFFFF else lookups

    return Ok(copy.replace(source, lookups=(*source.lookups, *fitted(1.5, 2.0, 3.0, 6.0, math.inf))))


def _line(source: Source, face: Face, /) -> _Line:
    """Letters, the ligatures a lookup forms from them, and the spaces a pause mark stands on, without the `calt` forms that take the moves of the letter they stand for."""
    formed = {
        target
        for lookup in source.lookups
        for applied in ((lookup,) if isinstance(lookup, Substitution) else tuple(*held for rule in lookup.rules for _, held in rule.input) if isinstance(lookup, ChainedSubstitution) else ())
        for targets in applied.rules.values()
        for target in targets
    }
    letters = (glyph for glyph in source.by_role(Role.LETTER) if source.bounds(glyph.name.text))
    ligatures = (glyph for glyph in source.by_role(Role.LIGATURE) if glyph.name.text in formed and all(unicodedata.category(chr(code)) == "Lo" for code in glyph.name.codes))
    spaces = (source.named[name] for code in face.script.spaces if (name := source.key(code)) in source.named and source.named[name].anchors)
    return _Line(
        glyphs=tuple(source.drawn(glyph.name.text) for glyph in (*letters, *ligatures, *spaces) if not _alternate(glyph)),
        kerns={marked: _kerns(source, marked=marked) for marked in (False, True)},
        upem=source.upem,
        clearance=face.proportions.clearance * source.upem,
    )


def _kerns(source: Source, /, *, marked: bool) -> dict[tuple[str, ...], int]:
    """Distance `kern` adds after the first letter of each pair, the lookups that see marks left out where one follows it."""
    held = (lookup.rules for lookup in source.lookups if isinstance(lookup, Adjustment) and "kern" in lookup.features and (not marked or lookup.flags & LOOKUP_FLAG_IGNORE_MARKS))
    return {pair: sum(values) for pair, values in grouped((pair, value.x_advance) for rules in held for pair, value in rules.items() if len(pair) > 1).items()}


def _alternate(glyph: Glyph, /) -> bool:
    return any(suffix.startswith("calt") for suffix in glyph.name.suffixes)


def _lifted(source: Source, face: Face, line: _Line, side: Side, /) -> Callable[[float], tuple[ChainedAdjustment, ...]]:
    """Returns the lookup that clears the marks of a side by how much farther than it needs a move can take a mark, none where every mark stands clear."""
    feet = {
        glyph.name.text: anchor.name.removeprefix(f"{MARK_PREFIX}{side}")
        for glyph in source.by_role(Role.MARK)
        if Side.of(glyph.name.codes[0]) is side
        for anchor in glyph.anchors[:1]
        if anchor.name.startswith(MARK_PREFIX)
    }
    seats = _seats(line, side, _kinds(source, face, side, feet))
    seen = {after: _faced(face, line, seats, after=after) for after in (False, True)}
    tiers = grouped((tier, name) for name, tier in feet.items()) | {"any": tuple(feet)}

    def lifted(slack: float, /) -> tuple[ChainedAdjustment, ...]:
        facing = {
            after: tuple(copy.replace(near, obstacles=_settled(seat, near, far, near.obstacles, slack)) for seat, near, far in zip(seats, seen[after], seen[not after], strict=True))
            for after in (False, True)
        }
        rules = tuple(_rules(source, line, seats, facing, _meetings(face, line, seats, facing, slack), tiers, face.proportions.mark_depth))
        return (ChainedAdjustment(features=frozendict(mark=frozendict()), mark_filtering=frozenset(feet), rules=rules),) if rules else ()

    return lifted


# --- [MARKS]


def _kinds(source: Source, face: Face, side: Side, feet: Mapping[str, str], /) -> dict[tuple[str, ...], shapely.Geometry]:
    """Area the marks of each kind cover about the foot of the first, for every reading mark of the script and every run of marks the face's texts hold."""
    script, corpus, depth = face.script, face.coverage.corpus, face.proportions.mark_depth
    texts = (*corpus.vowels, *corpus.mark_stacks, *corpus.word_runs)
    typed = ("".join(run) for text in texts for marked, run in groupby(text, lambda character: unicodedata.category(character) == "Mn") if marked)
    held = {tuple(source.key(ord(character)) for character in _stacked(run) if Side.of(ord(character)) is side)[:depth] for run in typed}
    runs = sorted({(source.key(code),) for code in script.marks} | held)

    def drawn(run: tuple[str, ...], /) -> shapely.Geometry:
        parts = tuple(source.drawn(name) for name in run)
        heads = accumulate(parts, lambda at, glyph: (at[0] + glyph.anchors[-1].x - glyph.anchors[0].x, at[1] + glyph.anchors[-1].y - glyph.anchors[0].y), initial=(0.0, 0.0))
        return shapely.union_all([glyph.outline.shifted(x - glyph.anchors[0].x, y - glyph.anchors[0].y).region for glyph, (x, y) in zip(parts, heads, strict=False)])

    kinds = grouped((_kind(tuple(feet[name] for name in run)), drawn(run)) for run in runs if run and all(name in feet for name in run))
    return {kind: shapely.simplify(shapely.union_all(areas), 1.0) for kind, areas in kinds.items()}


def _kind(tiers: tuple[str, ...], /) -> tuple[str, ...]:
    """Kind of a run by its tiers: one mark or two vowels as they are, any other run by its first mark and its length."""
    return tiers if len(tiers) == 1 or tiers == ("", "") else (tiers[0], *("any" for _ in tiers[1:]))


def _stacked(text: str, /) -> str:
    """Marks in the order HarfBuzz sets them, a shadda first and the others by combining class."""
    return "".join(sorted(text, key=lambda character: (character != "\N{ARABIC SHADDA}", unicodedata.combining(character))))


def _seats(line: _Line, side: Side, kinds: Mapping[tuple[str, ...], shapely.Geometry], /) -> tuple[_Seat, ...]:
    """Seats every kind of marks on every letter, the first of a doubled letter taking none above, as the shadda of the second stands for it.

    Returns:
        A seat for each letter that anchors a kind, its moves widening in steps up to over the tallest marked letter, and to either side while the middle of the marks stays over the letter and they keep their distance from it.
    """
    unit, sign = line.clearance or 1.0, 1.0 if side is Side.ABOVE else -1.0
    bounds, spans = shapely.total_bounds(line.grown), shapely.bounds(list(kinds.values()))
    peak = (bounds[3] if side is Side.ABOVE else -bounds[1]) + (spans[:, 3] - spans[:, 1]).max(initial=0.0) + 2 * line.clearance

    def rise(area: shapely.Geometry, other: shapely.Geometry, /) -> float:
        """Least lift taking an area over another."""
        steps = numpy.arange(0.0, peak, unit)
        free = ~shapely.intersects(other, _moved(area, numpy.stack((0 * steps, sign * steps), axis=1)))
        return sign * float(steps[free.argmax()]) if free.any() else 0.0

    def seated(owner: int, kind: tuple[str, ...], /) -> Iterator[_Seat]:
        glyph = line.glyphs[owner]
        region, anchors = glyph.outline.region, tuple(anchor for anchor in glyph.anchors if anchor.name.partition(LIGA_SEPARATOR)[0] == f"{side}{kind[0]}")
        if not anchors:
            return
        unmarked = side is Side.ABOVE and len(anchors) > 1 and glyph.name.codes[0] == glyph.name.codes[1]
        feet = numpy.array([(anchor.x, anchor.y) for anchor in anchors[unmarked:]], dtype=numpy.float64)
        lift = max((rise(area, region) for area in _moved(kinds[kind], feet)), key=abs) if len(kind) > 1 else 0.0
        placed = _moved(kinds[kind], feet + numpy.array((0.0, lift)))
        vowels = tuple(_moved(kinds.get(("",) * count, kinds[kind]), feet) for count in range(1, len(kind) + 1))
        splits = tuple(
            max((rise(over, shapely.buffer(under, line.clearance / 2)) for under, over in zip(former, vowels[0][1:], strict=False)), key=abs, default=0.0) for former in vowels[: len(kind) - 1]
        )
        areas = {False: placed[0], True: shapely.union_all([placed[-1], *(_moved(vowels[0][-1], numpy.array([(0.0, split)]))[0] for split in splits if split)])}
        both = shapely.union_all(list(areas.values()))
        (left, low, right, high), (start, _, end, _) = both.bounds, (0.0, 0.0, glyph.advance, 0.0) if region.is_empty else region.bounds
        middle, foot = (left + right) / 2, low if side is Side.ABOVE else -high
        doublings = numpy.arange(math.ceil(math.log2(max((peak - foot) / unit, 1.0))) + 1)
        steps = unit * numpy.unique(numpy.outer((1.0, 1.5), 2.0**doublings).round())
        across = numpy.concatenate((-steps, steps))
        slides = numpy.stack((across, 0 * across), axis=1)[(start - middle <= across) & (across <= end - middle)]
        apart = line.clearance if region.is_empty else min(line.clearance, shapely.distance(region, both))
        moves = numpy.concatenate((numpy.stack((0 * steps, sign * steps), axis=1), slides[~shapely.dwithin(region, _moved(both, slides), apart - 1)]))
        ordered = moves[numpy.abs(moves).sum(axis=1).argsort(kind="stable")]
        yield _Seat(owner=owner, kind=kind, areas=areas, rest=(lift, *(lift + split for split in splits)), moves=numpy.concatenate((numpy.zeros((1, 2)), ordered)))

    return tuple(seat for owner, kind in product(range(len(line.glyphs)), kinds) for seat in seated(owner, kind))


# --- [NEIGHBORS]


@dataclass(frozen=True, kw_only=True, eq=False)
class _Facing:
    """Letters on one side of a seat with their places: the moves clear of every one the seat stands clear of, the moves within the face's lift, and the ones it does not stand clear of."""

    letters: NDArray[numpy.intp]
    places: Mapping[bool, NDArray[numpy.float64]]
    safe: Callable[[], NDArray[numpy.bool]]
    near: NDArray[numpy.bool]
    obstacles: tuple[_Obstacle, ...]

    def taken(self, clear: NDArray[numpy.bool], beyond: NDArray[numpy.bool], /) -> int:
        """First move that clears a neighbor here and every letter beyond, within the face's lift where one does, zero where none clears the neighbor."""
        return next((int(found.argmax()) for found in (clear & beyond & self.near, clear & beyond, clear & self.near, clear) if found.any()), 0)


def _faced(face: Face, line: _Line, seats: tuple[_Seat, ...], /, *, after: bool) -> tuple[_Facing, ...]:
    """Bare letters on one side of each seat."""
    lifts = face.proportions.mark_lifts
    besides = tuple(line.beside(owner, after=after) for owner in range(len(line.glyphs)))

    def faced(seat: _Seat, /) -> _Facing:
        letters, places = besides[seat.owner]
        form = line.glyphs[seat.owner].name.form

        def clear(chosen: NDArray[numpy.bool], moves: NDArray[numpy.float64], /) -> NDArray[numpy.bool]:
            """Whether each move clears each chosen letter at both of its places, as a mark on its other side alone also sets it farther."""
            near = _open(seat.areas[after], line.grown[letters[chosen]], places[False][chosen], moves)
            both = (places[False][chosen] != places[True][chosen]).any(axis=1)
            near[both] &= _open(seat.areas[after], line.grown[letters[chosen][both]], places[True][chosen][both], moves)
            return near

        still = clear(numpy.ones(len(letters), dtype=numpy.bool), seat.moves[:1])[:, 0]
        rows = clear(~still, seat.moves)
        return _Facing(
            letters=letters,
            places=places,
            safe=cache(lambda: clear(still, seat.moves).all(axis=0)),
            near=numpy.abs(seat.moves[:, 1]) <= lifts[form.left if after else form.right] * line.upem,
            obstacles=tuple(_Obstacle(letter=letter, marks=None, clear=rows[place]) for place, letter in enumerate(letters[~still].tolist())),
        )

    return tuple(map(faced, seats))


def _settled(seat: _Seat, facing: _Facing, beyond: _Facing, obstacles: tuple[_Obstacle, ...], slack: float, /) -> tuple[_Obstacle, ...]:
    """Gives each obstacle on one side its move, a letter keeping to as few as clear them all without going past a multiple of what one needs, twice that multiple for a tanwin or a sign."""
    if not obstacles:
        return ()
    length, farthest, safe = numpy.abs(seat.moves).sum(axis=1), 2 * slack if any(seat.kind) else slack, beyond.safe()
    least = tuple((facing.taken(obstacle.clear, safe), obstacle) for obstacle in obstacles)

    def shared(moves: tuple[int, ...], needed: tuple[int, _Obstacle], /) -> int:
        """Shortest of some moves that serves an obstacle in place of the least one, that one where none does."""
        move, obstacle = needed
        fits = (held for held in moves if obstacle.clear[held] and (safe[held] or not safe[move]) and length[move] <= length[held] <= farthest * length[move])
        return min(fits, default=move) if move else 0

    start: tuple[int, ...] = ()
    moves = reduce(lambda held, needed: tuple(dict.fromkeys((*held, shared(held, needed)))), sorted((needed for needed in least if needed[0]), key=lambda needed: -length[needed[0]]), start)
    return tuple(copy.replace(needed[1], move=shared(moves, needed)) for needed in least)


def _meetings(face: Face, line: _Line, seats: tuple[_Seat, ...], facing: Mapping[bool, tuple[_Facing, ...]], slack: float, /) -> dict[tuple[int, bool], tuple[_Obstacle, ...]]:
    """Finds marks of two neighbors that meet where their letters leave them. A wide mark ends its word but for the silent letter a tanwin leans on, signs meet others on a space or a small letter alone, and a stack of three meets single vowels.

    Returns:
        The meetings as obstacles of the one that moves, by its seat and side: a wide mark before a vowel, else the one with the shorter way.
    """
    script, owners, count = face.script, numpy.array([seat.owner for seat in seats], dtype=numpy.intp), len(line.glyphs)
    heads = tuple(line.glyphs[seat.owner].name.codes[0] for seat in seats)
    silent, loose, wide, plain, short, vowel, stack = (
        numpy
        .array(
            [
                (
                    head in script.tanwin,
                    head in script.spaces or (unicodedata.category(chr(head)) == "Lm" and head != script.kashida),
                    seat.kind[-1] in {"wide", "any"},
                    seat.kind[0] != "sign" and not (seat.kind[-1] and line.glyphs[seat.owner].name.form.left),
                    len(seat.kind) < 3,
                    seat.kind == ("",),
                    len(seat.kind) > 2 and not seat.kind[0],
                )
                for head, seat in zip(heads, seats, strict=True)
            ],
            dtype=numpy.bool,
        )
        .reshape(-1, 7)
        .T
    )
    grown = {after: _grown([seat.areas[after] for seat in seats], line.clearance) for after in facing}

    def stood(*, after: bool) -> NDArray[numpy.float64]:
        """Move of each seat beside each bare letter of a side."""
        table = numpy.zeros((len(seats), count, 2))
        for index, (seat, near) in enumerate(zip(seats, facing[after], strict=True)):
            table[index, [obstacle.letter for obstacle in near.obstacles]] = seat.moves[[obstacle.move for obstacle in near.obstacles]]
        return table

    stands = {after: stood(after=after) for after in facing}

    def met(first: int, /) -> Iterator[tuple[int, int]]:
        """Seats on the letters after a seat's whose marks come too near to its own."""
        places = numpy.full((count, 2), numpy.nan)
        places[facing[True][first].letters] = facing[True][first].places[True]
        apart = short & short[first] & (loose | loose[first] | (plain & plain[first] & (silent | ~wide[first])))
        partners = numpy.flatnonzero(numpy.isfinite(places[owners, 0]) & (apart | (stack & vowel[first]) | (vowel & stack[first])))
        spots = places[owners[partners]] + stands[False][partners, owners[first]] - stands[True][first, owners[partners]]
        return ((first, other) for other in partners[~_open(seats[first].areas[True], grown[False][partners], spots, seats[first].moves[:1])[:, 0]].tolist())

    pairs = tuple(*met(index) for index in range(len(seats)))

    def ways(me: int, others: tuple[int, ...], /, *, after: bool) -> dict[int, _Obstacle]:
        """Each meeting as an obstacle: moves clear of the other's marks where they stand and of its letter, no lower than the letter alone asks."""
        seat, near, partners = seats[me], facing[after][me], numpy.array(others, dtype=numpy.intp)
        places, height = numpy.zeros((count, 2)), numpy.abs(seat.moves[:, 1])
        places[near.letters] = near.places[True]
        letters, inverse = numpy.unique(owners[partners], return_inverse=True)
        clear = _open(seat.areas[after], grown[not after][partners], places[owners[partners]] + stands[not after][partners, seat.owner], seat.moves)
        clear &= _open(seat.areas[after], line.grown[letters], places[letters], seat.moves)[inverse]
        least = numpy.abs(stands[after][me, owners[partners], 1])
        obstacles = tuple(
            _Obstacle(letter=letter, marks=seats[other].kind, clear=row & (height >= low)) for other, letter, row, low in zip(others, owners[partners].tolist(), clear, least, strict=True)
        )
        return dict(zip(others, _settled(seat, near, facing[not after][me], obstacles, slack), strict=True))

    sided = grouped(entry for first, second in pairs for entry in (((first, True), second), ((second, False), first)))
    found = {(me, after): ways(me, others, after=after) for (me, after), others in sided.items()}

    def order(me: int, obstacle: _Obstacle, /) -> tuple[bool, bool, float]:
        return not obstacle.move, not wide[me], float(numpy.abs(seats[me].moves[obstacle.move]).sum())

    return grouped(
        ((first, True), one) if order(first, one) <= order(second, two) else ((second, False), two)
        for first, second in pairs
        for one, two in ((found[first, True][second], found[second, False][first]),)
        if one.move or two.move
    )


# --- [RULES]


class _Rule(msgspec.Struct, frozen=True):
    """What the letters of one rule share: the marks it takes, their rest, the sides it looks at with the marks there, and the move."""

    kind: tuple[str, ...]
    rest: tuple[float, ...]
    beside: tuple[tuple[bool, tuple[str, ...] | None], ...]
    move: tuple[int, int]
    height: int

    @property
    def rank(self) -> tuple[int, bool, int, int, int, bool, tuple[bool, ...]]:
        """Place among the rules, of which the first that fits applies: more marks before fewer, both neighbors before one, then the highest move, which clears either side, a marked neighbor before a bare one, and the letter before."""
        marks = tuple(tier for _, held in self.beside for tier in held or ())
        return -len(self.kind), "any" in self.kind, -len(self.beside), -self.height, -len(marks), "any" in marks, tuple(after for after, _ in self.beside)


def _rules(
    source: Source,
    line: _Line,
    seats: tuple[_Seat, ...],
    facing: Mapping[bool, tuple[_Facing, ...]],
    meetings: Mapping[tuple[int, bool], tuple[_Obstacle, ...]],
    tiers: Mapping[str, tuple[str, ...]],
    depth: int,
    /,
) -> Iterator[Context[ValueRecord | None]]:
    """Writes the moves of every seat, letters and neighbors of one move together."""
    variants = grouped(
        (copy.replace(glyph.name, suffixes=tuple(suffix for suffix in glyph.name.suffixes if not suffix.startswith("calt"))).text, glyph.name.text) for glyph in source.glyphs if _alternate(glyph)
    )
    singles = {(seat.owner, seat.kind): index for index, seat in enumerate(seats) if len(seat.kind) == 1}
    stacks = sorted({seat.kind for seat in seats if len(seat.kind) == 2 and not seat.kind[0]})

    def named(letters: Iterable[int], /) -> tuple[str, ...]:
        return tuple(name for letter in sorted(letters) for held in (line.names[letter],) for name in (held, *variants.get(held, ())))

    def beside(index: int, /, *, after: bool) -> dict[tuple[int, tuple[str, ...] | None], _Obstacle]:
        return {(obstacle.letter, obstacle.marks): obstacle for obstacle in (*meetings.get((index, after), ()), *facing[after][index].obstacles)}

    def moved(index: int, seat: _Seat, /) -> Iterator[tuple[_Rule, tuple[int, ...]]]:
        """Rules of a seat with its letter and the neighbors of each. A rule for one mark also takes the first of a stack, so a longer run has one of its own only where that move does not serve it."""

        def rule(move: int, /, *sides: tuple[bool, _Obstacle]) -> tuple[_Rule, tuple[int, ...]]:
            across, up = (otRound(value) for value in seat.moves[move].tolist())
            height = max(abs(up), *(otRound(obstacle.over) for _, obstacle in sides), 0)
            marks = tuple((after, obstacle.marks) for after, obstacle in sides)
            return _Rule(kind=seat.kind, rest=seat.rest, beside=marks, move=(across, up), height=height), (seat.owner, *(obstacle.letter for _, obstacle in sides))

        if any(seat.rest):
            yield rule(0)

        own = {after: beside(index, after=after) for after in facing}
        still = _Obstacle(letter=seat.owner, marks=None, clear=numpy.ones(len(seat.moves), dtype=numpy.bool))
        stacked = tuple(
            copy.replace(own[True].get((letter, None), still), letter=letter, marks=stack, over=abs(float(seat.moves[obstacle.move][1])))
            for (letter, marks), obstacle in own[True].items()
            if marks == ("",)
            for stack in stacks
            if (letter, stack) not in own[True]
        )
        single, places = singles.get((seat.owner, seat.kind[:1]), index), {tuple(move): place for place, move in enumerate(seat.moves.tolist())}
        shorter = {} if single == index or any(seat.rest) else {key: places.get(tuple(seats[single].moves[obstacle.move].tolist())) for key, obstacle in beside(single, after=False).items()}
        served = {key for key, move in shorter.items() if move is not None and facing[True][index].safe()[move] and own[False].get(key, still).clear[move]}
        kept = tuple(copy.replace(still, letter=letter, marks=marks) for letter, marks in shorter.keys() - served - own[False].keys())
        held = {False: (*own[False].values(), *kept), True: (*own[True].values(), *stacked)}
        yield from (rule(obstacle.move, (after, obstacle)) for after, obstacles in held.items() for obstacle in obstacles if after or (obstacle.letter, obstacle.marks) not in served)

        reached = {after: _reached(line, seat, facing[after][index], tuple(obstacle.move for obstacle in held[not after]), after=after) for after in facing}
        for one, two in product(*((*held[after], *reached[after]) for after in facing)):
            if (one.marks is None or two.marks is None) and max(len(one.marks or ()), len(two.marks or ())) < 2:
                first, second = (rule(obstacle.move, (after, obstacle))[0].rank for after, obstacle in ((False, one), (True, two)))
                won, lost = (one, two) if first < second and (one.letter, one.marks) not in served else (two, one)
                joint = one.clear & two.clear
                if not lost.clear[won.move]:
                    yield rule(int(joint.argmax()) if joint.any() else won.move, (False, one), (True, two))

    shared = grouped(entry for index, seat in enumerate(seats) for entry in moved(index, seat))
    for rule, rows in sorted(shared.items(), key=lambda entry: (entry[0].rank, repr(entry[0]))):
        across, up = rule.move
        values = tuple(ValueRecord(x_placement=across, y_placement=up + otRound(rise)) if across or up + otRound(rise) else None for rise in rule.rest)
        for owners, *letters in _products(rows):
            sides = {after: (named(held), *(tiers[tier] for tier in marks or ())) for (after, marks), held in zip(rule.beside, letters, strict=True)}
            for count in range(depth if (False, None) in rule.beside else 1):
                yield Context(
                    backtrack=(*sides.get(False, ()), *((tiers[""],) * count)),
                    input=((named(owners), None), *zip((tiers[tier] for tier in rule.kind), values, strict=True)),
                    lookahead=sides.get(True, ()),
                )


def _reached(line: _Line, seat: _Seat, facing: _Facing, moves: tuple[int, ...], /, *, after: bool) -> tuple[_Obstacle, ...]:
    """Letters on one side that a seat stands clear of and a move off the other side runs into."""
    used = [move for move in dict.fromkeys(moves) if move and not facing.safe()[move]]
    if not used:
        return ()
    still = ~numpy.isin(facing.letters, [obstacle.letter for obstacle in facing.obstacles])
    rows = _open(seat.areas[after], line.grown[facing.letters[still]], facing.places[False][still], seat.moves)
    return tuple(_Obstacle(letter=letter, marks=None, clear=rows[place]) for place, letter in enumerate(facing.letters[still].tolist()) if not rows[place, used].all())


def _products(rows: Iterable[tuple[int, ...]], /) -> tuple[tuple[frozenset[int], ...], ...]:
    """Sets of letters whose combinations are exactly some rows, in the fewest any order of joining the columns gives."""
    single = tuple(tuple(frozenset((letter,)) for letter in row) for row in dict.fromkeys(rows))

    def joined(held: tuple[tuple[frozenset[int], ...], ...], column: int, /) -> tuple[tuple[frozenset[int], ...], ...]:
        alike = grouped(((row[:column], row[column + 1 :]), row[column]) for row in held)
        return tuple((*left, frozenset().union(*letters), *right) for (left, right), letters in alike.items())

    return min((reduce(joined, order, single) for order in permutations(range(len(single[0])))), key=len)


# --- [GEOMETRY]


def _grown(areas: Iterable[shapely.Geometry], distance: float, /) -> NDArray[numpy.object_]:
    """Areas grown by a distance to within a unit, prepared for repeated tests."""
    grown = shapely.simplify(shapely.buffer(numpy.array(list(areas), dtype=numpy.object_), distance), 1.0)
    shapely.prepare(grown)
    return numpy.atleast_1d(grown)


def _moved(area: shapely.Geometry, shifts: NDArray[numpy.float64], /) -> list[shapely.Geometry]:
    """An area at each of several places."""
    size = int(shapely.get_num_coordinates(area))
    moved: list[shapely.Geometry] = shapely.transform(numpy.full(len(shifts), area, dtype=numpy.object_), lambda points: points + numpy.repeat(shifts, size, axis=0)).tolist()
    return moved


def _open(area: shapely.Geometry, blocked: NDArray[numpy.object_], places: NDArray[numpy.float64], moves: NDArray[numpy.float64], /) -> NDArray[numpy.bool]:
    """Whether an area keeps out of each blocked one at each move, the extents alone deciding it where they stand apart."""
    shifts = moves[None] - places[:, None]
    (left, low, right, high), bounds = shapely.bounds(area), shapely.bounds(blocked).reshape(-1, 1, 4)
    near = (left + shifts[..., 0] < bounds[..., 2]) & (right + shifts[..., 0] > bounds[..., 0]) & (low + shifts[..., 1] < bounds[..., 3]) & (high + shifts[..., 1] > bounds[..., 1])
    rows, columns = near.nonzero()
    free = ~near
    free[rows, columns] = ~shapely.intersects(blocked[rows], _moved(area, shifts[rows, columns]))
    return free


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
