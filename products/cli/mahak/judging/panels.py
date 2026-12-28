"""A panel at work: every judge asked with the sides hidden, then shown its own marks beside the reference, and what each of them gave."""

from collections import Counter
from collections.abc import Callable, Iterable, Mapping
import copy
from functools import partial
import statistics

from anyio import to_thread
from expression import Error, Ok, Some
from expression.extra.result import catch
import msgspec

from rasm.mahak.comparisons.comparison import Comparison, Role
from rasm.mahak.judging.judges import Judge, Reply
from rasm.mahak.judging.responses import Answer, Assessment, Diagnosis, Difference, Preference, Recognition, Usage
from rasm.mahak.judging.sessions import diagnosis, drawn, questions, Session
from rasm.mahak.rubric.attributes import Attribute, Discrimination, Severity
from rasm.mahak.tasks import gathered
from rasm.mahak.views.frames import Side
from rasm.mahak.views.matching import RUN
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.iterables import grouped

# --- [TYPES] ----------------------------------------------------------------------------


class Heard(msgspec.Struct, frozen=True, kw_only=True):
    """What became of one question: its answer, placed in the pictures of the comparison, with the model that gave it and its cost, or why it has none where somebody was asked."""

    session: Session
    answer: Answer | None = None
    model: str = ""
    usage: Usage = Usage()
    refused: str = ""


