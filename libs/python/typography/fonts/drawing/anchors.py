"""Anchors set from outlines at the original's mark clearance and inside their letter, and dots moved off a joined neighbor."""

lazy from collections.abc import Callable, Collection, Mapping
lazy import copy
lazy from functools import partial, reduce
lazy from graphlib import TopologicalSorter
lazy from itertools import compress, pairwise
lazy import math
lazy from operator import not_

lazy from expression.collections import Map
lazy from fontTools.misc.transform import Offset, Transform
lazy import msgspec
lazy import shapely
lazy from ufo2ft.featureWriters.markFeatureWriter import LIGA_SEPARATOR, MARK_PREFIX
lazy from ufo2ft.filters.propagateAnchors import anchors_traversing_components, get_xy_rotation, rename_anchor_for_scale
lazy import ufoLib2.objects

lazy from rasm.fonts.drawing import measures
lazy from rasm.fonts.drawing.clearing import parted
lazy from rasm.fonts.faces import Face
lazy from rasm.fonts.scripts.languages import Tashkil
lazy from rasm.fonts.sources.glyphs import Anchor, Glyph, Role, Side, Source
lazy from rasm.fonts.sources.outlines import Box, Outline
lazy from rasm.records.faults import Outcome
lazy from rasm.records.iterables import grouped

# --- [OPERATIONS] -----------------------------------------------------------------------


def anchored(source: Source, face: Face, /) -> Outcome[Source]:
    """Anchors every letter, ligature and mark, sets composite marks on their bases, and moves dots off a joined neighbor under `calt`. Letters that join on several lines keep the anchors and dots they are drawn with.

    Returns:
        Ok(source), `ABSENT` for a face without a drawn stem.
    """
    level = measures.line(source)

    def finished(_: Glyph, stem: Box, scale: Transform, /) -> Source:
        return _supplied(source) if level is None else parted(_attached(source, face, stem, scale.xx), face, level)

    return measures.placement(source, face.script.stem).map(lambda placed: finished(*placed))


# --- [ATTACHMENT]


def _attached(source: Source, face: Face, stem: Box, scale: float, /) -> Source:
    """Sets anchors at the original's median mark clearance in each corpus letter form, spaces as the stem and kashida, and carries them through components."""
    script, corpus, original = face.script, face.coverage.corpus, source.original
    marked = original.marks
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
    clearance = face.proportions.clearance * source.upem
    marks = tuple((glyph.name.codes[:1], box.width) for glyph in source.by_role(Role.MARK) if (box := source.bounds(glyph.name.text)))
    single = frozenset(code for code, shape in script.marks.items() if shape not in {Tashkil.FATHATAN, Tashkil.DAMMATAN})
    vowel = face.proportions.wide_marks * max((width for codes, width in marks if not single.isdisjoint(codes)), default=stem.width)
    tiers = {glyph.name.text: "wide" if box.width > vowel else "" if glyph.name.codes[0] in script.marks else "sign" for glyph in source.by_role(Role.MARK) if (box := source.bounds(glyph.name.text))}
    widths = {tier: max((box.width for name, held in tiers.items() if held == tier and (box := source.bounds(name))), default=vowel) for tier in ("", "wide", "sign")}
    anchorable = {*(glyph.name.text for glyph in source.glyphs if glyph.role in {Role.LETTER, Role.LIGATURE, Role.MARK}), *(source.key(code) for code in (script.dotted_circle,) if code is not None)}
    seat = measures.naming(partial(_seated, max(above, math.ceil(clearance)), max(below, math.ceil(clearance)), face.proportions.mark_gap * source.upem, clearance, widths, tiers, stem))
    seated = source.replaced(*(seat(glyph) for glyph in source.glyphs if glyph.name.text in anchorable and not glyph.components))
    feet = {anchor.name for glyph in seated.glyphs for anchor in glyph.anchors if anchor.name.startswith(MARK_PREFIX)}
    unused = {anchor.name for glyph in seated.glyphs for anchor in glyph.seats if f"{MARK_PREFIX}{anchor.name.partition(LIGA_SEPARATOR)[0]}" not in feet}
    placed = seated.replaced(*(copy.replace(glyph, anchors=tuple(anchor for anchor in glyph.anchors if anchor.name not in unused)) for glyph in seated.glyphs if glyph.seats))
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


