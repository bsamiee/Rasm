"""The scale a judge showed on real originals, untouched and with a measured loss, and how far a count can be trusted."""

from collections.abc import Iterable, Mapping
from itertools import combinations
import math
import statistics
from typing import Final, override, Self

import msgspec
import numpy
from scipy import stats

from rasm.mahak.judging.panels import Judgment
from rasm.mahak.rubric.attributes import Attribute, PASS
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.sources import Anchor
from rasm.mahak.views.matching import worded
from rasm.records.iterables import grouped

# --- [VALUES] ---------------------------------------------------------------------------

CONFIDENCE: Final = 0.95
_PLAIN: Final = 4.0

# --- [TYPES] ----------------------------------------------------------------------------


class Share(msgspec.Struct, frozen=True):
    """How many of some independent specimens showed one thing, a specimen shown several times counting by its mean."""

    held: float
    of: int

    @classmethod
    def among(cls, specimens: Iterable[Iterable[bool | float]], /) -> Self:
        """Counts each specimen once, whatever the number of its pictures and judges."""
        means = tuple(statistics.fmean(marks) for marks in map(tuple, specimens) if marks)
        return cls(held=math.fsum(means), of=len(means))

    @property
    def mean(self) -> float:
        """The share observed, 0 without a specimen."""
        return self.held / max(self.of, 1)

    @property
    def least(self) -> float:
        """The exact lower bound of the true share at 95 percent confidence (Clopper and Pearson)."""
        return float(numpy.nan_to_num(stats.beta.ppf(1.0 - CONFIDENCE, self.held, self.of - self.held + 1.0)))

    @property
    def majority(self) -> bool:
        """Whether more than half of all such specimens would show the thing, which an even split gives in fewer than 1 of 20 tries."""
        return self.least > 0.5

    @override
    def __str__(self) -> str:
        """The count with the share of all such specimens it proves."""
        return f"{self.held:.3g} of {self.of} (at least {self.least:.0%} of all)"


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
    def of(cls, medium: Medium, judge: str, model: str, sittings: Iterable[tuple[Anchor, Mapping[Attribute, float], float]], /) -> Self:
        """Reads what a judge gave each step of two originals or more, and the photograph beside it, oldest first. A later sitting replaces an earlier one on the same step, and each original counts once."""
        steps = {(anchor.original, anchor.loss, anchor.difference): (anchor, given, original) for anchor, given, original in sittings}
        rated = tuple((anchor, {item: given[item] for item in anchor.attributes if item in given}) for _, (anchor, given, _) in sorted(steps.items(), key=lambda step: step[0]))
        ladders = grouped((anchor.original, (anchor, min(given.values()))) for anchor, given in rated if given).values()
        levels = tuple(original for _, _, original in steps.values())
        return cls(
            medium=medium,
            judge=judge,
            model=model,
            originals=frozenset(anchor.original for anchor, _ in rated),
            attributes=frozenset(item for _, given in rated for item in given),
            kept=Share.among([score >= PASS for anchor, score in ladder if anchor.difference == 0.0] for ladder in ladders),
            withheld=Share.among([score < PASS for anchor, score in ladder if anchor.difference >= _PLAIN] for ladder in ladders),
            ordered=Share.among(
                [((finer > coarser) + (finer >= coarser)) / 2.0 for (less, finer), (more, coarser) in combinations(ladder, 2) if less.loss == more.loss and more.difference - less.difference >= 1.0]
                for ladder in ladders
            ),
            center=statistics.fmean(levels),
            spread=statistics.stdev(levels),
        )

    @property
    def doubts(self) -> tuple[str, ...]:
        """Why a 9.5 of this judge does not yet mean what the scale says, empty once it does."""
        claims = ((self.kept, f"gives untouched originals {PASS:g}"), (self.withheld, f"withholds {PASS:g} from a plain loss"), (self.ordered, "puts losses in the order of their size"))
        return tuple(f"{claim} in only {share}" for share, claim in claims if not share.majority)

    def uncovered(self, judgment: Judgment, /) -> tuple[str, ...]:
        """Says why the scale does not yet cover what its judge gave in a study."""
        untested, original = judgment.candidate.keys() - self.attributes, self.center if judgment.original is None else judgment.original
        gaps = (
            (bool(untested), f"was never shown a known loss of {worded(untested)}"),
            (abs(original - self.center) > self.reach, f"gives this photograph {original:.1f} and the originals {self.center:.1f} ± {self.reach:.1f}"),
        )
        return (*self.doubts, *(said for applies, said in gaps if applies))

    @property
    def reach(self) -> float:
        """How far one more sitting can fall from the center at 95 percent confidence on either side."""
        return float(stats.t.ppf(0.5 + CONFIDENCE / 2.0, len(self.originals) - 1)) * self.spread * math.sqrt(1.0 + 1.0 / len(self.originals))

    @override
    def __str__(self) -> str:
        """Whether the scale is settled, with the counts behind it."""
        called = " on ".join(dict.fromkeys((self.judge, self.model)))
        return (
            f"{self.medium}  {called}  {'open' if self.doubts else 'settled'}  originals kept {self.kept}  plain losses withheld {self.withheld}  "
            f"order {self.ordered}  originals {self.center:.2f} ± {self.reach:.2f}  tested on {worded(self.attributes)}"
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def margin(scales: tuple[Calibration, ...], /) -> float:
    """How far an overall grade of one judge or more together can lie above the true one at 95 percent confidence."""
    return float(stats.t.ppf(CONFIDENCE, min(len(scale.originals) for scale in scales) - 1)) * math.hypot(*(scale.spread for scale in scales)) / len(scales)
