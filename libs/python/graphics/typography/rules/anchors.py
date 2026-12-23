"""Anchors from outlines: mark anchors at the original's clearance in a vowel and a wide class, ligature component anchors and carets, composite marks attached, `calt` dot and hamza groups moved clear of a joined neighbor, and `mark` lifts and drops of marks clear of neighbors."""

from typing import Annotated
lazy from bisect import bisect_left
lazy from collections.abc import Callable, Collection, Hashable, Iterable, Mapping
lazy import copy
lazy from functools import partial, reduce
lazy from graphlib import TopologicalSorter
lazy from itertools import accumulate, compress, groupby, islice, pairwise
lazy import math
lazy from operator import not_

import msgspec
lazy from expression import Error, Ok
lazy from expression.collections import Block, Map
lazy from fontTools.misc.roundTools import otRound
lazy from fontTools.misc.transform import Offset, Transform
lazy from fontTools.otlLib.builder import LOOKUP_FLAG_IGNORE_MARKS
lazy from scipy.optimize import root_scalar
lazy from ufo2ft.featureWriters.markFeatureWriter import LIGA_SEPARATOR, MARK_PREFIX
lazy from ufo2ft.filters.propagateAnchors import anchors_traversing_components, get_xy_rotation, rename_anchor_for_scale
lazy from ufoLib2.objects import Component

from rasm.typography.faces.declaration import Band, Code, Em, Ratio, Script
from rasm.typography.rules import measures
lazy from rasm.records.faults import Outcome
lazy from rasm.typography.faces.glyphs import Anchor, Glyph, Letter, Ligature, Mark, Point, Side, Source
lazy from rasm.typography.faces.layout import Adjustment, Chain, Contextual, Lifts, Ligatures, Single
lazy from rasm.typography.outlines import measure, paths
lazy from rasm.typography.shaping.corpus import Corpus
lazy from rasm.typography.shaping.runs import Binary

# --- [TYPES] ----------------------------------------------------------------------------


