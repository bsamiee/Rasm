"""Dots and marks moved off the letters beside theirs and off the dots and marks of those, each by its shortest way that stays clear on both sides."""

from dataclasses import dataclass
from functools import cache, cached_property, reduce
lazy from collections.abc import Callable, Collection, Container, Iterable, Iterator, Mapping
lazy import copy
lazy from itertools import accumulate, groupby, permutations, product
lazy import math
lazy import unicodedata

import msgspec
lazy from expression import Ok
lazy from expression.collections import Block
lazy from fontTools.misc.roundTools import otRound
lazy from fontTools.otlLib.builder import LOOKUP_FLAG_IGNORE_MARKS
lazy import numpy
lazy from numpy.typing import NDArray
lazy import shapely
lazy from ufo2ft.featureWriters.markFeatureWriter import LIGA_SEPARATOR, MARK_PREFIX

lazy from rasm.fonts.drawing import measures
lazy from rasm.fonts.faces import Face
lazy from rasm.fonts.scripts.languages import Tashkil
lazy from rasm.fonts.sources.glyphs import Anchor, Glyph, Role, Side, Source
lazy from rasm.fonts.sources.lookups import Adjustment, Applied, ChainedAdjustment, ChainedSubstitution, Context, members, Substitution, ValueRecord
lazy from rasm.fonts.sources.outlines import Box, Outline
lazy from rasm.records.faults import Outcome
lazy from rasm.records.iterables import grouped

# --- [TYPES] ----------------------------------------------------------------------------


@dataclass(frozen=True, kw_only=True)
class _Line:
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
        return _grown([glyph.outline.region for glyph in self.glyphs], self.clearance)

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


@dataclass(frozen=True, kw_only=True, eq=False)
class _Seat:
    """Marks of one kind on one letter where they rest: their area toward either side, and the one beside marked letters, where no shadda stands alone and a tanwin has ended the word, the moves open to them from none to the farthest, and the rise of each mark.

    A stack rises off its own letter and a later mark off the component before, one mark more than the kind holds.
    """

    owner: int
    kind: tuple[str, ...]
    areas: Mapping[bool, shapely.Geometry]
    paired: Mapping[bool, shapely.Geometry]
    moves: NDArray[numpy.float64]
    rest: tuple[float, ...]


@dataclass(frozen=True, kw_only=True, eq=False)
class _Obstacle:
    """Neighbor a run of marks would come too near to, bare or for the marks of a kind on it, with the moves that clear it, the one taken, the height its rule goes before, and whether the rule of fewer marks takes the run there."""

    letter: int
    marks: tuple[str, ...] | None
    clear: NDArray[numpy.bool]
    move: int = 0
    over: float = 0.0
    led: bool = False


type _Neighbor = tuple[int, tuple[str, ...] | None]
type _Beside = dict[_Neighbor, _Obstacle]

# --- [OPERATIONS] -----------------------------------------------------------------------


def cleared(source: Source, face: Face, /) -> Outcome[Source]:
    """Moves marks off the letters beside theirs and off the marks on them, at the distances kerning sets. Letters that join on several lines keep their marks where they are drawn.

    Returns:
        Ok(source with a lookup for each side that needs one).
    """
    level = measures.line(source)
    if level is None:
        return Ok(source)
    line = _line(source, face, level)
    return Ok(copy.replace(source, lookups=(*source.lookups, *(*_lifted(source, face, line, side) for side in Side))))


def parted(source: Source, face: Face, level: float, /) -> Source:
    """Moves dots off the letters joined to theirs at a height and off the dots of those, in `calt` forms of the letters, a letter between two others clear of both.

    Dots slide inside their letter or a quarter of their width past it, and go up or down by as much as takes them past another row of their height. Marks on that side of the letter stay off them.

    Returns:
        The source with the forms, each after the letter it is of, so that a class holding both is one range of glyphs, and the lookups that set them, dots over the letters before dots under them.
    """
    drawn = tuple(source.drawn(glyph.name.text) for glyph in (*source.by_role(Role.LETTER), *_ligatures(source)) if source.bounds(glyph.name.text))
    line = _Line(glyphs=drawn, kerns={False: {}, True: {}}, upem=source.upem, clearance=face.proportions.joined_dot_gap * source.upem, level=level)
    vowels = {side: tuple(row for row in measures.vowels(source, face.script, side) if row[0] == side) for side in Side}
    piece = measures.middle(tuple(held.area for code, name in source.encoded.items() if chr(code).isalpha() for held in source.drawn(name).outline.groups[1:]))
    nuqta, clearance = measures.nuqta(source, face.dotted).area, face.proportions.clearance * source.upem
    order = max((lookup.order for lookup in source.lookups), default=0) + 1

    def moved(held: Source, side: Side, /) -> Source:
        sizes = _sizes(line, side, nuqta, 3.5 * piece / (nuqta or 1.0))
        rules = _dotted(line, side, tuple(_dots(glyph, side, nuqta, size) for glyph, size in zip(line.glyphs, sizes, strict=True)), vowels[side], face.proportions.dot_gap * source.upem, clearance)
        forms = grouped((_base(glyph), glyph.name.text) for glyph in held.glyphs)
        named = {(owner, move): None for rule in rules for owner in rule[0] for move in (rule[2],)}
        count = sum(map(_alternate, held.glyphs))
        alternates = {
            (form, move): copy.replace(
                held.named[form],
                name=copy.replace(held.named[form].name, suffixes=(*held.named[form].name.suffixes, f"calt{index}")),
                codes=frozenset(),
                components=(),
                outline=kept + dots,
                anchors=tuple(_followed_by(anchor, side, dots, clearance) if move[1] else anchor for anchor in held.named[form].anchors),
            )
            for index, (form, owner, move) in enumerate(((form, owner, move) for owner, move in named for form in forms[line.names[owner]]), count + 1)
            for kept, dots in (_shifted(held.drawn(form).outline, line.glyphs[owner], side, nuqta, sizes[owner], move),)
        }
        done = held.replaced(*alternates.values())
        variants = grouped((_base(glyph), glyph.name.text) for glyph in done.glyphs)
        contexts = tuple(
            Context[Applied](
                backtrack=((*(name for letter in sorted(before) for name in variants[line.names[letter]]),),) if before else (),
                input=((tuple(changed), (Substitution(features=frozendict(), rules=frozendict({(form,): (alternates[form, move].name.text,) for form in changed})),)),),
                lookahead=((*(name for letter in sorted(after) for name in variants[line.names[letter]]),),) if after else (),
            )
            for owners, (before, after), move in rules
            for changed in ([form for owner in sorted(owners) for form in forms[line.names[owner]]],)
        )
        lookup = ChainedSubstitution(features=frozendict(calt=frozendict()), order=order, flags=LOOKUP_FLAG_IGNORE_MARKS, rules=contexts)
        return copy.replace(done, lookups=(*done.lookups, *((lookup,) if contexts else ())))

    done = reduce(moved, Side, source)
    return copy.replace(done, glyphs=tuple(*held for held in grouped((_base(glyph), glyph) for glyph in done.glyphs).values()))


def _base(glyph: Glyph, /) -> str:
    """Name of the letter a glyph is a `calt` form of, its own where it is none."""
    return copy.replace(glyph.name, suffixes=tuple(suffix for suffix in glyph.name.suffixes if not suffix.startswith("calt"))).text


