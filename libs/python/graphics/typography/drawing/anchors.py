"""Anchors set from outlines at the original's mark clearance, dots moved off a joined neighbor, and marks moved off the letters beside theirs."""

lazy from bisect import bisect_left
lazy from collections.abc import Callable, Collection, Hashable, Iterable, Mapping
lazy import copy
lazy from functools import partial, reduce
lazy from graphlib import TopologicalSorter
lazy from itertools import accumulate, compress, groupby, islice, pairwise
lazy import math
lazy from operator import not_

lazy from expression.collections import Block, Map
lazy from fontTools.misc.roundTools import otRound
lazy from fontTools.misc.transform import Offset, Transform
lazy from fontTools.otlLib.builder import LOOKUP_FLAG_IGNORE_MARKS
lazy import msgspec
lazy from scipy.optimize import root_scalar
lazy from ufo2ft.featureWriters.markFeatureWriter import LIGA_SEPARATOR, MARK_PREFIX
lazy from ufo2ft.filters.propagateAnchors import anchors_traversing_components, get_xy_rotation, rename_anchor_for_scale
lazy import ufoLib2.objects

lazy from rasm.records.faults import Outcome
lazy from rasm.typography.compiled import CompiledFont
lazy from rasm.typography.corpora import Corpus
lazy from rasm.typography.drawing import measures
lazy from rasm.typography.faces import Face
lazy from rasm.typography.sources.glyphs import Anchor, Glyph, Role, Side, Source
lazy from rasm.typography.sources.lookups import ChainedAdjustment, ChainedSubstitution, Context, LigatureSubstitution, SingleSubstitution, ValueRecord
lazy from rasm.typography.sources.outlines import Box, Outline

# --- [OPERATIONS] -----------------------------------------------------------------------


def anchored(source: Source, face: Face, original: CompiledFont, corpus: Corpus, /) -> Outcome[Source]:
    """Anchors every letter, ligature and mark, sets composite marks on their bases, moves dots off a joined neighbor under `calt`, and moves marks off a neighbor after `mark`.

    Returns:
        Ok(source), `ABSENT` for a face without a drawn stem.
    """

    def finished(_: Glyph, stem: Box, scale: Transform, /) -> Source:
        done = _attached(source, face, original, corpus, stem, scale.xx)
        letters, bases = accumulate(tuple(drawn for glyph in done.by_role(role) if (drawn := done.drawn(glyph.name.text)).outline) for role in (Role.LETTER, Role.LIGATURE))
        boxes = {glyph.name.text: box for glyph in bases if (box := glyph.outline.bounds)}
        alternates, dots, variants = _parted(done, face, letters, boxes)
        moves = (*_lifted(done, face, bases, boxes, variants, side) for side in Side)
        return copy.replace(done.replaced(*alternates), lookups=(*done.lookups, *dots, *moves))

    return measures.placement(source, original, face.script.stem).map(lambda placed: finished(*placed))


# --- [ATTACHMENT]


def _attached(source: Source, face: Face, original: CompiledFont, corpus: Corpus, stem: Box, scale: float, /) -> Source:
    """Sets anchors at the original's median mark clearance in each corpus letter form, spaces as the stem and kashida, and carries them through components."""
    script, marked = face.script, original.marks
    above, below = (
        scale
        * measures.middle(
            tuple(
                distance
                for letter in corpus.letters
                for form in corpus.forms(letter, chr(vowel))
                for language in corpus.languages
                for run in (original.shaped(form, language=language),)
                for outlines, carried in ((original.outlines(run), tuple(map(marked.__contains__, run.names))),)
                if (base := Outline.union(*compress(outlines, map(not_, carried)))) and (mark := Outline.union(*compress(outlines, carried))) and (distance := base.gap(mark)) > 0
            )
        )
        for vowel in script.vowels
    )
    marks = tuple((glyph.name.codes[:1], box.width) for glyph in source.by_role(Role.MARK) if (box := source.bounds(glyph.name.text)))
    widths = {
        "": face.proportions.wide_marks * max((width for codes, width in marks for code in codes if code in script.marks), default=stem.width),
        "wide": max((width for _, width in marks), default=stem.width),
    }
    anchorable = {*(glyph.name.text for glyph in source.glyphs if glyph.role in {Role.LETTER, Role.LIGATURE, Role.MARK}), *(source.key(code) for code in (script.dotted_circle,) if code is not None)}
    seat = partial(_seated, above, below, face.proportions.mark_gap * source.upem, widths, stem)
    placed = source.replaced(*(seat(glyph) for glyph in source.glyphs if glyph.name.text in anchorable and not glyph.components))
    seats = tuple(
        anchor
        for side, code in ((Side.ABOVE, script.stem), (Side.BELOW, script.kashida))
        if code is not None and (name := placed.key(code)) in placed.named
        for tier in widths
        for anchor in placed.named[name].anchor(f"{side}{tier}").to_list()
    )
    return _propagated(
        seat,
        anchorable,
        placed.replaced(
            *(
                copy.replace(glyph, anchors=tuple(copy.replace(anchor, x=glyph.advance / 2) for anchor in seats))
                for glyph in placed.glyphs
                if not glyph.codes.isdisjoint(script.spaces) and not glyph.components
            )
        ),
    )


