"""Grade a comparison against its calibrated judges and earlier sittings."""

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

_PASS_GRADE: Final = 9.5
_CONFIDENCE: Final = 0.95
_MIN_PREFERENCE_SHARE: Final = 0.75

# --- [TYPES] ----------------------------------------------------------------------------

# --- [CALIBRATION]


class _Share(msgspec.Struct, frozen=True, dict=True):
    held: float = 0.0
    of: int = 0

    @classmethod
    def from_specimens(cls, specimens: Iterable[Iterable[bool | float]], /) -> Self:
        means = tuple(statistics.fmean(marks) for marks in map(tuple, specimens) if marks)
        return cls(held=math.fsum(means), of=len(means))

    @cached_property
    def lower_bound(self) -> float:
        return float(numpy.nan_to_num(stats.beta.ppf(1.0 - _CONFIDENCE, self.held, self.of - self.held + 1.0)))

    @override
    def __str__(self) -> str:
        return f"{self.held:.3g} of {self.of} (at least {self.lower_bound:.0%} of all)"


class Calibration(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """A judge has a separate scale for each medium and model."""

    medium: Medium
    judge: str
    model: str
    originals: frozenset[str]
    attributes: frozenset[Attribute]
    kept: _Share
    withheld: _Share
    ordered: _Share
    center: float
    spread: float

    @classmethod
    def from_grades(cls, grades: Iterable["Grade"], /) -> tuple[Self, ...]:
        """Two originals suffice to report a scale. Its confidence bounds determine whether it has settled."""
        sittings = grouped(
            ((grade.medium, judge, judgment.model), (grade.anchor, judgment.candidate, judgment.original))
            for grade in grades
            if grade.anchor is not None and not grade.reasons.get(_State.UNUSABLE, ()) and grade.rubric == rubric_digest(grade.medium)
            for judge, judgment in grade.judges.items()
            if judgment.candidate and judgment.original is not None and not (judgment.aside or judgment.lacking)
        )
        return tuple(cls._from_sittings(*key, rows) for key, rows in sittings.items() if len({anchor.original for anchor, _, _ in rows}) > 1)

    @classmethod
    def _from_sittings(cls, medium: Medium, judge: str, model: str, sittings: Iterable[tuple[Anchor, Mapping[Attribute, float], float]], /) -> Self:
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
            kept=_Share.from_specimens([score >= _PASS_GRADE for anchor, score in ladder if anchor.difference == 0.0] for ladder in ladders),
            withheld=_Share.from_specimens([score < _PASS_GRADE for anchor, score in ladder if anchor.difference >= 4.0] for ladder in ladders),
            ordered=_Share.from_specimens(
                [((finer > coarser) + (finer >= coarser)) / 2.0 for (less, finer), (more, coarser) in combinations(ladder, 2) if less.loss == more.loss and more.difference - less.difference >= 1.0]
                for ladder in ladders
            ),
            center=statistics.fmean(levels),
            spread=statistics.stdev(levels),
        )

    @cached_property
    def _doubts(self) -> tuple[str, ...]:
        claims = ((self.kept, f"gives untouched originals {_PASS_GRADE:g}"), (self.withheld, f"withholds {_PASS_GRADE:g} from a plain loss"), (self.ordered, "puts losses in the order of their size"))
        return active_messages((share.lower_bound <= 0.5, f"{claim} in only {share}") for share, claim in claims)

    @cached_property
    def _tolerance(self) -> float:
        """Two-sided prediction half-interval for a new hidden original."""
        return float(stats.t.ppf(0.5 + _CONFIDENCE / 2.0, len(self.originals) - 1)) * self.spread * math.sqrt(1.0 + 1.0 / len(self.originals))

    def gaps_for(self, judgment: Judgment, /) -> tuple[str, ...]:
        """The hidden original and all rated attributes must lie within the calibration."""
        untested, original = judgment.candidate.keys() - self.attributes, self.center if judgment.original is None else judgment.original
        gaps = (
            (untested, f"was never shown a known loss of {format_attributes(untested)}"),
            (abs(original - self.center) > self._tolerance, f"gives this recording {original:.1f} and the originals {self.center:.1f} ± {self._tolerance:.1f}"),
        )
        return (*self._doubts, *active_messages(gaps))

    @override
    def __str__(self) -> str:
        return (
            f"{self.medium}  {' on '.join(dict.fromkeys((self.judge, self.model)))}  {'open' if self._doubts else 'settled'}  originals kept {self.kept}  plain losses withheld {self.withheld}  "
            f"order {self.ordered}  originals {self.center:.2f} ± {self._tolerance:.2f}  tested on {format_attributes(self.attributes)}"
        )


