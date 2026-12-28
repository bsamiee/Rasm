"""Grades from blind judgments, and the evidence that lets one pass."""

from collections.abc import Iterable, Iterator, Mapping
from datetime import datetime
from itertools import chain
import math
import re
import statistics
from typing import Final

from rasm.mahak.comparisons.comparison import Comparison
from rasm.mahak.comparisons.pairs import Role
from rasm.mahak.grades.calibration import margin, Scores
from rasm.mahak.grades.choices import Choice, choices, Contest, doubts, mistakes
from rasm.mahak.grades.findings import fallen, findings
from rasm.mahak.grades.record import Grade, scales
from rasm.mahak.judging.responses import Judgment, Recognition, weakest
from rasm.mahak.judging.sessions import rubric
from rasm.mahak.rubric.attributes import Attribute, Discrimination, FLOOR, HALVES, overall, PASS, UNNAMED
from rasm.mahak.subjects.captures import Provenance
from rasm.mahak.views.coverage import worded
from rasm.mahak.views.frames import Side
from rasm.records.faults import completed, Outcome

# --- [VALUES] ---------------------------------------------------------------------------

SHARE: Final = 0.75
APART: Final = 0.5
STRAY: Final = 1.0
MOVING: Final[Mapping[str, float]] = {"drift": 0.03, "flicker": 0.01}

# --- [OPERATIONS] -----------------------------------------------------------------------


def grade(comparison: Comparison, judgments: tuple[Judgment, ...], history: Iterable[Grade], /, *, at: datetime) -> Outcome[Grade]:
    """Grades a study from its blind ratings, and passes one whose judges are settled, whose evidence is whole and which stands beside the real thing untold or is wanted over a made one.

    Judges with a settled scale decide alone once a medium has enough of them. Until then every judge without a mistake
    counts, and the grade stays provisional. A study that calibrates judges passes nothing.

    Returns:
        The grade with all that holds it back, or the fault of a picture a finding could not be marked in.
    """
    medium, alone, earlier = comparison.medium, comparison.anchor is None, tuple(history)
    whole = tuple(judgment for judgment in judgments if judgment.ratings and not judgment.lacking)
    doubted = doubts(comparison, whole)
    aside = dict(_aside(comparison, whole, doubted)) if alone else {}
    heard = {judgment.judge: scored(comparison, judgment, aside.get(judgment.judge, "")) for judgment in judgments}
    held = scales(old for old in earlier if old.medium is medium and old.study != comparison.study and not seen(comparison, old)) if alone else {}
    known = {judge: scale for judge, scores in heard.items() if (scale := held.get((medium, judge, scores.model))) is not None}
    reliable = tuple(judgment for judgment in whole if judgment.judge not in aside)
    uncovered = {judgment.judge: tuple(known[judgment.judge].uncovered(heard[judgment.judge])) if judgment.judge in known else (f"has no settled scale for {medium}",) for judgment in reliable}
    settled = tuple(judgment for judgment in reliable if not uncovered[judgment.judge])
    counted = settled if len(settled) >= medium.judges else reliable

    given = {attribute: sorted(scores.candidate[attribute] for judgment in counted for scores in (heard[judgment.judge],) if attribute in scores.candidate) for attribute in Attribute}
    grades = {attribute: statistics.median_low(scores) for attribute, scores in given.items() if scores}
    chosen = tuple(chain.from_iterable(choices(comparison, judgment.preferences) for judgment in counted))
    contest = Contest.of(comparison, chosen)
    caps = limits(comparison, counted, chosen)
    score = min((overall(grades.values()), *caps.values())) if grades else None
    within = margin(known[judgment.judge] for judgment in counted) if all(judgment.judge in known for judgment in counted) else None
    provisional = (
        *(line for judgment in judgments for line in unfinished(judgment, aside.get(judgment.judge, ""))),
        *(f"{judge} moved {scores.repeat:.1f} points on pictures it saw twice" for judge, scores in heard.items() if scores.repeat is not None and scores.repeat > STRAY),
        *(f"{side} states no {', '.join(origin.lacking)}" for side, origin in comparison.origins.items() if origin.lacking),
        *comparison.omitted,
        *(f"{name} {comparison.motion[name] / limit:.1f} times its limit" for name, limit in MOVING.items() if comparison.motion.get(name, 0.0) > limit),
        *(lacking(comparison, counted, given, doubted) if alone else ()),
        *(f"{judgment.judge} {cause}" for judgment in counted if alone for cause in uncovered[judgment.judge]),
        *(repeated(comparison, heard, earlier) if alone else ()),
        *filter(None, (contest.unproven(comparison, SHARE) if alone and counted and Side.REFERENCE in comparison.origins else "",)),
        *((f"spread of the judges reaches {score - within:.1f}",) if score is not None and within is not None and score >= PASS and score - within <= HALVES else ()),
    )
    reached = grades.keys() == set(Attribute) and score is not None and score >= PASS and min(grades.values()) >= FLOOR
    return completed(findings(comparison, counted, grades) if alone else ()).map(
        lambda located: Grade(
            at=at,
            subject=comparison.subject,
            word=comparison.word,
            medium=medium,
            study=comparison.study,
            digest=comparison.digest,
            rubric=rubric(medium),
            route=comparison.route,
            folder=str(comparison.folder),
            scope=comparison.coverage.scope,
            sources=comparison.sources,
            samples=frozenset() if alone else frozenset(frame.source for frame in comparison.frames),
            origins=comparison.origins,
            anchor=comparison.anchor,
            calibrations=known,
            attributes={} if comparison.faults else grades,
            overall=None if comparison.faults else score,
            margin=within,
            passed=reached and alone and not (comparison.faults or provisional or caps),
            unusable=comparison.faults,
            capped=() if comparison.faults else tuple(caps),
            provisional=provisional,
            open=tuple(line for judgment in reliable for line in _addable(judgment, heard[judgment.judge], () if judgment in counted else uncovered[judgment.judge])) if alone else (),
            hidden=contest.hidden,
            wanted=contest.wanted,
            measures=comparison.measures,
            statistics={**comparison.statistics, **comparison.motion},
            findings=located,
            keep=tuple(dict.fromkeys(strength for judgment in counted if judgment.diagnosis is not None for strength in judgment.diagnosis.strengths))[:3],
            judges=heard,
        )
    )


