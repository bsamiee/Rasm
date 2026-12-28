"""Grades from blind judgments, and the evidence that lets one pass."""

from collections.abc import Iterable, Iterator, Mapping
from datetime import datetime
from itertools import groupby
import math
from pathlib import Path
import re
import statistics
from typing import Final, override

import msgspec

from rasm.mahak.comparisons.comparison import Comparison, marked
from rasm.mahak.comparisons.pairs import Role
from rasm.mahak.grades.calibration import Calibration, CONFIDENCE, margin, Scores, Share
from rasm.mahak.judging.panels import certain, foreseen, named, told, unreliable
from rasm.mahak.judging.responses import Difference, Judgment
from rasm.mahak.judging.sessions import wording
from rasm.mahak.rubric.attributes import Attribute, CONTESTS, Discrimination, FLOOR, HALVES, overall, PASS, Severity, TRIALS, UNNAMED
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.captures import Anchor, Provenance
from rasm.mahak.views.coverage import Coverage
from rasm.mahak.views.frames import Frame, Side
from rasm.records.faults import completed, Outcome
from rasm.records.hashes import content_hash

# --- [VALUES] ---------------------------------------------------------------------------

SHARE: Final = 0.75
APART: Final = 0.5
STRAY: Final = 1.0
MOVING: Final[Mapping[str, float]] = {"drift": 0.03, "flicker": 0.01}

# --- [TYPES] ----------------------------------------------------------------------------


