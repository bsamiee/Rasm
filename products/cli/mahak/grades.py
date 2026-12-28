"""Grades: from what each judge gave to the grade a study keeps, with the scale of every judge, the rules that keep a grade from passing and the defects behind it."""

from collections import Counter
from collections.abc import Iterable, Iterator, Mapping
import copy
from datetime import datetime
from functools import cached_property
from itertools import chain, combinations, starmap
import math
from pathlib import Path
import re
import statistics
from typing import Final, override, Self

from expression import Ok
import msgspec
import numpy
from scipy import stats

from rasm.mahak.comparisons import Compared, Comparison, Role
from rasm.mahak.judging.judges import Judgment
from rasm.mahak.judging.questions import active_messages, Defect, Difference, rubric_digest
from rasm.mahak.rubric.attributes import Attribute, Discrimination, HALF_STEP_LIMIT
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.captures import ImageCodes, read_frame
from rasm.mahak.subjects.sources import Anchor, Provenance
from rasm.mahak.views.frames import Factor, Frame, Side
from rasm.mahak.views.matching import CLIP_RUN, format_attributes
from rasm.mahak.views.shots import CROP_SIZE
from rasm.rasters.files.images import write_codes
from rasm.records.faults import accumulated, completed, Outcome
from rasm.records.files import RecordFile
from rasm.records.hashes import content_hash
from rasm.records.iterables import grouped
from rasm.records.structs import FieldEnum

# --- [VALUES] ---------------------------------------------------------------------------

_PASS: Final = 9.5
_CONFIDENCE: Final = 0.95
_SHARE: Final = 0.75

# --- [TYPES] ----------------------------------------------------------------------------

# --- [SCALES]


class Share(msgspec.Struct, frozen=True):
    """How many of some independent specimens showed one thing, a specimen shown several times counting by its mean."""

    held: float = 0.0
    of: int = 0

    @classmethod
    def among(cls, specimens: Iterable[Iterable[bool | float]], /) -> Self:
        """Counts each specimen once, whatever the number of its pictures and judges."""
        means = tuple(statistics.fmean(marks) for marks in map(tuple, specimens) if marks)
        return cls(held=math.fsum(means), of=len(means))

    @property
    def least(self) -> float:
        """The exact lower bound of the true share at 95 percent confidence (Clopper and Pearson)."""
        return float(numpy.nan_to_num(stats.beta.ppf(1.0 - _CONFIDENCE, self.held, self.of - self.held + 1.0)))

    @override
    def __str__(self) -> str:
        return f"{self.held:.3g} of {self.of} (at least {self.least:.0%} of all)"


class Calibration(msgspec.Struct, frozen=True, kw_only=True):
    """The scale of one judge on one model in one medium, from its ratings of untouched originals and copies with known losses."""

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
        """Reads what a judge gave each step of two originals or more, and the reference beside it, oldest first. A later sitting replaces an earlier one on the same step."""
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
            kept=Share.among([score >= _PASS for anchor, score in ladder if anchor.difference == 0.0] for ladder in ladders),
            withheld=Share.among([score < _PASS for anchor, score in ladder if anchor.difference >= 4.0] for ladder in ladders),
            ordered=Share.among(
                [((finer > coarser) + (finer >= coarser)) / 2.0 for (less, finer), (more, coarser) in combinations(ladder, 2) if less.loss == more.loss and more.difference - less.difference >= 1.0]
                for ladder in ladders
            ),
            center=statistics.fmean(levels),
            spread=statistics.stdev(levels),
        )

    @property
    def doubts(self) -> tuple[str, ...]:
        """Why a 9.5 of this judge does not yet mean what the scale says."""
        claims = ((self.kept, f"gives untouched originals {_PASS:g}"), (self.withheld, f"withholds {_PASS:g} from a plain loss"), (self.ordered, "puts losses in the order of their size"))
        return active_messages((share.least <= 0.5, f"{claim} in only {share}") for share, claim in claims)

    @property
    def reach(self) -> float:
        """How far one more sitting can fall from the center at 95 percent confidence on either side."""
        return float(stats.t.ppf(0.5 + _CONFIDENCE / 2.0, len(self.originals) - 1)) * self.spread * math.sqrt(1.0 + 1.0 / len(self.originals))

    def uncovered(self, judgment: Judgment, /) -> tuple[str, ...]:
        """Says why the scale does not yet cover what its judge gave in a study."""
        untested, original = judgment.candidate.keys() - self.attributes, self.center if judgment.original is None else judgment.original
        gaps = (
            (untested, f"was never shown a known loss of {format_attributes(untested)}"),
            (abs(original - self.center) > self.reach, f"gives this recording {original:.1f} and the originals {self.center:.1f} ± {self.reach:.1f}"),
        )
        return (*self.doubts, *active_messages(gaps))

    @override
    def __str__(self) -> str:
        return (
            f"{self.medium}  {' on '.join(dict.fromkeys((self.judge, self.model)))}  {'open' if self.doubts else 'settled'}  originals kept {self.kept}  plain losses withheld {self.withheld}  "
            f"order {self.ordered}  originals {self.center:.2f} ± {self.reach:.2f}  tested on {format_attributes(self.attributes)}"
        )