# --- [JUDGES]


def scored(comparison: Comparison, judgment: Judgment, aside: str, /) -> Scores:
    """Keeps what one judge gave both sides, with its view of the hidden photograph and of the pictures it saw twice."""
    originals = tuple(score for rating in judgment.reference if (score := rating.score) is not None) if comparison.real_reference else ()
    chosen = tuple(choices(comparison, judgment.preferences))
    return Scores(
        model=judgment.model,
        candidate=weakest(judgment.ratings),
        reference=weakest(judgment.reference),
        told={moment: count for moment in Discrimination if comparison.real_reference and (count := sum(choice.told is moment for choice in chosen))},
        wanted={side: count for side in Side if (count := sum(choice.wanted is side for choice in chosen))},
        original=statistics.fmean(originals) if originals else None,
        repeat=math.sqrt(statistics.fmean(move * move for move in judgment.moves)) if judgment.moves else None,
        substance=named(comparison, judgment.recognitions, Side.CANDIDATE) or "",
        aside=aside,
        lacking=judgment.lacking,
        fallen=fallen(comparison, judgment),
        usage=judgment.usage,
    )


def _aside(comparison: Comparison, judgments: tuple[Judgment, ...], doubted: frozenset[str], /) -> Iterator[tuple[str, str]]:
    """Names each judge that does not count with the reason: a second voice of one model, or a mistake where the answer is known."""
    for nth, judgment in enumerate(judgments):
        twin = next((other.judge for other in judgments[:nth] if not judgment.voices.isdisjoint(other.voices)), None)
        reasons = (*(() if twin is None else (f"is a second voice of the model behind {twin}",)), *mistakes(comparison, judgment.preferences, doubted))
        if reasons:
            yield judgment.judge, "; ".join(reasons)


def unfinished(judgment: Judgment, aside: str, /) -> Iterator[str]:
    """Says what a judge still has to answer and where, or why it does not count."""
    asked, why = judgment.usage.questions + judgment.lacking, f": {'; '.join(judgment.refusals)}" if judgment.refusals else ""
    match judgment:
        case Judgment(lacking=0):
            yield from (f"{judgment.judge} does not count, as it {aside}" for _ in filter(None, (aside,)))
        case Judgment(folder=""):
            yield f"{judgment.judge} gave no answer to {judgment.lacking} of {asked} questions{why}"
        case Judgment(folder=folder):
            yield f"{judgment.judge} has answered {judgment.usage.questions} of {asked} questions, and the rest wait in {folder}{why}"


def _addable(judgment: Judgment, scores: Scores, uncovered: tuple[str, ...], /) -> Iterator[str]:
    """Names what a judge could still add to a grade that stands without it, `uncovered` why its scale does not count beside settled ones."""
    if uncovered and scores.candidate:
        yield f"{judgment.judge} gives {overall(scores.candidate.values()):.1f} and is not counted beside settled judges, as it {'; '.join(uncovered)}"
    if judgment.diagnosis is None and judgment.marks:
        yield f"{judgment.judge} can look at its marks beside the reference{f' in {judgment.folder}' if judgment.folder else ''}{f': {"; ".join(judgment.refusals)}' if judgment.refusals else ''}"


# --- [EVIDENCE]


