"""Grades from blind judgments: which judges count, what their answers show together, and the evidence that lets a grade pass."""

from collections.abc import Iterable, Iterator, Mapping
from datetime import datetime
from functools import cached_property
from itertools import chain
import math
import re
import statistics
from typing import Final

import msgspec

from rasm.mahak.comparisons.comparison import Comparison
from rasm.mahak.comparisons.pairs import Role
from rasm.mahak.grades.calibration import Calibration, margin, Scores, Share
from rasm.mahak.grades.findings import fallen, findings
from rasm.mahak.grades.record import Grade, scales
from rasm.mahak.judging.responses import Judgment, Rating
from rasm.mahak.judging.sessions import rubric
from rasm.mahak.rubric.attributes import Attribute, CONTESTS, Discrimination, FEWEST, FLOOR, HALVES, overall, PASS, UNNAMED
from rasm.mahak.subjects.captures import Provenance
from rasm.mahak.views.frames import Side
from rasm.mahak.views.matching import worded

# --- [VALUES] ---------------------------------------------------------------------------

_SHARE: Final = 0.75
_MOVING: Final[Mapping[str, float]] = {"drift": 0.03, "flicker": 0.01}

# --- [TYPES] ----------------------------------------------------------------------------

type Choice = tuple[Discrimination, Side | None]


