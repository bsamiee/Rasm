"""Word space at a ratio of the gap inside words, and kerning of every letter that ends a part to one gap."""

lazy import copy
lazy from functools import reduce
lazy from itertools import groupby, pairwise
lazy import math

lazy from fontTools.misc.roundTools import otRound
lazy from fontTools.misc.transform import Transform
lazy from fontTools.otlLib.builder import LOOKUP_FLAG_IGNORE_MARKS
lazy import msgspec
lazy import numpy
lazy from scipy.ndimage import maximum_filter1d

lazy from rasm.fonts.drawing import measures
lazy from rasm.fonts.faces import Face
lazy from rasm.fonts.scripts.joining import cursive, JoiningType
lazy from rasm.fonts.sources.glyphs import Glyph, Role, Side, Source
lazy from rasm.fonts.sources.lookups import Adjustment, ChainedAdjustment, Context, Group, ValueRecord
lazy from rasm.fonts.sources.names import Form
lazy from rasm.fonts.sources.outlines import Box, Outline
lazy from rasm.records.faults import Outcome

# --- [OPERATIONS] -----------------------------------------------------------------------


def spaced(source: Source, face: Face, /) -> Outcome[Source]:
    """Sets the word spaces from the original's shaped prose, kerns the letters that end a part, and widens a space under a mark wider than it. The original's kerning stays between glyphs of scripts that do not join, and between letters that join on several lines.

    Returns:
        Ok(source), `ABSENT` for a face without a drawn stem.
    """

    def kerned(stem: Box, scale: Transform, /) -> Source:
        width = _word_space(source, face, scale.xx)
        blanks = _blanks(source, face)
        spaced = source.replaced(
            *(copy.replace(glyph, advance=width, anchors=tuple(copy.replace(anchor, x=width / 2) for anchor in glyph.anchors)) for name in blanks for glyph in (source.named[name],))
        )
        kern, line = frozendict(kern=frozendict[tuple[str, str], bool]()), measures.line(source)
        letters = frozenset(glyph.name.text for glyph in source.glyphs if line is not None and glyph.role in {Role.LETTER, Role.LIGATURE} and any(map(cursive, glyph.name.codes)))
        inherited = tuple(
            msgspec.structs.replace(held, features=features)
            for lookup in source.lookups
            for held, chosen in ((lookup, False), *(((lookup.without(letters), True),) if isinstance(lookup, Adjustment) else ()))
            if (features := frozendict({tag: systems for tag, systems in lookup.features.items() if not isinstance(lookup, Adjustment) or (tag in kern) is chosen})) and held.rules
        )
        marked, bare = (frozendict[tuple[Group, ...], ValueRecord](),) * 2 if line is None else _pairs(source, face, stem, blanks, width, line)
        floor = face.proportions.clearance * source.upem
        widened = tuple(
            Context[ValueRecord | None](input=((blanks, ValueRecord(x_placement=otRound(grow / 2), x_advance=otRound(grow))), ((glyph.name.text,), None)))
            for glyph in source.by_role(Role.MARK)
            if blanks and (box := source.bounds(glyph.name.text)) and (grow := box.width + 2 * floor - width) > 0
        )
        return copy.replace(
            spaced,
            lookups=(
                *inherited,
                *((Adjustment(features=kern, flags=LOOKUP_FLAG_IGNORE_MARKS, rules=marked),) if marked else ()),
                *((Adjustment(features=kern, rules=bare),) if bare else ()),
                *((ChainedAdjustment(features=kern, rules=widened),) if widened else ()),
            ),
        )

    return measures.placement(source, face.script.stem).map(lambda placed: kerned(placed[1], placed[2]))


def _word_space(source: Source, face: Face, scale: float, /) -> float:
    """Word space at the face's ratio of the median gap inside words, held to its band and corrected by the bearings the original adds between words."""
    proportions, script, original = face.proportions, face.script, source.original
    space = original.encoded.get(script.spaces[0])
    body = 0.25 * original.outline(original.encoded[script.stem]).area
    runs = tuple(original.shaped(line, language=language) for language, lines in face.coverage.corpus.prose.items() for line in lines)
    words = tuple(
        tuple(
            Outline.union(*(outline for glyph, outline in group if glyph.name not in original.marks))
            for is_space, group in groupby(zip(run.glyphs, original.outlines(run), strict=True), key=lambda pair: pair[0].name == space)
            if not is_space
        )
        for run in runs
    )
    parts = tuple(
        tuple(piece for piece, _ in sorted(((piece, box) for piece in word.pieces if piece.area >= body for box in (piece.bounds,) if box), key=lambda held: msgspec.structs.astuple(held[1])))
        for line in words
        for word in line
    )
    inside, across = (
        scale * measures.middle(tuple(distance for row in rows for left, right in pairwise(row) if 0 < (distance := left.gap(right)) < math.inf)) / source.upem for rows in (parts, words)
    )
    advance = scale * next((glyph.x_advance for run in runs for glyph in run.glyphs if glyph.name == space), 0.0) / source.upem
    least, most = proportions.word_space
    return source.upem * (min(max(proportions.word_space_ratio * inside, least), most) - (across - advance) if across else least)