def _ligatures(source: Source, /) -> tuple[Glyph, ...]:
    """Ligatures of letters a lookup of the source forms."""
    formed = {
        target
        for lookup in source.lookups
        for applied in ((lookup,) if isinstance(lookup, Substitution) else lookup.substitutions if isinstance(lookup, ChainedSubstitution) else ())
        for targets in applied.rules.values()
        for target in targets
    }
    return tuple(glyph for glyph in source.by_role(Role.LIGATURE) if glyph.name.text in formed and all(unicodedata.category(chr(code)) == "Lo" for code in glyph.name.codes))


# --- [DOTS]


def _sizes(line: _Line, side: Side, nuqta: float, most: float, /) -> tuple[float, ...]:
    """Area in nuqtas up to which a piece of each letter is a dot, a larger hamza or stroke up to the greatest one of them only where it touches a joined neighbor."""
    outlines = _grown([glyph.outline.region for glyph in line.glyphs], 1.0)

    def touches(owner: int, piece: Outline, /) -> bool:
        form = line.glyphs[owner].name.form
        beside = (line.beside(owner, after=after) for after, joins in ((False, form.right), (True, form.left)) if joins)
        return any(not _open(piece.region, outlines[letters], places[True], numpy.zeros((1, 2))).all() for letters, places in beside)

    least = 2.5
    larger = tuple(_dots(glyph, side, nuqta, most)[1] for glyph in line.glyphs)
    return tuple(
        most if len(dots.groups) > len(_dots(glyph, side, nuqta, least)[1].groups) and touches(owner, dots) else least for owner, (glyph, dots) in enumerate(zip(line.glyphs, larger, strict=True))
    )


def _dots(glyph: Glyph, side: Side, nuqta: float, size: float, /) -> tuple[Outline, Outline]:
    """Drawing of a letter without its dots of a side, pieces up to a size in nuqtas, and those dots."""
    body, dots = measures.dotted(glyph, nuqta, (0.0, size)) if glyph.role is Role.LETTER else (glyph.outline, ())
    middle = body.bounds.middle[1] if body.bounds else 0.0
    over, under = Block(dots).partition(lambda dot: dot.bounds is not None and dot.bounds.middle[1] > middle)
    chosen, others = (over, under) if side is Side.ABOVE else (under, over)
    return sum(others, start=body), sum(chosen, start=Outline())


def _shifted(outline: Outline, letter: Glyph, side: Side, nuqta: float, size: float, move: tuple[int, int], /) -> tuple[Outline, Outline]:
    """Drawing of a form of a letter without its dots of a side, dots of the other side left where the form has them, and those dots moved."""
    _, own = _dots(letter, side, nuqta, size)
    kept, _ = _dots(copy.replace(letter, outline=outline), side, nuqta, size)
    return kept, own.shifted(*move)


def _followed_by(anchor: Anchor, side: Side, dots: Outline, clearance: float, /) -> Anchor:
    """Anchor for the marks of a side past the dots beside them, any other as it is."""
    if dots.bounds is None or not anchor.name.startswith(side):
        return anchor
    return copy.replace(anchor, y=max(anchor.y, dots.bounds.ymax + clearance) if side is Side.ABOVE else min(anchor.y, dots.bounds.ymin - clearance))