def seen(comparison: Comparison, grade: Grade, /) -> bool:
    """Whether a study shows a picture, a specimen or a source this comparison shows."""

    def traces(samples: Iterable[str], origins: Mapping[Side, Provenance], /) -> frozenset[str]:
        return frozenset((*samples, *(text.strip().casefold() for origin in origins.values() for text in (origin.specimen, origin.input) if text.strip())))

    return not traces(grade.samples, grade.origins).isdisjoint(traces((frame.source for frame in comparison.frames), comparison.origins))


def repeated(comparison: Comparison, heard: Mapping[str, Scores], history: Iterable[Grade], /) -> Iterator[str]:
    """Names what earlier studies of the same two things hold against this one, so that nobody asks again until the answer pleases.

    A study that gave these pictures less than a pass stands until it is resumed or the thing is changed, and a judge
    who answered in this study stays in it.

    Yields:
        One line for each such study.
    """
    latest = {held.study: held for held in history if held.anchor is None and held.sources == comparison.sources and held.rubric == rubric(comparison.medium)}
    for study, held in latest.items():
        gone = tuple(judge for judge, scores in held.judges.items() if judge not in heard and not (scores.aside or scores.lacking)) if study == comparison.study else ()
        if gone:
            yield f"{', '.join(gone)} graded this study before and has to stay in it"
        if study != comparison.study and held.overall is not None and held.overall < PASS:
            yield f"study {study} gave the same pictures {held.overall:.1f}"


def lacking(comparison: Comparison, judges: tuple[Judgment, ...], given: Mapping[Attribute, list[float]], doubted: frozenset[str], /) -> tuple[str, ...]:
    """Names the evidence a complete grade still needs."""
    least, coverage = comparison.medium.judges, comparison.coverage
    controls = sum(pair.role is Role.REFERENCE for pair in comparison.pairs)
    opposite = tuple(weakest(judgment.reference) for judgment in judges)
    few = tuple(attribute for attribute, scores in given.items() if attribute in coverage.settled and len(scores) < least)
    unopposed = tuple(attribute for attribute in Attribute if attribute in coverage.settled and sum(attribute in scores for scores in opposite) < least)
    apart = tuple(attribute for attribute, scores in given.items() if len(scores) == 2 and (scores[-1] - scores[0] > APART if scores[-1] < HALVES else scores[0] != scores[-1]))
    requirements = (
        (Side.REFERENCE not in comparison.origins, "something real or made to stand beside"),
        (len(comparison.sources) > 1 and len(set(comparison.sources.values())) == 1, "two different things, as both sides hold the same pictures"),
        (bool(comparison.missing), comparison.missing),
        (len(judges) < least, f"{least} judges, each a person or a model of its own, and {len(judges)} count"),
        (len(judges) >= least and bool(few), f"{least} grades for {worded(few)}, which the pictures show"),
        (len(judges) >= least and bool(unopposed), f"{least} grades of the reference for {worded(unopposed)}"),
        (comparison.real_reference and controls < 2, f"two pairs of real pictures at one scale, and it has {controls}"),
        (bool(apart), f"judges who agree on {worded(apart)}"),
        (bool(doubted), f"a reference no judge takes for made, as all do in {len(doubted)} of {controls} pairs of it"),
    )
    return (*coverage.lacking, *(reason for applies, reason in requirements if applies))


# --- [CAPS]


def named(comparison: Comparison, recognitions: Mapping[str, Recognition], side: Side, /) -> str | None:
    """The substance a judge named on one side without knowing the subject."""
    return next((recognition.substance for file, recognition in recognitions.items() if comparison.pictures[file].side is side), None)


def limits(comparison: Comparison, judges: tuple[Judgment, ...], chosen: tuple[Choice, ...], /) -> Mapping[str, float]:
    """Gives each reason that caps the grade, with the highest grade it leaves."""

    def family(name: str, /) -> bool:
        words = set(re.findall(r"\w+", name.casefold()))
        return any(set(re.findall(r"\w+", kind.casefold())) <= words for kind in comparison.families if kind.strip())

    called = tuple(
        own
        for judgment in judges
        if comparison.real_reference
        and (real := named(comparison, judgment.recognitions, Side.REFERENCE)) is not None
        and family(real)
        and (own := named(comparison, judgment.recognitions, Side.CANDIDATE)) is not None
    )
    strange = tuple(name for name in called if not family(name))
    total = len(chosen) if comparison.real_reference else 0
    soon = sum(choice.told is Discrimination.AT_ONCE for choice in chosen)
    late = sum(choice.told is not Discrimination.NOT_AT_ALL for choice in chosen)
    reasons = (
        (len(called) >= 2 and 2 * len(strange) > len(called), f"called {', '.join(sorted(set(strange)))} by {len(strange)} of {len(called)}", UNNAMED),
        (total > 0 and soon >= SHARE * total, f"told at once in {soon} of {total} pairs", Discrimination.AT_ONCE.leaves),
        (late >= SHARE * total > soon, f"told in {late} of {total} pairs", Discrimination.AFTER_A_LOOK.leaves),
    )
    return {reason: limit for applies, reason, limit in reasons if applies}
