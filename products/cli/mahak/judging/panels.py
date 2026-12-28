"""A panel at work: every judge asked with the sides hidden, then shown its own marks beside the reference."""

from collections.abc import Iterable, Iterator, Mapping
from dataclasses import dataclass, field
from functools import cached_property, partial, reduce
import operator
from pathlib import Path
from typing import Self

import anyio
from anyio import to_thread
from expression import Error, Ok, Option, Some
from expression.extra.result import catch
import msgspec

from rasm.mahak.comparisons.comparison import Comparison
from rasm.mahak.judging.judges import EFFORT, Judge, Reply
from rasm.mahak.judging.questionnaires import Question, Questionnaire, Sheet
from rasm.mahak.judging.responses import Assessment, Diagnosis, Judgment, Preference, Rating, Recognition, Usage
from rasm.mahak.judging.sessions import closer, diagnosis, drawn, Questions, Response, Session
from rasm.mahak.tasks import gathered
from rasm.mahak.views.frames import Frame, Side
from rasm.records.faults import accumulated, Fault, Faults, Outcome, Reason
from rasm.records.files import RecordFile

# --- [TYPES] ----------------------------------------------------------------------------


class Answered(msgspec.Struct, frozen=True, kw_only=True):
    """One answer as kept with its study: the question, the reply, and behind each neutral picture name the file it comes from with the left, top, width and height it shows."""

    question: str
    pictures: Mapping[str, tuple[str, tuple[float, float, float, float]]]
    reply: Reply


class Heard[T: Response](msgspec.Struct, frozen=True, kw_only=True):
    """What became of one question: its answer with the reply that holds it, or why it has none where somebody was asked."""

    session: Session[T]
    answer: T | None = None
    reply: Reply | None = None
    refused: str = ""


@dataclass(frozen=True, slots=True, eq=False)
class Seat:
    """A judge at work in one run, with the questions it takes at once across every comparison and what its service refused for good."""

    judge: Judge
    limiter: anyio.CapacityLimiter
    closed: list[Faults] = field(default_factory=list)
    questionnaires: dict[str, Questionnaire] = field(default_factory=dict)

    @property
    def asked(self) -> tuple[str, str, str]:
        """What an answer follows from besides its question: the judge, its model and the effort it is asked for."""
        return self.judge.name, self.judge.model, EFFORT

    def answers(self, comparison: Comparison, identity: str, /) -> RecordFile[Answered]:
        """The file a study keeps an answer in."""
        return RecordFile(path=Path(comparison.home) / "answers" / self.judge.name / f"{identity}.json", decoder=msgspec.json.Decoder(Answered))

    def questionnaire(self, comparison: Comparison, /) -> Questionnaire:
        """What the judge is given by hand, one folder for a whole study."""
        return self.questionnaires.setdefault(comparison.home, Questionnaire.of(Path(comparison.home) / "judges" / self.judge.name))

    async def replied(self, question: str, pictures: Mapping[str, Path], schema: Mapping[str, object], /) -> Outcome[Reply]:
        """Asks the service of the judge, and no more once it refused what no wait can mend."""
        async with self.limiter:
            match self.closed, self.judge.client:
                case [first, *_], _:
                    return Error(first)
                case _, None:
                    return Error(Fault.of(Reason.ABSENT, self.judge.name, member="service"))
                case _, client:
                    shown = {name: await anyio.Path(path).read_bytes() for name, path in pictures.items()}
                    answer = await client.answered(self.judge.model, question, shown, schema)
            if isinstance(answer, Error) and answer.error.lasting:
                self.closed.append(answer.error.faults)
            return answer.map_error(lambda refusal: refusal.faults)


class Panel(msgspec.Struct, frozen=True, dict=True):
    """The judges of a command, across every comparison."""

    seats: tuple[Seat, ...]

    @classmethod
    def of(cls, names: Iterable[str], /, *, at_once: int = 4) -> Outcome[Self]:
        """Seats the judges named, and nobody where none is. Two models under one name are refused, as they would share a folder."""

        def seated(judges: tuple[Judge, ...], /) -> Outcome[Self]:
            distinct = tuple(dict.fromkeys(judges))
            twice = next((judge.name for at, judge in enumerate(distinct) if judge.name in {other.name for other in distinct[:at]}), None)
            seats = cls(tuple(Seat(judge, anyio.CapacityLimiter(1 if judge.client is None else at_once)) for judge in distinct))
            return Ok(seats) if twice is None else Error(Fault.of(Reason.INVALID, twice, "Two judges go by this name, so give one of them another"))

        return accumulated(map(Judge.of, names)).bind(seated)

    @cached_property
    def voices(self) -> int:
        """How many of its judges are models of their own, as two names on one model count as one."""
        return len({seat.judge.model.casefold() for seat in self.seats})

    def planned(self, comparison: Comparison, /) -> Mapping[str, Usage]:
        """Counts the blind questions each judge has no answer to yet, with their pictures."""
        blind = Questions.of(comparison).blind
        return {seat.judge.name: _cost(session.pictures for session in blind if not seat.answers(comparison, session.identity(*seat.asked)).path.is_file()) for seat in self.seats}