def _dotted(
    line: _Line, side: Side, parts: tuple[tuple[Outline, Outline], ...], vowels: tuple[tuple[str, Outline], ...], gap: float, clearance: float, /
) -> tuple[tuple[frozenset[int], tuple[frozenset[int], frozenset[int]], tuple[int, int]], ...]:
    """Moves of the dots of a side, each letter given by its drawing without them and by them: letters, the ones before and after them each holds for, and the move, in the order they apply. Dots stay a clearance off the vowels of both neighbors where a move does."""
    still = [rest.region for rest, _ in parts]
    voweled = _grown([measures.seated(glyph, vowels).region for glyph in line.glyphs], clearance)
    near, bare = _grown(still, line.clearance), _grown(still, 2.0)
    sign = 1.0 if side is Side.ABOVE else -1.0

    def seated(owner: int, dots: Outline, /) -> _Seat:
        region, box, unit = dots.region, dots.bounds or Box(0.0, 0.0, 0.0, 0.0), line.clearance or 1.0
        steps = unit * numpy.unique(numpy.outer((1.0, 1.25, 1.5, 1.75), 2.0 ** numpy.arange(8)).round())
        left, right = (max(inside, 0.0) + box.width / 4 for inside in (box.xmin, line.glyphs[owner].advance - box.xmax))
        across = numpy.concatenate((numpy.zeros(1), -steps[steps <= left], steps[steps <= right]))
        up = numpy.unique((0.0, *steps[steps <= box.height * 1.01], unit * math.ceil(box.height / unit + 1)))
        moves = numpy.stack((numpy.repeat(across, len(up)), sign * numpy.tile(up, len(across))), axis=1)
        ordered = moves[numpy.abs(moves).sum(axis=1).argsort(kind="stable")]
        apart = min(gap, shapely.distance(still[owner], region)) - 1
        kept = numpy.concatenate((numpy.ones(1, dtype=numpy.bool), ~shapely.dwithin(still[owner], _moved(region, ordered[1:]), apart))) if len(ordered) > 1 else numpy.ones(1, dtype=numpy.bool)
        areas = {False: region, True: region}
        return _Seat(owner=owner, kind=("",), areas=areas, paired=areas, moves=ordered[kept], rest=(0.0,))

    seats = {owner: seated(owner, dots) for owner, (_, dots) in enumerate(parts) if dots}

    def beside(owner: int, /, *, after: bool) -> tuple[NDArray[numpy.intp], NDArray[numpy.float64]]:
        letters, places = line.beside(owner, after=after)
        form = line.glyphs[owner].name.form
        return (letters, places[True]) if (form.left if after else form.right) else (letters[:0], places[True][:0])

    def short(seat: _Seat, /) -> NDArray[numpy.bool]:
        """Whether each move goes up or down by no more than the height of the dots."""
        _, low, _, high = shapely.bounds(seat.areas[True])
        return numpy.abs(seat.moves[:, 1]) <= (high - low) * 1.01

    def kept_off(seat: _Seat, letters: NDArray[numpy.intp], places: NDArray[numpy.float64], /, *, after: bool) -> NDArray[numpy.bool]:
        """Whether each move keeps the gap off each neighbor, or off its outline alone where no short one does."""
        wide, touching = (_open(seat.areas[after], held[letters], places, seat.moves) for held in (near, bare))
        return numpy.where((wide & short(seat)).any(axis=1, keepdims=True), wide, touching)

    def unvoweled(seat: _Seat, letters: NDArray[numpy.intp], places: NDArray[numpy.float64], /, *, after: bool) -> NDArray[numpy.bool]:
        """Moves clear of the vowel on each letter of a side that the dots stand clear of."""
        apart = _open(seat.areas[after], voweled[letters], places, seat.moves[:1])[:, 0]
        return _open(seat.areas[after], voweled[letters[apart]], places[apart], seat.moves).all(axis=0)

    def faced(owner: int, seat: _Seat, /, *, after: bool) -> _Facing:
        letters, places = beside(owner, after=after)
        free = _open(seat.areas[after], near[letters], places, seat.moves[:1])[:, 0]
        rows = kept_off(seat, letters[~free], places[~free], after=after)
        return _Facing(
            letters=letters,
            places={False: places, True: places},
            safe=cache(lambda: _open(seat.areas[after], bare[letters[free]], places[free], seat.moves).all(axis=0)),
            free=cache(lambda: unvoweled(seat, letters, places, after=after)),
            lifts=numpy.zeros(len(seat.moves), dtype=numpy.intp),
            obstacles=tuple(_Obstacle(letter=letter, marks=None, clear=rows[place]) for place, letter in enumerate(letters[~free].tolist())),
        )

    seen = {after: {owner: faced(owner, seat, after=after) for owner, seat in seats.items()} for after in (False, True)}
    facing = {
        after: {owner: copy.replace(seen[after][owner], obstacles=_settled(seat, seen[after][owner], seen[not after][owner], seen[after][owner].obstacles)) for owner, seat in seats.items()}
        for after in (False, True)
    }

    def stands(owner: int, other: int, /, *, after: bool) -> NDArray[numpy.float64]:
        """Where the dots of a letter stand beside another, first, and beside any on its far side."""
        seat = seats[owner]
        own = next((obstacle.move for obstacle in facing[after][owner].obstacles if obstacle.letter == other), 0)
        far = dict.fromkeys((own, *(obstacle.move for obstacle in facing[not after][owner].obstacles)))
        return seat.moves[list(far)]

    def met(owner: int, seat: _Seat, /, *, after: bool) -> Iterator[tuple[int, _Obstacle]]:
        """Neighbors whose dots a letter's own come too near to where each stands beside the other, as obstacles for this letter."""
        letters, places = beside(owner, after=after)
        for letter, place in zip(map(int, letters), places, strict=True):
            if letter not in seats:
                continue
            mine, theirs = stands(owner, letter, after=after), stands(letter, owner, after=not after)
            held = [shapely.union_all(_moved(seats[letter].areas[after], theirs[:1])), shapely.union_all(_moved(seats[letter].areas[after], theirs))]
            if _open(seat.areas[after], _grown(held[:1], line.clearance), place[None], mine[:1]).all():
                continue
            wide, swept = _grown(held, line.clearance), _grown(held, 2.0)
            body, close = kept_off(seat, numpy.array([letter]), place[None], after=after)[0], short(seat)
            rows = [body & _open(seat.areas[after], grown[[index]], place[None], seat.moves)[0] for grown, index in ((wide, 1), (wide, 0), (swept, 1), (swept, 0))]
            yield letter, _Obstacle(letter=letter, marks=("",), clear=next((row for within in (close, ~close) for row in rows if (row & within).any()), rows[-1]))

    meetings = {
        (owner, after): dict(zip(found, _settled(seat, facing[after][owner], facing[not after][owner], tuple(found.values())), strict=True))
        for owner, seat in seats.items()
        for after in (False, True)
        for found in (dict(met(owner, seat, after=after)),)
        if found
    }

    def length(owner: int, obstacle: _Obstacle | None, /) -> tuple[bool, float]:
        return (True, 0.0) if obstacle is None or not obstacle.move else (False, float(numpy.abs(seats[owner].moves[obstacle.move]).sum()))

    def own(owner: int, /, *, after: bool) -> tuple[_Obstacle, ...]:
        """Obstacles on one side of a letter, a meeting in place of the bare letter where this one is the letter that moves."""
        meeting = {
            letter: obstacle
            for letter, obstacle in meetings.get((owner, after), {}).items()
            for theirs in (meetings.get((letter, not after), {}).get(owner),)
            if (length(owner, obstacle), not after) < (length(letter, theirs), after)
        }
        return tuple(({obstacle.letter: obstacle for obstacle in facing[after][owner].obstacles} | meeting).values())

    held = {(owner, after): own(owner, after=after) for owner in seats for after in (False, True)}
    dotted = [seats[index].areas[True] if index in seats else shapely.Point() for index in range(len(line.glyphs))]
    spaced, inked = (_grown(dotted, distance) for distance in (line.clearance, 2.0))

    def faces(owner: int, seat: _Seat, /, *, after: bool) -> Iterator[tuple[_Obstacle, tuple[NDArray[numpy.bool], ...]]]:
        """Obstacles on one side and the letters there that a move off the other side comes too near to, each with the moves that keep the gap off it and off its dots where they stand, and those that keep off both outlines."""
        moves = list(dict.fromkeys(obstacle.move for obstacle in held[owner, not after]))
        letters, places = beside(owner, after=after)
        if not len(letters):
            return
        obstacles = {obstacle.letter: obstacle for obstacle in held[owner, after]}
        stood = [next((seats[letter].moves[obstacle.move] for obstacle in held.get((letter, not after), ()) if obstacle.letter == owner), numpy.zeros(2)) for letter in letters.tolist()]
        spots = places + numpy.array(stood)
        met = ~(_open(seat.areas[after], near[letters], places, seat.moves[moves]) & _open(seat.areas[after], spaced[letters], spots, seat.moves[moves])).all(axis=1)
        chosen = met | numpy.isin(letters, list(obstacles))
        rows = tuple(
            _open(seat.areas[after], body[letters[chosen]], places[chosen], seat.moves) & _open(seat.areas[after], dots[letters[chosen]], spots[chosen], seat.moves)
            for body, dots in ((near, spaced), (bare, inked))
        )
        for place, letter in enumerate(letters[chosen].tolist()):
            wide, touching = (row[place] for row in rows)
            yield obstacles.get(letter, _Obstacle(letter=letter, marks=None, clear=touching)), (wide, touching)

    def ruled(owner: int, seat: _Seat, /) -> Iterator[tuple[tuple[int, tuple[bool, ...], tuple[int, int]], tuple[int, ...]]]:
        """Moves of a letter for each neighbor and for each pair of them one move does not serve, by their place in the order. A pair keeps the gap up to twice as far as the one move goes, and at any distance where that move touches."""
        sides, reach = {after: held[owner, after] for after in (False, True)}, numpy.abs(seat.moves).sum(axis=1)
        quiet = facing[False][owner].free() & facing[True][owner].free()

        def spelled(move: int, /) -> tuple[int, int]:
            across, up = seat.moves[move].tolist()
            return otRound(across), otRound(up)

        def height(obstacle: _Obstacle, /) -> tuple[int, bool]:
            return -otRound(float(numpy.abs(seat.moves[obstacle.move]).sum())), obstacle in sides[True]

        for after, obstacles in sides.items():
            for obstacle in obstacles:
                if obstacle.move:
                    yield (height(obstacle)[0], (after,), spelled(obstacle.move)), (owner, obstacle.letter)
        for (one, before), (two, behind) in product(*(tuple(faces(owner, seat, after=after)) for after in (False, True))):
            won, (wide, touching) = min(one, two, key=height).move, (first & second for first, second in zip(before, behind, strict=True))
            near = wide & (reach <= 2.0 * reach[won])
            joint = next((held for held in (near & quiet, near, *(() if touching[won] else (wide & quiet, wide, touching))) if held.any()), None)
            if joint is not None and not joint[won]:
                yield (-(1 << 20), (False, True), spelled(int(joint.argmax()))), (owner, one.letter, two.letter)

    shared = grouped(entry for owner, seat in seats.items() for entry in ruled(owner, seat))
    return tuple(
        (owners, (beside_letters.get(False, frozenset()), beside_letters.get(True, frozenset())), move)
        for (_, sides, move), rows in sorted(shared.items())
        for owners, *letters in _products(rows)
        for beside_letters in (dict(zip(sides, letters, strict=True)),)
    )


