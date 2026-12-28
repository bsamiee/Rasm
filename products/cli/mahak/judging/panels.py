"""A panel at work: every judge asked with the sides hidden, then shown its own marks beside the reference."""

from collections.abc import Iterable, Mapping
import copy
from functools import partial
from pathlib import Path

import anyio
from anyio import to_thread
from expression import Error, Ok, Option, Some
from expression.extra.result import catch
import msgspec

from rasm.mahak.comparisons.comparison import Comparison
from rasm.mahak.judging.judges import Judge, Questionnaire, Reply
from rasm.mahak.judging.responses import Assessment, Judgment, Usage
from rasm.mahak.judging.sessions import closer, diagnosis, drawn, placed, Questions, Response, Session
from rasm.mahak.tasks import gathered
from rasm.mahak.views.frames import Side
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.files import RecordFile
from rasm.records.iterables import grouped

# --- [TYPES] ----------------------------------------------------------------------------


class Answered(msgspec.Struct, frozen=True, kw_only=True):
    """One answer as kept with its study: the question, the reply, and behind each neutral picture name the file it comes from with the left, top, width and height it shows."""

    question: str
    pictures: Mapping[str, tuple[str, tuple[float, float, float, float]]]
    reply: Reply


class Heard[T: Response](msgspec.Struct, frozen=True, kw_only=True):
    """What became of one question: its answer, placed in the pictures of the comparison, with the reply that holds it, or why it has none where somebody was asked."""

    session: Session[T]
    answer: T | None = None
    reply: Reply | None = None
    refused: str = ""


# --- [OPERATIONS] -----------------------------------------------------------------------


def workload(comparisons: Iterable[Comparison], judge: Judge | None = None, /) -> Usage:
    """Counts the blind questions a judge has no answer to yet, or all that anyone gets, with their pictures, one that several comparisons share once.

    Returns:
        Questions and pictures, to which a closer look and the diagnosis can add two more questions for each comparison.
    """
    rows = ((comparison, session) for comparison in comparisons for session in Questions.of(comparison).blind)
    waiting = {session.identity(): len(session.pictures) for comparison, session in rows if judge is None or not _kept(comparison, judge, session).path.is_file()}
    return Usage(questions=len(waiting), pictures=sum(waiting.values()))


async def consulted(comparison: Comparison, judges: tuple[Judge, ...], /) -> tuple[Judgment, ...]:
    """Asks every judge about one comparison and keeps its pictures and answers with the study, where the same question finds them again.

    Returns:
        One judgment for each judge in their order, and none for a comparison its own evidence voids. A judge that failed says why, one that has not answered yet says where its questions lie, and neither stops the others.
    """
    if comparison.faults:
        return ()
    questions = Questions.of(comparison)
    await to_thread.run_sync(drawn, comparison, questions.blind, _pictures(comparison))
    return await gathered(*(_judged(comparison, questions, judge) for judge in judges))