# --- [OPERATIONS] -----------------------------------------------------------------------


def workload(comparison: Comparison, /) -> Usage:
    """Counts the blind questions and pictures every judge gets, from the frames alone. A closer look and the diagnosis can add two more questions."""
    return _cost(session.pictures for session in Questions.of(comparison).blind)


def _cost(questions: Iterable[Mapping[str, Frame]], /) -> Usage:
    return reduce(operator.add, (Usage(questions=1, pictures=len(pictures)) for pictures in questions), Usage())


async def consulted(comparison: Comparison, panel: Panel, /) -> tuple[Judgment, ...]:
    """Asks every judge about one comparison and keeps its pictures and answers with the study, where the same question finds them again.

    Returns:
        One judgment for each judge, in the order of the panel, and none for a comparison its own evidence voids. A judge that failed says why, one that has not answered yet says where its questions lie, and neither stops the others.
    """
    if comparison.faults or not panel.seats:
        return ()
    questions = Questions.of(comparison)
    match await to_thread.run_sync(drawn, comparison, questions.blind, Path(comparison.home) / "pictures"):
        case Error(faults):
            refusals = tuple(fault.message for fault in faults)
            return tuple(Judgment(judge=seat.judge.name, asked=seat.judge.model, model=seat.judge.model, lacking=len(questions.blind), refusals=refusals) for seat in panel.seats)
        case _:
            return await gathered(*(_heard(comparison, questions, seat) for seat in panel.seats))


async def _heard(comparison: Comparison, questions: Questions, seat: Seat, /) -> Judgment:
    """Asks what a judge sees, wants and grades, each question by itself, and names the sides only once all of it is answered.

    A judge asked over a service also sees at full size what it pointed at. One who answers by hand gets every blind
    question at once, so nobody waits for a second folder.

    Returns:
        All it has answered so far, and what it still lacks.
    """
    named = await _asked(comparison, seat, questions.recognitions)
    spots = dict(held.session.pointed(comparison, held.answer) for held in named if held.answer is not None)
    compared = await _asked(comparison, seat, tuple(questions.preferences.values()))
    rated = await _asked(comparison, seat, (*questions.assessments, *(questions.again or ())[1:], *(closer(comparison, spots) if seat.judge.client is not None else ())))

    asked = (*named, *compared, *rated)
    replies = tuple(held.reply for held in asked if held.reply is not None)
    models = dict.fromkeys(reply.model for reply in replies)
    unanswered = tuple(held for held in asked if held.answer is None)

    def given(side: Side, /) -> tuple[Rating, ...]:
        return tuple(
            held.session.rated(comparison, rating)
            for held in rated
            if held.answer is not None and not held.session.again
            for rating in held.answer.ratings
            if held.session.side(rating.position) is side
        )

    judgment = Judgment(
        judge=seat.judge.name,
        asked=seat.judge.model,
        model=" and ".join(models) or seat.judge.model,
        recognitions=spots,
        preferences={file: held.answer for file, held in zip(questions.preferences, compared, strict=True) if held.answer is not None},
        ratings=given(Side.CANDIDATE),
        reference=given(Side.REFERENCE),
        moves=tuple(_moves(questions, rated)),
        usage=reduce(operator.add, (reply.usage for reply in replies), Usage()),
        lacking=len(unanswered),
    )
    if unanswered or comparison.anchor is not None:
        return await _left(comparison, seat, unanswered, judgment)
    match diagnosis(comparison, judgment):
        case None:
            return await _left(comparison, seat, (), judgment)
        case session:
            (seen,) = await _asked(comparison, seat, (session,))
    if seen.answer is None or seen.reply is None:
        return await _left(comparison, seat, (seen,), judgment)
    differences = tuple(msgspec.structs.replace(held, defect=session.traced(comparison, held.defect)) for held in seen.answer.differences)
    revealed = msgspec.structs.replace(judgment, diagnosis=msgspec.structs.replace(seen.answer, differences=differences), usage=judgment.usage + seen.reply.usage)
    return await _left(comparison, seat, (), revealed)