# --- [LINES]


def _line(source: Source, face: Face, level: float, /) -> _Line:
    """Letters, the ligatures a lookup forms from them, and the spaces a pause mark stands on, without the `calt` forms that take the moves of the letter they stand for."""
    letters = (glyph for glyph in source.by_role(Role.LETTER) if source.bounds(glyph.name.text))
    spaces = (source.named[name] for code in face.script.spaces if (name := source.key(code)) in source.named and source.named[name].anchors)
    glyphs = tuple(source.drawn(glyph.name.text) for glyph in (*letters, *_ligatures(source), *spaces) if not _alternate(glyph))
    names = frozenset(glyph.name.text for glyph in glyphs)
    return _Line(glyphs=glyphs, kerns={marked: _kerns(source, names, marked=marked) for marked in (False, True)}, upem=source.upem, clearance=face.proportions.clearance * source.upem, level=level)


def _kerns(source: Source, names: Container[str], /, *, marked: bool) -> dict[tuple[str, ...], int]:
    """Distance `kern` adds after the first of each pair of some letters, the lookups that see marks left out where one follows it."""
    held = (lookup.rules for lookup in source.lookups if isinstance(lookup, Adjustment) and "kern" in lookup.features and (not marked or lookup.flags & LOOKUP_FLAG_IGNORE_MARKS))
    rows = ((pair, value.x_advance) for rules in held for parts, value in rules.items() if len(parts) > 1 for pair in product(*(filter(names.__contains__, members(part)) for part in parts)))
    return {pair: sum(values) for pair, values in grouped(rows).items()}


def _alternate(glyph: Glyph, /) -> bool:
    return any(suffix.startswith("calt") for suffix in glyph.name.suffixes)


def _lifted(source: Source, face: Face, line: _Line, side: Side, /) -> tuple[ChainedAdjustment, ...]:
    """Returns the lookup that clears the marks of a side, none where every mark stands clear."""
    feet = {
        glyph.name.text: anchor.name.removeprefix(f"{MARK_PREFIX}{side}")
        for glyph in source.by_role(Role.MARK)
        if Side.of(glyph.name.codes[0]) is side
        for anchor in glyph.anchors[:1]
        if anchor.name.startswith(MARK_PREFIX)
    }
    seats = _seats(line, side, *_kinds(source, face, side, feet))
    seen = {after: _faced(face, line, seats, after=after) for after in (False, True)}
    tiers = grouped((tier, name) for name, tier in feet.items()) | {"any": tuple(feet)}
    settled = {
        after: tuple(copy.replace(near, obstacles=_settled(seat, near, far, near.obstacles)) for seat, near, far in zip(seats, seen[after], seen[not after], strict=True)) for after in (False, True)
    }
    led = _led(seats, settled, {}, {})
    facing = settled | {False: tuple(copy.replace(near, obstacles=tuple(held[obstacle.letter, None] for obstacle in near.obstacles)) for near, held in zip(settled[False], led, strict=True))}
    row = _Row(line=line, seats=seats, facing=facing)
    rules = tuple(_rules(source, row, _meetings(face, row), tiers, _threes(source, face, side, feet), face.proportions.mark_depth))
    return (ChainedAdjustment(features=frozendict(mark=frozendict()), mark_filtering=frozenset(feet), rules=rules),) if rules else ()


# --- [MARKS]


def _kinds(source: Source, face: Face, side: Side, feet: Mapping[str, str], /) -> tuple[dict[tuple[str, ...], shapely.Geometry], dict[bool, shapely.Geometry], tuple[shapely.Geometry, ...]]:
    """Area the marks of each kind cover about the foot of the first, for every reading mark of the script and every run of marks the face's texts hold.

    Returns:
        The area by kind, the one of a single vowel toward the marks on either side, where no shadda stands alone and no letter after a tanwin is marked, and that of vowels before other marks by how many stand on each other.
    """
    script, corpus, depth = face.script, face.coverage.corpus, face.proportions.mark_depth
    texts = (*corpus.vowels, *corpus.mark_stacks, *corpus.word_runs)
    held = {_marks(source, side, run)[:depth] for text in texts for marked, run in _runs(text) if marked}
    runs = sorted({(source.key(code),) for code in script.marks} | held)

    def drawn(run: tuple[str, ...], /) -> shapely.Geometry:
        parts = tuple(source.drawn(name) for name in run)
        heads = accumulate(parts, lambda at, glyph: (at[0] + glyph.anchors[-1].x - glyph.anchors[0].x, at[1] + glyph.anchors[-1].y - glyph.anchors[0].y), initial=(0.0, 0.0))
        return shapely.union_all([glyph.outline.shifted(x - glyph.anchors[0].x, y - glyph.anchors[0].y).region for glyph, (x, y) in zip(parts, heads, strict=False)])

    placed = tuple((run, tuple(feet[name] for name in run), drawn(run)) for run in runs if run and all(name in feet for name in run))
    shapes, tanwin = {source.key(code): shape for code, shape in script.marks.items()}, {Tashkil.FATHATAN, Tashkil.DAMMATAN}
    read = tuple((run, {shapes.get(name) for name in run}, area) for run, tiers, area in placed if not any(tiers) and [shapes.get(name) for name in run] != [Tashkil.SHADDA])
    paired: dict[bool, shapely.Geometry] = {
        after: shapely.simplify(shapely.union_all([area for run, held, area in read if len(run) == 1 and not (after and held & tanwin)]), 1.0) for after in (False, True)
    }
    vowels = grouped((len(run), area) for run, held, area in read if not held & tanwin)
    kinds = grouped((_kind(tiers), area) for _, tiers, area in placed)
    return {kind: shapely.simplify(shapely.union_all(areas), 1.0) for kind, areas in kinds.items()}, paired, tuple(shapely.union_all(areas) for _, areas in sorted(vowels.items()))


def _threes(source: Source, face: Face, side: Side, feet: Mapping[str, str], /) -> frozenset[tuple[tuple[str, ...], ...]]:
    """Kinds of marks on three letters in a row, as the words of the face's texts hold them."""
    runs = (tuple(_runs(text)) for text in face.coverage.corpus.word_runs)
    rows = (row for held in runs for row in zip(*(held[start:] for start in range(5)), strict=False) if row[0][0] and len(row[1][1]) == len(row[3][1]) == 1)
    threes = (tuple(_marks(source, side, run)[: face.proportions.mark_depth] for _, run in row[::2]) for row in rows)
    return frozenset(tuple(_kind(tuple(feet[name] for name in run)) for run in three) for three in threes if all(run and all(name in feet for name in run) for run in three))