def _blanks(source: Source, face: Face, /) -> tuple[str, ...]:
    """Blank glyphs mapped at the script's spaces or drawn as one that is."""

    def blank(glyph: Glyph, /) -> bool:
        return not glyph.codes.isdisjoint(face.script.spaces) or (len(glyph.components) == 1 and blank(source.named[glyph.components[0].name]))

    return tuple(sorted(name for name, glyph in source.named.items() if blank(glyph) and source.bounds(name) is None))


def _pairs(source: Source, face: Face, stem: Box, blanks: tuple[str, ...], width: float, line: float, /) -> tuple[frozendict[tuple[Group, ...], ValueRecord], ...]:
    """Kerning of each letter and ligature that joins nothing after it to the median gap after upright letters, kept the clearance off the next part's first two letters and the next word's first.

    Returns:
        The kerning tightened no further than the clearance between the letters' vowels, and the rest of the way for a letter no mark follows.
    """
    proportions, script = face.proportions, face.script
    letters = tuple(
        drawn
        for glyph in (*source.by_role(Role.LETTER), *source.by_role(Role.LIGATURE))
        if not (glyph.role is Role.LETTER and JoiningType.of(glyph.name.codes[0]) is JoiningType.CAUSING) and (drawn := source.drawn(glyph.name.text)).outline
    )
    vowels = tuple(*measures.vowels(source, script, side) for side in Side)
    outlines = tuple(
        tuple(outline.shifted(0.0, rise) if rise else outline for outline in (glyph.outline, glyph.outline | measures.seated(glyph, vowels) if glyph.name.form is not Form.MEDI else Outline()))
        for glyph in letters
        for rise in (line - measures.joint(glyph, line, after=True)[1] if glyph.name.form.left else 0.0,)
    )
    frame = reduce(Box.__or__, tuple(box for pair in outlines for outline in pair if (box := outline.bounds)) or (stem,))
    strips = frame.strips(proportions.kern_rows, axis=1)
    starts, ends = (
        numpy
        .array(
            [
                (box.xmin, box.xmax - glyph.advance) if (box := outline.strip(strip.ymin, strip.ymax, axis=1).bounds) else (math.inf, -math.inf)
                for glyph, pair in zip(letters, outlines, strict=True)
                for outline in pair
                for strip in strips
            ],
            dtype=numpy.float64,
        )
        .reshape(-1, 2, proportions.kern_rows, 2)
        .transpose(3, 1, 0, 2)
    )
    left, right, upright = numpy.array([(glyph.name.form.left, glyph.name.form.right, glyph.name.codes[0] in script.rhythm) for glyph in letters], dtype=numpy.bool).reshape(-1, 3).T
    floor, above = proportions.clearance * source.upem, sum(strip.ymin < 0 for strip in strips)
    reach = maximum_filter1d(ends, 2 * math.ceil(floor / (frame.height / proportions.kern_rows or math.inf)) + 1, mode="constant", cval=-math.inf)
    clear, carried = ((floor - starts[index, ~left][:, None] + reach[index, ~right]).max(axis=2) for index in (0, 1))
    following = (floor - starts[0, ~left] + reach[0, right].max(axis=0, initial=-math.inf)).max(axis=1)[:, None] - numpy.where(left, [glyph.advance for glyph in letters], math.inf)[~right]
    gaps = (starts[0, ~left][:, None, above:] - ends[0, ~right][:, above:]).min(axis=2, initial=math.inf)
    facing = numpy.isfinite(gaps)
    short = measures.middle(tuple(gaps[facing & upright[~left, None]].tolist())) - gaps
    before_space = numpy.ceil(clear.max(axis=1, initial=width) - width)
    even = numpy.where(numpy.abs(short) > proportions.kern_tolerance * source.upem, short, 0.0)
    marked, bare = (
        numpy.concatenate(
            (numpy.where(facing, numpy.ceil(numpy.maximum(eased, numpy.maximum(clear, following))), 0.0), numpy.broadcast_to(before_space[:, None], (len(before_space), len(blanks)))), axis=1
        )
        for eased in (numpy.maximum(even, numpy.minimum(carried, 0.0)), even)
    )
    lasts = tuple(glyph.name.text for glyph in letters if not glyph.name.form.left)
    followers = (*(glyph.name.text for glyph in letters if not glyph.name.form.right), *blanks)
    return tuple(
        frozendict({(lasts[row], followers[column]): ValueRecord(x_placement=value, x_advance=value) for row, column in numpy.argwhere(kerns).tolist() for value in (int(kerns[row, column]),)})
        for kerns in (marked, bare - marked)
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