class Finding(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """A difference located in the source picture, with its size on the thing where known.

    `foreseen` names the judges who marked the place for this attribute before they knew the sides.
    """

    judge: str
    difference: Difference
    foreseen: tuple[str, ...] = ()
    millimeters: float | None = None
    source_pixel: tuple[float, float] | None = None
    position: tuple[float, float] | None = None
    crop: str = ""

    @override
    def __str__(self) -> str:
        """The attribute, the place and the loss in one sentence, with who saw it blind."""
        defect = self.difference.defect
        blind = f"seen blind by {', '.join(self.foreseen)}" if self.foreseen else "first named after the reveal"
        return f"{self.difference.attribute.label} is lost at x {defect.x}, y {defect.y} of {defect.picture}, {blind}: {self.difference.candidate}"


class Grade(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """One study: the blind grades, how sure they are, what limits them and the differences located afterwards.

    `overall` covers the attributes judged. `rubric` identifies the text every judge scored by, `margin` is how far the
    overall grade can lie above the true one. `hidden` counts the independent specimens no judge told from the real thing,
    `wanted` those chosen over it, and `pairs` the answers behind both.
    """

    at: datetime
    commit: str
    subject: str
    token: str
    medium: Medium
    digest: str
    rubric: str
    route: str = ""
    study: str = ""
    evidence: str = ""
    scope: str = ""
    sources: Mapping[Side, str] = {}
    samples: frozenset[str] = frozenset()
    origins: Mapping[Side, Provenance] = {}
    anchor: Anchor | None = None
    calibrations: Mapping[str, Calibration] = {}
    unusable: tuple[str, ...] = ()
    capped: tuple[str, ...] = ()
    provisional: tuple[str, ...] = ()
    attributes: Mapping[Attribute, float] = {}
    overall: float | None = None
    margin: float | None = None
    passed: bool = False
    told: Mapping[Discrimination, int] = {}
    hidden: Share = Share(0.0, 0)
    wanted: Share = Share(0.0, 0)
    pairs: int = 0
    measures: Mapping[str, float] = {}
    statistics: Mapping[str, float] = {}
    findings: tuple[Finding, ...] = ()
    keep: tuple[str, ...] = ()
    judges: Mapping[str, Scores] = {}

    @override
    def __str__(self) -> str:
        """The number with what it covers and how sure it is, each attribute, the lowest place, what is missing and the folder."""
        absent = tuple(attribute.label.casefold() for attribute in Attribute if attribute not in self.attributes)
        number = (
            "unusable" if self.unusable else "no grade" if self.overall is None else f"{self.overall:.1f} over {len(self.attributes)} of {len(Attribute)}",
            f"{', '.join(absent)} not shown" if absent and self.attributes else "",
            f"above {self.overall - self.margin:.1f} at {CONFIDENCE:.0%}" if self.overall is not None and self.margin is not None else "",
            "passed" if self.passed else "",
        )
        shown = ", ".join(f"{attribute.label.casefold()} {self.attributes[attribute]:g}" for attribute in Attribute if attribute in self.attributes)
        states = (("unusable", self.unusable), ("capped", self.capped), ("provisional", self.provisional))
        return "  ".join(
            filter(
                None,
                (
                    f"{self.subject}  {', '.join(filter(None, number))}",
                    shown,
                    self.scope,
                    next(map(str, self.findings), ""),
                    f"not told apart {self.hidden}" if self.hidden.of else "",
                    f"wanted {self.wanted}" if self.wanted.of else "",
                    *(f"{name}: {'; '.join(causes)}" for name, causes in states if causes),
                    str(Path(self.evidence).parent) if self.evidence else "",
                ),
            )
        )


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [JUDGES]


def rubric(medium: Medium, /) -> str:
    """Identifies the text a judge scores this medium by, so a scale settled on other words stops counting."""
    return content_hash(Grade, wording(medium)).hex()


def scales(history: Iterable[Grade], /) -> Mapping[tuple[Medium, str], Calibration]:
    """Reads the scale of every model in every medium from the studies of originals, under the words judges read today."""
    sittings = sorted(
        (
            (grade.medium, heard.model, grade.at, grade.anchor, heard)
            for grade in history
            if grade.anchor is not None and not grade.unusable and grade.rubric == rubric(grade.medium)
            for heard in grade.judges.values()
            if not heard.replaced
        ),
        key=lambda sitting: sitting[:3],
    )
    held = ((key, Calibration.of(key[0], ((anchor, heard) for _, _, _, anchor, heard in group))) for key, group in groupby(sittings, key=lambda sitting: sitting[:2]))
    return {key: scale for key, scale in held if scale is not None}


def seen(comparison: Comparison, grade: Grade, /) -> bool:
    """Whether a study shows a picture, a specimen or a source this comparison shows."""

    def traces(samples: Iterable[str], origins: Mapping[Side, Provenance], /) -> frozenset[str]:
        return frozenset((*samples, *(text.strip().casefold() for origin in origins.values() for text in (origin.specimen, origin.input) if text.strip())))

    return not traces(grade.samples, grade.origins).isdisjoint(traces((frame.source for frame in comparison.frames), comparison.origins))


def screened(comparison: Comparison, judgments: tuple[Judgment, ...], known: Mapping[str, Calibration], /) -> tuple[Judgment, ...]:
    """Sets aside a second voice of one model, an unreliable judge and one whose 9.5 is not settled."""
    whole = tuple(judgment for judgment in judgments if judgment.ratings and not (judgment.replaced or judgment.waiting))
    voices = {judgment.model.strip().casefold(): judgment.judge for judgment in reversed(whole)}
    answered = tuple(judgment for judgment in whole if voices[judgment.model.strip().casefold()] == judgment.judge)
    doubted = doubts(comparison, answered)

    def cause(judgment: Judgment, /) -> str:
        match judgment:
            case Judgment(replaced=str(reason)) if reason or judgment.waiting:
                return reason
            case _ if judgment not in answered:
                return "duplicate model or missing ratings"
            case _:
                strayed = known[judgment.judge].doubts if judgment.judge in known else ()
                return "; ".join(filter(None, (unreliable(comparison, judgment.preferences, doubted), *strayed)))

    return tuple(msgspec.structs.replace(judgment, replaced=cause(judgment)) for judgment in judgments)


def doubts(comparison: Comparison, judgments: tuple[Judgment, ...], /) -> frozenset[str]:
    """Names the pairs of two real pictures in which every judge saw a made one."""
    return frozenset.intersection(*(certain(comparison, judgment.preferences) for judgment in judgments)) if len(judgments) > 1 else frozenset()


def scored(comparison: Comparison, judgment: Judgment, /) -> Scores:
    """Keeps what one judge gave both sides, with its view of the hidden photograph and of the pictures it saw twice."""
    originals = tuple(score for rating in judgment.reference if (score := rating.score) is not None) if comparison.real_reference else ()
    changes = tuple(second - first for before, after in judgment.repeated if (first := before.score) is not None and (second := after.score) is not None)
    moments, _, _ = told(comparison, (judgment,))
    return Scores(
        model=judgment.model,
        candidate=judgment.grades,
        reference=judgment.opponent,
        told=moments,
        original=statistics.fmean(originals) if originals else None,
        repeat=math.sqrt(statistics.fmean(change * change for change in changes)) if changes else None,
        substance=named(comparison, judgment.recognitions, Side.CANDIDATE) or "",
        replaced=judgment.replaced,
        open=judgment.open,
        waiting=judgment.waiting,
        fallen=judgment.fallen,
        usage=judgment.usage,
    )


# --- [GRADES]


def grade(
    comparison: Comparison,
    coverage: Coverage,
    token: str,
    families: frozenset[str],
    judgments: tuple[Judgment, ...],
    measures: Mapping[str, float],
    texture: Mapping[str, float],
    history: Iterable[Grade],
    /,
    *,
    at: datetime,
) -> Outcome[Grade]:
    """Grades a study from its blind ratings, and passes one whose judges are settled, whose evidence is whole and whose specimens stand beside the real thing untold or are wanted over a made one."""
    medium, anchor = comparison.medium, comparison.anchor
    settled = scales(previous for previous in history if previous.medium is medium and previous.study != comparison.study and not seen(comparison, previous)) if anchor is None else {}
    known = {judgment.judge: settled[medium, judgment.model] for judgment in judgments if (medium, judgment.model) in settled}
    judgments = screened(comparison, judgments, known)
    counted = tuple(judgment for judgment in judgments if judgment.ratings and not (judgment.replaced or judgment.waiting))
    heard = {judgment.judge: scored(comparison, judgment) for judgment in judgments}
    given = {attribute: sorted(judgment.grades[attribute] for judgment in counted if attribute in judgment.grades) for attribute in Attribute}
    grades = {attribute: statistics.median_low(scores) for attribute, scores in given.items() if scores}
    moments, chosen, pairs = told(comparison, counted)
    specimens = comparison.independent if pairs else 0
    hidden = Share(specimens * moments.get(Discrimination.NOT_AT_ALL, 0) / max(pairs, 1), specimens if comparison.real_reference else 0)
    wanted = Share(specimens * chosen / max(pairs, 1), specimens)
    beside = hidden.majority if comparison.real_reference else wanted.of >= CONTESTS and wanted.mean >= SHARE
    caps = limits(comparison, counted, families, moments)
    score = min((overall(grades.values()), *caps.values())) if grades else None
    within = margin(known[judgment.judge] for judgment in counted) if counted and all(judgment.judge in known for judgment in counted) else None
    provisional = (
        *(coverage.lacking if anchor is None else ()),
        *lacking(comparison, counted, given, pairs),
        *(f"{judgment.judge} replaced: {judgment.replaced}" for judgment in judgments if judgment.replaced),
        *(f"waits for {judgment.judge}: {', '.join(judgment.waiting)}" for judgment in judgments if judgment.waiting),
        *(f"{judgment.judge} {issue}" for judgment in judgments for issue in judgment.open),
        *(f"{name} {comparison.motion[name] / limit:.1f} times its limit" for name, limit in MOVING.items() if comparison.motion.get(name, 0.0) > limit),
        *(f"{judge} moved {scores.repeat:.1f} points on pictures it saw twice" for judge, scores in heard.items() if scores.repeat is not None and scores.repeat > STRAY),
        *(cause for judgment in counted if anchor is None for cause in unsettled(medium, heard[judgment.judge], known.get(judgment.judge), judgment.judge)),
        *((unproven(hidden, wanted),) if anchor is None and pairs and not beside else ()),
        *((f"spread of the judges reaches {score - within:.1f}",) if score is not None and within is not None and score >= PASS and score - within <= HALVES else ()),
    )
    reached = grades.keys() == set(Attribute) and score is not None and score >= PASS and min(grades.values()) >= FLOOR
    return completed(findings(comparison, counted, grades)).map(
        lambda located: Grade(
            at=at,
            commit=comparison.commit,
            subject=comparison.subject,
            token=token,
            medium=medium,
            digest=comparison.digest,
            rubric=rubric(medium),
            route=comparison.route,
            study=comparison.study,
            evidence=str(comparison.folder / "comparison.json"),
            scope=coverage.scope,
            sources=comparison.sources,
            samples=frozenset(frame.source for frame in comparison.frames) if anchor is not None else frozenset(),
            origins=comparison.origins,
            anchor=anchor,
            calibrations=known,
            unusable=comparison.faults,
            capped=() if comparison.faults else tuple(caps),
            provisional=provisional,
            attributes={} if comparison.faults else grades,
            overall=None if comparison.faults else score,
            margin=within,
            passed=reached and anchor is None and not (comparison.faults or provisional or caps),
            told=moments,
            hidden=hidden,
            wanted=wanted,
            pairs=pairs,
            measures=measures,
            statistics={**texture, **comparison.motion},
            findings=located,
            keep=tuple(dict.fromkeys(strength for judgment in counted for strength in judgment.diagnosis.strengths))[:3],
            judges=heard,
        )
    )


def unproven(hidden: Share, wanted: Share, /) -> str:
    """Says what the choices of the judges do not show yet, beside the real thing or beside a made one."""
    return (
        f"not told from the real thing in {hidden} specimens, which does not show that most cannot be told"
        if hidden.of
        else f"wanted in {wanted} specimens, where a made opponent takes {SHARE:.0%} of {CONTESTS} or more"
    )


def limits(comparison: Comparison, judges: tuple[Judgment, ...], families: frozenset[str], moments: Mapping[Discrimination, int], /) -> Mapping[str, float]:
    """Gives each reason that caps the grade, with the highest grade it leaves."""

    def family(name: str, /) -> bool:
        words = set(re.findall(r"\w+", name.casefold()))
        return any(set(re.findall(r"\w+", kind.casefold())) <= words for kind in families if kind.strip())

    called = tuple(
        own
        for judgment in judges
        if families
        and comparison.real_reference
        and (real := named(comparison, judgment.recognitions, Side.REFERENCE)) is not None
        and family(real)
        and (own := named(comparison, judgment.recognitions, Side.CANDIDATE)) is not None
    )
    strange = tuple(name for name in called if not family(name))
    total, soon = sum(moments.values()), moments.get(Discrimination.AT_ONCE, 0)
    late = soon + moments.get(Discrimination.AFTER_A_LOOK, 0)
    reasons = (
        (len(called) >= 2 and 2 * len(strange) > len(called), f"called {', '.join(sorted(set(strange)))} by {len(strange)} of {len(called)}", UNNAMED),
        (total > 0 and soon >= SHARE * total, f"told at once in {soon} of {total} pairs", Discrimination.AT_ONCE.leaves),
        (late >= SHARE * total > soon, f"told in {late} of {total} pairs", Discrimination.AFTER_A_LOOK.leaves),
    )
    return {reason: limit for applies, reason, limit in reasons if applies}


def lacking(comparison: Comparison, judges: tuple[Judgment, ...], given: Mapping[Attribute, list[float]], pairs: int, /) -> tuple[str, ...]:
    """Names the evidence a complete grade still needs."""
    alone, least = comparison.anchor is None, comparison.medium.judges
    expected = max(least, len(judges)) * (TRIALS if comparison.real_reference else CONTESTS)
    few = tuple(attribute for attribute, scores in given.items() if len(scores) < least)
    unopposed = tuple(attribute for attribute in Attribute if sum(attribute in judgment.opponent for judgment in judges) < least)
    apart = tuple(attribute for attribute, scores in given.items() if len(scores) == 2 and (scores[-1] - scores[0] > APART if scores[-1] < HALVES else scores[0] != scores[-1]))
    controls = sum(pair.role is Role.REFERENCE for pair in comparison.pairs)
    doubted = doubts(comparison, judges)
    requirements = (
        (alone and Side.REFERENCE not in comparison.origins, "reference captures absent"),
        (len(comparison.sources) > 1 and len(set(comparison.sources.values())) == 1, "identical candidate and reference media"),
        (bool(comparison.missing), f"subject gap: {comparison.missing}"),
        (len(judges) < least, f"{len(judges)} of {least} judges"),
        (bool(few), f"insufficient ratings for {' '.join(few)}"),
        (alone and bool(unopposed), f"insufficient reference ratings for {' '.join(unopposed)}"),
        (alone and comparison.real_reference and controls < 2, f"only {controls} matched reference controls"),
        (bool(apart), f"judges apart on {' '.join(apart)}"),
        (alone and bool(doubted), f"reference reads as made in {' '.join(sorted(doubted))}"),
        (alone and pairs < expected, f"{pairs} of {expected} independent blind decisions"),
    )
    return (
        *(f"{side} states no {', '.join(origin.lacking)}" for side, origin in comparison.origins.items() if origin.lacking),
        *(reason for applies, reason in requirements if applies),
        *comparison.omitted,
    )


def unsettled(medium: Medium, scores: Scores, scale: Calibration | None, judge: str, /) -> tuple[str, ...]:
    """Says why the scale of a judge does not cover what it graded here."""
    match scale:
        case None:
            return (f"{judge} has no settled scale for {medium}",)
        case _:
            untested = scores.candidate.keys() - scale.attributes
            drifted = scores.original is not None and abs(scores.original - scale.center) > scale.reach
    return (
        *((f"{judge} was never shown a known loss of {' '.join(sorted(untested))}",) if untested else ()),
        *((f"{judge} gives this photograph {scores.original:.1f} and its originals {scale.center:.1f} ± {scale.reach:.1f}",) if drifted else ()),
    )


# --- [DEFECTS]


def findings(comparison: Comparison, judges: tuple[Judgment, ...], grades: Mapping[Attribute, float], /) -> Iterator[Outcome[Finding]]:
    """Locates the five most severe differences of each attribute in their source picture, weakest attribute first."""
    severities = tuple(Severity)
    found = sorted(
        (
            (grades.get(difference.attribute, math.inf), difference.attribute, severities.index(difference.defect.severity), judgment.judge, difference, frame)
            for judgment in judges
            for difference in judgment.diagnosis.differences
            if (frame := comparison.pictures.get(difference.defect.picture)) is not None and frame.side is Side.CANDIDATE and difference.defect.located(frame)
        ),
        key=lambda entry: entry[:4],
    )

    def located(judge: str, difference: Difference, frame: Frame, /) -> Outcome[Finding]:
        defect = difference.defect
        target = comparison.folder / "defects" / f"{difference.attribute}-{judge}-{content_hash(Difference, difference).hex()}.png"
        return marked(comparison, frame, (defect.x, defect.y), defect.across, target).map(
            lambda path: Finding(
                judge=judge,
                difference=difference,
                foreseen=foreseen(comparison, judges, difference),
                millimeters=None if frame.pitch is None else 1000.0 * frame.pitch * defect.across,
                source_pixel=frame.source_pixel(defect.x, defect.y),
                position=frame.position(defect.x + 0.5, defect.y + 0.5),
                crop=str(path),
            )
        )

    return (located(judge, difference, frame) for _, group in groupby(found, key=lambda entry: entry[1]) for _, _, _, judge, difference, frame in tuple(group)[:5])
