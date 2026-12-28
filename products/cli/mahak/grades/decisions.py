"""Grades from blind judgments: which judges count, what their answers settle together, and the rules that keep a grade from passing."""

from collections import Counter
from collections.abc import Iterable, Iterator, Mapping
import copy
from datetime import datetime
from functools import cached_property
from itertools import chain
import re
import statistics
from typing import Final

import msgspec

from rasm.mahak.comparisons.comparison import Comparison, Role
from rasm.mahak.grades.calibration import Calibration, margin, Share
from rasm.mahak.grades.findings import findings
from rasm.mahak.grades.record import Grade, scales, State
from rasm.mahak.judging.panels import Judgment
from rasm.mahak.judging.sessions import rubric
from rasm.mahak.rubric.attributes import Attribute, CONTESTS, Discrimination, FEWEST, FLOOR, HALVES, overall, PASS, UNNAMED
from rasm.mahak.subjects.sources import Provenance
from rasm.mahak.views.frames import Side
from rasm.mahak.views.matching import worded
from rasm.records.iterables import grouped

# --- [VALUES] ---------------------------------------------------------------------------

_SHARE: Final = 0.75

# --- [TYPES] ----------------------------------------------------------------------------


class Decision(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """What the judges of one comparison decide together, from what each of them gave and the grades given before it.

    Judges with a settled scale decide alone once a medium has enough of them. Until then every judge without a mistake
    counts, and the grade stays provisional. A study that calibrates judges drops nobody and passes nothing.
    """

    comparison: Comparison
    judges: Mapping[str, Judgment]
    history: tuple[Grade, ...] = ()

    # --- [JUDGES]

    @cached_property
    def shown(self) -> Counter[Role]:
        """How many pairs are shown for each purpose."""
        return Counter(pair.role for pair in self.comparison.pairs)

    @cached_property
    def doubted(self) -> frozenset[str]:
        """The pairs of two real pictures in which every judge saw a made one, which speaks against the pictures and for the judges."""
        whole = tuple(judgment.invented for judgment in self.judges.values() if not judgment.lacking)
        return frozenset.intersection(*whole) if len(whole) > 1 else frozenset()

    @cached_property
    def aside(self) -> Mapping[str, str]:
        """The judges that do not count although they answered every question, each with the reason: a second name for one model, or a mistake on a pair whose answer is known, never an answer about the thing under study."""
        whole = tuple((judge, judgment) for judge, judgment in self.judges.items() if not judgment.lacking and self.comparison.anchor is None)

        def mistakes(nth: int, judgment: Judgment, /) -> Iterator[tuple[object, str]]:
            twin, invented = next((other for other, earlier in whole[:nth] if judgment.models & earlier.models), ""), len(judgment.invented - self.doubted)
            yield twin, f"same model as {twin}"
            yield judgment.missed, f"missed a plain loss in {judgment.missed} of {self.shown[Role.DEGRADED]} pairs"
            yield invented, f"saw a made picture in {invented} of {self.shown[Role.REFERENCE]} pairs of real ones"

        reasons = {judge: "; ".join(said for applies, said in mistakes(nth, judgment) if applies) for nth, (judge, judgment) in enumerate(whole)}
        return {judge: reason for judge, reason in reasons.items() if reason}

    @cached_property
    def scales(self) -> Mapping[str, Calibration]:
        """The scale of each judge that has one, read from studies of originals that show nothing this one does, or else as this study was graded by it on another machine."""
        own, shown = self.comparison, _traces((frame.source for frame in self.comparison.frames), self.comparison.origins)
        earlier = (old.calibrations.values() for old in self.history if (old.study, old.digest, old.rubric) == (own.study, own.digest, rubric(own.medium)))
        apart = scales(old for old in self.history if old.study != own.study and shown.isdisjoint(_traces(old.samples, old.origins)))
        held = {(scale.medium, scale.judge, scale.model): scale for scale in (*chain.from_iterable(earlier), *apart) if own.anchor is None}
        return {judge: held[key] for judge, judgment in self.judges.items() if (key := (own.medium, judge, judgment.model)) in held}

    @cached_property
    def uncovered(self) -> Mapping[str, tuple[str, ...]]:
        """Why the scale of each judge without a mistake does not yet cover what it gave, empty for one whose scale is settled."""
        missing = (f"has no settled scale for {self.comparison.medium}",)
        reliable = {judge: judgment for judge, judgment in self.judges.items() if not judgment.lacking and judge not in self.aside}
        return {judge: self.scales[judge].uncovered(judgment) if judge in self.scales else missing for judge, judgment in reliable.items()}

    @cached_property
    def counted(self) -> Mapping[str, Judgment]:
        """The judges a grade is taken from."""
        settled = tuple(judge for judge, causes in self.uncovered.items() if not causes)
        return {judge: self.judges[judge] for judge in (settled if len(settled) >= self.comparison.medium.judges else self.uncovered)}

    # --- [EVIDENCE]

    @cached_property
    def given(self) -> Mapping[Attribute, tuple[float, ...]]:
        """What they gave each attribute, the lowest first, nothing for one none of them saw."""
        return grouped((item, score) for item in Attribute for score in sorted(scores.candidate[item] for scores in self.counted.values() if item in scores.candidate))

    @cached_property
    def told(self) -> Counter[Discrimination]:
        """How soon they told the candidate from the other side, over every pair and judge."""
        return Counter({moment: sum(scores.told.get(moment, 0) for scores in self.counted.values()) for moment in Discrimination})

    def among(self, chosen: int, /) -> Share:
        """Counts what was chosen in some pairs over the independent specimens, each once whatever the number of its pairs and judges."""
        specimens = self.comparison.independent if self.told.total() else 0
        return Share(specimens * chosen / max(self.told.total(), 1), specimens)

    @cached_property
    def hidden(self) -> Share:
        """The specimens in which nobody told the candidate from a real thing."""
        return self.among(self.told[Discrimination.NOT_AT_ALL]) if self.comparison.real_reference else Share(0.0, 0)

    @cached_property
    def wanted(self) -> Mapping[Side, Share]:
        """The specimens in which either side was wanted."""
        return {side: self.among(sum(scores.wanted.get(side, 0) for scores in self.counted.values())) for side in Side}

    @cached_property
    def caps(self) -> Mapping[str, float]:
        """Each reason that caps the grade beside a real thing, with the highest grade it leaves."""
        families = tuple(frozenset(re.findall(r"\w+", name.casefold())) for name in self.comparison.families if name.strip())

        def recognized(name: str, /) -> bool:
            return any(family.issubset(re.findall(r"\w+", name.casefold())) for family in families)

        named = tuple(scores.called[Side.CANDIDATE] for scores in self.counted.values() if scores.called.keys() == set(Side) and recognized(scores.called[Side.REFERENCE]))
        strange = tuple(name for name in named if not recognized(name))
        total, soon = self.told.total(), self.told[Discrimination.AT_ONCE]
        late = total - self.told[Discrimination.NOT_AT_ALL]
        rows = (
            (len(named) >= 2 and 2 * len(strange) > len(named), f"called {', '.join(sorted(set(strange)))} by {len(strange)} of {len(named)}", UNNAMED),
            (soon >= _SHARE * total > 0, f"told at once in {soon} of {total} pairs", Discrimination.AT_ONCE.leaves),
            (late >= _SHARE * total > soon, f"told in {late} of {total} pairs", Discrimination.AFTER_A_LOOK.leaves),
        )
        return {said: leaves for applies, said, leaves in rows if applies and self.comparison.real_reference}

    @cached_property
    def score(self) -> float | None:
        """The overall grade as far as a cap lets it, over the lower middle of each attribute."""
        return min((overall(map(statistics.median_low, self.given.values())), *self.caps.values())) if self.given else None

    @cached_property
    def reach(self) -> float | None:
        """How far that can lie above the true one, unknown until each of them has a scale."""
        held = tuple(self.scales[judge] for judge in self.counted if judge in self.scales)
        return margin(held) if held and len(held) == len(self.counted) else None

    # --- [RULES]

    def rules(self) -> Iterator[tuple[object, str]]:
        """States what keeps a grade provisional, each rule with whether it applies."""
        comparison, surest = self.comparison, (self.score or 0.0) - (self.reach or 0.0)
        for judge, judgment in self.judges.items():
            given, lacking, asked = judgment.usage.questions, judgment.lacking, judgment.usage.questions + judgment.lacking
            waits = f"has answered {given} of {asked} questions, and the rest wait in {judgment.folder}" if judgment.folder else f"gave no answer to {lacking} of {asked} questions"
            yield lacking, judgment.explained(f"{judge} {waits}")
            yield judge in self.aside, f"{judge} does not count: {self.aside.get(judge)}"
            yield judgment.repeat > 1.0, f"{judge} moved {judgment.repeat:.1f} points on pictures seen twice"
        yield from ((True, line) for line in comparison.unsaid)
        moved = {name: comparison.motion.get(name, 0.0) / limit for name, limit in (("drift", 0.03), ("flicker", 0.01))}
        yield from ((times > 1.0, f"{name} {times:.1f} times its limit") for name, times in moved.items())
        yield from ((True, item) for item in comparison.omitted) if comparison.anchor else self.claims()
        yield self.reach is not None and (self.score or 0.0) >= PASS and surest <= HALVES, f"spread of the judges reaches {surest:.1f}"

    def claims(self) -> Iterator[tuple[object, str]]:
        """States what a claim about a thing under study takes beside them.

        A study that gave the same two things less than a pass stands until it is resumed or the thing is changed, and a
        judge who counted in this study stays in it, so that nobody asks again until the answer pleases.
        """
        comparison, judges, least, controls = self.comparison, len(self.counted), self.comparison.medium.judges, self.shown[Role.REFERENCE]
        real, settled, own, other = comparison.real_reference, comparison.coverage.settled, self.wanted[Side.CANDIDATE], self.wanted[Side.REFERENCE]
        few = tuple(item for item in settled if judges >= least > len(self.given.get(item, ())))
        unopposed = tuple(item for item in settled if judges >= least > sum(item in judgment.reference for judgment in self.counted.values()))
        apart = tuple(item for item, scores in self.given.items() if len(scores) == 2 and scores[1] - scores[0] > (0.5 if scores[1] < HALVES else 0.0))
        yield from ((True, item) for item in comparison.lacking)
        yield len(comparison.sources) > len(set(comparison.sources.values())), "two different things, as both sides hold the same pictures"
        yield judges < least, f"{least} independent judges, each a person or another model, and {judges} of them so far"
        yield few, f"{least} grades for {worded(few)}, which the pictures show"
        yield unopposed, f"{least} grades of the reference for {worded(unopposed)}"
        yield real and controls < 2, f"two pairs of real pictures at one scale, and it has {controls}"
        yield apart, f"judges who agree on {worded(apart)}"
        yield self.doubted, f"a reference no judge takes for made, as all do in {len(self.doubted)} of {controls} pairs of it"
        yield from ((True, f"{judge} {cause}") for judge in self.counted for cause in self.uncovered[judge])

        alike = (held for held in self.history if held.anchor is None and held.sources == comparison.sources and held.rubric == rubric(comparison.medium))
        for study, (before, earlier) in {held.study: (held.overall, held.judges) for held in alike if held.overall is not None}.items():
            gone = ", ".join(judge for judge, judgment in earlier.items() if judge not in self.judges and not (judgment.aside or judgment.lacking))
            yield study == comparison.study and gone, f"{gone} graded this study before and has to stay in it"
            yield study != comparison.study and before < PASS, f"study {study} gave the same pictures {before:.1f}"

        proves = judges and Side.REFERENCE in comparison.origins and (not comparison.pairs or comparison.independent >= (FEWEST if real else CONTESTS))
        contest = f"wanted in {own.held:.3g} of {own.of}, the made thing beside it in {other.held:.3g} and neither in {own.of - own.held - other.held:.3g}"
        yield proves and real and not self.hidden.majority, f"not told from the real thing in {self.hidden}, which does not show that most cannot be told"
        yield proves and not real and (own.of < CONTESTS or own.mean < _SHARE), f"{contest}. To stand beside a made thing takes {_SHARE * CONTESTS:.0f} of {CONTESTS}"

    def addable(self) -> Iterator[tuple[object, str]]:
        """States what a judge could still add to a grade that stands without it, and why the scale of one does not count beside settled ones."""
        for judge, causes in self.uncovered.items():
            judgment, mean = self.judges[judge], overall(self.judges[judge].candidate.values() or (0.0,))
            again = " in ".join(filter(None, (f"{judge} can look at the marks again beside the reference", judgment.folder)))
            yield judge not in self.counted and judgment.candidate, f"{judge} gives {mean:.1f} and is not counted beside settled judges: {'; '.join(causes)}"
            yield judgment.marks and not judgment.looked and self.comparison.anchor is None, judgment.explained(again)

    # --- [GRADE]

    def grade(self, at: datetime, /) -> Grade:
        """Grades the comparison from its blind ratings with all that holds it back, and passes one whose judges are settled, whose evidence is whole and which stands beside the real thing untold or is wanted over a made one."""
        comparison, grades = self.comparison, {item: statistics.median_low(scores) for item, scores in self.given.items()}
        reasons = {
            State.UNUSABLE: comparison.faults,
            State.CAPPED: tuple(self.caps),
            State.PROVISIONAL: tuple(said for applies, said in self.rules() if applies),
            State.OPEN: tuple(said for applies, said in self.addable() if applies),
        }
        reached = grades.keys() == set(Attribute) and (self.score or 0.0) >= PASS and min(grades.values()) >= FLOOR
        judges = {judge: copy.replace(judgment, aside=self.aside.get(judge, ""), marks=(), differences=(), strengths=()) for judge, judgment in self.judges.items()}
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
            samples=frozenset(frame.source for frame in comparison.frames if comparison.anchor),
            origins=comparison.origins,
            anchor=comparison.anchor,
            calibrations=self.scales,
            attributes=grades,
            overall=self.score,
            margin=self.reach,
            passed=reached and comparison.anchor is None and not any(said for state, said in reasons.items() if state is not State.OPEN),
            reasons=reasons,
            hidden=self.hidden,
            wanted=self.wanted,
            measures=comparison.measures,
            readings=comparison.readings,
            statistics={**comparison.statistics, **comparison.motion},
            findings=() if comparison.anchor else findings(comparison, self.counted, grades),
            keep=tuple(dict.fromkeys(strength for judgment in self.counted.values() for strength in judgment.strengths))[:3],
            judges=judges,
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def _traces(samples: Iterable[str], origins: Mapping[Side, Provenance], /) -> frozenset[str]:
    """Names the pictures, the specimens and the sources a study shows."""
    return frozenset((*samples, *(text.strip().casefold() for origin in origins.values() for text in (origin.specimen, origin.input) if text.strip())))