def _runs(text: str, /) -> Iterator[tuple[bool, str]]:
    """Runs of letters and of marks a text alternates between, with whether each is of marks."""
    return ((marked, "".join(run)) for marked, run in groupby(text, lambda character: unicodedata.category(character) == "Mn"))


def _marks(source: Source, side: Side, run: str, /) -> tuple[str, ...]:
    """Names of the marks of a side in a run of marks, in the order HarfBuzz sets them."""
    return tuple(source.key(ord(character)) for character in _stacked(run) if Side.of(ord(character)) is side)


def _kind(tiers: tuple[str, ...], /) -> tuple[str, ...]:
    """Kind of a run by its tiers: one mark or two vowels as they are, any other run by its first mark and its length."""
    return tiers if len(tiers) == 1 or tiers == ("", "") else (tiers[0], *("any" for _ in tiers[1:]))


def _stacked(text: str, /) -> str:
    """Marks in the order HarfBuzz sets them, a shadda first and the others by combining class."""
    return "".join(sorted(text, key=lambda character: (character != "\N{ARABIC SHADDA}", unicodedata.combining(character))))


def _seats(line: _Line, side: Side, kinds: Mapping[tuple[str, ...], shapely.Geometry], paired: Mapping[bool, shapely.Geometry], vowels: tuple[shapely.Geometry, ...], /) -> tuple[_Seat, ...]:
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
        single, later = (_moved(area, feet) for area in (kinds.get(("",), kinds[kind]), paired[True]))
        splits = tuple(
            max((rise(over, shapely.buffer(under, line.clearance / 2)) for under, over in zip(_moved(stack, feet), later[1:], strict=False)), key=abs, default=0.0) for stack in vowels[: len(kind)]
        )
        areas = {
            False: shapely.union_all([placed[0], *(single[:1] if len(feet) > 1 and len(kind) > 1 else ())]),
            True: shapely.union_all([placed[-1], *(_moved(single[-1], numpy.array([(0.0, split)]))[0] for split in splits[: len(kind) - 1] if split)]),
        }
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
        beside = {after: _moved(area, feet)[-after] for after, area in paired.items()} if kind == ("",) else areas
        yield _Seat(
            owner=owner,
            kind=kind,
            areas=areas,
            paired=beside,
            rest=(lift, *(lift + split for split in (*splits, *(0.0,) * len(kind))[: len(kind)])),
            moves=numpy.concatenate((numpy.zeros((1, 2)), ordered)),
        )

    return tuple(seat for owner, kind in product(range(len(line.glyphs)), kinds) for seat in seated(owner, kind))


# --- [NEIGHBORS]


@dataclass(frozen=True, kw_only=True, eq=False)
class _Facing:
    """Letters on one side of a seat with their places: the moves clear of every one the seat stands clear of, the ones clear of every vowel on them it stands clear of, the tier of the face's lifts each move is within, and the ones it does not stand clear of."""

    letters: NDArray[numpy.intp]
    places: Mapping[bool, NDArray[numpy.float64]]
    safe: Callable[[], NDArray[numpy.bool]]
    free: Callable[[], NDArray[numpy.bool]]
    lifts: NDArray[numpy.intp]
    obstacles: tuple[_Obstacle, ...]

    def taken(self, clear: NDArray[numpy.bool], beyond: _Facing, /) -> int:
        """First move that clears a neighbor here and every letter beyond, with its vowel where one does, the lowest of the face's lifts first, zero where none clears the neighbor."""
        letters, (low, high) = clear & beyond.safe(), (self.lifts <= tier for tier in (0, 1))
        both = letters & beyond.free()
        return next((int(found.argmax()) for found in (both & low, both & high, letters & low, letters & high, letters, clear & low, clear & high, clear) if found.any()), 0)


def _faced(face: Face, line: _Line, seats: tuple[_Seat, ...], /, *, after: bool) -> tuple[_Facing, ...]:
    """Bare letters on one side of each seat, the silent ones and spaces alone after a tanwin or a pause, which end a word."""
    last = numpy.array([glyph.name.codes[0] in {*face.script.tanwin, *face.script.spaces} and len(glyph.name.codes) == 1 for glyph in line.glyphs], dtype=numpy.bool)
    lifts = face.proportions.mark_lifts
    besides = tuple(line.beside(owner, after=after) for owner in range(len(line.glyphs)))
    single = {seat.owner: seat.paired[not after] for seat in seats if seat.kind == ("",)}
    vowels = _grown([single.get(owner, shapely.Point()) for owner in range(len(line.glyphs))], line.clearance)

    def faced(seat: _Seat, /) -> _Facing:
        letters, places = besides[seat.owner]
        if after and seat.kind == ("wide",):
            letters, places = letters[last[letters]], {marked: held[last[letters]] for marked, held in places.items()}
        form = line.glyphs[seat.owner].name.form

        def clear(chosen: NDArray[numpy.bool], moves: NDArray[numpy.float64], /) -> NDArray[numpy.bool]:
            """Whether each move clears each chosen letter at both of its places, as a mark on its other side alone also sets it farther."""
            near = _open(seat.areas[after], line.grown[letters[chosen]], places[False][chosen], moves)
            both = (places[False][chosen] != places[True][chosen]).any(axis=1)
            near[both] &= _open(seat.areas[after], line.grown[letters[chosen][both]], places[True][chosen][both], moves)
            return near

        def unmet() -> NDArray[numpy.bool]:
            """Moves clear of the vowel on each letter that the seat stands clear of."""
            apart = _open(seat.paired[after], vowels[letters], places[True], seat.moves[:1])[:, 0]
            return _open(seat.paired[after], vowels[letters[apart]], places[True][apart], seat.moves).all(axis=0)

        still = clear(numpy.ones(len(letters), dtype=numpy.bool), seat.moves[:1])[:, 0]
        rows = clear(~still, seat.moves)
        return _Facing(
            letters=letters,
            places=places,
            safe=cache(lambda: clear(still, seat.moves).all(axis=0)),
            free=cache(unmet),
            lifts=(numpy.abs(seat.moves[:, 1])[:, None] > numpy.array((lifts[form.left if after else form.right], max(lifts))) * line.upem).sum(axis=1),
            obstacles=tuple(_Obstacle(letter=letter, marks=None, clear=rows[place]) for place, letter in enumerate(letters[~still].tolist())),
        )

    return tuple(map(faced, seats))