# --- [GRADES]


class Finding(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """A defect of the candidate, `foreseen` by the judges who marked it before they knew the sides and `checked` once its judge looked at it beside the reference. `crop` is empty where the pictures behind it were gone."""

    judge: str
    difference: Difference
    foreseen: tuple[str, ...] = ()
    checked: bool = False
    millimeters: float | None = None
    source: str
    source_pixel: tuple[float, float]
    position: tuple[float, float] | None = None
    crop: str = ""

    @override
    def __str__(self) -> str:
        held, defect, (x, y) = self.difference, self.difference.defect, self.source_pixel
        size = () if self.millimeters is None else (f"{self.millimeters:.2g} mm wide",)
        blind = f"seen blind by {', '.join(self.foreseen)}" if self.foreseen else "first named after the reveal"
        beside = f". The reference: {held.reference}" if held.reference else ""
        place = f"open {self.crop}, which is" if self.crop else "at"
        return f"{', '.join((held.attribute.label, defect.severity, *size, blind))}: {(held.candidate or defect.loss).rstrip('. ')}{beside}\n    {place} x {x:.0f} y {y:.0f} of {self.source}"


class State(FieldEnum):
    """What a reason does to a grade: takes its number, stops the number, keeps it from passing or changes nothing, with the words that lead it in."""

    UNUSABLE = "unusable", "unusable"
    CAPPED = "capped", "capped"
    PROVISIONAL = "provisional", "still needs"
    OPEN = "open", "open"

    lead: str


class Grade(Compared, frozen=True, kw_only=True, omit_defaults=True):
    """The grade of one study with all behind it.

    `overall` covers the attributes judged, and `margin` is how far it can lie above the true one. `rubric` identifies the
    text every judge scored by. `hidden` counts the specimens in which the candidate was not told from the real thing, and
    `wanted` those in which either side was wanted, each specimen by the mean of its pairs and judges.
    """

    at: datetime
    rubric: str
    route: str = ""
    folder: str = ""
    scope: str = ""
    samples: frozenset[str] = frozenset()
    calibrations: Mapping[str, Calibration] = {}
    attributes: Mapping[Attribute, float] = {}
    overall: float | None = None
    margin: float | None = None
    passed: bool = False
    reasons: Mapping[State, tuple[str, ...]] = {}
    hidden: Share = Share()
    wanted: Mapping[Side, Share] = {}
    statistics: Mapping[str, float] = {}
    findings: tuple[Finding, ...] = ()
    keep: tuple[str, ...] = ()
    judges: Mapping[str, Judgment] = {}

    @property
    def headline(self) -> str:
        """The number with what it covers and how sure it is."""
        absent = format_attributes(frozenset(Attribute) - self.attributes.keys())
        match self:
            case Grade(reasons={State.UNUSABLE: (_, *_)}):
                return f"{self.subject}: unusable"
            case Grade(overall=float(overall), margin=margin):
                surest = "" if margin is None else f"above {overall - margin:.1f} at {_CONFIDENCE:.0%}"
                parts = f"{overall:.1f} over {len(self.attributes)} of {len(Attribute)}", f"{absent} not shown" if absent else "", surest, "passed" if self.passed else ""
            case _:
                parts = ("no grade" if self.judges else "not judged",)
        return f"{self.subject}: {', '.join(filter(None, (*parts, *(state for state in (State.CAPPED, State.PROVISIONAL) if self.reasons.get(state, ())))))}"

    @override
    def __str__(self) -> str:
        own = self.wanted.get(Side.CANDIDATE, Share())
        ranked = sorted(self.measures.items(), key=lambda held: held[1], reverse=True)
        apart = ", ".join(f"{self.readings.get(name, name)} ({value:.1f})" for name, value in ranked if value > 1.0)
        within = ", ".join(name for name, value in ranked if value <= 1.0)
        unjudged = not self.attributes and not self.reasons.get(State.UNUSABLE, ())
        numbers = (
            (apart, f"stands apart: {apart}, where two parts of the reference differ by 1"),
            (within, f"no further than the reference from itself: {within}"),
            (ranked, "numbers find faults and pass nothing"),
            (not ranked and self.medium is Medium.MATERIAL, "no comparable texture measurements"),
        )
        rows = (
            (True, self.headline),
            (self.attributes, ", ".join(f"{attribute.label.casefold()} {grade:g}" for attribute, grade in self.attributes.items())),
            (self.scope, self.scope),
            *(numbers if unjudged else ()),
            (self.hidden.of, f"not told from the real thing in {self.hidden}"),
            (own.of, f"wanted in {own}, {_contest(self, self.wanted)}"),
            *((True, str(finding)) for finding in self.findings[:1]),
            (len(self.findings) > 1, f"{len(self.findings) - 1} more in {self.folder}/defects"),
            *((True, f"{state.lead}: {reason}") for state in State for reason in self.reasons.get(state, ())),
        )
        return "\n  ".join(active_messages(rows))


class Listed(Grade, frozen=True, kw_only=True, omit_defaults=True):
    """A grade among others, which reads as one line."""

    @override
    def __str__(self) -> str:
        return self.headline


# --- [DECISION]


class Decision(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """What the judges of one comparison decide together, those with a settled scale alone once a medium has enough of them. A study that calibrates judges drops nobody and passes nothing."""

    comparison: Comparison
    judges: Mapping[str, Judgment]
    history: tuple[Grade, ...] = ()

    # --- [JUDGES]

    @cached_property
    def whole(self) -> Mapping[str, Judgment]:
        """The judges who have answered every question."""
        return {judge: judgment for judge, judgment in self.judges.items() if not judgment.lacking}

    @cached_property
    def doubted(self) -> frozenset[str]:
        """The pairs of two real pictures in which every judge saw a made one, which speaks against the pictures and for the judges."""
        return frozenset.intersection(*(judgment.invented for judgment in self.whole.values())) if len(self.whole) > 1 else frozenset()

    @cached_property
    def aside(self) -> Mapping[str, str]:
        """The judges that do not count although they answered every question, each with the reason, never an answer about the thing under study."""
        shown, seated = Counter(pair.role for pair in self.comparison.pairs), tuple(self.whole.items())

        def mistakes(nth: int, judgment: Judgment, /) -> Iterator[tuple[object, str]]:
            twin, invented = next((other for other, earlier in seated[:nth] if judgment.models & earlier.models), ""), len(judgment.invented - self.doubted)
            yield twin, f"same model as {twin}"
            yield judgment.missed, f"missed a plain loss in {judgment.missed} of {shown[Role.DEGRADED]} pairs"
            yield invented, f"saw a made picture in {invented} of {shown[Role.REFERENCE]} pairs of real ones"

        reasons = {judge: "; ".join(active_messages(mistakes(nth, judgment))) for nth, (judge, judgment) in enumerate(seated)}
        return {judge: reason for judge, reason in reasons.items() if reason and self.comparison.anchor is None}

    @cached_property
    def scales(self) -> Mapping[str, Calibration]:
        """The scale of each judge that has one, read from every step of an original this study shows no piece of, or else as this study was graded by it on another machine, where it holds none of those either."""

        def traces(sources: Iterable[str], origins: Mapping[Side, Provenance], /, *names: str) -> frozenset[str]:
            return frozenset(sources) | _pieces(*names, *(text for origin in origins.values() for text in (origin.specimen, origin.input, origin.settings.get("file", ""))))

        own = self.comparison
        shown = traces((frame.source for frame in own.frames), own.origins, *dict.fromkeys(frame.specimen for frame in own.frames))
        again = (old.calibrations.values() for old in self.history if (old.study, old.digest, old.rubric) == (own.study, own.digest, rubric_digest(own.medium)))
        earlier = (scale for scale in chain.from_iterable(again) if shown.isdisjoint(_pieces(*scale.originals)))
        apart = scales(old for old in self.history if old.study != own.study and shown.isdisjoint(traces(old.samples, old.origins)))
        held = {(scale.medium, scale.judge, scale.model): scale for scale in (*earlier, *apart) if own.anchor is None}
        return {judge: held[key] for judge, judgment in self.judges.items() if (key := (own.medium, judge, judgment.model)) in held}

    @cached_property
    def uncovered(self) -> Mapping[str, tuple[str, ...]]:
        """Why the scale of each judge without a mistake does not yet cover what it gave, empty for one whose scale is settled."""
        missing = (f"has no settled scale for {self.comparison.medium}",)
        return {judge: self.scales[judge].uncovered(judgment) if judge in self.scales else missing for judge, judgment in self.whole.items() if judge not in self.aside}

    @cached_property
    def counted(self) -> Mapping[str, Judgment]:
        """The judges a grade is taken from."""
        settled = tuple(judge for judge, causes in self.uncovered.items() if not causes)
        return {judge: self.judges[judge] for judge in (settled if len(settled) >= self.comparison.medium.judges else self.uncovered)}

    # --- [EVIDENCE]

    @cached_property
    def given(self) -> Mapping[Attribute, tuple[float, ...]]:
        """What they gave each attribute one of them saw, the lowest first."""
        return grouped((item, score) for item in Attribute for score in sorted(judgment.candidate[item] for judgment in self.counted.values() if item in judgment.candidate))

    @cached_property
    def told(self) -> Counter[Discrimination]:
        """How soon they told the candidate from the other side, over every pair and judge."""
        return sum((Counter(judgment.told) for judgment in self.counted.values()), Counter[Discrimination]())

    @cached_property
    def shares(self) -> tuple[Share, Mapping[Side, Share]]:
        """The specimens in which the candidate was not told from a real thing, and those in which either side was wanted, whatever the number of their pairs and judges."""
        total, wanted = self.told.total(), sum((Counter(judgment.wanted) for judgment in self.counted.values()), Counter[Side]())
        specimens = self.comparison.independent_samples if total else 0

        def among(count: int, /) -> Share:
            return Share(specimens * count / max(total, 1), specimens)

        return among(self.told[Discrimination.NOT_AT_ALL]) if self.comparison.reference_provenance.route.recorded else Share(), {side: among(wanted[side]) for side in Side}

    @cached_property
    def caps(self) -> Mapping[str, float]:
        """Each reason that caps the grade beside a real thing, with the highest grade it leaves."""

        def words(name: str, /) -> frozenset[str]:
            return frozenset(re.findall(r"\w+", name.casefold()))

        def recognized(name: str, /) -> bool:
            return any(family <= words(name) for family in filter(None, map(words, self.comparison.families)))

        named = tuple(held.called[Side.CANDIDATE] for held in self.counted.values() if held.called.keys() == set(Side) and recognized(held.called[Side.REFERENCE]))
        strange = tuple(name for name in named if not recognized(name))
        total, soon = self.told.total(), self.told[Discrimination.AT_ONCE]
        late = total - self.told[Discrimination.NOT_AT_ALL]
        rows = (
            (len(named) >= 2 and 2 * len(strange) > len(named), f"called {', '.join(sorted(set(strange)))} by {len(strange)} of {len(named)}", 3.0),
            (soon >= _SHARE * total > 0, f"told at once in {soon} of {total} pairs", Discrimination.AT_ONCE.leaves),
            (late >= _SHARE * total > soon, f"told in {late} of {total} pairs", Discrimination.AFTER_A_LOOK.leaves),
        )
        return {said: leaves for applies, said, leaves in rows if applies and self.comparison.reference_provenance.route.recorded}

    @cached_property
    def margin(self) -> float | None:
        """How far the overall grade can lie above the true one at 95 percent confidence, unknown until each of them has a scale."""
        held = tuple(self.scales[judge] for judge in self.counted if judge in self.scales)
        known = held and len(held) == len(self.counted)
        return float(stats.t.ppf(_CONFIDENCE, min(len(scale.originals) for scale in held) - 1)) * math.hypot(*(scale.spread for scale in held)) / len(held) if known else None

    # --- [RULES]

    def rules(self, score: float, /) -> Iterator[str]:
        """States what keeps a grade provisional."""
        comparison, surest = self.comparison, score - (self.margin or 0.0)
        for judge, judgment in self.judges.items():
            given, asked = judgment.usage.questions, judgment.usage.questions + judgment.lacking
            waits = f"has answered {given} of {asked} questions, and the rest wait in {judgment.folder}" if judgment.folder else f"gave no answer to {judgment.lacking} of {asked} questions"
            yield from active_messages((
                (judgment.lacking, ": ".join(filter(None, (f"{judge} {waits}", "; ".join(judgment.refusals))))),
                (judge in self.aside, f"{judge} does not count: {self.aside.get(judge)}"),
                (judgment.repeat > 1.0, f"{judge} moved {judgment.repeat:.1f} points on pictures seen twice"),
            ))
        yield from comparison.missing_requirements
        moved = ((name, comparison.motion.get(name, 0.0) / limit) for name, limit in (("drift", 0.03), ("flicker", 0.01)))
        yield from (f"{name} {times:.1f} times its limit" for name, times in moved if times > 1.0)
        yield from chain(self.claims(), self.memory()) if comparison.anchor is None else ()
        yield from active_messages(((score >= _PASS and surest <= HALF_STEP_LIMIT, f"spread of the judges reaches {surest:.1f}"),))

    def claims(self) -> Iterator[str]:
        """States what a claim about a thing under study takes beside them."""
        comparison, judges, least, controls = self.comparison, len(self.counted), self.comparison.medium.judges, sum(pair.role is Role.REFERENCE for pair in self.comparison.pairs)
        real, settled, (untold, wanted) = comparison.reference_provenance.route.recorded, comparison.coverage.settled, self.shares
        few = tuple(item for item in settled if judges >= least > len(self.given.get(item, ())))
        unopposed = tuple(item for item in settled if judges >= least > sum(item in judgment.reference for judgment in self.counted.values()))
        apart = tuple(item for item, scores in self.given.items() if len(scores) == 2 and scores[1] - scores[0] > (0.5 if scores[1] < HALF_STEP_LIMIT else 0.0))
        yield from active_messages((
            (len(comparison.sources) > len(set(comparison.sources.values())), "two different things, as both sides hold the same pictures"),
            (judges < least, f"{least} independent judges, each a person or another model, and {judges} of them so far"),
            (few, f"{least} grades for {format_attributes(few)}, which the pictures show"),
            (unopposed, f"{least} grades of the reference for {format_attributes(unopposed)}"),
            (real and controls < 2, f"two pairs of real pictures at one scale, and it has {controls}"),
            (apart, f"judges who agree on {format_attributes(apart)}"),
            (self.doubted, f"a reference no judge takes for made, as all do in {len(self.doubted)} of {controls} pairs of it"),
        ))
        yield from (f"{judge} {cause}" for judge in self.counted for cause in self.uncovered[judge])

        own, (samples, _) = wanted[Side.CANDIDATE], comparison.sample_limits
        proves = judges and Side.REFERENCE in comparison.origins and (not comparison.pairs or comparison.independent_samples >= samples)
        told = untold.least <= 0.5, f"not told from the real thing in {untold}, which does not show that most cannot be told"
        contest = f"wanted in {own.held:.3g} of {own.of}, {_contest(comparison, wanted)}. To stand beside a made thing takes {_SHARE * samples:.0f} of {samples}"
        applies, said = told if real else (own.held < _SHARE * max(own.of, samples), contest)
        yield from active_messages(((proves and applies, said),))

    def memory(self) -> Iterator[str]:
        """States what earlier grades of the same two things hold against this one, so that nobody asks again until the answer pleases: each judge of this study whose answers it is without, and a lower one under another name or seed."""
        own = self.comparison
        alike = tuple(held for held in self.history if held.anchor is None and held.sources == own.sources and held.rubric == rubric_digest(own.medium))
        gone = dict.fromkeys(
            " on ".join(dict.fromkeys((judge, judgment.model)))
            for held in alike
            if held.study == own.study
            for judge, judgment in held.judges.items()
            if not (judgment.aside or judgment.lacking or (judge in self.judges and judgment.models & self.judges[judge].models))
        )
        yield from active_messages(((gone, f"{', '.join(gone)} graded this study before and has to stay in it"),))
        latest = {(held.study, held.seed): held.overall for held in alike if held.overall is not None}
        yield from (f"study {study} gave the same pictures {before:.1f} at seed {seed}" for (study, seed), before in latest.items() if before < _PASS and (study, seed) != (own.study, own.seed))

    def addable(self) -> Iterator[tuple[object, str]]:
        """States what a judge could still add to a grade that stands without it, and why the scale of one does not count beside settled ones."""
        for judge, causes in self.uncovered.items():
            judgment, mean = self.judges[judge], _overall(self.judges[judge].candidate.values())
            again = " in ".join(filter(None, (f"{judge} can look at the marks again beside the reference", judgment.folder)))
            yield judge not in self.counted and judgment.candidate, f"{judge} gives {mean:.1f} and is not counted beside settled judges: {'; '.join(causes)}"
            yield judgment.marks and not judgment.looked and self.comparison.anchor is None, ": ".join(filter(None, (again, "; ".join(judgment.refusals))))

    # --- [GRADE]

    def findings(self, grades: Mapping[Attribute, float], /) -> tuple[Finding, ...]:
        """Locates the five most severe defects of each attribute, weakest attribute first, and marks each in a picture of its own that a study draws once."""
        comparison, opposite = self.comparison, grouped((own.file, other) for own, other in self.comparison.matching.pairs)
        found = sorted(
            ((judge, held) for judge, judgment in self.counted.items() for held in judgment.differences),
            key=lambda row: (grades.get(row[1].attribute, math.inf), row[1].attribute, row[1].defect.severity.leaves, row[0]),
        )

        def marked(views: tuple[Frame, ...], defect: Defect, target: Path, /) -> Outcome[Path]:
            """Writes the neighborhood of a defect with a ring around it, and the same place of the reference to its right."""
            parts = tuple(frame.crop_around(defect.x, defect.y, max(CROP_SIZE // 2, 2 * defect.across + 32)) for frame in views)
            place = defect.in_frame(views[0], parts[0], target.name)

            def beside(shown: tuple[ImageCodes, ...], /) -> ImageCodes:
                rows, columns = numpy.ogrid[: parts[0].rows, : parts[0].columns]
                ring = numpy.abs(numpy.hypot(columns - place.x, rows - place.y) - place.across / 2.0 - 4.0) < 1.5
                gap = numpy.full((parts[0].rows, 16, 3), 128, numpy.uint8)
                return numpy.hstack((numpy.where(ring[..., None], numpy.array((255, 0, 255), numpy.uint8), shown[0]), *chain.from_iterable((gap, codes) for codes in shown[1:])))

            return completed(read_frame(part, comparison.source_path(part)) for part in parts).map(beside).bind(lambda codes: write_codes(target, codes))

        def located(judge: str, held: Difference, /) -> Finding:
            frame, defect = comparison.pictures[held.defect.picture], held.defect
            target = comparison.folder / "defects" / f"{held.attribute.name.lower()}-{content_hash(Difference, held, judge).hex()[:12]}.png"
            crop = Ok(target) if target.is_file() else marked((frame, *opposite.get(frame.file, ())), defect, target)
            alike = ((other, mark.defect) for other, judgment in self.counted.items() for mark in judgment.marks if mark.attribute is held.attribute)
            return Finding(
                judge=judge,
                difference=held,
                foreseen=tuple(dict.fromkeys(other for other, mark in alike if mark.overlaps(defect, comparison.pictures))),
                checked=self.counted[judge].looked,
                millimeters=None if frame.pitch is None or Factor.WIDTH in frame.estimated else 1000.0 * frame.pitch * defect.across,
                source=str(comparison.source_path(frame)),
                source_pixel=frame.source_pixel(defect.x, defect.y),
                position=frame.position(defect.x + 0.5, defect.y + 0.5),
                crop=crop.map(str).default_value(""),
            )

        worst = grouped((held.attribute, (judge, held)) for judge, held in found).values()
        return tuple(starmap(located, chain.from_iterable(rows[:CLIP_RUN] for rows in worst)))

    def grade(self, at: datetime, /) -> Grade:
        """Grades the comparison from blind ratings of all ten attributes and the verdict on likeness or preference."""
        comparison, grades = self.comparison, {item: statistics.median_low(scores) for item, scores in self.given.items()}
        score = min((_overall(grades.values()), *self.caps.values()))
        reasons = {State.UNUSABLE: comparison.faults, State.CAPPED: tuple(self.caps), State.PROVISIONAL: tuple(self.rules(score)), State.OPEN: active_messages(self.addable())}
        stands = comparison.anchor is None and not any(said for state, said in reasons.items() if state is not State.OPEN)
        hidden, wanted = self.shares
        return Grade(
            **{name: getattr(comparison, name) for name in Compared.__struct_fields__},
            at=at,
            rubric=rubric_digest(comparison.medium),
            route=" / ".join(f"{side} {origin.route}" for side, origin in comparison.origins.items()),
            folder=str(comparison.folder),
            scope=comparison.coverage.scope,
            samples=frozenset(frame.source for frame in comparison.frames if comparison.anchor),
            calibrations=self.scales,
            attributes=grades,
            overall=score if grades else None,
            margin=self.margin,
            passed=stands and grades.keys() == set(Attribute) and score >= _PASS and min(grades.values()) >= 9.3,
            reasons=reasons,
            hidden=hidden,
            wanted=wanted,
            statistics={**comparison.statistics, **comparison.motion},
            findings=() if comparison.anchor else self.findings(grades),
            keep=tuple(dict.fromkeys(strength for judgment in self.counted.values() for strength in judgment.strengths))[:3],
            judges={judge: copy.replace(judgment, aside=self.aside.get(judge, ""), marks=(), differences=(), strengths=()) for judge, judgment in self.judges.items()},
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def _overall(grades: Iterable[float], /) -> float:
    """The overall grade of some attributes: their mean, at most the lowest and 1, cut to one decimal, and 0 without any."""
    held = tuple(grades) or (0.0,)
    return math.floor(10.0 * min(statistics.fmean(held), min(held) + 1.0) + 1e-9) / 10.0


def _contest(thing: Compared, wanted: Mapping[Side, Share], /) -> str:
    """Says how often what stands beside a thing was wanted and how often neither, and whether somebody made it."""
    own, other = (wanted.get(side, Share()) for side in Side)
    beside = "one" if thing.origins.get(Side.REFERENCE, Provenance()).route.recorded else "made thing"
    return f"the {beside} beside it in {other.held:.3g} and neither in {max(0.0, round(own.of - own.held - other.held, 6)):.3g}"


def _pieces(*texts: str) -> frozenset[str]:
    """What a piece is known by, however its title is spelled: each text whole, the address of its page or file, and its number in a collection, a word of five digits or more. Of an address the last part alone tells a number, and dates and measures (`3840x2160`) tell none."""
    link, said = r"\w+://[^\s,]+", tuple(text.strip().casefold() for text in texts if text.strip())
    addresses = tuple(address.rstrip("/") for text in said for address in re.findall(link, text))
    parts = (*(re.sub(link, " ", text) for text in said), *(address.rpartition("/")[2] for address in addresses))
    words = (word for part in parts for word in re.findall(r"[^\W_]+(?:[.-][^\W_]+)*", part) if re.search(r"\d[^\W\d_]|^\d{4}(?:-\d{2,4})+$", word) is None)
    return frozenset((*said, *addresses, *(word for word in words if sum(map(str.isdecimal, word)) > 4)))


def recorded(*paths: Path) -> Outcome[tuple[Grade, ...]]:
    """Reads every grade of some records in the order they were given, none from a record nobody has begun."""
    files = accumulated(RecordFile(path=path, decoder=msgspec.json.Decoder(Grade).decode_lines).found() for path in dict.fromkeys(paths))
    return files.map(lambda held: tuple(sorted((grade for grades in held for grade in grades.default_value([])), key=lambda grade: grade.at)))


def standing(grades: Iterable[Grade], /) -> tuple[Listed, ...]:
    """Keeps the latest study of each subject, medium and route, the unscored and the lowest first, apart from those that calibrate judges."""
    latest = {(grade.subject, grade.medium, grade.route): msgspec.convert(grade, Listed, from_attributes=True) for grade in grades if grade.anchor is None}
    return tuple(sorted(latest.values(), key=lambda grade: grade.overall or -1.0))


def scales(grades: Iterable[Grade], /) -> tuple[Calibration, ...]:
    """Reads the scale of every judge on its model in every medium from the studies of two originals or more it has finished, under the words judges read today."""
    sittings = grouped(
        ((grade.medium, judge, judgment.model), (grade.anchor, judgment.candidate, judgment.original))
        for grade in grades
        if grade.anchor is not None and not grade.reasons.get(State.UNUSABLE, ()) and grade.rubric == rubric_digest(grade.medium)
        for judge, judgment in grade.judges.items()
        if judgment.candidate and judgment.original is not None and not (judgment.aside or judgment.lacking)
    )
    return tuple(Calibration.of(*key, rows) for key, rows in sittings.items() if len({anchor.original for anchor, _, _ in rows}) > 1)
