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

lazy from rasm.records.faults import Outcome
lazy from rasm.typography.compiled import CompiledFont
lazy from rasm.typography.corpora import Corpus
lazy from rasm.typography.drawing import measures
lazy from rasm.typography.faces import Face
lazy from rasm.typography.scripts.joining import JoiningType
lazy from rasm.typography.sources.glyphs import Glyph, Role, Side, Source
lazy from rasm.typography.sources.lookups import ChainedAdjustment, Context, PairAdjustment, ValueRecord
lazy from rasm.typography.sources.names import Form
lazy from rasm.typography.sources.outlines import Box, Outline

# --- [OPERATIONS] -----------------------------------------------------------------------


def spaced(source: Source, face: Face, original: CompiledFont, corpus: Corpus, /) -> Outcome[Source]:
    """Sets the word spaces from the original's shaped prose, kerns the letters that end a part, and widens a space under a mark wider than it.

    Returns:
        Ok(source), `ABSENT` for a face without a drawn stem.
    """

    def kerned(stem: Box, scale: Transform, /) -> Source:
        width = _word_space(source, face, original, corpus, scale.xx)
        blanks = _blanks(source, face)
        spaced = source.replaced(
            *(copy.replace(glyph, advance=width, anchors=tuple(copy.replace(anchor, x=width / 2) for anchor in glyph.anchors)) for name in blanks for glyph in (source.named[name],))
        )
        kern = frozendict(kern=frozendict[tuple[str, str], bool]())
        inherited = (
            msgspec.structs.replace(lookup, features=features)
            for lookup in source.lookups
            if (features := frozendict({tag: systems for tag, systems in lookup.features.items() if not isinstance(lookup, PairAdjustment) or tag not in kern}))
        )
        pairs = _pairs(source, face, stem, blanks, width)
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
                *((PairAdjustment(features=kern, flags=LOOKUP_FLAG_IGNORE_MARKS, values=pairs),) if pairs else ()),
                *((ChainedAdjustment(features=kern, rules=widened),) if widened else ()),
            ),
        )

    return measures.placement(source, original, face.script.stem).map(lambda placed: kerned(placed[1], placed[2]))


def _word_space(source: Source, face: Face, original: CompiledFont, corpus: Corpus, scale: float, /) -> float:
    """Word space at the face's ratio of the median gap inside words, held to its band and corrected by the bearings the original adds between words."""
    proportions, script = face.proportions, face.script
    space = original.encoded.get(script.spaces[0])
    body = 0.25 * original.outline(original.encoded[script.stem]).area
    runs = tuple(original.shaped(line, language=language) for language, lines in corpus.prose.items() for line in lines)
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


def _pairs(source: Source, face: Face, stem: Box, blanks: tuple[str, ...], width: float, /) -> frozendict[tuple[str, str], ValueRecord]:
    """Kerning of each letter and ligature that joins nothing after it to the median gap after upright letters, kept the clearance off the next part's first two letters and the next word's first and tightened no further than the clearance between their vowels."""
    proportions, script = face.proportions, face.script
    letters = tuple(
        drawn
        for glyph in (*source.by_role(Role.LETTER), *source.by_role(Role.LIGATURE))
        if not (glyph.role is Role.LETTER and JoiningType.of(glyph.name.codes[0]) is JoiningType.CAUSING) and (drawn := source.drawn(glyph.name.text)).outline
    )
    vowels = tuple(*measures.vowels(source, script, side) for side in Side)
    outlines = tuple((glyph.outline, glyph.outline | measures.seated(glyph, vowels) if glyph.name.form is not Form.MEDI else Outline()) for glyph in letters)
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
    eased = numpy.where(numpy.abs(short) > proportions.kern_tolerance * source.upem, numpy.maximum(short, numpy.minimum(carried, 0.0)), 0.0)
    before_space = numpy.ceil(clear.max(axis=1, initial=width) - width)
    kerns = numpy.concatenate(
        (numpy.where(facing, numpy.ceil(numpy.maximum(eased, numpy.maximum(clear, following))), 0.0), numpy.broadcast_to(before_space[:, None], (len(before_space), len(blanks)))), axis=1
    )
    lasts = tuple(glyph.name.text for glyph in letters if not glyph.name.form.left)
    followers = (*(glyph.name.text for glyph in letters if not glyph.name.form.right), *blanks)
    return frozendict({(lasts[row], followers[column]): ValueRecord(x_placement=value, x_advance=value) for row, column in numpy.argwhere(kerns).tolist() for value in (int(kerns[row, column]),)})


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