class Anchors(measures.Rule, frozen=True, kw_only=True):
    """Anchors at the original's vowel clearance over a column `wide` vowels across, wider marks over the widest, spaces as the stem, the `dot` letter's dots `dots` off a joined neighbor, stacks of up to `depth` marks moved by their first mark up to `lifts` (unjoined, joined) or slid clear."""

    script: Script
    stack: Em
    clearance: Em
    lifts: Band = (0.1, 0.46)
    dots: Em = 0.015
    wide: Ratio = 1.15
    depth: Annotated[int, msgspec.Meta(gt=0)] = 2
    dot: Code | None = None

    def applied(self, source: Source, /, *, original: Binary, corpus: Corpus, **_: object) -> Outcome[Source]:
        """Sets every base, ligature, and mark anchor from outlines at the original's median mark clearance in each corpus letter form, attaches composite marks, and adds the `calt` dot alternates and the lifts and drops off a neighbor, apart for a neighbor carrying marks of the side.

        Returns:
            Ok(anchored source with its alternates and lifts), `ABSENT` for a face without a drawn stem.
        """

        def anchored_source(stem: paths.Box, scale: float, /) -> Source:
            """Returns the function anchoring a glyph at the original's median mark clearance, the keys it covers, and the source with each covered glyph of its own contours anchored and spaces anchored as the stem and kashida."""
            script, marked = self.script, original.marks
            above, below = (
                scale
                * measures.middle(
                    tuple(
                        distance
                        for letter in corpus.letters
                        for form in corpus.forms(letter, chr(vowel))
                        for language in corpus.languages
                        for run in (original.shaped(form, language=language),)
                        for outlines, carried in ((original.drawn(run), tuple(map(marked.__contains__, run.names))),)
                        if (base := paths.union(*compress(outlines, map(not_, carried)))) and (mark := paths.union(*compress(outlines, carried))) and (distance := measure.gap(base, mark)) > 0
                    )
                )
                for vowel in script.vowels
            )
            marks = tuple((glyph.name.codes[:1], paths.Box(*rect).width) for glyph in source.by_role(Mark) if (rect := source.bounds(glyph.name.text)) is not None)
            widths = {
                "": self.wide * max((width for codes, width in marks for code in codes if code in script.recipes), default=stem.width),
                "wide": max((width for _, width in marks), default=stem.width),
            }
            anchorable = {*(glyph.name.text for glyph in source.glyphs if isinstance(glyph.role, Letter | Ligature | Mark)), *(source.key(code) for code in (script.carrier,) if code is not None)}
            anchored = partial(_anchored, above, below, self.stack * source.upm, widths, stem)
            placed = source.replaced(*(anchored(glyph) for glyph in source.glyphs if glyph.name.text in anchorable and not glyph.components))
            seats = tuple(
                anchor
                for side, code in ((Side.ABOVE, script.stem), (Side.BELOW, script.kashida))
                if code is not None
                for model in placed.glyph(placed.key(code)).to_list()
                for tier in widths
                for anchor in model.anchor(f"{side}{tier}").to_list()
            )
            spaced = placed.replaced(
                *(
                    copy.replace(glyph, anchors=tuple(copy.replace(anchor, x=glyph.advance / 2) for anchor in seats))
                    for glyph in placed.glyphs
                    if not glyph.codes.isdisjoint(script.spaces) and not glyph.components
                )
            )
            return propagated(anchored, anchorable, spaced)

        def parted(source: Source, letters: tuple[Glyph, ...], boxes: Mapping[str, paths.Box], /) -> tuple[Collection[Glyph], tuple[Contextual, ...], Mapping[str, tuple[str, ...]]]:
            """Returns the alternates holding each letter's dot groups moved clear of a joined neighbor, the `calt` lookup setting them, none without an alternate, and each moved letter's name with its alternates' names."""

            def cleared(group: tuple[tuple[Point, ...], ...], other: tuple[tuple[Point, ...], ...], dx: float, rise: float, /) -> int:
                """Vertical move up to a signed rise that takes a dot group moved by `dx` out of the reach of a neighbour, else off it, zero where the horizontal move clears it or no such move does."""

                def distance(dy: float, /) -> float:
                    return measure.gap(paths.transformed(group, Offset(dx, dy)), other)

                return next(
                    (
                        otRound(math.copysign(math.ceil(abs(root_scalar(lambda dy, target: distance(dy) - target, args=(target,), bracket=(0.0, rise)).root)), rise))
                        for start in (distance(0.0),)
                        if start < reach
                        for end in (distance(rise),)
                        for target in (reach, 0.0)
                        if start < target <= end
                    ),
                    0,
                )

            reach, step, nuqta = self.dots * source.upm, self.stack * source.upm / 2, paths.area(measures.nuqta(source, self.dot))
            groups = {
                glyph.name.text: (glyph, (body, tuple(*group for group, _, _ in parts)), parts)
                for glyph in letters
                for body, dots in (measures.dotted(glyph, nuqta),)
                if dots
                for frame in filter(None, (paths.bounds(body),))
                if (
                    parts := tuple(
                        (group, box, sign * box.height)
                        for sign, side in zip((1.0, -1.0), Block(dots).partition(lambda dot: (paths.bounds(dot) or frame).middle[1] > frame.middle[1]), strict=True)
                        for group in (paths.union(*side),)
                        if (box := paths.bounds(group))
                    )
                )
            }
            moves = sorted(
                (glyph.name.text, after, motion, other.name.text)
                for glyph, _, parts in groups.values()
                for other, after, shift, joined in _neighbors(glyph, letters)
                if joined and any(box.grown(reach) & boxes[other.name.text].shifted(shift, 0) for _, box, _ in parts)
                for near, loose in (tuple(paths.transformed(part, Offset(shift, 0)) for part in groups.get(other.name.text, (other, (other.contours, ()), ()))[1]),)
                for motion in (
                    tuple(
                        (dx, cleared(group, (*near, *loose), dx, rise))
                        for group, box, rise in parts
                        for short in (max(reach - measure.gap(group, near), (reach - measure.gap(group, loose)) / 2, 0.0),)
                        for slide in (min(math.ceil(short / step) * step if step else short, max(glyph.advance - box.xmax if after else box.xmin, 0.0)),)
                        for dx in (otRound(slide if after else -slide),)
                    ),
                )
                if any(any(move) for move in motion)
            )
            alternates = {
                (name, motion): copy.replace(
                    glyph,
                    name=copy.replace(glyph.name, suffixes=(*glyph.name.suffixes, f"calt{index}")),
                    codes=frozenset(),
                    contours=(*body, *(*paths.transformed(group, Offset(*move)) for (group, _, _), move in zip(parts, motion, strict=True))),
                )
                for index, (name, motion) in enumerate(dict.fromkeys((name, motion) for name, _, motion, _ in moves), 1)
                for glyph, (body, _), parts in (groups[name],)
            }
            variants = {name: (name, *(glyph.name.text for _, glyph in held)) for name, held in groupby(alternates.items(), key=lambda item: item[0][0])}
            rules = tuple(
                Chain[tuple[Single | Ligatures, ...]](
                    backtrack=(others,) * (not after), input=(((name,), (Single(features=frozendict(), mapping=frozendict({name: alternates[name, motion].name.text})),)),), lookahead=(others,) * after
                )
                for (name, after, motion), held in groupby(moves, key=lambda row: row[:3])
                for others in (tuple(*variants.get(other, (other,)) for *_, other in held),)
            )
            order = max((lookup.order for lookup in source.lookups), default=0) + 1
            dotted = (Contextual(features=frozendict(calt=frozendict()), order=order, flags=LOOKUP_FLAG_IGNORE_MARKS, rules=rules),) if rules else ()
            return alternates.values(), dotted, variants

        def lifted(source: Source, bases: tuple[Glyph, ...], boxes: Mapping[str, paths.Box], variants: Mapping[str, tuple[str, ...]], side: Side, /) -> tuple[Lifts, ...]:
            """Returns the lookup moving a side's marks clear of a neighbor, up to the lift of its join or else over their own letter, neighbors carrying marks of the side first, none where every mark stands clear."""
            clearance, unit = self.clearance * source.upm, self.stack * source.upm / 2 or 1.0
            marks = tuple(glyph.name.text for glyph in source.glyphs if isinstance(glyph.role, Mark) and glyph.role.side is side)
            vowels = measures.vowels(source, self.script.recipes, side)
            seated = {
                glyph.name.text: (glyph, outline, seat, paths.union(glyph.contours, outline)) for glyph in bases for outline in (measures.seated(glyph, vowels),) if (seat := paths.bounds(outline))
            }

            def clears(outline: tuple[tuple[Point, ...], ...], near: tuple[tuple[Point, ...], ...], dx: float, dy: float, count: int, /) -> bool:
                return measure.gap(paths.transformed(outline, Offset(dx * count, dy * count)), near) >= clearance

            shifted = sorted(
                (
                    (owner.name.text, (after, carried, lift), other.name.text)
                    for owner, outline, seat, _ in seated.values()
                    for other, after, shift, joined in _neighbors(owner, bases)
                    if seat.grown(clearance) & boxes[other.name.text].shifted(shift, 0)
                    for carried, contours in enumerate((other.contours, *seated.get(other.name.text, ())[3:]))
                    for near in (paths.transformed(contours, Offset(shift, 0)),)
                    if (short := clearance - measure.gap(outline, near)) > 0
                    for frame in (boxes[owner.name.text],)
                    for room in (frame.xmax - seat.middle[0] if after else seat.middle[0] - frame.xmin,)
                    for lift in islice(
                        (
                            (otRound(dx * count), otRound(dy * count))
                            for dx, dy, limit in ((0.0, unit if side is Side.ABOVE else -unit, self.lifts[joined] * source.upm), (unit if after else -unit, 0.0, room))
                            for counts in (range(math.ceil(short / unit), math.floor(limit / unit) + 1),)
                            if counts and clears(outline, near, dx, dy, counts[-1])
                            for count in (counts[bisect_left(counts, x=True, key=partial(clears, outline, near, dx, dy))],)
                        ),
                        1,
                    )
                ),
                key=lambda row: (not row[1][1], row),
            )
            owners = _classes(((name, (move, other)) for name, move, other in shifted), variants)
            others = _classes(((other, (name, move)) for name, move, other in shifted), variants)
            rules = tuple(
                Chain(backtrack=context * (not after), input=moved, lookahead=context * after)
                for owned, (after, carried, (dx, dy)), other in dict.fromkeys((owners[name], move, others[other]) for name, move, other in shifted)
                for count in range(self.depth, 0, -1)
                for moved in (((owned, None), (marks, Adjustment(dx=dx, dy=dy)), *((marks, None),) * (count - 1)),)
                for preceding_marks in ((carried,) if after else range(carried, self.depth + 1))
                for context in ((other, *((marks,) * preceding_marks)),)
            )
            return (Lifts(features=frozendict(mark=frozendict()), mark_filtering=frozenset(marks), rules=rules),) if marks and rules else ()

        def propagated(anchored: Callable[[Glyph], Glyph], anchorable: Collection[str], source: Source, /) -> Source:
            """Moves the mark of each base and mark composite onto the base anchor its foot names and propagates anchors through components in dependency order, a composite inheriting none anchored over its own outline."""

            def placed(held_glyphs: tuple[Map[str, Glyph], Map[str, int]], name: str, /) -> tuple[Map[str, Glyph], Map[str, int]]:
                named, counts = held_glyphs
                match source.named[name]:
                    case Glyph(components=(base, mark)) as held if isinstance(named[mark.name].role, Mark):
                        heads, feet = (
                            {rename_anchor_for_scale(anchor.name, *scale): matrix.transformPoint((anchor.x, anchor.y)) for anchor in named[part.name].anchors}
                            for part in held.components
                            for matrix in (Transform(*part.transform),)
                            for scale in (get_xy_rotation(matrix),)
                        )
                        glyph = next(
                            (
                                copy.replace(held, components=(base, copy.replace(mark, transform=Offset(head[0] - x, head[1] - y).transform(mark.transform))))
                                for foot, (x, y) in feet.items()
                                if foot.startswith(MARK_PREFIX) and (head := heads.get(foot.removeprefix(MARK_PREFIX))) is not None
                            ),
                            held,
                        )
                    case held:
                        glyph = held
                native_counts = {part.name: counts[part.name] for part in glyph.components}
                propagate = partial(
                    anchors_traversing_components,
                    glyph_name=name,
                    components=[Component(part.name, part.transform) for part in glyph.components],
                    is_mark=isinstance(glyph.role, Mark),
                    is_ligature=isinstance(glyph.role, Ligature),
                    done_anchors={part.name: named[part.name].anchors for part in glyph.components},
                    base_glyph_counts=native_counts,
                )
                anchors = propagate(existing_anchors=glyph.anchors) or (propagate(existing_anchors=anchored(glyph.decomposed(named)).anchors) if name in anchorable else [])
                return named.add(name, copy.replace(glyph, anchors=msgspec.convert(anchors, tuple[Anchor, ...], from_attributes=True))), counts.add(name, native_counts.get(name, 0))

            graph = TopologicalSorter({name: tuple(part.name for part in glyph.components) for name, glyph in source.named.items()})
            named, _ = reduce(placed, graph.static_order(), (Map[str, Glyph].empty(), Map[str, int].empty()))
            return copy.replace(source, glyphs=tuple(named[name] for name in source.named))

        match measures.placement(source, original, self.script.stem):
            case Ok((_, stem, matrix)):
                done = anchored_source(stem, matrix.xx)
                letters, bases = accumulate(tuple(drawn for glyph in done.by_role(role) if (drawn := done.drawn(glyph.name.text)).contours) for role in (Letter, Ligature))
                boxes = {glyph.name.text: box for glyph in bases if (box := paths.bounds(glyph.contours))}
                alternates, dotted, variants = parted(done, letters, boxes)
                lifts = (*lifted(done, bases, boxes, variants, side) for side in Side)
                return Ok(copy.replace(done.replaced(*alternates), lookups=(*done.lookups, *dotted, *lifts)))
            case Error() as failed:
                return failed