async def _judged(comparison: Comparison, questions: Questions, judge: Judge, /) -> Judgment:
    """Asks what a judge sees, wants and grades, each question by itself, and names the sides only once all of it is answered.

    A judge asked over a service also sees at full size what it pointed at. One who answers by hand gets every blind
    question at once, so nobody waits for a second folder.

    Returns:
        All it has answered so far, and what it still lacks.
    """

    async def asked[T: Response](*sessions: Session[T]) -> tuple[Heard[T], ...]:
        return await gathered(*(_heard(comparison, judge, session) for session in sessions))

    named = await asked(*questions.recognitions)
    spots = {frame.file: held.answer for held in named if held.answer is not None for frame in held.session.pictures.values()}
    compared = await asked(*questions.preferences.values())
    rated = await asked(*questions.assessments, *(questions.again or ())[1:], *(() if isinstance(judge.source, Questionnaire) else closer(comparison, spots)))
    blind = (*named, *compared, *rated)
    replies = tuple(held.reply for held in blind if held.reply is not None)
    models = dict.fromkeys(reply.model for reply in replies)
    ratings = grouped((held.session.side(rating.position), rating) for held in rated if held.answer is not None and not held.session.again for rating in held.answer.ratings)
    judgment = Judgment(
        judge=judge.name,
        model=" and ".join(models) or judge.model,
        models=frozenset(name.casefold() for name in (judge.model, *models)),
        recognitions=spots,
        preferences={file: held.answer for file, held in zip(questions.preferences, compared, strict=True) if held.answer is not None},
        ratings=ratings.get(Side.CANDIDATE, ()),
        reference=ratings.get(Side.REFERENCE, ()),
        moves=_moves(questions, rated),
        usage=sum((reply.usage for reply in replies), Usage()),
        lacking=sum(held.answer is None for held in blind),
    )

    revealed = None if judgment.lacking or comparison.anchor is not None else diagnosis(comparison, judgment)
    seen = () if revealed is None else await asked(revealed)
    waiting = tuple(held for held in (*blind, *seen) if held.answer is None)
    refusals = tuple(dict.fromkeys(held.refused for held in waiting if held.refused))
    folder = ""
    if isinstance(judge.source, Questionnaire):
        rows = tuple((held.session.room(judge.identity(held.session)), held.session, held.refused) for held in waiting)
        async with judge.limiter:
            left = await to_thread.run_sync(judge.source.left, rows, _pictures(comparison))
        folder = str(judge.source.folder) if rows and isinstance(left, Ok) else ""
        refusals = (*refusals, *(fault.message for fault in left.swap().default_value(())))
    return copy.replace(
        judgment, diagnosis=next((held.answer for held in seen), None), usage=sum((held.reply.usage for held in seen if held.reply is not None), judgment.usage), refusals=refusals, folder=folder
    )


def _moves(questions: Questions, rated: tuple[Heard[Assessment], ...], /) -> tuple[float, ...]:
    """How far each rating moved when its question came again with the sides exchanged."""
    scores = tuple(
        {(asked.side(rating.position), rating.attribute): rating.score for rating in held.answer.ratings}
        for asked in questions.again or ()
        for held in rated
        if held.session is asked and held.answer is not None
    )
    match scores:
        case (before, after):
            return tuple(second - first for key, first in before.items() if first is not None and (second := after[key]) is not None)
        case _:
            return ()


async def _heard[T: Response](comparison: Comparison, judge: Judge, session: Session[T], /) -> Heard[T]:
    """Reads the answer this study already holds, else asks the judge with pictures drawn where the study lacks them, and keeps an answer that fits its question."""
    record, pictures = _kept(comparison, judge, session), _pictures(comparison)

    def read(subject: object, reply: Reply, /) -> Outcome[Heard[T]]:
        answer = catch(msgspec.json.Decoder(session.form).decode, exception=msgspec.DecodeError)(reply.answer).map_error(partial(Fault.of, Reason.INVALID, subject))
        fitting = answer.filter_with(lambda held: not session.flaws(held), lambda held: Fault.of(Reason.INVALID, subject, "; ".join(session.flaws(held))))
        return fitting.map(lambda held: Heard(session=session, answer=placed(session, comparison, held), reply=reply))

    def settled(found: Option[tuple[object, Reply]], /) -> Outcome[Heard[T]]:
        match found:
            case Some((subject, reply)):
                parts = {name: (frame.file, frame.native) for name, frame in session.pictures.items()}
                return read(subject, reply).bind(lambda held: record.write(Answered(question=session.question, pictures=parts, reply=reply)).map(lambda _: held))
            case _:
                return Ok(Heard(session=session))

    async with judge.turns.setdefault(record.path.name, anyio.Lock()):
        match await to_thread.run_sync(record.found):
            case Ok(Some(held)):
                outcome = read(record.path, held.reply)
            case Ok(_):
                ready = await to_thread.run_sync(drawn, comparison, (session,), pictures)
                outcome = (await ready.abind(lambda _: judge.replied(session, pictures))).bind(settled)
            case Error(faults):
                outcome = Error(faults)
    return outcome.default_with(lambda faults: Heard(session=session, refused="; ".join(fault.message for fault in faults)))


# --- [FILES]


def _pictures(comparison: Comparison, /) -> Path:
    """The folder a study keeps what its judges are shown in."""
    return Path(comparison.home) / "pictures"


def _kept[T: Response](comparison: Comparison, judge: Judge, session: Session[T], /) -> RecordFile[Answered]:
    """The file a study keeps an answer in."""
    return RecordFile(path=Path(comparison.home) / "answers" / judge.name / f"{judge.identity(session)}.json", decoder=msgspec.json.Decoder(Answered))
