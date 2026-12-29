"""Dots moved off the letters joined to theirs and off the dots of those, each by its shortest way that stays clear on both sides."""

from functools import cache, reduce
lazy from collections.abc import Callable, Iterator
lazy import copy
lazy from itertools import product
lazy import math

import msgspec
lazy from expression.collections import Block
lazy from fontTools.misc.roundTools import otRound
lazy from fontTools.otlLib.builder import LOOKUP_FLAG_IGNORE_MARKS
lazy import numpy
lazy from numpy.typing import NDArray
lazy import shapely

lazy from rasm.fonts.drawing import measures
lazy from rasm.fonts.drawing.lines import grown, ligatures, Line, moved, products, stands_clear
lazy from rasm.fonts.faces import Face
lazy from rasm.fonts.sources.glyphs import Anchor, Glyph, Role, Side, Source
lazy from rasm.fonts.sources.lookups import Applied, ChainedSubstitution, Context, Substitution
lazy from rasm.fonts.sources.outlines import Box, Outline
lazy from rasm.records.iterables import grouped

# --- [TYPES] ----------------------------------------------------------------------------

type _Move = tuple[tuple[frozenset[str], ...], tuple[frozenset[str], ...], str]
"""Rule that moves the dots of a letter: the letters before it, the ones after it, and the form it takes between them."""