# --- [OPERATIONS] -----------------------------------------------------------------------


def _anchored(above: float, below: float, stack: float, widths: Mapping[str, float], stem: paths.Box, glyph: Glyph, /) -> Glyph:
    """Anchors a mark at its foot, wide past the vowel width, marks stacked on it a stack gap past its head, a base over and under its outline column of each width, a ligature so per component arm above 0.8 of the stem, half a stem joined, or per equal strip where it draws fewer, carets between."""
    match paths.bounds(glyph.contours), glyph.role:
        case None, _:
            return glyph
        case paths.Box(middle=(x, _), ymin=ymin, ymax=ymax, width=width), Mark(side=side):
            foot, head = (ymin, ymax + stack) if side is Side.ABOVE else (ymax, ymin - stack)
            vowel, wide = widths
            return copy.replace(
                glyph, anchors=(Anchor(name=f"{MARK_PREFIX}{side}{wide if width > widths[vowel] else vowel}", x=x, y=foot), *(Anchor(name=f"{side}{tier}", x=x, y=head) for tier in widths))
            )
        case box, Ligature(components=components):
            arms = sorted(
                (
                    arm.grown(-stem.width / 2)
                    for foot in (stem.ymin + 0.8 * stem.height,)
                    if foot < box.ymax
                    for piece in paths.pieces(paths.offset(paths.strip(glyph.contours, foot, box.ymax, axis=1), stem.width / 2))
                    if (arm := paths.bounds(piece))
                ),
                key=lambda arm: -arm.xmax,
            )[: len(components)]
            spans = arms if len(arms) == len(components) else box.band(0.0, glyph.advance).strips(len(components))[::-1]
            seats = {f"{LIGA_SEPARATOR}{index}": span.middle[0] for index, span in enumerate(spans, 1)}
            carets = tuple(Anchor(name=f"caret_{index}", x=(right.xmin + left.xmax) / 2, y=0.0) for index, (right, left) in enumerate(pairwise(spans), 1))
        case box, _:
            x = glyph.anchor(Side.ABOVE).map(lambda anchor: anchor.x).default_value(box.middle[0])
            seats, carets = {"": min(max(x, box.xmin, 0.0), box.xmax, glyph.advance)}, ()
    return copy.replace(
        glyph,
        anchors=(
            *(
                Anchor(name=f"{side}{tier}{suffix}", x=x, y=y)
                for suffix, x in seats.items()
                for tier, width in widths.items()
                for column in (paths.bounds(paths.strip(glyph.contours, x - width / 2, x + width / 2)) or box,)
                for side, y in ((Side.ABOVE, column.ymax + above), (Side.BELOW, min(column.ymin, 0.0) - below))
            ),
            *carets,
        ),
    )


def _neighbors(owner: Glyph, candidates: Iterable[Glyph], /) -> Iterable[tuple[Glyph, bool, float, bool]]:
    """Neighbors with facing joining forms, positioned in the owner's coordinate system."""
    return (
        (other, after, shift, joined)
        for other in candidates
        for after, shift, joined, facing in ((True, -other.advance, owner.name.form.left, other.name.form.right), (False, owner.advance, owner.name.form.right, other.name.form.left))
        if joined == facing
    )


def _classes(rows: Iterable[tuple[str, Hashable]], variants: Mapping[str, tuple[str, ...]], /) -> dict[str, tuple[str, ...]]:
    """Glyphs each mapped to the class of glyphs holding the same rest of every row naming them, with their `calt` variants, so rules over the classes stay class-based."""
    signatures = {name: frozenset(rest for _, rest in group) for name, group in groupby(sorted(rows, key=lambda row: row[0]), key=lambda row: row[0])}
    shared = {signature: tuple(*variants.get(name, (name,)) for name, rests in signatures.items() if rests == signature) for signature in set(signatures.values())}
    return {name: shared[signature] for name, signature in signatures.items()}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Anchors"]