@dataclass(frozen=True, kw_only=True, eq=False)
class _Row:
    """Seats of the marks of a side on the letters of a line, with the letters each faces."""

    line: _Line
    seats: tuple[_Seat, ...]
    facing: Mapping[bool, tuple[_Facing, ...]]

    @cached_property
    def owners(self) -> NDArray[numpy.intp]:
        """Letter of each seat."""
        return numpy.array([seat.owner for seat in self.seats], dtype=numpy.intp)

    @cached_property
    def spaced(self) -> NDArray[numpy.bool]:
        """Seats on a space, which a word and its tanwin end before."""
        return numpy.array([self.line.glyphs[seat.owner].role is Role.SPACE for seat in self.seats], dtype=numpy.bool)

    @cached_property
    def grown(self) -> Mapping[tuple[bool, bool], NDArray[numpy.object_]]:
        """Area around the marks of each seat toward a side, beside a marked letter and beside a space, that other marks keep out of."""
        return {(after, spaced): _grown([(seat.areas if spaced else seat.paired)[after] for seat in self.seats], self.line.clearance) for after in (False, True) for spaced in (False, True)}

    @cached_property
    def stands(self) -> Mapping[bool, NDArray[numpy.float64]]:
        """Move of each seat beside each bare letter of a side."""

        def stood(near: tuple[_Facing, ...], /) -> NDArray[numpy.float64]:
            table = numpy.zeros((len(self.seats), len(self.line.glyphs), 2))
            for index, (seat, facing) in enumerate(zip(self.seats, near, strict=True)):
                table[index, [obstacle.letter for obstacle in facing.obstacles]] = seat.moves[[obstacle.move for obstacle in facing.obstacles]]
            return table

        return {after: stood(near) for after, near in self.facing.items()}

    def apart(self, me: int, partners: NDArray[numpy.intp], places: NDArray[numpy.float64], moves: NDArray[numpy.float64], /, *, after: bool) -> NDArray[numpy.bool]:
        """Whether the marks of a seat stand clear of those of partners on a side, each at a place, by partner and move."""
        seat, across = self.seats[me], self.spaced[partners] | self.spaced[me]
        clear = _open(seat.paired[after], self.grown[not after, False][partners], places, moves)
        clear[across] = _open(seat.areas[after], self.grown[not after, True][partners[across]], places[across], moves)
        return clear

    def past(self, me: int, partners: NDArray[numpy.intp], shifts: NDArray[numpy.float64], /, *, after: bool) -> NDArray[numpy.bool]:
        """Whether each move of a seat clears the marks of each partner on a side, moved by a shift, and its letter."""
        seat, near = self.seats[me], self.facing[after][me]
        letters, inverse = numpy.unique(self.owners[partners], return_inverse=True)
        places = near.places[True][numpy.array([{letter: place for place, letter in enumerate(near.letters.tolist())}[letter] for letter in letters.tolist()], dtype=numpy.intp)]
        return self.apart(me, partners, places[inverse] + shifts, seat.moves, after=after) & _open(seat.areas[after], self.line.grown[letters], places, seat.moves)[inverse]


def _settled(seat: _Seat, facing: _Facing, beyond: _Facing, obstacles: tuple[_Obstacle, ...], /) -> tuple[_Obstacle, ...]:
    """Gives each obstacle on one side its move, a letter keeping to as few as clear them all without going half as far again as one needs, or three times as far for a tanwin or a sign within the face's lifts."""
    if not obstacles:
        return ()
    length, farthest, safe = numpy.abs(seat.moves).sum(axis=1), 3.0 if any(seat.kind) else 1.5, beyond.safe()
    kept = safe & beyond.free()
    least = tuple((facing.taken(obstacle.clear, beyond), obstacle) for obstacle in obstacles)

    def shared(moves: tuple[int, ...], needed: tuple[int, _Obstacle], /) -> int:
        """Shortest of some moves that serves an obstacle in place of the least one, that one where none does."""
        move, obstacle = needed
        fits = (
            held
            for held in moves
            if obstacle.clear[held]
            and (safe[held] or not safe[move])
            and (kept[held] or not kept[move])
            and facing.lifts[held] <= facing.lifts[move]
            and length[move] <= length[held] <= (farthest if facing.lifts[held] < 2 else 1.5) * length[move]
        )
        return min(fits, default=move) if move else 0

    start: tuple[int, ...] = ()
    moves = reduce(lambda held, needed: tuple(dict.fromkeys((*held, shared(held, needed)))), sorted((needed for needed in least if needed[0]), key=lambda needed: -length[needed[0]]), start)
    return tuple(copy.replace(needed[1], move=shared(moves, needed)) for needed in least)


def _led(seats: tuple[_Seat, ...], facing: Mapping[bool, tuple[_Facing, ...]], meetings: Mapping[tuple[int, bool], tuple[_Obstacle, ...]], given: Mapping[int, _Beside], /) -> tuple[_Beside, ...]:
    """Obstacles before each seat with the move its marks make there. A run without a rule of its own is taken by the next one that fits it, of any marks as many or of fewer, so it keeps that move where it serves and has its own rule where it does not."""
    held_at = {(seat.owner, seat.kind): index for index, seat in enumerate(seats)}

    @cache
    def led(index: int, /) -> _Beside:
        seat, safe = seats[index], facing[True][index].safe
        own, met = {(obstacle.letter, obstacle.marks): obstacle for obstacle in (*meetings.get((index, False), ()), *facing[False][index].obstacles)}, given.get(index, {})
        head, count = seat.kind[0], len(seat.kind)
        looser = tuple((head, *("any",) * (size - 1)) for size in range(count - (seat.kind != ("", "")), 0, -1))
        orders = () if count == 1 or any(seat.rest[:count]) else (looser, *((("", ""), *looser) for _ in range(count > 2 and not head)))
        takers = tuple(tuple(held_at[seat.owner, kind] for kind in kinds if (seat.owner, kind) in held_at) for kinds in orders)
        still = _Obstacle(letter=seat.owner, marks=None, clear=numpy.ones(len(seat.moves), dtype=numpy.bool))
        places = {tuple(move): place for place, move in enumerate(seat.moves.tolist())}

        def stands(order: tuple[int, ...], key: _Neighbor, /) -> int | None:
            """Move the first rule of some seats of the letter makes beside a neighbor, `None` where this seat has no such move."""
            found = ((taker, held) for taker in order for held in (led(taker).get(key, led(taker).get((key[0], None))),) if held is not None and not held.led)
            return next((places.get(tuple(seats[taker].moves[held.move].tolist())) for taker, held in found), 0)

        def kept(key: _Neighbor, /) -> _Obstacle:
            """Obstacle with the move of the rule that takes the run where it serves, else with its own."""
            bare = own.get((key[0], None), still)
            asked = copy.replace(own.get(key, bare), letter=key[0], marks=key[1], led=False)
            asked = copy.replace(asked, clear=met[key].clear) if key in met and key not in own else asked
            move, *others = {stands(order, key) for order in takers}
            if move is None or others or not (move == asked.move or (key in own and asked.clear[move] and safe()[move])):
                return asked
            return copy.replace(asked, move=move, led=True)

        found = {key: kept(key) for key in dict.fromkeys((*own, *(key for order in takers for taker in order for key in led(taker))))} if takers else own
        ruled = {letter for (letter, marks), obstacle in found.items() if marks is None and not obstacle.led}
        return {key: obstacle for key, obstacle in found.items() if key in own or obstacle.led or key[0] not in ruled or key[1] is None or any(key[1])}

    return tuple(map(led, range(len(seats))))


def _given(row: _Row, moved: Iterable[tuple[int, int, int]], /, *, after: bool) -> dict[int, _Beside]:
    """Obstacles of seats beside marks that move where they meet, by the seat, its neighbor's and the neighbor's move: the moves that clear those marks there, and the one the seat makes beside the bare letter."""

    def beside(me: int, others: tuple[tuple[int, int], ...], /) -> _Beside:
        clear = row.past(me, numpy.array([other for other, _ in others], dtype=numpy.intp), numpy.array([row.seats[other].moves[move] for other, move in others]), after=after)
        bare = {obstacle.letter: obstacle.move for obstacle in row.facing[after][me].obstacles}
        return {
            (seat.owner, seat.kind): _Obstacle(letter=seat.owner, marks=seat.kind, clear=clear[place], move=bare.get(seat.owner, 0))
            for place, (other, _) in enumerate(others)
            for seat in (row.seats[other],)
        }

    return {me: beside(me, others) for me, others in grouped((me, (other, move)) for me, other, move in moved).items()}


