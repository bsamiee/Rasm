"""A panel at work: every judge asked with the sides hidden, then shown its own marks beside the reference, and how far its answers can be relied on."""

from collections import Counter
from collections.abc import Iterable, Iterator, Mapping
from functools import partial
from itertools import starmap
import math
from pathlib import Path

import anyio
from anyio import to_thread
from expression import Error, NOTHING, Ok, Option, Some
from expression.extra.result import catch
import msgspec

from rasm.mahak.comparisons.comparison import Comparison
from rasm.mahak.comparisons.pairs import Role
from rasm.mahak.judging.judges import Client, EFFORT, Judge, Reply
from rasm.mahak.judging.responses import Assessment, Defect, Difference, Judgment, Preference, Rating, Recognition, Usage
from rasm.mahak.judging.sessions import assessments, closer, diagnosis, drawn, preferences, recognitions, repeated, Response, Session
from rasm.mahak.rubric.attributes import Discrimination
from rasm.mahak.tasks import gathered
from rasm.mahak.views.frames import Side
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.files import atomic_write, copy_files, RecordFile
from rasm.records.hashes import content_hash

# --- [TYPES] ----------------------------------------------------------------------------


class Panel(msgspec.Struct, frozen=True):
    """The judges of a command, each with the questions it takes at once across every comparison."""

    seats: Mapping[Judge, anyio.CapacityLimiter]

    @classmethod
    def of(cls, names: Iterable[str], /, *, at_once: int = 4) -> "Outcome[Panel]":
        """Seats the judges named, or every model whose credentials the environment holds where none is."""
        asked = tuple(names) or tuple(client for client in Client if client.key is not None)
        return accumulated(map(Judge.of, asked)).map(lambda judges: cls({judge: anyio.CapacityLimiter(at_once) for judge in judges}))

    def planned(self, comparison: Comparison, /) -> Mapping[str, Usage]:
        """Counts the blind questions and pictures each judge gets, from the frames alone. A closer look and the diagnosis can add two more questions."""
        rated = assessments(comparison)
        blind = (*recognitions(comparison), *preferences(comparison).values(), *rated, *(repeated(comparison, rated) or ())[1:])
        cost = sum((Usage(questions=1, pictures=len(session.pictures)) for session in blind), Usage())
        return {judge.name: cost for judge in self.seats}


class Answered(msgspec.Struct, frozen=True, kw_only=True):
    """One answer as kept with its study: the question, the reply, and behind each neutral picture name the file it comes from with the left, top, width and height it shows."""

    question: str
    pictures: Mapping[str, tuple[str, tuple[float, float, float, float]]]
    reply: Reply


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [ASKING]


async def consulted(comparison: Comparison, panel: Panel, folder: Path, /) -> tuple[Judgment, ...]:
    """Asks every judge about one comparison and keeps its questions and answers in `folder`, where the same study finds them again.

    Returns:
        One judgment for each judge, in the order of the panel, and none for a comparison its own evidence voids. A judge that failed says why and one that has not answered lists what it still holds, and neither stops the others.
    """
    if comparison.faults:
        return ()
    sessions = (*recognitions(comparison), *preferences(comparison).values(), *assessments(comparison))
    match await to_thread.run_sync(drawn, comparison, {path: part for session in sessions for path, part in session.lacking(folder / "pictures").items()}):
        case Error(faults):
            return tuple(Judgment(judge=judge.name, model=judge.model, replaced="; ".join(fault.message for fault in faults)) for judge in panel.seats)
        case _:
            return await gathered(*(_heard(comparison, judge, limiter, folder) for judge, limiter in panel.seats.items()))