class Decision(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """What the judges of one comparison decide together, from all they answered and the grades given before it.

    Judges with a settled scale decide alone once a medium has enough of them. Until then every judge without a mistake
    counts, and the grade stays provisional. A study that calibrates judges drops nobody and passes nothing.
    """

    comparison: Comparison
    judgments: tuple[Judgment, ...]
    history: tuple[Grade, ...] = ()

    @property
    def alone(self) -> bool:
        """Whether the study grades a thing, and calibrates no judge."""
        return self.comparison.anchor is None

    # --- [JUDGES]

    @cached_property
    def whole(self) -> tuple[Judgment, ...]:
        """The judges who have answered every blind question."""
        return tuple(judgment for judgment in self.judgments if judgment.ratings and not judgment.lacking)

    @cached_property
    def choices(self) -> Mapping[str, tuple[Choice, ...]]:
        """How soon each judge told the candidate from the other side of a pair, and which of them it wants, over every pair it answered both ways round.

        An answer that follows a side, or one it gives one way round alone, counts as not telling and as wanting neither.
        """
        swaps, moments = {pair.twin: pair for pair in self.comparison.pairs if pair.role is Role.SWAPPED}, tuple(Discrimination)
        shown = tuple((pair, *((swaps[pair.file],) if pair.file in swaps else ())) for pair in self.comparison.pairs if pair.role is Role.TEST)

        def chosen(judgment: Judgment, /) -> Iterator[Choice]:
            for pairs in shown:
                if judgment.preferences.keys() >= {pair.file for pair in pairs}:
                    rows = tuple((judgment.preferences[pair.file], pair.made) for pair in pairs)
                    told = max((Discrimination.NOT_AT_ALL if held.real in {None, made} else held.told for held, made in rows), key=moments.index)
                    wanted = {None if held.wanted is None else Side.CANDIDATE if held.wanted is made else Side.REFERENCE for held, made in rows}
                    yield told, wanted.pop() if len(wanted) == 1 else None

        return {judgment.judge: tuple(chosen(judgment)) for judgment in self.judgments}

    @cached_property
    def controls(self) -> frozenset[str]:
        """The pairs that show two real pictures."""
        return frozenset(pair.file for pair in self.comparison.pairs if pair.role is Role.REFERENCE)

    def invented(self, judgment: Judgment, /) -> frozenset[str]:
        """The pairs of two real pictures in which a judge saw a made one."""
        return frozenset(file for file, held in judgment.preferences.items() if file in self.controls and held.real is not None)

    @cached_property
    def doubted(self) -> frozenset[str]:
        """Those in which every judge did, which speaks against the pictures and for the judges."""
        return frozenset.intersection(*map(self.invented, self.whole)) if len(self.whole) > 1 else frozenset()

    @cached_property
    def aside(self) -> Mapping[str, str]:
        """The judges that do not count, each with the reason: a second name for one model, or a mistake on a pair whose answer is known.

        Its answers about the thing under study are no ground to drop a judge, as two things that look alike leave it
        nothing to go by. A spoiled copy stands on either side once, so whoever keeps to one side misses it.
        """
        spoiled = tuple(pair for pair in self.comparison.pairs if pair.role is Role.DEGRADED)

        def why(nth: int, judgment: Judgment, /) -> str:
            twin = next((other.judge for other in self.whole[:nth] if not judgment.models.isdisjoint(other.models)), None)
            answers = tuple((judgment.preferences.get(pair.file), pair.made) for pair in spoiled)
            missed = sum(held is None or made in {held.wanted, held.real} or (held.wanted is None and held.real is None) for held, made in answers)
            invented = len(self.invented(judgment) - self.doubted)
            mistakes = (
                (twin is not None, f"same model as {twin}"),
                (missed > 0, f"missed a plain loss in {missed} of {len(spoiled)} pairs"),
                (invented > 0, f"saw a made picture in {invented} of {len(self.controls)} pairs of real ones"),
            )
            return "; ".join(reason for applies, reason in mistakes if applies)

        return {judgment.judge: reason for nth, judgment in enumerate(self.whole) if self.alone and (reason := why(nth, judgment))}

    @cached_property
    def scores(self) -> Mapping[str, Scores]:
        """What each judge gave both sides, with its view of the hidden photograph and of the pictures it saw twice."""
        real = self.comparison.real_reference

        def weakest(ratings: tuple[Rating, ...], /) -> Mapping[Attribute, float]:
            """Keeps the lowest score of each attribute, as a thing is believed no longer than its worst view."""
            return {item: min(given) for item in Attribute if (given := tuple(score for rating in ratings if rating.attribute is item and (score := rating.score) is not None))}

        def scored(judgment: Judgment, chosen: tuple[Choice, ...], /) -> Scores:
            originals = tuple(score for rating in judgment.reference if (score := rating.score) is not None) if real else ()
            return Scores(
                model=judgment.model,
                candidate=weakest(judgment.ratings),
                reference=weakest(judgment.reference),
                told={moment: count for moment in Discrimination if real and (count := sum(told is moment for told, _ in chosen))},
                wanted={side: count for side in Side if (count := sum(wanted is side for _, wanted in chosen))},
                original=statistics.fmean(originals) if originals else None,
                repeat=math.sqrt(statistics.fmean(move * move for move in judgment.moves)) if judgment.moves else None,
                substance=self.called(judgment, Side.CANDIDATE) or "",
                aside=self.aside.get(judgment.judge, ""),
                lacking=judgment.lacking,
                fallen=fallen(self.comparison, judgment),
                usage=judgment.usage,
            )

        return {judgment.judge: scored(judgment, self.choices[judgment.judge]) for judgment in self.judgments}

    @cached_property
    def scales(self) -> Mapping[str, Calibration]:
        """The scale of each judge that has one, read from studies of originals that show nothing this one does, or else as this study was graded by it on another machine."""
        medium, words, shown = self.comparison.medium, rubric(self.comparison.medium), _traces((frame.source for frame in self.comparison.frames), self.comparison.origins)
        apart = (old for old in self.history if old.medium is medium and old.study != self.comparison.study and shown.isdisjoint(_traces(old.samples, old.origins)))
        own = (old.calibrations for old in self.history if (old.study, old.digest, old.rubric) == (self.comparison.study, self.comparison.digest, words))
        held = {(medium, judge, scale.model): scale for earlier in own for judge, scale in earlier.items()} | scales(apart) if self.alone else {}
        return {judge: scale for judge, scores in self.scores.items() if (scale := held.get((medium, judge, scores.model))) is not None}

    @cached_property
    def uncovered(self) -> Mapping[str, tuple[str, ...]]:
        """Why the scale of each judge without a mistake does not yet cover what it gave, empty for one whose scale is settled."""
        missing = (f"has no settled scale for {self.comparison.medium}",)
        names = tuple(judgment.judge for judgment in self.whole if judgment.judge not in self.aside)
        return {judge: tuple(self.scales[judge].uncovered(self.scores[judge])) if judge in self.scales else missing for judge in names}

    @cached_property
    def counted(self) -> tuple[Judgment, ...]:
        """The judges a grade is taken from."""
        reliable = tuple(judgment for judgment in self.whole if judgment.judge in self.uncovered)
        settled = tuple(judgment for judgment in reliable if not self.uncovered[judgment.judge])
        return settled if len(settled) >= self.comparison.medium.judges else reliable

    # --- [EVIDENCE]

    @cached_property
    def given(self) -> Mapping[Attribute, tuple[float, ...]]:
        """What the judges that count gave each attribute, the lowest first, nothing for one none of them saw."""
        rows = tuple(self.scores[judgment.judge].candidate for judgment in self.counted)
        return {item: tuple(sorted(row[item] for row in rows if item in row)) for item in Attribute}

    @cached_property
    def chosen(self) -> tuple[Choice, ...]:
        """Every choice of the judges that count."""
        return tuple(chain.from_iterable(self.choices[judgment.judge] for judgment in self.counted))

    def among(self, held: Iterable[bool], /) -> Share:
        """Counts what was chosen over the independent specimens, each once whatever the number of its pairs and judges."""
        specimens = self.comparison.independent if self.chosen else 0
        return Share(specimens * sum(held) / max(len(self.chosen), 1), specimens)

    @property
    def hidden(self) -> Share:
        """The specimens in which nobody told the candidate from a real thing."""
        return self.among(told is Discrimination.NOT_AT_ALL for told, _ in self.chosen) if self.comparison.real_reference else Share(0.0, 0)

    @property
    def wanted(self) -> Mapping[Side, Share]:
        """The specimens in which either side was wanted."""
        return {side: self.among(wanted is side for _, wanted in self.chosen) for side in Side}

    def called(self, judgment: Judgment, side: Side, /) -> str | None:
        """The substance a judge named on one side without knowing the subject."""
        return next((held.substance for file, held in judgment.recognitions.items() if self.comparison.pictures[file].side is side), None)

    @property
    def caps(self) -> Mapping[str, float]:
        """Each reason that caps the grade, with the highest grade it leaves."""

        def family(name: str, /) -> bool:
            said = set(re.findall(r"\w+", name.casefold()))
            return any(set(re.findall(r"\w+", kind.casefold())) <= said for kind in self.comparison.families if kind.strip())

        real = self.comparison.real_reference
        named = tuple((self.called(judgment, Side.CANDIDATE), self.called(judgment, Side.REFERENCE)) for judgment in self.counted if real)
        called = tuple(own for own, other in named if own is not None and other is not None and family(other))
        strange = tuple(name for name in called if not family(name))
        total, soon = len(self.chosen) if real else 0, sum(told is Discrimination.AT_ONCE for told, _ in self.chosen)
        late = sum(told is not Discrimination.NOT_AT_ALL for told, _ in self.chosen)
        reasons = (
            (len(called) >= 2 and 2 * len(strange) > len(called), f"called {', '.join(sorted(set(strange)))} by {len(strange)} of {len(called)}", UNNAMED),
            (total > 0 and soon >= _SHARE * total, f"told at once in {soon} of {total} pairs", Discrimination.AT_ONCE.leaves),
            (late >= _SHARE * total > soon, f"told in {late} of {total} pairs", Discrimination.AFTER_A_LOOK.leaves),
        )
        return {reason: limit for applies, reason, limit in reasons if applies}

    def unfinished(self) -> Iterator[str]:
        """Says what each judge still has to answer and where, or why it does not count."""
        for judgment in self.judgments:
            asked, why = judgment.usage.questions + judgment.lacking, f": {'; '.join(judgment.refusals)}" if judgment.refusals else ""
            if judgment.lacking and judgment.folder:
                yield f"{judgment.judge} has answered {judgment.usage.questions} of {asked} questions, and the rest wait in {judgment.folder}{why}"
            elif judgment.lacking:
                yield f"{judgment.judge} gave no answer to {judgment.lacking} of {asked} questions{why}"
            elif judgment.judge in self.aside:
                yield f"{judgment.judge} does not count: {self.aside[judgment.judge]}"

    def lacking(self) -> Iterator[str]:
        """Names the evidence a complete grade still needs, what earlier studies of the same two things hold against this one, so that nobody asks again until the answer pleases, and what the choices do not show yet.

        A study that gave these pictures less than a pass stands until it is resumed or the thing is changed, and a
        judge who counted in this study stays in it. The choices are enough once most real things of this kind could not
        be told from it, or a share of enough made ones was passed over for it. Pairs that show too few samples for
        either are named by the comparison.

        Yields:
            One line for each.
        """
        comparison, judges, least, settled = self.comparison, len(self.counted), self.comparison.medium.judges, self.comparison.coverage.settled
        real, own, other = comparison.real_reference, self.wanted[Side.CANDIDATE], self.wanted[Side.REFERENCE]
        few = tuple(item for item, scores in self.given.items() if item in settled and len(scores) < least)
        unopposed = tuple(item for item in settled if sum(item in self.scores[judgment.judge].reference for judgment in self.counted) < least)
        apart = tuple(item for item, scores in self.given.items() if len(scores) == 2 and (scores[-1] - scores[0] > 0.5 if scores[-1] < HALVES else scores[0] != scores[-1]))
        requirements = (
            (len(comparison.sources) > 1 and len(set(comparison.sources.values())) == 1, "two different things, as both sides hold the same pictures"),
            (judges < least, f"{least} independent judges, each a person or another model, and {judges} of them so far"),
            (judges >= least and bool(few), f"{least} grades for {worded(few)}, which the pictures show"),
            (judges >= least and bool(unopposed), f"{least} grades of the reference for {worded(unopposed)}"),
            (real and len(self.controls) < 2, f"two pairs of real pictures at one scale, and it has {len(self.controls)}"),
            (bool(apart), f"judges who agree on {worded(apart)}"),
            (bool(self.doubted), f"a reference no judge takes for made, as all do in {len(self.doubted)} of {len(self.controls)} pairs of it"),
        )
        yield from comparison.lacking
        yield from (reason for applies, reason in requirements if applies)
        yield from (f"{judgment.judge} {cause}" for judgment in self.counted for cause in self.uncovered[judgment.judge])

        same = (held for held in self.history if held.anchor is None and held.sources == comparison.sources and held.rubric == rubric(comparison.medium))
        for study, held in {held.study: held for held in same}.items():
            gone = tuple(judge for judge, scores in held.judges.items() if judge not in self.scores and not (scores.aside or scores.lacking))
            if study == comparison.study and gone:
                yield f"{', '.join(gone)} graded this study before and has to stay in it"
            if study != comparison.study and held.overall is not None and held.overall < PASS:
                yield f"study {study} gave the same pictures {held.overall:.1f}"
        proves = judges and Side.REFERENCE in comparison.origins and not (comparison.pairs and comparison.independent < (FEWEST if real else CONTESTS))
        if proves and real and not self.hidden.majority:
            yield f"not told from the real thing in {self.hidden}, which does not show that most cannot be told"
        if proves and not real and (own.of < CONTESTS or own.mean < _SHARE):
            yield f"wanted in {own.held:.3g} of {own.of}, the made thing beside it in {other.held:.3g} and neither in {own.of - own.held - other.held:.3g}. To stand beside a made thing takes {_SHARE * CONTESTS:.0f} of {CONTESTS}"

    def addable(self) -> Iterator[str]:
        """Names what a judge could still add to a grade that stands without it, and why the scale of one does not count beside settled ones."""
        for judgment in (held for held in self.whole if held.judge in self.uncovered):
            scores, uncovered = self.scores[judgment.judge], () if judgment in self.counted else self.uncovered[judgment.judge]
            if uncovered and scores.candidate:
                yield f"{judgment.judge} gives {overall(scores.candidate.values()):.1f} and is not counted beside settled judges: {'; '.join(uncovered)}"
            if judgment.diagnosis is None and judgment.marks:
                yield f"{judgment.judge} can look at the marks again beside the reference{f' in {judgment.folder}' if judgment.folder else ''}{f': {"; ".join(judgment.refusals)}' if judgment.refusals else ''}"

    # --- [GRADE]

    def grade(self, at: datetime, /) -> Grade:
        """Grades the comparison from its blind ratings, and passes one whose judges are settled, whose evidence is whole and which stands beside the real thing untold or is wanted over a made one.

        Returns:
            The grade with all that holds it back.
        """
        comparison, alone, caps = self.comparison, self.alone, self.caps
        grades = {item: statistics.median_low(scores) for item, scores in self.given.items() if scores}
        score = min((overall(grades.values()), *caps.values())) if grades else None
        within = margin(self.scales[judgment.judge] for judgment in self.counted) if all(judgment.judge in self.scales for judgment in self.counted) else None
        provisional = (
            *self.unfinished(),
            *(f"{judge} moved {scores.repeat:.1f} points on pictures seen twice" for judge, scores in self.scores.items() if scores.repeat is not None and scores.repeat > 1.0),
            *(f"{side} states no {', '.join(origin.lacking)}" for side, origin in comparison.origins.items() if origin.lacking),
            *(f"{name} {comparison.motion[name] / limit:.1f} times its limit" for name, limit in _MOVING.items() if comparison.motion.get(name, 0.0) > limit),
            *(self.lacking() if alone else comparison.omitted),
            *((f"spread of the judges reaches {score - within:.1f}",) if score is not None and within is not None and score >= PASS and score - within <= HALVES else ()),
        )
        reached = grades.keys() == set(Attribute) and score is not None and score >= PASS and min(grades.values()) >= FLOOR
        return Grade(
            at=at,
            subject=comparison.subject,
            word=comparison.word,
            medium=comparison.medium,
            study=comparison.study,
            digest=comparison.digest,
            rubric=rubric(comparison.medium),
            route=comparison.route,
            folder=str(comparison.folder),
            scope=comparison.coverage.scope,
            sources=comparison.sources,
            samples=frozenset() if alone else frozenset(frame.source for frame in comparison.frames),
            origins=comparison.origins,
            anchor=comparison.anchor,
            calibrations=self.scales,
            attributes={} if comparison.faults else grades,
            overall=None if comparison.faults else score,
            margin=within,
            passed=reached and alone and not (comparison.faults or provisional or caps),
            unusable=comparison.faults,
            capped=() if comparison.faults else tuple(caps),
            provisional=provisional,
            open=tuple(self.addable()) if alone else (),
            hidden=self.hidden,
            wanted=self.wanted,
            measures=comparison.measures,
            statistics={**comparison.statistics, **comparison.motion},
            findings=tuple(findings(comparison, self.counted, grades)) if alone else (),
            keep=tuple(dict.fromkeys(strength for judgment in self.counted if judgment.diagnosis is not None for strength in judgment.diagnosis.strengths))[:3],
            judges=self.scores,
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def _traces(samples: Iterable[str], origins: Mapping[Side, Provenance], /) -> frozenset[str]:
    """Names the pictures, the specimens and the sources a study shows."""
    return frozenset((*samples, *(text.strip().casefold() for origin in origins.values() for text in (origin.specimen, origin.input) if text.strip())))