# --- [GRADES]


class _Finding(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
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


class _State(FieldEnum):
    UNUSABLE = "unusable", "unusable"
    CAPPED = "capped", "capped"
    PROVISIONAL = "provisional", "still needs"
    OPEN = "open", "open"

    lead: str


class Grade(Compared, frozen=True, kw_only=True, omit_defaults=True):
    """Recorded verdict for one comparison, with per-attribute scores, uncertainty margin, shares, defects, and judgments."""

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
    reasons: Mapping[_State, tuple[str, ...]] = {}
    hidden: _Share = _Share()
    wanted: Mapping[Side, _Share] = {}
    statistics: Mapping[str, float] = {}
    findings: tuple[_Finding, ...] = ()
    keep: tuple[str, ...] = ()
    judges: Mapping[str, Judgment] = {}

    @classmethod
    def load(cls, *paths: Path) -> Outcome[tuple[Self, ...]]:
        """Reads all JSONL grades across `paths` in chronological order, ignoring absent files."""
        records = msgspec.json.Decoder(cls).decode_lines
        files = accumulated(RecordFile(path=path, decoder=records).found() for path in dict.fromkeys(paths))
        return files.map(lambda held: tuple(sorted((grade for grades in held for grade in grades.default_value([])), key=lambda grade: grade.at)))

    @staticmethod
    def latest(grades: Iterable["Grade"], /) -> tuple["Grade", ...]:
        """One line per subject, medium and route, lowest first. Anchors inform calibration alone."""
        latest = {(grade.subject, grade.medium, grade.route): grade for grade in grades if grade.anchor is None}
        return tuple(msgspec.convert(grade, _ListedGrade, from_attributes=True) for grade in sorted(latest.values(), key=lambda grade: grade.overall or -1.0))

    @property
    def _headline(self) -> str:
        match self:
            case Grade(reasons={_State.UNUSABLE: (_, *_)}):
                return f"{self.subject}: unusable"
            case Grade(overall=float(overall), margin=margin):
                absent = format_attributes(frozenset(Attribute) - self.attributes.keys())
                parts = active_messages((
                    (True, f"{overall:.1f} over {len(self.attributes)} of {len(Attribute)}"),
                    (absent, f"{absent} not shown"),
                    (margin is not None, f"above {overall - (margin or 0.0):.1f} at {_CONFIDENCE:.0%}"),
                    (self.passed, "passed"),
                ))
            case _:
                parts = ("no grade" if self.judges else "not judged",)
        flags = (state for state in (_State.CAPPED, _State.PROVISIONAL) if self.reasons.get(state))
        return f"{self.subject}: {', '.join((*parts, *flags))}"

    @override
    def __str__(self) -> str:
        own = self.wanted.get(Side.CANDIDATE, _Share())
        ranked = sorted(self.measures.items(), key=lambda held: held[1], reverse=True)
        apart = ", ".join(f"{self.readings.get(name, name)} ({value:.1f})" for name, value in ranked if value > 1.0)
        within = ", ".join(name for name, value in ranked if value <= 1.0)
        unjudged = not self.attributes and not self.reasons.get(_State.UNUSABLE, ())
        numbers = (
            (apart, f"stands apart: {apart}, where two parts of the reference differ by 1"),
            (within, f"no further than the reference from itself: {within}"),
            (ranked, "numbers find faults and pass nothing"),
            (not ranked and self.medium is Medium.MATERIAL, "no comparable texture measurements"),
        )
        rows = (
            (True, self._headline),
            (self.attributes, ", ".join(f"{attribute.label.casefold()} {grade:g}" for attribute, grade in self.attributes.items())),
            (self.scope, self.scope),
            *(numbers if unjudged else ()),
            (self.hidden.of, f"not told from the real thing in {self.hidden}"),
            (own.of, f"wanted in {own}, {_contest_summary(self, self.wanted)}"),
            *((True, str(finding)) for finding in self.findings[:1]),
            (len(self.findings) > 1, f"{len(self.findings) - 1} more in {self.folder}/defects"),
            *((True, f"{state.lead}: {reason}") for state in _State for reason in self.reasons.get(state, ())),
        )
        return "\n  ".join(active_messages(rows))


class _ListedGrade(Grade, frozen=True, kw_only=True, omit_defaults=True):
    @override
    def __str__(self) -> str:
        return self._headline


# --- [DECISION]


class Decision(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """One decision shares its judge selection, scores and margin across all verdict rules."""

    comparison: Comparison
    judges: Mapping[str, Judgment]
    history: tuple[Grade, ...] = ()

    # --- [JUDGES]

    @cached_property
    def _complete_judges(self) -> Mapping[str, Judgment]:
        return {judge: judgment for judge, judgment in self.judges.items() if not judgment.lacking}

    @cached_property
    def _unanimously_doubted(self) -> frozenset[str]:
        return frozenset.intersection(*(judgment.invented for judgment in self._complete_judges.values())) if len(self._complete_judges) > 1 else frozenset()

    @cached_property
    def _excluded_judges(self) -> Mapping[str, str]:
        if self.comparison.anchor is not None:
            return {}
        shown, seated = Counter(pair.role for pair in self.comparison.pairs), tuple(self._complete_judges.items())

        def check_controls(nth: int, judgment: Judgment, /) -> Iterator[tuple[object, str]]:
            twin, invented = next((other for other, earlier in seated[:nth] if judgment.models & earlier.models), ""), len(judgment.invented - self._unanimously_doubted)
            yield twin, f"same model as {twin}"
            yield judgment.missed, f"missed a plain loss in {judgment.missed} of {shown[Role.DEGRADED]} pairs"
            yield invented, f"saw a made picture in {invented} of {shown[Role.REFERENCE]} pairs of real ones"

        return {judge: "; ".join(reasons) for nth, (judge, judgment) in enumerate(seated) if (reasons := active_messages(check_controls(nth, judgment)))}

    @cached_property
    def _calibrations(self) -> Mapping[str, Calibration]:
        def traces(sources: Iterable[str], origins: Mapping[Side, Provenance], /, *names: str) -> frozenset[str]:
            return frozenset(sources) | _specimen_tokens(*names, *(text for origin in origins.values() for text in (origin.specimen, origin.input, origin.settings.get("file", ""))))

        own = self.comparison
        if own.anchor is not None:
            return {}
        identity = own.study, own.digest, rubric_digest(own.medium)
        shown = traces((frame.source for frame in own.frames), own.origins, *dict.fromkeys(frame.specimen for frame in own.frames))
        again = (old.calibrations.values() for old in self.history if (old.study, old.digest, old.rubric) == identity)
        earlier = (scale for scale in chain.from_iterable(again) if shown.isdisjoint(_specimen_tokens(*scale.originals)))
        apart = Calibration.from_grades(
            old for old in self.history if old.anchor is not None and old.medium is own.medium and old.study != own.study and shown.isdisjoint(traces(old.samples, old.origins))
        )
        held = {(scale.medium, scale.judge, scale.model): scale for scale in chain(earlier, apart)}
        return {judge: held[key] for judge, judgment in self.judges.items() if (key := (own.medium, judge, judgment.model)) in held}

    @cached_property
    def _calibration_gaps(self) -> Mapping[str, tuple[str, ...]]:
        missing = (f"has no settled scale for {self.comparison.medium}",)
        return {
            judge: self._calibrations[judge].gaps_for(judgment) if judge in self._calibrations else missing for judge, judgment in self._complete_judges.items() if judge not in self._excluded_judges
        }

    @cached_property
    def _counted_judges(self) -> Mapping[str, Judgment]:
        settled = tuple(judge for judge, causes in self._calibration_gaps.items() if not causes)
        return {judge: self.judges[judge] for judge in (settled if len(settled) >= self.comparison.medium.judges else self._calibration_gaps)}

    # --- [EVIDENCE]

    @cached_property
    def _attribute_scores(self) -> Mapping[Attribute, tuple[float, ...]]:
        scores = grouped(entry for judgment in self._counted_judges.values() for entry in judgment.candidate.items())
        return {item: tuple(sorted(scores[item])) for item in Attribute if item in scores}

    @cached_property
    def _discriminations(self) -> Counter[Discrimination]:
        return Counter({when: sum(judgment.told.get(when, 0) for judgment in self._counted_judges.values()) for when in Discrimination})

    @cached_property
    def _specimen_shares(self) -> tuple[_Share, Mapping[Side, _Share]]:
        total = self._discriminations.total()
        specimens = self.comparison.independent_samples if total else 0

        def share_of(count: int, /) -> _Share:
            return _Share(specimens * count / max(total, 1), specimens)

        hidden = share_of(self._discriminations[Discrimination.NOT_AT_ALL]) if self.comparison.reference_provenance.route.recorded else _Share()
        return hidden, {side: share_of(sum(judgment.wanted.get(side, 0) for judgment in self._counted_judges.values())) for side in Side}

    @cached_property
    def _score_caps(self) -> Mapping[str, float]:
        def words(name: str, /) -> frozenset[str]:
            return frozenset(re.findall(r"\w+", name.casefold()))

        if not self.comparison.reference_provenance.route.recorded:
            return {}
        families = tuple(filter(None, map(words, self.comparison.families)))

        def is_recognized(name: str, /) -> bool:
            called = words(name)
            return any(family <= called for family in families)

        named = tuple(held.called[Side.CANDIDATE] for held in self._counted_judges.values() if held.called.keys() == set(Side) and is_recognized(held.called[Side.REFERENCE]))
        strange = tuple(name for name in named if not is_recognized(name))
        total, soon = self._discriminations.total(), self._discriminations[Discrimination.AT_ONCE]
        late = total - self._discriminations[Discrimination.NOT_AT_ALL]
        rows = (
            (len(named) >= 2 and 2 * len(strange) > len(named), f"called {', '.join(sorted(set(strange)))} by {len(strange)} of {len(named)}", 3.0),
            (soon >= _MIN_PREFERENCE_SHARE * total > 0, f"told at once in {soon} of {total} pairs", Discrimination.AT_ONCE.leaves),
            (late >= _MIN_PREFERENCE_SHARE * total > soon, f"told in {late} of {total} pairs", Discrimination.AFTER_A_LOOK.leaves),
        )
        return {said: leaves for applies, said, leaves in rows if applies}

    @cached_property
    def _margin(self) -> float | None:
        held = tuple(self._calibrations[judge] for judge in self._counted_judges if judge in self._calibrations)
        known = held and len(held) == len(self._counted_judges)
        return float(stats.t.ppf(_CONFIDENCE, min(len(scale.originals) for scale in held) - 1)) * math.hypot(*(scale.spread for scale in held)) / len(held) if known else None

    # --- [RULES]

    def _provisional_reasons(self, score: float, /) -> Iterator[str]:
        comparison, surest = self.comparison, score - (self._margin or 0.0)
        for judge, judgment in self.judges.items():
            given, asked = judgment.usage.questions, judgment.usage.questions + judgment.lacking
            waits = f"has answered {given} of {asked} questions, and the rest wait in {judgment.folder}" if judgment.folder else f"gave no answer to {judgment.lacking} of {asked} questions"
            yield from active_messages((
                (judgment.lacking, ": ".join(filter(None, (f"{judge} {waits}", "; ".join(judgment.refusals))))),
                (judge in self._excluded_judges, f"{judge} does not count: {self._excluded_judges.get(judge)}"),
                (judgment.repeat > 1.0, f"{judge} moved {judgment.repeat:.1f} points on pictures seen twice"),
            ))
        yield from comparison.missing_requirements
        moved = ((name, comparison.motion.get(name, 0.0) / limit) for name, limit in (("drift", 0.03), ("flicker", 0.01)))
        yield from (f"{name} {times:.1f} times its limit" for name, times in moved if times > 1.0)
        yield from chain(self._claim_requirements(), self._history_constraints()) if comparison.anchor is None else ()
        yield from active_messages(((score >= _PASS_GRADE and surest <= HALF_STEP_LIMIT, f"spread of the judges reaches {surest:.1f}"),))

    def _claim_requirements(self) -> Iterator[str]:
        comparison, judges, least, controls = self.comparison, len(self._counted_judges), self.comparison.medium.judges, sum(pair.role is Role.REFERENCE for pair in self.comparison.pairs)
        real, settled, (untold, wanted) = comparison.reference_provenance.route.recorded, comparison.coverage.settled, self._specimen_shares
        few = tuple(item for item in settled if judges >= least > len(self._attribute_scores.get(item, ())))
        unopposed = tuple(item for item in settled if judges >= least > sum(item in judgment.reference for judgment in self._counted_judges.values()))
        apart = tuple(item for item, scores in self._attribute_scores.items() if len(scores) == 2 and scores[1] - scores[0] > (0.5 if scores[1] < HALF_STEP_LIMIT else 0.0))
        yield from active_messages((
            (len(comparison.sources) > len(set(comparison.sources.values())), "two different things, as both sides hold the same pictures"),
            (judges < least, f"{least} independent judges, each a person or another model, and {judges} of them so far"),
            (few, f"{least} grades for {format_attributes(few)}, which the pictures show"),
            (unopposed, f"{least} grades of the reference for {format_attributes(unopposed)}"),
            (real and controls < 2, f"two pairs of real pictures at one scale, and it has {controls}"),
            (apart, f"judges who agree on {format_attributes(apart)}"),
            (self._unanimously_doubted, f"a reference no judge takes for made, as all do in {len(self._unanimously_doubted)} of {controls} pairs of it"),
        ))
        yield from (f"{judge} {cause}" for judge in self._counted_judges for cause in self._calibration_gaps[judge])

        own, (samples, _) = wanted[Side.CANDIDATE], comparison.sample_limits
        proves = judges and Side.REFERENCE in comparison.origins and (not comparison.pairs or comparison.independent_samples >= samples)
        match real:
            case True if proves and untold.lower_bound <= 0.5:
                yield f"not told from the real thing in {untold}, which does not show that most cannot be told"
            case False if proves and own.held < _MIN_PREFERENCE_SHARE * max(own.of, samples):
                yield f"wanted in {own.held:.3g} of {own.of}, {_contest_summary(comparison, wanted)}. To stand beside a made thing takes {_MIN_PREFERENCE_SHARE * samples:.0f} of {samples}"

    def _history_constraints(self) -> Iterator[str]:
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
        yield from (f"study {study} gave the same pictures {before:.1f} at seed {seed}" for (study, seed), before in latest.items() if before < _PASS_GRADE and (study, seed) != (own.study, own.seed))

    def _open_notes(self) -> Iterator[tuple[object, str]]:
        for judge, causes in self._calibration_gaps.items():
            judgment, mean = self.judges[judge], _overall_score(self.judges[judge].candidate.values())
            again = " in ".join(filter(None, (f"{judge} can look at the marks again beside the reference", judgment.folder)))
            yield judge not in self._counted_judges and judgment.candidate, f"{judge} gives {mean:.1f} and is not counted beside settled judges: {'; '.join(causes)}"
            yield judgment.marks and not judgment.looked and self.comparison.anchor is None, ": ".join(filter(None, (again, "; ".join(judgment.refusals))))

    # --- [GRADE]

    def _findings(self, grades: Mapping[Attribute, float], /) -> tuple[_Finding, ...]:
        comparison, opposite = self.comparison, grouped((own.file, other) for own, other in self.comparison.matching.pairs)
        found = sorted(
            ((judge, held) for judge, judgment in self._counted_judges.items() for held in judgment.differences),
            key=lambda row: (grades.get(row[1].attribute, math.inf), row[1].attribute, row[1].defect.severity.leaves, row[0]),
        )

        def write_defect_crop(views: tuple[Frame, ...], defect: Defect, target: Path, /) -> Outcome[Path]:
            parts = tuple(frame.crop_around(defect.x, defect.y, max(CROP_SIZE // 2, 2 * defect.across + 32)) for frame in views)
            place = defect.in_frame(views[0], parts[0], target.name)

            def composite(shown: tuple[ImageCodes, ...], /) -> ImageCodes:
                rows, columns = numpy.ogrid[: parts[0].rows, : parts[0].columns]
                ring = numpy.abs(numpy.hypot(columns - place.x, rows - place.y) - place.across / 2.0 - 4.0) < 1.5
                gap = numpy.full((parts[0].rows, 16, 3), 128, numpy.uint8)
                return numpy.hstack((numpy.where(ring[..., None], numpy.array((255, 0, 255), numpy.uint8), shown[0]), *chain.from_iterable((gap, codes) for codes in shown[1:])))

            return completed(read_frame(part, comparison.source_path(part)) for part in parts).map(composite).bind(lambda codes: write_codes(target, codes))

        def locate_finding(judge: str, held: Difference, /) -> _Finding:
            frame, defect = comparison.pictures[held.defect.picture], held.defect
            target = comparison.folder / "defects" / f"{held.attribute.name.lower()}-{content_hash(Difference, held, judge).hex()[:12]}.png"
            crop = Ok(target) if target.is_file() else write_defect_crop((frame, *opposite.get(frame.file, ())), defect, target)
            alike = ((other, mark.defect) for other, judgment in self._counted_judges.items() for mark in judgment.marks if mark.attribute is held.attribute)
            return _Finding(
                judge=judge,
                difference=held,
                foreseen=tuple(dict.fromkeys(other for other, mark in alike if mark.overlaps(defect, comparison.pictures))),
                checked=self._counted_judges[judge].looked,
                millimeters=None if frame.pitch is None or Factor.WIDTH in frame.estimated else 1000.0 * frame.pitch * defect.across,
                source=str(comparison.source_path(frame)),
                source_pixel=frame.source_pixel(defect.x, defect.y),
                position=frame.position(defect.x + 0.5, defect.y + 0.5),
                crop=crop.map(str).default_value(""),
            )

        worst = grouped((held.attribute, (judge, held)) for judge, held in found).values()
        return tuple(starmap(locate_finding, chain.from_iterable(rows[:CLIP_RUN] for rows in worst)))

    def grade(self, at: datetime, /) -> Grade:
        """Only a study of a candidate writes defect crops."""
        comparison, grades = self.comparison, {item: statistics.median_low(scores) for item, scores in self._attribute_scores.items()}
        score = min((_overall_score(grades.values()), *self._score_caps.values()))
        reasons = {
            _State.UNUSABLE: comparison.faults,
            _State.CAPPED: tuple(self._score_caps),
            _State.PROVISIONAL: tuple(self._provisional_reasons(score)),
            _State.OPEN: active_messages(self._open_notes()),
        }
        stands = comparison.anchor is None and not any(said for state, said in reasons.items() if state is not _State.OPEN)
        hidden, wanted = self._specimen_shares
        return Grade(
            **{name: getattr(comparison, name) for name in Compared.__struct_fields__},
            at=at,
            rubric=rubric_digest(comparison.medium),
            route=" / ".join(f"{side} {origin.route}" for side, origin in comparison.origins.items()),
            folder=str(comparison.folder),
            scope=comparison.coverage.scope,
            samples=frozenset(frame.source for frame in comparison.frames if comparison.anchor),
            calibrations=self._calibrations,
            attributes=grades,
            overall=score if grades else None,
            margin=self._margin,
            passed=stands and grades.keys() == set(Attribute) and score >= _PASS_GRADE and min(grades.values()) >= 9.3,
            reasons=reasons,
            hidden=hidden,
            wanted=wanted,
            statistics={**comparison.statistics, **comparison.motion},
            findings=() if comparison.anchor else self._findings(grades),
            keep=tuple(dict.fromkeys(strength for judgment in self._counted_judges.values() for strength in judgment.strengths))[:3],
            judges={judge: copy.replace(judgment, aside=self._excluded_judges.get(judge, ""), marks=(), differences=(), strengths=()) for judge, judgment in self.judges.items()},
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def _overall_score(grades: Iterable[float], /) -> float:
    held = tuple(grades) or (0.0,)
    return math.floor(10.0 * min(statistics.fmean(held), min(held) + 1.0) + 1e-9) / 10.0


def _contest_summary(thing: Compared, wanted: Mapping[Side, _Share], /) -> str:
    own, other = (wanted.get(side, _Share()) for side in Side)
    beside = "one" if thing.origins.get(Side.REFERENCE, Provenance()).route.recorded else "made thing"
    return f"the {beside} beside it in {other.held:.3g} and neither in {max(0.0, round(own.of - own.held - other.held, 6)):.3g}"


def _specimen_tokens(*texts: str) -> frozenset[str]:
    link, said = r"\w+://[^\s,]+", tuple(text.strip().casefold() for text in texts if text.strip())
    addresses = tuple(address.rstrip("/") for text in said for address in re.findall(link, text))
    parts = (*(re.sub(link, " ", text) for text in said), *(address.rpartition("/")[2] for address in addresses))
    words = (word for part in parts for word in re.findall(r"[^\W_]+(?:[.-][^\W_]+)*", part) if re.search(r"\d[^\W\d_]|^\d{4}(?:-\d{2,4})+$", word) is None)
    return frozenset((*said, *addresses, *(word for word in words if sum(map(str.isdecimal, word)) > 4)))