async def _heard(comparison: Comparison, judge: Judge, limiter: anyio.CapacityLimiter, folder: Path, /) -> Judgment:
    """Asks what a judge sees, wants and grades, each question by itself, and names the sides only once all of it is answered."""

    async def ask[T: Response](sessions: Iterable[Session[T]], /) -> tuple[tuple[Session[T], Outcome[Option[tuple[T, Reply]]]], ...]:
        held = tuple(sessions)
        return tuple(zip(held, await gathered(*(_asked(comparison, judge, session, limiter, folder) for session in held)), strict=True))

    recognized = await ask(recognitions(comparison))
    spots = dict(session.pointed(comparison, seen) for session, seen, _ in _given(recognized))
    trials = preferences(comparison)
    compared = await ask(trials.values())
    conditions = assessments(comparison)
    twice = repeated(comparison, conditions)
    rated = await ask((*conditions, *(twice or ())[1:], *closer(comparison, spots)))

    rows, files = tuple(_given(rated)), {session.name: file for file, session in trials.items()}
    replies = (*(reply for _, _, reply in _given(recognized)), *(reply for _, _, reply in _given(compared)), *(reply for _, _, reply in rows))
    sides = {
        candidate: tuple(
            session.rated(comparison, rating)
            for session, answer, _ in rows
            if twice is None or session is not twice[1]
            for rating in answer.ratings
            if (rating.position is session.candidate) is candidate
        )
        for candidate in (True, False)
    }
    graded = {rating.attribute for rating in sides[True] if rating.score is not None}
    asked = (*recognized, *compared, *rated)
    judgment = Judgment(
        judge=judge.name,
        model=next((reply.model for reply in replies), judge.model),
        recognitions=spots,
        preferences={files[session.name]: answer for session, answer, _ in _given(compared)},
        ratings=sides[True],
        reference=sides[False],
        repeated=tuple(_moves(comparison, twice, rows)),
        usage=sum((reply.usage for reply in replies), Usage()),
        waiting=tuple(session.name for session, outcome in asked if outcome == Ok(NOTHING)),
        replaced="; ".join(fault.message for _, outcome in asked if isinstance(outcome, Error) for fault in outcome.error),
        open=tuple(f"saw no {attribute.label} in any picture: {seen}" for attribute, seen in {rating.attribute: rating.observation for rating in sides[True]}.items() if attribute not in graded),
    )
    return judgment if judgment.waiting or judgment.replaced or comparison.anchor is not None else await _revealed(comparison, judge, limiter, folder, judgment)


def _moves(comparison: Comparison, twice: tuple[Session[Assessment], Session[Assessment]] | None, rows: Iterable[tuple[Session[Assessment], Assessment, Reply]], /) -> Iterator[tuple[Rating, Rating]]:
    """Pairs what a judge gave each side and attribute of one question with what it gave them when asked again."""
    held = {session.name: {(rating.position is session.candidate, rating.attribute): session.rated(comparison, rating) for rating in answer.ratings} for session, answer, _ in rows}
    match tuple(held.get(session.name) for session in twice or ()):
        case (dict() as before, dict() as after):
            yield from ((rating, after[key]) for key, rating in before.items())
        case _:
            return


async def _revealed(comparison: Comparison, judge: Judge, limiter: anyio.CapacityLimiter, folder: Path, judgment: Judgment, /) -> Judgment:
    """Names the sides to a judge whose blind answers are in, and keeps which of its marks stand beside the reference."""
    match diagnosis(comparison, judgment):
        case None:
            return judgment
        case session, marks:
            outcome = await _asked(comparison, judge, session, limiter, folder)
    match outcome:
        case Error(faults):
            return msgspec.structs.replace(judgment, open=(*judgment.open, *(fault.message for fault in faults)))
        case Ok(Some((answer, reply))):
            differences = tuple(msgspec.structs.replace(held, defect=session.traced(comparison, held.defect)) for held in answer.differences)
            fallen = tuple(
                f"{attribute.label} at {defect.picture} x {defect.x} y {defect.y}: {defect.loss}"
                for attribute, defect in marks
                if not any(_near(comparison, defect, held.defect) for held in differences)
            )
            return msgspec.structs.replace(judgment, diagnosis=msgspec.structs.replace(answer, differences=differences), fallen=fallen, usage=judgment.usage + reply.usage)
        case _:
            return msgspec.structs.replace(judgment, open=(*judgment.open, f"still holds {session.name}"))