class _Seat(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Dots of a letter where they rest, and the moves open to them from none to the farthest."""

    region: shapely.Geometry
    moves: NDArray[numpy.float64]


class _Obstacle(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Neighbor the dots of a letter would come too near to, with the moves that clear it and the one taken."""

    letter: int
    clear: NDArray[numpy.bool]
    move: int = 0


class _Facing(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Letters on one side of a letter: the moves clear of every one its dots stand clear of, the ones clear of every vowel on them they stand clear of, and the letters they do not stand clear of."""

    safe: Callable[[], NDArray[numpy.bool]]
    free: Callable[[], NDArray[numpy.bool]]
    obstacles: tuple[_Obstacle, ...]

    def taken(self, clear: NDArray[numpy.bool], /) -> int:
        """First move that clears a neighbor on the other side and every letter on this one, with its vowel where one does, zero where none clears the neighbor."""
        letters = clear & self.safe()
        return next((int(found.argmax()) for found in (letters & self.free(), letters, clear) if found.any()), 0)


# --- [OPERATIONS] -----------------------------------------------------------------------


def parted(source: Source, face: Face, level: float, /) -> Source:
    """Moves dots off the letters joined to theirs at a height and off the dots of those, in `calt` forms of the letters, a letter between two others clear of both.

    Dots slide inside their letter or a quarter of their width past it, and go up or down by as much as takes them past another row of their height. Marks on that side of the letter stay off them.

    Returns:
        The source with the forms, each after the letter it is of, so that a class holding both is one range of glyphs, and the lookups that set them, dots over the letters before dots under them.
    """
    drawn = tuple(source.drawn(glyph.name.text) for glyph in (*source.by_role(Role.LETTER), *ligatures(source)) if source.bounds(glyph.name.text))
    line = Line(glyphs=drawn, kerns={False: {}, True: {}}, clearance=face.proportions.joined_dot_gap * source.upem, level=level)
    vowels = {side: tuple(row for row in measures.vowels(source, face.script, side) if row[0] == side) for side in Side}
    piece = measures.middle(tuple(held.area for code, name in source.encoded.items() if chr(code).isalpha() for held in source.drawn(name).outline.groups[1:]))
    nuqta, clearance = measures.nuqta(source, face.dotted).area, face.proportions.clearance * source.upem
    order = max((lookup.order for lookup in source.lookups), default=0) + 1

    def moved(held: Source, side: Side, /) -> Source:
        sizes = _sizes(line, side, nuqta, face.proportions.dot_limits[1] * piece / (nuqta or 1.0))
        rules = _dotted(line, side, tuple(_dots(glyph, side, nuqta, size) for glyph, size in zip(line.glyphs, sizes, strict=True)), vowels[side], face.proportions.dot_gap * source.upem, clearance)
        forms = grouped((glyph.name.base, glyph.name.text) for glyph in held.glyphs)
        named = {(owner, move): None for rule in rules for owner in rule[0] for move in (rule[2],)}
        count = sum(glyph.name.base != glyph.name.text for glyph in held.glyphs)
        alternates = {
            (form, move): copy.replace(
                held.named[form],
                name=held.named[form].name.contextual(index),
                codes=frozenset(),
                components=(),
                outline=kept + dots,
                anchors=tuple(_followed_by(anchor, side, dots, clearance) if move[1] else anchor for anchor in held.named[form].anchors),
            )
            for index, (form, owner, move) in enumerate(((form, owner, move) for owner, move in named for form in forms[line.names[owner]]), count + 1)
            for kept, dots in (_shifted(held.drawn(form).outline, line.glyphs[owner], side, nuqta, sizes[owner], move),)
        }
        done = held.replaced(*alternates.values())
        variants = grouped((glyph.name.base, glyph.name.text) for glyph in done.glyphs)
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
    return copy.replace(done, glyphs=tuple(*held for held in grouped((glyph.name.base, glyph) for glyph in done.glyphs).values()))


def shown(source: Source, line: Line, /) -> Callable[[tuple[int, int, bool]], tuple[str, ...]]:
    """Returns the forms a letter of a line can take beside another, whether it stands after that one or before it: the one the rules that move its dots give it there, or each they can give it for the letter on its far side."""
    letters = {glyph.name.text: glyph.name.base for glyph in source.glyphs if glyph.name.base in line.names}
    steps: tuple[dict[str, tuple[_Move, ...]], ...] = tuple(
        grouped(
            (name, (tuple(map(frozenset, rule.backtrack)), tuple(map(frozenset, rule.lookahead)), target))
            for rule in lookup.rules
            for _, applied in rule.input[:1]
            for change in applied
            if isinstance(change, Substitution)
            for (name, *_), (target, *_) in change.rules.items()
            if name in letters and letters[name] == letters.get(target)
        )
        for lookup in sorted(source.lookups, key=lambda lookup: lookup.order)
        if isinstance(lookup, ChainedSubstitution)
    )

    @cache
    def forms_beside(pair: tuple[int, int, bool], /) -> tuple[str, ...]:
        letter, beside, after = pair

        def taken(name: str, step: dict[str, tuple[_Move, ...]], /) -> Iterator[str]:
            for backtrack, lookahead, target in step.get(name, ()):
                near, far = (backtrack[-1:], lookahead) if after else (lookahead[:1], backtrack)
                if all(line.names[beside] in held for held in near):
                    yield target
                    if not far:
                        return
            yield name

        start = (line.names[letter],)
        return reduce(lambda held, step: tuple(dict.fromkeys(target for name in held for target in taken(name, step))), steps, start)

    return forms_beside


# --- [DOTS]


def _sizes(line: Line, side: Side, nuqta: float, most: float, /) -> tuple[float, ...]:
    """Area in nuqtas up to which a piece of each letter is a dot, a larger hamza or stroke up to the greatest one of them only where it touches a joined neighbor."""
    outlines = grown([glyph.outline.region for glyph in line.glyphs], 1.0)

    def touches(owner: int, piece: Outline, /) -> bool:
        form = line.glyphs[owner].name.form
        beside = (line.beside(owner, after=after) for after, joins in ((False, form.right), (True, form.left)) if joins)
        return any(not stands_clear(piece.region, outlines[letters], places[True], numpy.zeros((1, 2))).all() for letters, places in beside)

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
    line: Line, side: Side, parts: tuple[tuple[Outline, Outline], ...], vowels: tuple[tuple[str, Outline], ...], gap: float, clearance: float, /
) -> tuple[tuple[frozenset[int], tuple[frozenset[int], frozenset[int]], tuple[int, int]], ...]:
    """Moves of the dots of a side, each letter given by its drawing without them and by them: letters, the ones before and after them each holds for, and the move, in the order they apply. Dots stay a clearance off the vowels of both neighbors where a move does."""
    still = [rest.region for rest, _ in parts]
    voweled = grown([measures.seated(glyph, vowels).region for glyph in line.glyphs], clearance)
    near, bare = grown(still, line.clearance), grown(still, 2.0)
    sign = 1.0 if side is Side.ABOVE else -1.0

    def seated(owner: int, dots: Outline, /) -> _Seat:
        region, box, unit = dots.region, dots.bounds or Box(0.0, 0.0, 0.0, 0.0), line.clearance or 1.0
        left, right = (max(inside, 0.0) + box.width / 4 for inside in (box.xmin, line.glyphs[owner].advance - box.xmax))
        steps = unit * numpy.asarray(Line.steps(max(left, right, box.height * 1.01) / unit), dtype=numpy.float64)
        across = numpy.concatenate((numpy.zeros(1), -steps[steps <= left], steps[steps <= right]))
        up = numpy.unique((0.0, *steps[steps <= box.height * 1.01], unit * math.ceil(box.height / unit + 1)))
        moves = numpy.stack((numpy.repeat(across, len(up)), sign * numpy.tile(up, len(across))), axis=1)
        ordered = moves[numpy.abs(moves).sum(axis=1).argsort(kind="stable")]
        apart = min(gap, shapely.distance(still[owner], region)) - 1
        kept = numpy.concatenate((numpy.ones(1, dtype=numpy.bool), ~shapely.dwithin(still[owner], moved(region, ordered[1:]), apart))) if len(ordered) > 1 else numpy.ones(1, dtype=numpy.bool)
        return _Seat(region=region, moves=ordered[kept])

    seats = {owner: seated(owner, dots) for owner, (_, dots) in enumerate(parts) if dots}

    def beside(owner: int, /, *, after: bool) -> tuple[NDArray[numpy.intp], NDArray[numpy.float64]]:
        letters, places = line.beside(owner, after=after)
        form = line.glyphs[owner].name.form
        return (letters, places[True]) if (form.left if after else form.right) else (letters[:0], places[True][:0])

    def short(seat: _Seat, /) -> NDArray[numpy.bool]:
        """Whether each move goes up or down by no more than the height of the dots."""
        _, low, _, high = shapely.bounds(seat.region).tolist()
        within: NDArray[numpy.bool] = numpy.less_equal(numpy.abs(seat.moves[:, 1]), (high - low) * 1.01)
        return within

    def kept_off(seat: _Seat, letters: NDArray[numpy.intp], places: NDArray[numpy.float64], /) -> NDArray[numpy.bool]:
        """Whether each move keeps the gap off each neighbor, or off its outline alone where no short one does."""
        wide, touching = (stands_clear(seat.region, held[letters], places, seat.moves) for held in (near, bare))
        return numpy.where((wide & short(seat)).any(axis=1, keepdims=True), wide, touching)

    def unvoweled(seat: _Seat, letters: NDArray[numpy.intp], places: NDArray[numpy.float64], /) -> NDArray[numpy.bool]:
        """Moves clear of the vowel on each letter of a side that the dots stand clear of."""
        apart = stands_clear(seat.region, voweled[letters], places, seat.moves[:1])[:, 0]
        return stands_clear(seat.region, voweled[letters[apart]], places[apart], seat.moves).all(axis=0)

    def faced(owner: int, seat: _Seat, /, *, after: bool) -> _Facing:
        letters, places = beside(owner, after=after)
        free = stands_clear(seat.region, near[letters], places, seat.moves[:1])[:, 0]
        rows = kept_off(seat, letters[~free], places[~free])
        return _Facing(
            safe=cache(lambda: stands_clear(seat.region, bare[letters[free]], places[free], seat.moves).all(axis=0)),
            free=cache(lambda: unvoweled(seat, letters, places)),
            obstacles=tuple(_Obstacle(letter=letter, clear=rows[place]) for place, letter in enumerate(letters[~free].tolist())),
        )

    seen = {after: {owner: faced(owner, seat, after=after) for owner, seat in seats.items()} for after in (False, True)}
    facing = {
        after: {owner: copy.replace(seen[after][owner], obstacles=_settled(seat, seen[not after][owner], seen[after][owner].obstacles)) for owner, seat in seats.items()} for after in (False, True)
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
            held = [shapely.union_all(moved(seats[letter].region, theirs[:1])), shapely.union_all(moved(seats[letter].region, theirs))]
            if stands_clear(seat.region, grown(held[:1], line.clearance), place[None], mine[:1]).all():
                continue
            wide, swept = grown(held, line.clearance), grown(held, 2.0)
            body, close = kept_off(seat, numpy.array([letter]), place[None])[0], short(seat)
            rows = [body & stands_clear(seat.region, grown[[index]], place[None], seat.moves)[0] for grown, index in ((wide, 1), (wide, 0), (swept, 1), (swept, 0))]
            yield letter, _Obstacle(letter=letter, clear=next((row for within in (close, ~close) for row in rows if (row & within).any()), rows[-1]))

    meetings = {
        (owner, after): dict(zip(found, _settled(seat, facing[not after][owner], tuple(found.values())), strict=True))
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
    dotted = [seats[index].region if index in seats else shapely.Point() for index in range(len(line.glyphs))]
    spaced, inked = (grown(dotted, distance) for distance in (line.clearance, 2.0))

    def faces(owner: int, seat: _Seat, /, *, after: bool) -> Iterator[tuple[_Obstacle, tuple[NDArray[numpy.bool], ...]]]:
        """Obstacles on one side and the letters there that a move off the other side comes too near to, each with the moves that keep the gap off it and off its dots where they stand, and those that keep off both outlines."""
        moves = list(dict.fromkeys(obstacle.move for obstacle in held[owner, not after]))
        letters, places = beside(owner, after=after)
        if not len(letters):
            return
        obstacles = {obstacle.letter: obstacle for obstacle in held[owner, after]}
        stood = [next((seats[letter].moves[obstacle.move] for obstacle in held.get((letter, not after), ()) if obstacle.letter == owner), numpy.zeros(2)) for letter in letters.tolist()]
        spots = places + numpy.array(stood)
        met = ~(stands_clear(seat.region, near[letters], places, seat.moves[moves]) & stands_clear(seat.region, spaced[letters], spots, seat.moves[moves])).all(axis=1)
        chosen = met | numpy.isin(letters, list(obstacles))
        rows = tuple(
            stands_clear(seat.region, body[letters[chosen]], places[chosen], seat.moves) & stands_clear(seat.region, dots[letters[chosen]], spots[chosen], seat.moves)
            for body, dots in ((near, spaced), (bare, inked))
        )
        for place, letter in enumerate(letters[chosen].tolist()):
            wide, touching = (row[place] for row in rows)
            yield obstacles.get(letter, _Obstacle(letter=letter, clear=touching)), (wide, touching)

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
                yield (0, (False, True), spelled(int(joint.argmax()))), (owner, one.letter, two.letter)

    shared = grouped(entry for owner, seat in seats.items() for entry in ruled(owner, seat))
    return tuple(
        (owners, (beside_letters.get(False, frozenset()), beside_letters.get(True, frozenset())), move)
        for (_, sides, move), rows in sorted(shared.items(), key=lambda row: (-len(row[0][1]), row[0]))
        for owners, *letters in products(rows)
        for beside_letters in (dict(zip(sides, letters, strict=True)),)
    )


def _settled(seat: _Seat, beyond: _Facing, obstacles: tuple[_Obstacle, ...], /) -> tuple[_Obstacle, ...]:
    """Gives each obstacle on one side its move, a letter keeping to as few as clear them all without going half as far again as one needs."""
    if not obstacles:
        return ()
    length, safe = numpy.abs(seat.moves).sum(axis=1), beyond.safe()
    kept = safe & beyond.free()
    least = tuple((beyond.taken(obstacle.clear), obstacle) for obstacle in obstacles)

    def shared(moves: tuple[int, ...], needed: tuple[int, _Obstacle], /) -> int:
        """Shortest of some moves that serves an obstacle in place of the least one, that one where none does."""
        move, obstacle = needed
        fits = (held for held in moves if obstacle.clear[held] and (safe[held] or not safe[move]) and (kept[held] or not kept[move]) and length[move] <= length[held] <= 1.5 * length[move])
        return min(fits, default=move) if move else 0

    start: tuple[int, ...] = ()
    moves = reduce(lambda held, needed: tuple(dict.fromkeys((*held, shared(held, needed)))), sorted((needed for needed in least if needed[0]), key=lambda needed: -length[needed[0]]), start)
    return tuple(copy.replace(needed[1], move=shared(moves, needed)) for needed in least)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