def _seated(above: float, below: float, stack: float, widths: Mapping[str, float], stem: Box, glyph: Glyph, /) -> Glyph:
    """Anchors a mark at its foot, wide past the vowel width, marks stacked on it a gap past its head, a base over and under its outline column of each width, a ligature so per component arm above 0.8 of the stem, half a stem joined, or per equal strip where it draws fewer, carets between."""
    match glyph.outline.bounds, glyph.role:
        case None, _:
            return glyph
        case Box(middle=(x, _), ymin=ymin, ymax=ymax, width=width), Role.MARK:
            side = Side.of(glyph.name.codes[0])
            foot, head = (ymin, ymax + stack) if side is Side.ABOVE else (ymax, ymin - stack)
            vowel, wide = widths
            return copy.replace(
                glyph, anchors=(Anchor(name=f"{MARK_PREFIX}{side}{wide if width > widths[vowel] else vowel}", x=x, y=foot), *(Anchor(name=f"{side}{tier}", x=x, y=head) for tier in widths))
            )
        case box, Role.LIGATURE:
            count = len(glyph.name.codes)
            arms = sorted(
                (
                    arm.grown(-stem.width / 2)
                    for foot in (stem.ymin + 0.8 * stem.height,)
                    if foot < box.ymax
                    for piece in glyph.outline.strip(foot, box.ymax, axis=1).offset(stem.width / 2).pieces
                    if (arm := piece.bounds)
                ),
                key=lambda arm: -arm.xmax,
            )[:count]
            spans = arms if len(arms) == count else box.band(0.0, glyph.advance).strips(count)[::-1]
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
                for column in (glyph.outline.strip(x - width / 2, x + width / 2).bounds or box,)
                for side, y in ((Side.ABOVE, column.ymax + above), (Side.BELOW, min(column.ymin, 0.0) - below))
            ),
            *carets,
        ),
    )


def _propagated(seat: Callable[[Glyph], Glyph], anchorable: Collection[str], source: Source, /) -> Source:
    """Moves the mark of each base and mark composite onto the base anchor its foot names and carries anchors through components in dependency order, a composite inheriting none anchored over its own outline."""

    def placed(held_glyphs: tuple[Map[str, Glyph], Map[str, int]], name: str, /) -> tuple[Map[str, Glyph], Map[str, int]]:
        named, counts = held_glyphs
        match source.named[name]:
            case Glyph(components=(base, mark)) as held if named[mark.name].role is Role.MARK:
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
            components=[ufoLib2.objects.Component(part.name, part.transform) for part in glyph.components],
            is_mark=glyph.role is Role.MARK,
            is_ligature=glyph.role is Role.LIGATURE,
            done_anchors={part.name: named[part.name].anchors for part in glyph.components},
            base_glyph_counts=native_counts,
        )
        anchors = propagate(existing_anchors=glyph.anchors) or (propagate(existing_anchors=seat(glyph.decomposed(named)).anchors) if name in anchorable else [])
        return named.add(name, copy.replace(glyph, anchors=msgspec.convert(anchors, tuple[Anchor, ...], from_attributes=True))), counts.add(name, native_counts.get(name, 0))

    graph = TopologicalSorter({name: tuple(part.name for part in glyph.components) for name, glyph in source.named.items()})
    named, _ = reduce(placed, graph.static_order(), (Map[str, Glyph].empty(), Map[str, int].empty()))
    return copy.replace(source, glyphs=tuple(named[name] for name in source.named))


# --- [NEIGHBORS]