def _supplied(source: Source, /) -> Source:
    """Gives each mark without an anchor the point of every class of its side, as far off its foot or head as the marks of the class hold theirs at the median, and carries anchors through components."""
    drawn = tuple((glyph, Side.of(glyph.name.codes[0]), box) for glyph in source.by_role(Role.MARK) if (box := source.bounds(glyph.name.text)))

    def edge(name: str, side: Side, box: Box, /) -> float:
        return box.ymin if (side is Side.ABOVE) is name.startswith(MARK_PREFIX) else box.ymax

    held = grouped((anchor.name, anchor.y - edge(anchor.name, side, box)) for glyph, side, box in drawn for anchor in glyph.anchors if anchor.name.endswith(side))
    return _propagated(
        lambda glyph: glyph,
        frozenset[str](),
        source.replaced(
            *(
                copy.replace(glyph, anchors=tuple(Anchor(name=name, x=box.middle[0], y=edge(name, side, box) + measures.middle(away)) for name, away in held.items() if name.endswith(side)))
                for glyph, side, box in drawn
                if not glyph.anchors
            )
        ),
    )


def _seated(above: float, below: float, stack: float, clearance: float, widths: Mapping[str, float], tiers: Mapping[str, str], stem: Box, glyph: Glyph, /) -> Glyph:
    """Anchors a mark at its foot by the tier of its width, with one name for the marks stacked on it a gap past its head, last of its anchors, and a base over and under its outline column of each width, inside its advance where that keeps the height and every vowel on one line.

    Returns:
        The glyph with its anchors, a ligature's per component arm above 0.8 of the stem, half a stem joined, or per equal strip where it draws fewer, carets between, and a blank one as it is.
    """

    def column(x: float, width: float, /) -> Box:
        """Extent of the drawing over and under a mark."""
        whole = glyph.outline.bounds or stem
        held = shapely.clip_by_rect(glyph.outline.region, x - width / 2, whole.ymin, x + width / 2, whole.ymax)
        return whole if held.is_empty else Box(*held.bounds)

    match glyph.outline.bounds, glyph.role:
        case None, _:
            return glyph
        case Box(middle=(x, _), ymin=ymin, ymax=ymax), Role.MARK:
            side = Side.of(glyph.name.codes[0])
            foot, head = (ymin, ymax + stack) if side is Side.ABOVE else (ymax, ymin - stack)
            return copy.replace(
                glyph,
                anchors=(
                    Anchor(name=f"{MARK_PREFIX}{side}{tiers.get(glyph.name.text, '')}", x=x, y=foot),
                    Anchor(name=f"{MARK_PREFIX}{side}stack", x=x, y=foot),
                    *glyph.seats,
                    Anchor(name=f"{side}stack", x=x, y=head),
                ),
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
            seats = {(tier, f"{LIGA_SEPARATOR}{index}"): span.middle[0] for tier in widths for index, span in enumerate(spans, 1)}
            carets = tuple(Anchor(name=f"caret_{index}", x=(right.xmin + left.xmax) / 2, y=0.0) for index, (right, left) in enumerate(pairwise(spans), 1))
        case box, _:
            x = next((anchor.x for anchor in (*glyph.anchor(Side.ABOVE).to_list(), *glyph.seats) if anchor.name.endswith(Side.ABOVE)), box.middle[0])
            held, middle = min(max(x, box.xmin, 0.0), box.xmax, glyph.advance), glyph.advance / 2
            seats = {
                (tier, ""): inside if inside_top >= held_top - stem.width / 2 else held
                for tier, width in widths.items()
                for room in (max(middle - (width + clearance) / 2, 0.0),)
                for inside in (min(max(held, middle - room), middle + room),)
                for inside_top, held_top in ((column(at, width).ymax for at in (inside, held)),)
            }
            carets = ()
    columns = {(tier, suffix): column(x, widths[tier]) for (tier, suffix), x in seats.items()}
    lines = {(tier, suffix): reduce(Box.__or__, (held for (other, place), held in columns.items() if place == suffix and (other == tier or "sign" not in {other, tier}))) for tier, suffix in seats}
    return copy.replace(
        glyph,
        anchors=(
            *(
                Anchor(name=f"{side}{tier}{suffix}", x=x, y=y)
                for (tier, suffix), x in seats.items()
                for line in (lines[tier, suffix],)
                for side, y in ((Side.ABOVE, line.ymax + above), (Side.BELOW, min(line.ymin, 0.0) - below))
            ),
            *glyph.joints,
            *glyph.seats,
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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