async def _asked[T: Response](comparison: Comparison, judge: Judge, session: Session[T], limiter: anyio.CapacityLimiter, folder: Path, /) -> Outcome[Option[tuple[T, Reply]]]:
    """Reads the answer this study already holds, or asks a model, or leaves the question in the folder of a judge that is asked no other way.

    Returns:
        The answer with its reply, nothing while a folder still waits for one, or the fault of a refused answer by its file or judge and the field.
    """
    identity = content_hash(Session, judge.name, judge.model, EFFORT, session.question, session.schema, {name: frame.identity for name, frame in session.pictures.items()}).hex()
    record = RecordFile(path=folder / "answers" / judge.name / f"{session.name}-{identity}.json", decoder=msgspec.json.Decoder(Answered))
    decoder, pictures = msgspec.json.Decoder(session.form), session.files(folder / "pictures")

    def read(reply: Reply, subject: object, /) -> Outcome[tuple[T, Reply]]:
        answer = catch(decoder.decode, exception=msgspec.DecodeError)(reply.answer).map_error(partial(Fault.of, Reason.INVALID, subject))
        return answer.filter_with(lambda held: not session.flaws(held), lambda held: Fault.of(Reason.INVALID, subject, "; ".join(session.flaws(held)))).map(lambda held: (held, reply))

    def kept(held: tuple[T, Reply], /) -> Outcome[Option[tuple[T, Reply]]]:
        parts = {name: (frame.file, frame.native) for name, frame in session.pictures.items()}
        return record.write(Answered(question=session.question, pictures=parts, reply=held[1])).map(lambda _: Some(held))

    def left() -> Outcome[Option[tuple[T, Reply]]]:
        room = folder / "sessions" / judge.name / session.name
        place, asked = room / "answer.json", room / "question.txt"
        text = f"Look at the pictures of this folder in the order of their names, then write your answer to answer.json beside them in the form schema.json gives.\n\n{session.question}\n".encode()
        held = RecordFile(path=asked, decoder=bytes).found()
        match held, RecordFile(path=place, decoder=msgspec.json.Decoder(msgspec.Raw)).found():
            case (Error() as refused, _) | (_, Error() as refused):
                return refused
            case Ok(Some(question)), _ if question != text:
                return Error(Fault.of(Reason.INVALID, asked, "it holds another question than this study asks now, so the answers go into a new study"))
            case Ok(Some(_)), Ok(Some(raw)):
                return read(Reply(judge.model, raw.copy(), Usage(questions=1, pictures=len(session.pictures))), place).bind(kept)
            case Ok(Some(_)), _:
                return Ok(NOTHING)
            case _:
                form = msgspec.json.format(msgspec.json.encode(session.schema))
                copies = copy_files((path, room / name) for name, path in pictures.items())
                return copies.bind(lambda _: atomic_write(room / "schema.json", form)).bind(lambda _: atomic_write(asked, text)).map(lambda _: NOTHING)

    async def sent(client: Client, /) -> Outcome[Option[tuple[T, Reply]]]:
        async with limiter:
            shown = {name: await anyio.Path(path).read_bytes() for name, path in pictures.items()}
            reply = await client.answered(judge.model, session.question, shown, session.schema)
        return reply.bind(lambda held: read(held, f"{judge.name} on {session.name}")).bind(kept)

    match record.found(), judge.client:
        case Error() as refused, _:
            return refused
        case Ok(Some(held)), _:
            return read(held.reply, record.path).map(Some)
        case _, client:
            prepared = await to_thread.run_sync(drawn, comparison, session.lacking(folder / "pictures"))
    match prepared, client:
        case Error() as refused, _:
            return refused
        case _, Client():
            return await sent(client)
        case _:
            return await to_thread.run_sync(left)


def _given[T: Response](asked: Iterable[tuple[Session[T], Outcome[Option[tuple[T, Reply]]]]], /) -> Iterator[tuple[Session[T], T, Reply]]:
    """Keeps the questions that have an answer."""
    for session, outcome in asked:
        match outcome:
            case Ok(Some((answer, reply))):
                yield session, answer, reply
            case _:
                continue


# --- [RELIABILITY]


def certain(comparison: Comparison, preferences: Mapping[str, Preference], /) -> frozenset[str]:
    """Names pairs of two real pictures in which a judge saw a made one."""
    real = {pair.file for pair in comparison.pairs if pair.role is Role.REFERENCE}
    return frozenset(file for file, held in preferences.items() if file in real and held.real is not None)