def _meetings(face: Face, row: _Row, /) -> dict[tuple[int, bool], tuple[_Obstacle, ...]]:
    """Finds marks of two neighbors that meet where their letters leave them. A wide mark ends its word but for the silent letter a tanwin leans on, signs meet others on a space or a small letter alone, and a stack of three meets single vowels.

    Returns:
        The meetings as obstacles of the one that moves, by its seat and side: a wide mark before a vowel, else the one with the shorter way.
    """
    line, seats, facing, owners, stands = row.line, row.seats, row.facing, row.owners, row.stands
    script, count = face.script, len(line.glyphs)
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

    def sent(index: int, /, *, after: bool) -> shapely.Geometry:
        """Where the marks of a seat reach toward a side as letters on its other side move them, nowhere if none does."""
        moves = list(dict.fromkeys(obstacle.move for obstacle in facing[not after][index].obstacles if obstacle.move))
        return shapely.union_all(_moved(seats[index].paired[after], seats[index].moves[moves])) if moves else shapely.Point()

    spread = {after: _grown([sent(index, after=after) for index in range(len(seats))], line.clearance) for after in facing}

    def met(first: int, /) -> Iterator[tuple[int, int]]:
        """Seats on the letters after a seat's whose marks come too near to its own."""
        places = numpy.full((count, 2), numpy.nan)
        places[facing[True][first].letters] = facing[True][first].places[True]
        apart = short & short[first] & (loose | loose[first] | (plain & plain[first] & (silent | ~wide[first])))
        partners = numpy.flatnonzero(numpy.isfinite(places[owners, 0]) & (apart | (stack & vowel[first]) | (vowel & stack[first])))
        spots = places[owners[partners]] + stands[False][partners, owners[first]] - stands[True][first, owners[partners]]
        return ((first, other) for other in partners[~row.apart(first, partners, spots, seats[first].moves[:1], after=True)[:, 0]].tolist())

    pairs = tuple(*met(index) for index in range(len(seats)))

    def ways(me: int, others: tuple[int, ...], /, *, after: bool) -> dict[int, _Obstacle]:
        """Each meeting as an obstacle: moves clear of the other's marks where they stand and of its letter, no lower than the letter alone asks, and clear of where a third letter sends those marks if one lies half as far again at most."""
        seat, near, partners = seats[me], facing[after][me], numpy.array(others, dtype=numpy.intp)
        height, length, places = numpy.abs(seat.moves[:, 1]), numpy.abs(seat.moves).sum(axis=1), numpy.zeros((count, 2))
        places[near.letters] = near.places[True]
        clear = row.past(me, partners, stands[not after][partners, seat.owner], after=after) & (height >= numpy.abs(stands[after][me, owners[partners], 1])[:, None])
        sparing = clear & _open(seat.paired[after], spread[not after][partners], places[owners[partners]], seat.moves)

        def widest(whole: NDArray[numpy.bool], spared: NDArray[numpy.bool], /) -> NDArray[numpy.bool]:
            least, farther = (near.taken(held, facing[not after][me]) for held in (whole, spared))
            return spared if farther and near.lifts[farther] <= near.lifts[least] and length[farther] <= 1.5 * length[least] else whole

        obstacles = tuple(
            _Obstacle(letter=letter, marks=seats[other].kind, clear=widest(clear[place], sparing[place])) for place, (other, letter) in enumerate(zip(others, owners[partners].tolist(), strict=True))
        )
        return dict(zip(others, _settled(seat, near, facing[not after][me], obstacles), strict=True))

    sided = grouped(entry for first, second in pairs for entry in (((first, True), second), ((second, False), first)))
    found = {(me, after): ways(me, others, after=after) for (me, after), others in sided.items()}

    def order(me: int, obstacle: _Obstacle, /) -> tuple[bool, bool, float]:
        return not obstacle.move, not (wide[me] and short[me]), float(numpy.abs(seats[me].moves[obstacle.move]).sum())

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
    def rank(self) -> tuple[int, bool, int, tuple[int, int], int, int, bool, tuple[bool, ...]]:
        """Place among the rules, of which the first that fits applies: more marks before fewer, both neighbors before one and of those the ones that name more marks, then the highest move, which clears either side, a marked neighbor before a bare one, and the letter before."""
        marks = tuple(tier for _, held in self.beside for tier in held or ())
        named = (-sum(held is not None for _, held in self.beside), -len(marks)) if len(self.beside) > 1 else (0, 0)
        return -len(self.kind), "any" in self.kind, -len(self.beside), named, -self.height, -len(marks), "any" in marks, tuple(after for after, _ in self.beside)