class Judgment(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """What one judge gave both blind sides of a study, each picture named by its file in the comparison.

    `model` is the one that says it answered, or every one of them, and `models` holds each name it goes by, the one it
    was asked under among them. `candidate` and `reference` hold its lowest score of each attribute, as a thing is
    believed no longer than its worst view. `told` and `wanted` count the pairs by what it said both ways round, as an
    answer that follows a side tells nothing. `missed` counts the spoiled copies it did not tell, and `invented` names
    the pairs of two real pictures in which it saw a made one. `original` is the mean rating of the hidden photograph
    and `repeat` the root mean square change of a rating asked again. `marks` are its blind defects of the candidate,
    the most severe on the weakest rating first, `differences` those it bore out beside the reference, or one mark at
    each place until it has `looked`, and `fallen` those it did not find again. `aside` says why it does not count,
    `lacking` how many blind questions it has not answered, `refusals` why, and `folder` where they wait for a reader.
    """

    model: str
    models: frozenset[str]
    candidate: Mapping[Attribute, float] = {}
    reference: Mapping[Attribute, float] = {}
    told: Mapping[Discrimination, int] = {}
    wanted: Mapping[Side, int] = {}
    called: Mapping[Side, str] = {}
    missed: int = 0
    invented: frozenset[str] = frozenset()
    original: float | None = None
    repeat: float = 0.0
    marks: tuple[Difference, ...] = ()
    differences: tuple[Difference, ...] = ()
    strengths: tuple[str, ...] = ()
    looked: bool = False
    fallen: tuple[str, ...] = ()
    usage: Usage = Usage()
    aside: str = ""
    lacking: int = 0
    refusals: tuple[str, ...] = ()
    folder: str = ""

    @classmethod
    def of(cls, comparison: Comparison, judge: Judge, heard: tuple[Heard, ...], /) -> "Judgment":
        """Adds up all a judge has answered so far."""
        given, said = tuple((held.session, held.answer) for held in heard), tuple(dict.fromkeys(held.model for held in heard if held.model))
        choices = {session.about: (session.sides.get(held.wanted), session.sides.get(held.real), held.told) for session, held in given if isinstance(held, Preference)}
        trials = grouped((pair.role, (pair, *choices[pair.file])) for pair in comparison.pairs if pair.file in choices)
        turned = tuple((choices[pair.twin], choices[pair.file]) for pair, *_ in trials.get(Role.SWAPPED, ()) if pair.twin in choices)

        rated = tuple((session, session.sides[rating.position], rating) for session, held in given if isinstance(held, Assessment) for rating in held.ratings)
        scores = {(session.again, session.about, side, rating.attribute): score for session, side, rating in rated if (score := rating.score) is not None}
        first = {side: tuple((item, score) for (again, _, own, item), score in scores.items() if own is side and not again) for side in Side}
        moves = tuple(score - scores[False, *key] for (again, *key), score in scores.items() if again and (False, *key) in scores)

        severities = tuple(Severity)
        blind = ((rating, defect) for session, side, rating in rated if side is Side.CANDIDATE and not session.again for defect in rating.defects)
        ranked = sorted(blind, key=lambda row: (severities.index(row[1].severity), row[0].score or 0.0))
        marks = tuple(Difference(rating.attribute, defect, defect.loss, "", "", "", "") for rating, defect in ranked)
        apart = tuple(held[0] for held in grouped(((mark.defect.picture, mark.defect.x, mark.defect.y), mark) for mark in marks).values())
        seen = tuple(held for _, held in given if isinstance(held, Diagnosis))
        borne = next(iter(seen), Diagnosis(apart, ()))
        return cls(
            model=" and ".join(said) or judge.model,
            models=frozenset(map(str.casefold, (judge.model, *said))),
            candidate={item: min(held) for item, held in grouped(first[Side.CANDIDATE]).items()},
            reference={item: min(held) for item, held in grouped(first[Side.REFERENCE]).items()},
            told=dict(Counter(max(before[2], after[2], key=lambda told: told.leaves) if before[1] is after[1] is Side.REFERENCE else Discrimination.NOT_AT_ALL for before, after in turned)),
            wanted=dict(Counter(before[0] for before, after in turned if before[0] is not None and before[0] is after[0])),
            called={frame.side: held.substance for session, held in given if isinstance(held, Recognition) for frame in session.pictures.values()},
            missed=sum({wanted, real} - {None} != {Side.REFERENCE} for _, wanted, real, _ in trials.get(Role.DEGRADED, ())),
            invented=frozenset(pair.file for pair, _, real, _ in trials.get(Role.REFERENCE, ()) if real is not None),
            original=statistics.fmean(score for _, score in first[Side.REFERENCE]) if comparison.real_reference and first[Side.REFERENCE] else None,
            repeat=statistics.pstdev(moves or (0.0,), 0.0),
            marks=marks,
            differences=borne.differences,
            strengths=borne.strengths,
            looked=bool(seen),
            fallen=tuple(
                f"{mark.attribute.label} at {mark.defect.picture} x {mark.defect.x} y {mark.defect.y}: {mark.defect.loss}"
                for mark in apart[:RUN]
                if not any(mark.defect.touches(held.defect, comparison.pictures) for held in borne.differences)
            ),
            usage=sum((held.usage for held in heard), Usage()),
            lacking=sum(held.answer is None for held in heard if held.session.form is not Diagnosis),
            refusals=tuple(dict.fromkeys(held.refused for held in heard if held.refused)),
            folder=judge.folder,
        )

    def explained(self, said: str, /) -> str:
        """Ends a line with why answers are missing, where somebody was asked."""
        return ": ".join(filter(None, (said, "; ".join(self.refusals))))


# --- [OPERATIONS] -----------------------------------------------------------------------


def workload(comparisons: Iterable[Comparison], answered: Callable[[Session], bool] = lambda _: False, /) -> Usage:
    """Counts the blind questions nobody has `answered`, with their pictures, one that several comparisons share once. A closer look and the diagnosis can add two for each comparison."""
    waiting = {session.identity(): len(session.pictures) for comparison in comparisons for session in questions(comparison) if not answered(session)}
    return Usage(questions=len(waiting), pictures=sum(waiting.values()))


async def consulted(comparison: Comparison, judges: tuple[Judge, ...], /) -> Mapping[str, Judgment]:
    """Asks every judge about one comparison, unless its own evidence voids it, and keeps its pictures and answers with the study, where the same question finds them again.

    Returns:
        What each judge gave by its name. One that failed says why, one that has not answered yet says where its questions lie, and neither stops the others.
    """
    asked = () if comparison.faults else questions(comparison)
    await to_thread.run_sync(drawn, comparison, tuple(session for session in asked if not all(judge.answered(session) for judge in judges)))
    judged = await gathered(*(_judged(comparison, asked, judge) for judge in judges if asked))
    return dict(zip((judge.name for judge in judges), judged, strict=False))


async def _judged(comparison: Comparison, asked: tuple[Session, ...], judge: Judge, /) -> Judgment:
    """Asks a judge each question by itself, then what it is to look at closer, and names the sides only once all of it is answered."""

    async def heard(sessions: Iterable[Session], /) -> tuple[Heard, ...]:
        return await gathered(*(_heard(comparison, judge, session) for session in sessions))

    whole = await heard(asked)
    blind = (*whole, *await heard(judge.closer(comparison, {held.session.about: held.answer for held in whole if isinstance(held.answer, Recognition)})))
    judgment = Judgment.of(comparison, judge, blind)
    every = (*blind, *await heard(() if judgment.lacking or comparison.anchor is not None else diagnosis(comparison, judgment.differences)))
    left = await to_thread.run_sync(judge.left, tuple((held.session, held.refused) for held in every if held.answer is None), limiter=judge.limiter)
    judgment = Judgment.of(comparison, judge, every)
    return copy.replace(judgment, refusals=(*judgment.refusals, *(fault.message for fault in left.swap().default_value(()))))


async def _heard(comparison: Comparison, judge: Judge, session: Session, /) -> Heard:
    """Reads the answer this study already holds, else asks the judge with pictures drawn where the study lacks them, and keeps an answer that fits its question."""
    record = judge.record(session)

    def read(reply: Reply, /) -> Outcome[Heard]:
        def fitted(answer: Answer, /) -> Outcome[Heard]:
            match tuple(text for text, holds in answer.claims(session) if not holds):
                case ():
                    return Ok(Heard(session=session, answer=answer.placed(session, comparison), model=reply.model, usage=reply.usage))
                case flaws:
                    return Error(Fault.of(Reason.INVALID, reply.source, "; ".join(flaws)))

        return catch(msgspec.json.Decoder(session.form).decode, exception=msgspec.DecodeError)(reply.answer).map_error(partial(Fault.of, Reason.INVALID, reply.source)).bind(fitted)

    async def asked() -> Outcome[Heard]:
        ready = await to_thread.run_sync(drawn, comparison, (session,))
        replied = await ready.abind(lambda _: judge.replied(session))
        return replied.bind(lambda found: found.map(lambda reply: read(reply).bind(lambda held: record.write(reply).map(lambda _: held))).default_value(Ok(Heard(session=session))))

    async with judge.turns[record.path.name]:
        match await to_thread.run_sync(record.found):
            case Ok(Some(reply)):
                outcome = read(copy.replace(reply, source=str(record.path)))
            case Ok(_):
                outcome = await asked()
            case Error() as refused:
                outcome = refused
    return outcome.default_with(lambda faults: Heard(session=session, refused="; ".join(fault.message for fault in faults)))