def unreliable(comparison: Comparison, preferences: Mapping[str, Preference], doubted: frozenset[str], /) -> str:
    """Says why the choices of a judge cannot be counted: they follow a side, see a made picture among real ones or miss a plain loss."""
    swaps = tuple((preferences[pair.twin], preferences[pair.file]) for pair in comparison.pairs if pair.role is Role.SWAPPED and {pair.twin, pair.file} <= preferences.keys())

    def held(picks: Iterable[tuple[object, object]], what: str, /) -> tuple[str, ...]:
        telling = tuple(pick for pick in picks if None not in pick)
        followed = sum(first is second for first, second in telling)
        return (f"{what} the same side in {followed} of {len(telling)} swapped pairs",) if len(telling) >= 4 and 8 * followed >= 3 * len(telling) else ()

    degraded = {pair.file: pair.made for pair in comparison.pairs if pair.role is Role.DEGRADED}
    return "; ".join((
        *held(((first.real, second.real) for first, second in swaps), "called real"),
        *held(((first.wanted, second.wanted) for first, second in swaps), "wanted"),
        *(f"saw a made side among real pictures in {file}" for file in sorted(certain(comparison, preferences) - doubted)),
        *(
            f"missed the degraded side in {file}"
            for file, made in degraded.items()
            if (choice := preferences.get(file)) is None or not {choice.wanted, choice.real} - {None} or made in {choice.wanted, choice.real}
        ),
    ))


# --- [COUNTS]


def told(comparison: Comparison, judgments: Iterable[Judgment], /) -> tuple[Counter[Discrimination], int, int]:
    """Counts each test pair once for each judge, by what it answered both ways round where the pair was also shown swapped.

    Returns:
        How soon the candidate was told from a real reference, how often it was wanted, and the pairs answered. A pair told or wanted one way round alone counts as neither.
    """
    made, swaps = {pair.file: pair.made for pair in comparison.pairs}, {pair.twin: (pair.file,) for pair in comparison.pairs if pair.role is Role.SWAPPED}
    trials = tuple((pair.file, *swaps.get(pair.file, ())) for pair in comparison.pairs if pair.role is Role.TEST)
    moments = tuple(Discrimination)
    rows = tuple(tuple((judgment.preferences[file], made[file]) for file in files) for judgment in judgments for files in trials if judgment.preferences.keys() >= set(files))

    def moment(choice: Preference, position: object, /) -> Discrimination:
        return Discrimination.NOT_AT_ALL if choice.real is None or choice.real is position else choice.told

    evidence = Counter(max(starmap(moment, row), key=moments.index) for row in rows if comparison.real_reference)
    return evidence, sum(all(choice.wanted is position for choice, position in row) for row in rows), len(rows)


def named(comparison: Comparison, recognitions: Mapping[str, Recognition], side: Side, /) -> str | None:
    """The substance a judge named on one side without knowing the subject."""
    return next((seen.substance for file, seen in recognitions.items() if comparison.pictures[file].side is side), None)


def foreseen(comparison: Comparison, judgments: Iterable[Judgment], difference: Difference, /) -> tuple[str, ...]:
    """Names the judges who marked the place of a difference for its attribute before the sides were named, empty where it was first named afterwards."""
    return tuple(
        judgment.judge
        for judgment in judgments
        if any(rating.attribute is difference.attribute and _near(comparison, defect, difference.defect) for rating in judgment.ratings for defect in rating.defects)
    )


def _near(comparison: Comparison, first: Defect, second: Defect, /) -> bool:
    """Whether two defects touch in the source both pictures were cut out of."""

    def spot(defect: Defect, /) -> tuple[tuple[object, ...], tuple[float, float], float]:
        frame = comparison.pictures[defect.picture]
        return (frame.source, frame.index), frame.source_pixel(defect.x, defect.y), defect.across * frame.native[2] / frame.columns

    (source, center, across), (other, opposite, span) = spot(first), spot(second)
    return source == other and math.dist(center, opposite) <= (across + span) / 2.0
