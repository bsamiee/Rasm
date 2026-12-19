"""Spacing: the word space from the gap ratio over the original's shaped words, widened under a mark it carries, and `kern` pairs holding every letter and ligature that ends a part, across a joining break or ZWNJ, to the median inside gap."""

from typing import Annotated
lazy import copy
lazy from functools import reduce
lazy from itertools import groupby, pairwise
lazy import math

import msgspec
lazy from expression import Error, Ok
lazy from fontTools.misc.roundTools import otRound
lazy from fontTools.otlLib.builder import LOOKUP_FLAG_IGNORE_MARKS
lazy import numpy
lazy from scipy.ndimage import maximum_filter1d

lazy from rasm.records.faults import Outcome

from ..faces.declaration import Band, Em, Ratio, Script
from . import measures
lazy from ..faces.glyphs import Glyph, Letter, Ligature, Mark, Side, Source
lazy from ..faces.joining import Joining
lazy from ..faces.layout import Adjustment, Chain, Lifts, Pairs
lazy from ..faces.names import Form
lazy from ..outlines import measure, paths
lazy from ..shaping.corpus import Corpus
lazy from ..shaping.runs import Binary

# --- [MODELS] ---------------------------------------------------------------------------


class Spacing(measures.Rule, frozen=True, kw_only=True):
    """Word space at the ratio of the inside gap in a band, and `kern` pairs holding each part-ending letter within a tolerance of the gap after standing letters, the floor off the next part's first two letters and the next word's first, tightened no further than the floor between their vowels."""

    script: Script
    ratio: Ratio
    band: Band
    tolerance: Em = 0.03
    floor: Em
    rows: Annotated[int, msgspec.Meta(gt=0)] = 32

    def applied(self, source: Source, /, *, original: Binary, corpus: Corpus, **_: object) -> Outcome[Source]:
        """Sets the word spaces and the glyphs drawn as them to the gap ratio times the inside gap within a band, their anchors over the middle, and kerns non-joining tails to the median gap after standing letters.

        Returns:
            Ok(spaced source with its kerning), `ABSENT` for a face without a drawn stem.
        """
        script = self.script
        match measures.placement(source, original, script.stem):
            case Ok((_, stem, move)):
                space = original.encoded.get(script.spaces[0])
                body = 0.25 * paths.area(original.outline(original.encoded[script.stem]))
                runs = tuple(original.shaped(line, language=language) for language, lines in corpus.prose.items() for line in lines)
                words = tuple(
                    tuple(
                        paths.union(*(contours for placed, contours in group if placed.glyph not in original.marks))
                        for is_space, group in groupby(zip(run.placed, original.drawn(run), strict=True), key=lambda pair: pair[0].glyph == space)
                        if not is_space
                    )
                    for run in runs
                )
                bodies = tuple(
                    tuple(
                        piece
                        for piece, _ in sorted(
                            ((piece, box) for piece in paths.pieces(word) if paths.area(piece) >= body for box in (paths.bounds(piece),) if box), key=lambda held: msgspec.structs.astuple(held[1])
                        )
                    )
                    for line in words
                    for word in line
                )
                measured = (
                    *(measures.middle(tuple(distance for row in rows for left, right in pairwise(row) if 0 < (distance := measure.gap(left, right)) < math.inf)) for rows in (bodies, words)),
                    next((placed.advance for run in runs for placed in run.placed if placed.glyph == space), 0.0),
                )
                inside, across, advance = (move.xx * value / source.upm for value in measured)
                width = source.upm * (min(max(self.ratio * inside, self.band[0]), self.band[1]) - (across - advance) if across else self.band[0])

                def blank(glyph: Glyph, /) -> bool:
                    return not glyph.codes.isdisjoint(script.spaces) or (len(glyph.components) == 1 and blank(source.named[glyph.components[0].name]))

                blanks = tuple(sorted(name for name, glyph in source.named.items() if blank(glyph) and source.bounds(name) is None))
                letters = tuple(
                    drawn
                    for glyph in (*source.by_role(Letter), *source.by_role(Ligature))
                    if not (isinstance(glyph.role, Letter) and glyph.role.joining is Joining.CAUSING) and (drawn := source.drawn(glyph.name.text)).contours
                )
                vowels = tuple(*measures.vowels(source, script.recipes, side) for side in Side)
                outlines = tuple((glyph.contours, paths.union(glyph.contours, measures.seated(glyph, vowels)) if glyph.name.form is not Form.MEDI else ()) for glyph in letters)
                frame = reduce(paths.Box.__or__, tuple(box for pair in outlines for outline in pair if (box := paths.bounds(outline))) or (stem,))
                strips = frame.strips(self.rows, axis=1)
                starts, ends = (
                    numpy
                    .array(
                        [
                            (box.xmin, box.xmax - glyph.advance) if (box := paths.bounds(paths.strip(outline, strip.ymin, strip.ymax, axis=1))) else (math.inf, -math.inf)
                            for glyph, pair in zip(letters, outlines, strict=True)
                            for outline in pair
                            for strip in strips
                        ],
                        dtype=numpy.float64,
                    )
                    .reshape(-1, 2, self.rows, 2)
                    .transpose(3, 1, 0, 2)
                )
                left, right, standing = numpy.array([(glyph.name.form.left, glyph.name.form.right, glyph.name.codes[0] in script.standing) for glyph in letters], dtype=numpy.bool).reshape(-1, 3).T
                floor, above = self.floor * source.upm, sum(strip.ymin < 0 for strip in strips)
                reach = maximum_filter1d(ends, 2 * math.ceil(floor / (frame.height / self.rows or math.inf)) + 1, mode="constant", cval=-math.inf)
                clear, carried = ((floor - starts[index, ~left][:, None] + reach[index, ~right]).max(axis=2) for index in (0, 1))
                following = (floor - starts[0, ~left] + reach[0, right].max(axis=0, initial=-math.inf)).max(axis=1)[:, None] - numpy.where(left, [glyph.advance for glyph in letters], math.inf)[~right]
                gaps = (starts[0, ~left][:, None, above:] - ends[0, ~right][:, above:]).min(axis=2, initial=math.inf)
                facing = numpy.isfinite(gaps)
                short = measures.middle(tuple(gaps[facing & standing[~left, None]].tolist())) - gaps
                eased = numpy.where(numpy.abs(short) > self.tolerance * source.upm, numpy.maximum(short, numpy.minimum(carried, 0.0)), 0.0)
                kerns = numpy.column_stack((
                    numpy.where(facing, numpy.ceil(numpy.maximum(eased, numpy.maximum(clear, following))), 0.0),
                    *[numpy.ceil(clear.max(axis=1, initial=width) - width)] * len(blanks),
                ))
                tails = tuple(glyph.name.text for glyph in letters if not glyph.name.form.left)
                followers = (*(glyph.name.text for glyph in letters if not glyph.name.form.right), *blanks)
                kern = frozendict(kern=frozendict[tuple[str, str], bool]())
                return Ok(
                    copy.replace(
                        source.replaced(
                            *(copy.replace(glyph, advance=width, anchors=tuple(copy.replace(anchor, x=width / 2) for anchor in glyph.anchors)) for name in blanks for glyph in (source.named[name],))
                        ),
                        lookups=(
                            *(
                                msgspec.structs.replace(lookup, features=features)
                                for lookup in source.lookups
                                for features in (frozendict({tag: systems for tag, systems in lookup.features.items() if not isinstance(lookup, Pairs) or tag not in kern}),)
                                if features
                            ),
                            *(
                                Pairs(features=kern, flags=LOOKUP_FLAG_IGNORE_MARKS, values=values)
                                for values in (
                                    frozendict({
                                        (tails[row], followers[column]): Adjustment(dx=value, advance=value) for row, column in numpy.argwhere(kerns).tolist() for value in (int(kerns[row, column]),)
                                    }),
                                )
                                if values
                            ),
                            *(
                                Lifts(features=kern, rules=rules)
                                for rules in (
                                    tuple(
                                        Chain(input=((blanks, Adjustment(dx=otRound(grow / 2), advance=otRound(grow))), ((glyph.name.text,), None)))
                                        for glyph in source.by_role(Mark)
                                        for rect in (source.bounds(glyph.name.text),)
                                        if rect is not None
                                        for grow in (rect[2] - rect[0] + 2 * floor - width,)
                                        if blanks and grow > 0
                                    ),
                                )
                                if rules
                            ),
                        ),
                    )
                )
            case Error() as refused:
                return refused


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Spacing"]