def _parted(source: Source, face: Face, letters: tuple[Glyph, ...], boxes: Mapping[str, Box], /) -> tuple[Collection[Glyph], tuple[ChainedSubstitution, ...], Mapping[str, tuple[str, ...]]]:
    """Returns the alternates holding each letter's dots moved clear of a joined neighbor, the `calt` lookup setting them, none without an alternate, and each moved letter's name with its alternates' names."""
    reach, step, nuqta = face.proportions.joined_dot_gap * source.upem, face.proportions.mark_gap * source.upem / 2, measures.nuqta(source, face.dotted).area

    def cleared(group: Outline, other: Outline, dx: float, rise: float, /) -> int:
        """Vertical move up to a signed rise that takes a dot group moved by `dx` out of the reach of a neighbour, else off it, zero where the horizontal move clears it or no such move does."""

        def distance(dy: float, /) -> float:
            return group.shifted(dx, dy).gap(other)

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

    groups = {
        glyph.name.text: (glyph, (body, sum((group for group, _, _ in parts), start=Outline())), parts)
        for glyph in letters
        for body, dots in (measures.dotted(glyph, nuqta),)
        if dots
        for frame in filter(None, (body.bounds,))
        if (
            parts := tuple(
                (group, box, sign * box.height)
                for sign, side in zip((1.0, -1.0), Block(dots).partition(lambda dot: (dot.bounds or frame).middle[1] > frame.middle[1]), strict=True)
                for group in (Outline.union(*side),)
                if (box := group.bounds)
            )
        )
    }
    moves = sorted(
        (glyph.name.text, after, motion, other.name.text)
        for glyph, _, parts in groups.values()
        for other, after, shift, joined in _neighbors(glyph, letters)
        if joined and any(box.grown(reach) & boxes[other.name.text].shifted(shift, 0) for _, box, _ in parts)
        for near, loose in (tuple(part.shifted(shift) for part in groups.get(other.name.text, (other, (other.outline, Outline()), ()))[1]),)
        for motion in (
            tuple(
                (dx, cleared(group, near + loose, dx, rise))
                for group, box, rise in parts
                for short in (max(reach - group.gap(near), (reach - group.gap(loose)) / 2, 0.0),)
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
            outline=sum((group.shifted(*move) for (group, _, _), move in zip(parts, motion, strict=True)), start=body),
        )
        for index, (name, motion) in enumerate(dict.fromkeys((name, motion) for name, _, motion, _ in moves), 1)
        for glyph, (body, _), parts in (groups[name],)
    }
    variants = {name: (name, *(glyph.name.text for _, glyph in held)) for name, held in groupby(alternates.items(), key=lambda item: item[0][0])}
    rules = tuple(
        Context[tuple[SingleSubstitution | LigatureSubstitution, ...]](
            backtrack=(others,) * (not after),
            input=(((name,), (SingleSubstitution(features=frozendict(), mapping=frozendict({name: alternates[name, motion].name.text})),)),),
            lookahead=(others,) * after,
        )
        for (name, after, motion), held in groupby(moves, key=lambda row: row[:3])
        for others in (tuple(*variants.get(other, (other,)) for *_, other in held),)
    )
    order = max((lookup.order for lookup in source.lookups), default=0) + 1
    dots = (ChainedSubstitution(features=frozendict(calt=frozendict()), order=order, flags=LOOKUP_FLAG_IGNORE_MARKS, rules=rules),) if rules else ()
    return alternates.values(), dots, variants


def _lifted(source: Source, face: Face, bases: tuple[Glyph, ...], boxes: Mapping[str, Box], variants: Mapping[str, tuple[str, ...]], side: Side, /) -> tuple[ChainedAdjustment, ...]:
    """Returns the lookup moving a side's marks clear of a neighbor, up to the lift of its join or else over their own letter, neighbors carrying marks of the side first, none where every mark stands clear."""
    proportions = face.proportions
    clearance, unit, depth = proportions.clearance * source.upem, proportions.mark_gap * source.upem / 2 or 1.0, proportions.mark_depth
    marks = tuple(glyph.name.text for glyph in source.by_role(Role.MARK) if Side.of(glyph.name.codes[0]) is side)
    vowels = measures.vowels(source, face.script, side)
    seated = {glyph.name.text: (glyph, outline, seat, glyph.outline | outline) for glyph in bases for outline in (measures.seated(glyph, vowels),) if (seat := outline.bounds)}

    def clears(outline: Outline, near: Outline, dx: float, dy: float, count: int, /) -> bool:
        return outline.shifted(dx * count, dy * count).gap(near) >= clearance

    shifted = sorted(
        (
            (owner.name.text, (after, carried, lift), other.name.text)
            for owner, outline, seat, _ in seated.values()
            for other, after, shift, joined in _neighbors(owner, bases)
            if seat.grown(clearance) & boxes[other.name.text].shifted(shift, 0)
            for carried, drawing in enumerate((other.outline, *seated.get(other.name.text, ())[3:]))
            for near in (drawing.shifted(shift),)
            if (short := clearance - outline.gap(near)) > 0
            for frame in (boxes[owner.name.text],)
            for room in (frame.xmax - seat.middle[0] if after else seat.middle[0] - frame.xmin,)
            for lift in islice(
                (
                    (otRound(dx * count), otRound(dy * count))
                    for dx, dy, limit in ((0.0, unit if side is Side.ABOVE else -unit, proportions.mark_lifts[joined] * source.upem), (unit if after else -unit, 0.0, room))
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
        Context[ValueRecord | None](backtrack=context * (not after), input=moved, lookahead=context * after)
        for owned, (after, carried, (dx, dy)), other in dict.fromkeys((owners[name], move, others[other]) for name, move, other in shifted)
        for own, theirs in (((count, carried) for count in range(1, depth + 1)) if after else ((1, count) for count in range(carried, depth + 1)))
        for moved in (((owned, None), (marks, ValueRecord(x_placement=dx, y_placement=dy)), *((marks, None),) * (own - 1)),)
        for context in ((other, *((marks,) * theirs)),)
    )
    return (ChainedAdjustment(features=frozendict(mark=frozendict()), mark_filtering=frozenset(marks), rules=rules),) if marks and rules else ()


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

__all__ = ()
