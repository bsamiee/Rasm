"""What the pairs of a study show: how often a thing was told or wanted, and which judges err where the answer is known."""

from collections.abc import Iterable, Iterator, Mapping
from itertools import starmap

import msgspec

from rasm.mahak.comparisons.comparison import Comparison
from rasm.mahak.comparisons.pairs import Position, Role
from rasm.mahak.grades.calibration import Share
from rasm.mahak.judging.responses import Judgment, Preference
from rasm.mahak.rubric.attributes import CONTESTS, Discrimination
from rasm.mahak.views.frames import Side

# --- [TYPES] ----------------------------------------------------------------------------


class Choice(msgspec.Struct, frozen=True):
    """What one judge says of one pair both ways round: how soon it told the candidate from the other side, and which of them it wants.

    An answer that follows a side, or one it gives one way round alone, counts as not telling and as wanting neither.
    """

    told: Discrimination
    wanted: Side | None


class Contest(msgspec.Struct, frozen=True, kw_only=True):
    """The choices of all judges over the independent specimens of a study: those in which nobody told the candidate from a real thing, and those in which either side was wanted."""

    hidden: Share = Share(0.0, 0)
    wanted: Mapping[Side, Share] = {}

    @classmethod
    def of(cls, comparison: Comparison, choices: tuple[Choice, ...], /) -> "Contest":
        """Counts what was chosen, each specimen once whatever the number of its pairs and judges."""
        specimens = comparison.independent if choices else 0

        def among(held: Iterable[bool], /) -> Share:
            return Share(specimens * sum(held) / max(len(choices), 1), specimens)

        return cls(
            hidden=among(choice.told is Discrimination.NOT_AT_ALL for choice in choices) if comparison.real_reference else Share(0.0, 0),
            wanted={side: among(choice.wanted is side for choice in choices) for side in Side},
        )

    def unproven(self, comparison: Comparison, share: float, /) -> str:
        """Says what the choices do not show yet, empty once most real things of this kind could not be told from it, or a share of enough made ones was passed over for it."""
        own, other = (self.wanted.get(side, Share(0.0, 0)) for side in (Side.CANDIDATE, Side.REFERENCE))
        match comparison.real_reference:
            case True if not self.hidden.majority:
                return f"not told from the real thing in {self.hidden}, which does not show that most cannot be told"
            case False if own.of < CONTESTS or own.mean < share:
                neither = own.of - own.held - other.held
                return f"wanted in {own.held:.3g} of {own.of}, the made thing beside it in {other.held:.3g} and neither in {neither:.3g}. To stand beside a made thing takes {share * CONTESTS:.0f} of {CONTESTS}"
            case _:
                return ""


# --- [OPERATIONS] -----------------------------------------------------------------------


def choices(comparison: Comparison, preferences: Mapping[str, Preference], /) -> Iterator[Choice]:
    """Reads each test pair with its swap. One the judge has not answered both ways round is left out."""
    made, swaps = {pair.file: pair.made for pair in comparison.pairs}, {pair.twin: (pair.file,) for pair in comparison.pairs if pair.role is Role.SWAPPED}
    moments = tuple(Discrimination)

    def moment(choice: Preference, position: Position | None) -> Discrimination:
        return Discrimination.NOT_AT_ALL if choice.real is None or choice.real is position else choice.told

    def wanted(choice: Preference, position: Position | None) -> Side | None:
        return None if choice.wanted is None else Side.CANDIDATE if choice.wanted is position else Side.REFERENCE

    for files in ((pair.file, *swaps.get(pair.file, ())) for pair in comparison.pairs if pair.role is Role.TEST):
        if preferences.keys() >= set(files):
            rows = tuple((preferences[file], made[file]) for file in files)
            first, *others = starmap(wanted, rows)
            yield Choice(told=max(starmap(moment, rows), key=moments.index), wanted=first if all(other is first for other in others) else None)


# --- [CONTROLS]


def certain(comparison: Comparison, preferences: Mapping[str, Preference], /) -> frozenset[str]:
    """Names pairs of two real pictures in which a judge saw a made one."""
    real = {pair.file for pair in comparison.pairs if pair.role is Role.REFERENCE}
    return frozenset(file for file, held in preferences.items() if file in real and held.real is not None)


def doubts(comparison: Comparison, judgments: tuple[Judgment, ...], /) -> frozenset[str]:
    """Names the pairs of two real pictures in which every judge saw a made one, which speaks against the pictures and for the judges."""
    return frozenset.intersection(*(certain(comparison, judgment.preferences) for judgment in judgments)) if len(judgments) > 1 else frozenset()


def mistakes(comparison: Comparison, preferences: Mapping[str, Preference], doubted: frozenset[str], /) -> Iterator[str]:
    """Says what a judge got wrong on pairs whose answer is known.

    Its answers about the thing under study are no ground to drop it, as two things that look alike leave a judge
    nothing to go by. A spoiled copy stands on either side once, so whoever keeps to one side misses it.

    Yields:
        One reason for each kind of mistake.
    """
    spoiled = tuple((preferences.get(pair.file), pair.made) for pair in comparison.pairs if pair.role is Role.DEGRADED)
    missed = sum(choice is None or made in {choice.wanted, choice.real} or (choice.wanted is None and choice.real is None) for choice, made in spoiled)
    invented = certain(comparison, preferences) - doubted
    if missed:
        yield f"missed a plain loss in {missed} of {len(spoiled)} pairs"
    if invented:
        yield f"saw a made picture in {len(invented)} of {sum(pair.role is Role.REFERENCE for pair in comparison.pairs)} pairs of real ones"