def _moves(questions: Questions, rated: tuple[Heard[Assessment], ...], /) -> Iterator[float]:
    """How far each rating moved when its question came again with the sides exchanged."""
    scores = tuple(
        {(asked.side(rating.position), rating.attribute): rating.score for rating in held.answer.ratings}
        for asked in questions.again or ()
        for held in rated
        if held.session is asked and held.answer is not None
    )
    match scores:
        case (before, after):
            yield from (second - first for key, first in before.items() if first is not None and (second := after[key]) is not None)
        case _:
            return


async def _left(comparison: Comparison, seat: Seat, unanswered: tuple[Heard[Recognition] | Heard[Preference] | Heard[Assessment] | Heard[Diagnosis], ...], judgment: Judgment, /) -> Judgment:
    """Says why questions have no answer, and leaves them in the folder of a judge that is asked no other way."""
    refusals = tuple(dict.fromkeys(held.refused for held in unanswered if held.refused))
    if seat.judge.client is not None:
        return msgspec.structs.replace(judgment, refusals=refusals)
    questionnaire, pictures = seat.questionnaire(comparison), Path(comparison.home) / "pictures"
    sheets = {
        session.room(session.identity(*seat.asked)): Sheet(
            question=Question(
                matter=session.matter,
                text=session.question,
                pictures={name: (frame.columns, frame.rows) for name, frame in session.pictures.items()},
                captions=session.captions,
                started=session.started,
                refused=held.refused,
            ),
            schema=session.schema,
            files=session.files(pictures),
        )
        for held in unanswered
        for session in (held.session,)
    }
    async with seat.limiter:
        match await to_thread.run_sync(questionnaire.left, sheets):
            case Error(faults):
                return msgspec.structs.replace(judgment, refusals=(*refusals, *(fault.message for fault in faults)))
            case _:
                return msgspec.structs.replace(judgment, refusals=refusals, folder=str(questionnaire.folder) if sheets else "")


async def _asked[T: Response](comparison: Comparison, seat: Seat, sessions: tuple[Session[T], ...], /) -> tuple[Heard[T], ...]:
    """Puts questions side by side, each by itself, those among them whose pictures the study lacks after drawing them."""
    pictures = Path(comparison.home) / "pictures"
    match await to_thread.run_sync(drawn, comparison, sessions, pictures):
        case Error(faults):
            return tuple(Heard(session=session, refused="; ".join(fault.message for fault in faults)) for session in sessions)
        case _:
            return await gathered(*(_answered(comparison, seat, session, pictures) for session in sessions))


async def _answered[T: Response](comparison: Comparison, seat: Seat, session: Session[T], pictures: Path, /) -> Heard[T]:
    """Reads the answer this study already holds, else asks the service of the judge or looks into its folder, and keeps an answer that fits its question."""
    identity = session.identity(*seat.asked)
    record, decoder = seat.answers(comparison, identity), msgspec.json.Decoder(session.form)

    def read(reply: Reply, subject: object, /) -> Outcome[Heard[T]]:
        answer = catch(decoder.decode, exception=msgspec.DecodeError)(reply.answer).map_error(partial(Fault.of, Reason.INVALID, subject))
        fitting = answer.filter_with(lambda held: not session.flaws(held), lambda held: Fault.of(Reason.INVALID, subject, "; ".join(session.flaws(held))))
        return fitting.map(lambda held: Heard(session=session, answer=held, reply=reply))

    def kept(held: Heard[T], reply: Reply, /) -> Outcome[Heard[T]]:
        parts = {name: (frame.file, frame.native) for name, frame in session.pictures.items()}
        return record.write(Answered(question=session.question, pictures=parts, reply=reply)).map(lambda _: held)

    def by_hand() -> Outcome[Option[tuple[Reply, object]]]:
        return (
            seat
            .questionnaire(comparison)
            .given(session.room(identity))
            .map(lambda held: held.map(lambda row: (Reply(seat.judge.model, row[1].copy(), Usage(questions=1, pictures=len(session.pictures))), row[0])))
        )

    def settled(found: Option[tuple[Reply, object]], /) -> Outcome[Heard[T]]:
        match found:
            case Some((reply, subject)):
                return read(reply, subject).bind(lambda held: kept(held, reply))
            case _:
                return Ok(Heard(session=session))

    match await to_thread.run_sync(record.found):
        case Error() as refused:
            outcome: Outcome[Heard[T]] = refused
        case Ok(Some(held)):
            outcome = read(held.reply, record.path)
        case _ if seat.judge.client is None:
            outcome = (await to_thread.run_sync(by_hand)).bind(settled)
        case _:
            outcome = (await seat.replied(session.question, session.files(pictures), session.schema)).bind(lambda reply: settled(Some((reply, seat.judge.name))))
    return outcome.default_with(lambda faults: Heard(session=session, refused="; ".join(fault.message for fault in faults)))