def _rules(
    source: Source, row: _Row, meetings: Mapping[tuple[int, bool], tuple[_Obstacle, ...]], tiers: Mapping[str, tuple[str, ...]], threes: Collection[tuple[tuple[str, ...], ...]], depth: int, /
) -> Iterator[Context[ValueRecord | None]]:
    """Writes the moves of every seat, letters and neighbors of one move together, and those between two marked neighbors for the kinds the face's texts set in a row."""
    line, seats, facing = row.line, row.seats, row.facing
    variants = grouped((_base(glyph), glyph.name.text) for glyph in source.glyphs if _alternate(glyph))
    places = {(seat.owner, seat.kind): index for index, seat in enumerate(seats)}
    ahead = ((places[obstacle.letter, obstacle.marks], index, obstacle.move) for (index, after), held in meetings.items() if after for obstacle in held if obstacle.marks is not None)
    yielding = _given(row, ahead, after=False)
    before = _led(seats, facing, meetings, yielding)
    behind_them = (
        (places[letter, marks], index, obstacle.move)
        for index, held in enumerate(before)
        for (letter, marks), obstacle in held.items()
        if marks is not None and (letter, marks) in places and obstacle.move != (held[letter, None].move if (letter, None) in held else 0)
    )
    given = {False: yielding, True: _given(row, behind_them, after=True)}
    stacks = sorted({seat.kind for seat in seats if len(seat.kind) == 2 and not seat.kind[0]})

    def named(letters: Iterable[int], /) -> tuple[str, ...]:
        return tuple(name for letter in sorted(letters) for held in (line.names[letter],) for name in (held, *variants.get(held, ())))

    def moved(index: int, seat: _Seat, /) -> Iterator[tuple[_Rule, tuple[int, ...]]]:
        """Rules of a seat with its letter and the neighbors of each. A rule for one mark also takes the first of a stack, so a longer run has one of its own only where that move does not serve it."""

        def rule(move: int, /, *sides: tuple[bool, _Obstacle]) -> tuple[_Rule, tuple[int, ...]]:
            across, up = (otRound(value) for value in seat.moves[move].tolist())
            height = max(abs(up), *(otRound(obstacle.over) for _, obstacle in sides), 0)
            marks = tuple((after, obstacle.marks) for after, obstacle in sides)
            return _Rule(kind=seat.kind, rest=seat.rest[: len(seat.kind)], beside=marks, move=(across, up), height=height), (seat.owner, *(obstacle.letter for _, obstacle in sides))

        if any(seat.rest[: len(seat.kind)]):
            yield rule(0)
        if len(seat.kind) == depth and seat.rest[-1] != seat.rest[0]:
            yield _Rule(kind=(*seat.kind, "any"), rest=seat.rest, beside=(), move=(0, 0), height=0), (seat.owner,)

        met = {after: held.get(index, {}) for after, held in given.items()}
        behind = {(obstacle.letter, obstacle.marks): obstacle for obstacle in (*meetings.get((index, True), ()), *facing[True][index].obstacles)}
        still = _Obstacle(letter=seat.owner, marks=None, clear=numpy.ones(len(seat.moves), dtype=numpy.bool))
        lifts = {letter: abs(float(seat.moves[obstacle.move][1])) for (letter, marks), obstacle in behind.items() if marks == ("",)}
        stacked = (
            *(copy.replace(obstacle, over=lifts.get(letter, 0.0)) if marks is not None and len(marks) > 1 and not marks[0] else obstacle for (letter, marks), obstacle in behind.items()),
            *(
                copy.replace(bare, letter=letter, marks=stack, over=lift, clear=met[True].get((letter, stack), bare).clear)
                for letter, lift in lifts.items()
                for bare in (behind.get((letter, None), still),)
                for stack in stacks
                if (letter, stack) not in behind
            ),
        )
        held = {False: tuple(before[index].values()), True: stacked}
        yield from (rule(obstacle.move, (after, obstacle)) for after, obstacles in held.items() for obstacle in obstacles if not obstacle.led)

        ruled = {after: {(obstacle.letter, obstacle.marks) for obstacle in obstacles} for after, obstacles in held.items()}
        beside = {after: {three[2 if after else 0] for three in threes if three[1] == seat.kind and len(three[2 if after else 0]) > 1} for after in held}
        sides = {
            after: (
                *held[after],
                *(obstacle for key, obstacle in met[after].items() if key not in ruled[after]),
                *_reached(line, seat, facing[after][index], tuple(obstacle.move for obstacle in held[not after]), after=after),
                *(
                    obstacle
                    for obstacle in _struck(row, index, tuple(obstacle.move for obstacle in held[not after] if obstacle.marks is not None), beside[after], after=after)
                    if (obstacle.letter, obstacle.marks) not in ruled[after] and (obstacle.letter, obstacle.marks) not in met[after]
                ),
            )
            for after in held
        }
        ranks = {
            after: [
                (int(obstacle.led), rule(obstacle.move, (after, obstacle))[0].rank)
                if place < len(held[after])
                else (0 if obstacle.move else 2, rule(obstacle.move, (after, copy.replace(obstacle, marks=None)))[0].rank)
                for place, obstacle in enumerate(side)
            ]
            for after, side in sides.items()
        }
        order = {rank: place for place, rank in enumerate(sorted({*ranks[False], *ranks[True]}))}
        first, second = ([order[rank] for rank in ranks[after]] for after in (False, True))
        yield from (rule(move, (False, one), (True, two)) for one, two, move in _between(seat.kind, (sides[False], sides[True]), (first, second), threes))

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


def _between(
    kind: tuple[str, ...], sides: tuple[tuple[_Obstacle, ...], tuple[_Obstacle, ...]], order: tuple[list[int], list[int]], threes: Collection[tuple[tuple[str, ...], ...]], /
) -> Iterator[tuple[_Obstacle, _Obstacle, int]]:
    """Pairs of a neighbor before and one after that the first rule to apply does not clear both of, with the move for them: one clear of both, else the one that applies. A stack after a letter opens like a single mark, so it takes a pair of its own wherever the single one does."""
    if not all(sides):
        return
    before, after = sides
    clear = tuple(numpy.array([obstacle.clear for obstacle in side]) for side in sides)
    won = numpy.array(order[0])[:, None] < numpy.array(order[1])
    crossed = ~numpy.where(won, clear[1][:, [obstacle.move for obstacle in before]].T, clear[0][:, [obstacle.move for obstacle in after]])
    marks = tuple(list(dict.fromkeys(obstacle.marks for obstacle in side)) for side in sides)
    cells = numpy.ix_(*([held.index(obstacle.marks) for obstacle in side] for held, side in zip(marks, sides, strict=True)))
    set_in_a_row = numpy.array([[one is None or two is None or (one, kind, two) in threes for two in marks[1]] for one in marks[0]])[cells]
    single = numpy.array([[(one is None) == (two is None) or len(one or two or ()) < 2 for two in marks[1]] for one in marks[0]])[cells]
    apart = crossed & set_in_a_row & single
    heads = {obstacle.letter: place for place, obstacle in enumerate(after) if obstacle.marks == ("",)}
    opened = apart[:, [heads.get(obstacle.letter, place) if obstacle.marks is not None and not obstacle.marks[0] else place for place, obstacle in enumerate(after)]]
    for at, to in numpy.argwhere(apart | (opened & set_in_a_row)).tolist():
        joint = before[at].clear & after[to].clear
        yield before[at], after[to], int(joint.argmax()) if crossed[at, to] and joint.any() else (before[at] if won[at, to] else after[to]).move


def _reached(line: _Line, seat: _Seat, facing: _Facing, moves: tuple[int, ...], /, *, after: bool) -> tuple[_Obstacle, ...]:
    """Letters on one side that a seat stands clear of and a move off the other side runs into."""
    used = [move for move in dict.fromkeys(moves) if move and not facing.safe()[move]]
    if not used:
        return ()
    still = ~numpy.isin(facing.letters, [obstacle.letter for obstacle in facing.obstacles])
    rows = _open(seat.areas[after], line.grown[facing.letters[still]], facing.places[False][still], seat.moves)
    return tuple(_Obstacle(letter=letter, marks=None, clear=rows[place]) for place, letter in enumerate(facing.letters[still].tolist()) if not rows[place, used].all())


def _struck(row: _Row, me: int, moves: tuple[int, ...], stacks: Collection[tuple[str, ...]], /, *, after: bool) -> tuple[_Obstacle, ...]:
    """Stacks of some kinds on the letters of one side, where those letters leave them, that a seat stands clear of and a move off the marks on its other side runs into."""
    used = [move for move in dict.fromkeys(moves) if move]
    beside = numpy.flatnonzero(numpy.isin(row.owners, row.facing[after][me].letters)).tolist() if used and stacks else ()
    partners = numpy.array([place for place in beside if row.seats[place].kind in stacks], dtype=numpy.intp)
    if not len(partners):
        return ()
    clear = row.past(me, partners, row.stands[not after][partners, row.seats[me].owner], after=after)
    return tuple(
        _Obstacle(letter=row.seats[partner].owner, marks=row.seats[partner].kind, clear=clear[place])
        for place, partner in enumerate(partners.tolist())
        if clear[place, 0] and not clear[place, used].all()
    )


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
    return list(shapely.transform(numpy.full(len(shifts), area, dtype=numpy.object_), lambda points: points + numpy.repeat(shifts, size, axis=0)))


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
