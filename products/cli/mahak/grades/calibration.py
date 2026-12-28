"""The scale a judge showed on real originals, untouched and with a measured loss, and how far a count can be trusted."""

from collections.abc import Callable, Iterable, Iterator, Mapping
from itertools import combinations
import math
import statistics
from typing import Final, override, Self

import msgspec
from scipy import stats

from rasm.mahak.judging.responses import Usage
from rasm.mahak.rubric.attributes import Attribute, Discrimination, PASS
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.captures import Anchor
from rasm.mahak.views.frames import Side
from rasm.mahak.views.matching import worded
from rasm.records.iterables import grouped

# --- [VALUES] ---------------------------------------------------------------------------

CONFIDENCE: Final = 0.95
PLAIN: Final = 4.0

# --- [TYPES] ----------------------------------------------------------------------------


class Share(msgspec.Struct, frozen=True):
    """How many of some independent specimens showed one thing, a specimen shown several times counting by its mean."""

    held: float
    of: int

    @classmethod
    def among(cls, specimens: Iterable[Iterable[float]], /) -> Self:
        """Counts each specimen once, whatever the number of its pictures and judges."""
        means = tuple(statistics.fmean(marks) for marks in map(tuple, specimens) if marks)
        return cls(held=math.fsum(means), of=len(means))

    @property
    def mean(self) -> float:
        """The share observed, 0 without a specimen."""
        return self.held / self.of if self.of else 0.0

    @property
    def least(self) -> float:
        """The exact lower bound of the true share at 95 percent confidence (Clopper and Pearson)."""
        return float(stats.beta.ppf(1.0 - CONFIDENCE, self.held, self.of - self.held + 1.0)) if self.held > 0.0 else 0.0

    @property
    def majority(self) -> bool:
        """Whether more than half of all such specimens would show the thing, which an even split gives in fewer than 1 of 20 tries."""
        return self.least > 0.5

    @override
    def __str__(self) -> str:
        """The count with the share of all such specimens it proves."""
        return f"{self.held:.3g} of {self.of} (at least {self.least:.0%} of all)"


class Scores(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """What one judge gave both blind sides of a study, with the model that answered.

    `told` and `wanted` count its pairs by what it said both ways round. `original` is the mean rating of the hidden
    photograph, `repeat` the root mean square change of a rating asked again and `fallen` the blind marks the judge did
    not find again beside the reference. `aside` says why it does not count, and `lacking` is how many blind questions
    it has not answered.
    """

    model: str
    candidate: Mapping[Attribute, float] = {}
    reference: Mapping[Attribute, float] = {}
    told: Mapping[Discrimination, int] = {}
    wanted: Mapping[Side, int] = {}
    original: float | None = None
    repeat: float | None = None
    substance: str = ""
    aside: str = ""
    lacking: int = 0
    fallen: tuple[str, ...] = ()
    usage: Usage = Usage()


class Calibration(msgspec.Struct, frozen=True, kw_only=True):
    """The scale of one judge on one model in one medium, read from what it gave real originals and the same originals with a known loss."""

    medium: Medium
    judge: str
    model: str
    originals: frozenset[str]
    attributes: frozenset[Attribute]
    kept: Share
    withheld: Share
    ordered: Share
    center: float
    spread: float

    @classmethod
    def of(cls, medium: Medium, judge: str, sittings: Iterable[tuple[Anchor, Scores]], /) -> "Calibration | None":
        """Reads the sittings of one judge, oldest first, a later one replacing an earlier one on the same step, and counts each original once.

        Returns:
            The scale, or nothing below two originals, which show no spread.
        """
        steps = {(anchor.original, anchor.loss, anchor.difference): (anchor, scores) for anchor, scores in sittings}
        ordered = sorted(steps.values(), key=lambda step: (step[0].original, step[0].loss, step[0].difference))
        ladders = tuple(grouped((anchor.original, (anchor, scores)) for anchor, scores in ordered).values())
        levels = tuple(scores.original for ladder in ladders for _, scores in ladder if scores.original is not None)

        def given(anchor: Anchor, scores: Scores, /) -> float | None:
            return min((scores.candidate[attribute] for attribute in anchor.attributes if attribute in scores.candidate), default=None)

        def counted(marked: Callable[[tuple[tuple[Anchor, float], ...]], Iterable[float]], /) -> Share:
            return Share.among(marked(tuple((anchor, score) for anchor, scores in ladder if (score := given(anchor, scores)) is not None)) for ladder in ladders)

        return (
            None
            if len(ladders) < 2 or len(levels) < 2
            else cls(
                medium=medium,
                judge=judge,
                model=next(scores.model for _, scores in steps.values()),
                originals=frozenset(anchor.original for anchor, _ in steps.values()),
                attributes=frozenset(attribute for anchor, scores in steps.values() for attribute in anchor.attributes if attribute in scores.candidate),
                kept=counted(lambda ladder: (float(score >= PASS) for anchor, score in ladder if anchor.difference == 0.0)),
                withheld=counted(lambda ladder: (float(score < PASS) for anchor, score in ladder if anchor.difference >= PLAIN)),
                ordered=counted(
                    lambda ladder: (
                        float(finer > coarser) + 0.5 * float(finer == coarser)
                        for (less, finer), (more, coarser) in combinations(ladder, 2)
                        if less.loss == more.loss and more.difference - less.difference >= 1.0
                    )
                ),
                center=statistics.fmean(levels),
                spread=statistics.stdev(levels),
            )
        )

    @property
    def doubts(self) -> tuple[str, ...]:
        """Why a 9.5 of this judge does not yet mean what the scale says, empty once it does."""
        claims = ((self.kept, f"gives untouched originals {PASS:g}"), (self.withheld, f"withholds {PASS:g} from a plain loss"), (self.ordered, "puts losses in the order of their size"))
        return tuple(f"{claim} in only {share}" for share, claim in claims if not share.majority)

    def uncovered(self, scores: Scores, /) -> Iterator[str]:
        """Says why the scale does not yet cover what its judge gave in a study."""
        yield from self.doubts
        untested = scores.candidate.keys() - self.attributes
        if untested:
            yield f"was never shown a known loss of {worded(untested)}"
        if scores.original is not None and abs(scores.original - self.center) > self.reach:
            yield f"gives this photograph {scores.original:.1f} and the originals {self.center:.1f} ± {self.reach:.1f}"

    @property
    def reach(self) -> float:
        """How far one more sitting can fall from the center at 95 percent confidence on either side."""
        return float(stats.t.ppf(0.5 + CONFIDENCE / 2.0, len(self.originals) - 1)) * self.spread * math.sqrt(1.0 + 1.0 / len(self.originals))

    @override
    def __str__(self) -> str:
        """Whether the scale is settled, with the counts behind it."""
        return (
            f"{self.medium}  {self.judge}{f' on {self.model}' if self.model != self.judge else ''}  {'open' if self.doubts else 'settled'}  originals kept {self.kept}  plain losses withheld {self.withheld}  "
            f"order {self.ordered}  originals {self.center:.2f} ± {self.reach:.2f}  tested on {worded(self.attributes)}"
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def margin(scales: Iterable[Calibration], /) -> float | None:
    """How far an overall grade of these judges together can lie above the true one at 95 percent confidence, unknown without a scale."""
    held = tuple(scales)
    return float(stats.t.ppf(CONFIDENCE, min(len(scale.originals) for scale in held) - 1)) * math.hypot(*(scale.spread for scale in held)) / len(held) if held else None
