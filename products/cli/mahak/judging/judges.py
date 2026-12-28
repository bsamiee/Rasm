"""Who judges and what each gave: models asked over their own services, which get the exact pictures and nothing about their maker, and people or agents who answer in a folder or on the page in it."""

from abc import ABC, abstractmethod
from base64 import b64encode
from collections import Counter, defaultdict
from collections.abc import Callable, Iterable, Mapping
import copy
from dataclasses import dataclass, field
from datetime import datetime
from functools import cached_property, partial
from itertools import chain
import os
from pathlib import Path
import re
import statistics
from typing import Annotated, Final, get_args, override, Self

import anyio
from anyio import to_thread
from expression import Error, Ok, Option, option, Some
from expression.extra.result import catch
import httpx2
import msgspec
from tenacity import AsyncRetrying, retry_if_exception, stop_after_attempt, wait_exponential_jitter

from rasm.mahak.comparisons.comparison import Comparison, Role
from rasm.mahak.judging.questions import Answer, Assessment, closer, Diagnosis, diagnosis, Difference, drawn, Preference, questions, Rating, Recognition, schema, Session, stated
from rasm.mahak.rubric.attributes import Attribute, Discrimination, SCALE, Severity, STEPS
from rasm.mahak.tasks import gathered
from rasm.mahak.views.frames import Side
from rasm.mahak.views.matching import RUN
from rasm.records.faults import accumulated, completed, Fault, Faults, Outcome, Reason
from rasm.records.files import atomic_write, read_bytes, RecordFile, remove_folder
from rasm.records.hashes import content_hash
from rasm.records.iterables import grouped
from rasm.records.structs import FieldEnum

# --- [VALUES] ---------------------------------------------------------------------------

_EFFORT: Final = "medium"

# --- [TYPES] ----------------------------------------------------------------------------


class Usage(msgspec.Struct, frozen=True, omit_defaults=True):
    """What questions cost, `read` and `written` in tokens."""

    questions: int = 0
    pictures: int = 0
    read: int = 0
    written: int = 0

    @classmethod
    def of(cls, sessions: Iterable[Session], /) -> Self:
        """Counts some questions, one that several comparisons share once. A closer look and the diagnosis can add two for each comparison."""
        asked = {session.identity(): len(session.pictures) for session in sessions}
        return cls(len(asked), sum(asked.values()))

    @override
    def __str__(self) -> str:
        return f"{self.questions} questions with {self.pictures} pictures" if self.questions else "nothing left to ask"


class Reply(msgspec.Struct, frozen=True, kw_only=True):
    """One answer as it came from a `source`, kept beside its question and, by the name of each picture, the file it comes from with the left, top, width and height it shows."""

    source: str
    model: str
    answer: msgspec.Raw
    usage: Usage
    question: str = ""
    pictures: Mapping[str, tuple[str, tuple[float, float, float, float]]] = {}


@dataclass(frozen=True, eq=False, kw_only=True)
class Judge(ABC):
    """One who judges in one run. `turns` lock each question, so that one several comparisons share is asked once, `closed` says what shut it out for good, and a `folder` holds the questions of one who answers by hand."""

    name: str
    model: str
    study: Path
    folder: str = ""
    limiter: anyio.CapacityLimiter = field(default_factory=partial(anyio.CapacityLimiter, 1))
    closed: list[Faults] = field(default_factory=list)
    turns: defaultdict[str, anyio.Lock] = field(default_factory=partial(defaultdict, anyio.Lock))

    def record(self, session: Session, /) -> RecordFile[Reply]:
        """The file the study keeps its answer to a question in, named by the question and by who is asked."""
        return RecordFile(path=self.study / "answers" / self.name / f"{session.identity(self.name, self.model, _EFFORT)}.json", decoder=msgspec.json.Decoder(Reply))

    def unanswered(self, sessions: Iterable[Session], /) -> tuple[Session, ...]:
        """The questions among some the study holds no answer of its to."""
        return tuple(session for session in sessions if not self.record(session).path.is_file())

    @abstractmethod
    async def replied(self, session: Session, /) -> Outcome[Option[Reply]]:
        """Its reply to a question, or nothing while that waits."""

    def left(self, _waiting: Iterable[tuple[Session, str]], /) -> Outcome[object]:
        """Leaves the questions of one comparison that still wait where it finds them, with what was wrong with their last answers."""
        return Ok(self.folder)

    def cleared(self) -> Outcome[object]:
        """Takes away what earlier runs left and nobody answered, once every comparison of this one has left its own."""
        return Ok(self.folder)


# --- [SERVICES]


class _Part(msgspec.Struct, frozen=True):
    type: str
    text: str = ""
    content: tuple["_Part", ...] = ()


class _Body(msgspec.Struct, frozen=True):
    model: str
    usage: Mapping[str, object]
    status: str | None = None
    stop_reason: str | None = None
    content: tuple[_Part, ...] = ()
    output: tuple[_Part, ...] = ()
    steps: tuple[_Part, ...] = ()


class Client(FieldEnum):
    """A service whose model judges, with the model asked unless one is named, the header each variable with a credential fills, the variable of its base address with its own base and path, and the version it is asked by."""

    model: str
    credentials: Mapping[str, tuple[str, str]]
    address: tuple[str, str, str]
    version: Mapping[str, str]

    CLAUDE = (
        "claude",
        "claude-opus-5-6",
        {"ANTHROPIC_API_KEY": ("x-api-key", ""), "ANTHROPIC_AUTH_TOKEN": ("authorization", "Bearer ")},
        ("ANTHROPIC_BASE_URL", "https://api.anthropic.com", "/v1/messages"),
        {"anthropic-version": "2023-06-01"},
    )
    GPT = "gpt", "gpt-6.3-astra", {"OPENAI_API_KEY": ("authorization", "Bearer ")}, ("OPENAI_BASE_URL", "https://api.openai.com/v1", "/responses"), {}
    GEMINI = (
        "gemini",
        "gemini-4-carbon",
        {"GEMINI_API_KEY": ("x-goog-api-key", ""), "GOOGLE_API_KEY": ("x-goog-api-key", "")},
        ("GOOGLE_GEMINI_BASE_URL", "https://generativelanguage.googleapis.com", "/v1beta/interactions"),
        {},
    )

    @property
    def key(self) -> Mapping[str, str]:
        """The header with the first credential the environment holds, empty without one."""
        return next(({header: f"{scheme}{value}"} for name, (header, scheme) in self.credentials.items() if (value := os.environ.get(name, ""))), {})

    def request(self, model: str, question: str, pictures: Mapping[str, bytes], form: Mapping[str, object], /) -> Mapping[str, object]:
        """Writes one question with its pictures ahead of it. Claude refuses a picture above its limits in place of reducing it, GPT keeps the original size, and Gemini spends the most detail it has."""

        def content(kind: str, image: Callable[[bytes], Mapping[str, object]], /) -> tuple[Mapping[str, object], ...]:
            return *(part for name, picture in pictures.items() for part in ({"type": kind, "text": name}, image(picture))), {"type": kind, "text": question}

        match self:
            case Client.CLAUDE:
                shown = content("text", lambda picture: {"type": "image", "source": {"type": "base64", "media_type": "image/webp", "data": picture}, "transformations": {"oversized_image": "error"}})
                output = {"effort": _EFFORT, "format": {"type": "json_schema", "schema": form}}
                return {"model": model, "max_tokens": 32_000, "thinking": {"type": "adaptive"}, "output_config": output, "messages": [{"role": "user", "content": shown}]}
            case Client.GPT:
                shown = content("input_text", lambda picture: {"type": "input_image", "image_url": f"data:image/webp;base64,{b64encode(picture).decode()}", "detail": "original"})
                output = {"format": {"type": "json_schema", "name": "answer", "strict": True, "schema": form}}
                return {"model": model, "store": False, "reasoning": {"effort": _EFFORT}, "text": output, "input": [{"role": "user", "content": shown}]}
            case Client.GEMINI:
                shown = content("text", lambda picture: {"type": "image", "mime_type": "image/webp", "data": picture, "resolution": "ultra_high"})
                output = {"type": "text", "mime_type": "application/json", "schema": form}
                return {"model": model, "store": False, "generation_config": {"thinking_level": _EFFORT}, "response_format": output, "input": shown}


@dataclass(frozen=True, eq=False, kw_only=True)
class Service(Judge):
    """A model this product asks itself, called by the name of that model."""

    client: Client
    limiter: anyio.CapacityLimiter = field(default_factory=partial(anyio.CapacityLimiter, 4))

    @override
    async def replied(self, session: Session, /) -> Outcome[Option[Reply]]:
        """Asks up to five times while the service is busy, each in a connection of its own that carries nothing over from another, and nothing more once it refused for good."""
        (variable, base, path), later = self.client.address, frozenset((408, 409, 429))
        headers = {"content-type": "application/json", **self.client.version, **self.client.key}

        def ended(statuses: frozenset[int], error: BaseException, /) -> bool:
            """Whether the service or the way to it failed, whatever it was asked, or answered with one of some statuses."""
            match error:
                case httpx2.HTTPStatusError(response=response):
                    return response.status_code in statuses or response.is_server_error
                case _:
                    return isinstance(error, httpx2.TransportError) and not isinstance(error, httpx2.ReadTimeout)

        async def sent(body: bytes, /) -> bytes:
            async with httpx2.AsyncClient(timeout=httpx2.Timeout(900.0, connect=30.0)) as service:
                answer = await service.post(f"{(os.environ.get(variable) or base).rstrip('/')}{path}", content=body, headers=headers)
                return answer.raise_for_status().content

        async with self.limiter:
            if self.closed:
                return Error(self.closed[0])
            shown = {name: await anyio.Path(file).read_bytes() for name, file in session.files(self.study).items()}
            tries = AsyncRetrying(stop=stop_after_attempt(5), wait=wait_exponential_jitter(multiplier=4.0, max=90.0), retry=retry_if_exception(partial(ended, later)), reraise=True)
            try:
                raw = await tries(sent, msgspec.json.encode(self.client.request(self.model, session.question, shown, schema(session.form))))
            except httpx2.HTTPError as error:
                said = f"{error.response.status_code} {error.response.text[-600:]}" if isinstance(error, httpx2.HTTPStatusError) else repr(error)
                refused = Fault.of(Reason.FAILED, self.client, said)
                self.closed.extend((refused,) if ended(later | {401, 402, 403, 404}, error) else ())
                return Error(refused)

        def read(body: _Body, /) -> Outcome[Option[Reply]]:
            """Joins the text of the message, and nothing a model thought or was asked, and refuses one the service cut short."""
            stopped, spoken = body.stop_reason or body.status or "no reason", (item for item in (*body.content, *body.output, *body.steps) if item.type in {"text", "message", "model_output"})
            text = "".join(part.text for item in spoken for part in (item, *item.content))
            asked, written = (
                sum(count for name in names if isinstance(count := body.usage.get(name), int))
                for names in (("input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens", "total_input_tokens"), ("output_tokens", "total_output_tokens", "total_thought_tokens"))
            )
            reply = Reply(source=self.client, model=body.model, answer=msgspec.Raw(text.encode()), usage=Usage(1, len(shown), asked, written))
            return Ok(Some(reply)) if stopped in {"end_turn", "completed"} else Error(Fault.of(Reason.FAILED, self.client, f"its answer ended with {stopped}"))

        return catch(msgspec.json.Decoder(_Body).decode, exception=msgspec.DecodeError)(raw).map_error(partial(Fault.of, Reason.INVALID, self.client)).bind(read)


# --- [FOLDERS]


@dataclass(frozen=True, eq=False, kw_only=True)
class Reader(Judge):
    """A person, whose own name stands for a model, or an agent, who answers in one folder that names no subject, no side and no other judge. `waiting` holds what this run leaves there, by the folder of each question."""

    waiting: dict[str, tuple[Session, str]] = field(default_factory=dict)

    def room(self, session: Session, /) -> str:
        """Names the folder of a question by the place of its form among all, so that names come in the order to answer, and tells nothing else of it."""
        return f"{get_args(Answer.__value__).index(session.form) + 1}-{self.record(session).path.stem[:12]}"

    @cached_property
    def saved(self) -> Outcome[Mapping[str, tuple[Path, msgspec.Raw]]]:
        """The latest answer the pages saved in its folder hold to each question, with the file it stands in."""
        form = msgspec.json.Decoder(tuple[Annotated[datetime, msgspec.Meta(tz=True)], dict[str, msgspec.Raw], msgspec.Raw])
        pages = completed(RecordFile(path=path, decoder=form).read().map(lambda page, path=path: (page[0], path, page[1])) for path in Path(self.folder).glob("answers*.json"))
        return pages.map(lambda held: {room: (path.with_name(f"{path.name}#{room}"), answer) for _, path, answers in sorted(held, key=lambda page: page[:2]) for room, answer in answers.items()})

    @property
    def shown(self) -> Mapping[str, Session]:
        """What it can answer now, in order. Its marks beside the reference come once no comparison has a blind question left, as they name the sides."""
        asked = {room: session for room, (session, _) in sorted(self.waiting.items())}
        return {room: session for room, session in asked.items() if session.form is not Diagnosis} or asked

    @override
    async def replied(self, session: Session, /) -> Outcome[Option[Reply]]:
        """Looks for the answer beside its question, or else for the latest a page saved."""
        room = self.room(session)
        beside = RecordFile(path=Path(self.folder, room, "answer.json"), decoder=msgspec.json.Decoder(msgspec.Raw))

        def read() -> Outcome[Option[tuple[Path, msgspec.Raw]]]:
            own = beside.found().map(lambda held: held.map(lambda answer: (beside.path, answer)))
            return own.bind(lambda held: Ok(held) if held.is_some() else self.saved.map(lambda answers: option.of_optional(answers.get(room))))

        given = await to_thread.run_sync(read)
        return given.map(lambda held: held.map(lambda row: Reply(source=str(row[0]), model=self.model, answer=row[1], usage=Usage(1, len(session.pictures)))))

    @override
    def left(self, waiting: Iterable[tuple[Session, str]], /) -> Outcome[object]:
        """Leaves each question whose pictures are there in a folder of its own, and all of this run on one page. Files are written in the order of their names and nothing else is copied with them, as the age of a picture can tell its side."""
        folder, page = Path(self.folder), Path(__file__).with_name("questions.html")
        ready = ((session, refused) for session, refused in waiting if all(path.is_file() for path in session.files(self.study).values()))
        self.waiting.update({self.room(session): (session, refused.partition(f"{folder}/")[2]) for session, refused in ready})
        lead = (
            "Look at the pictures of this folder, then write your answer to answer.json beside them in the form schema.json gives. "
            "Answer from these pictures alone, and open nothing outside this folder."
        )

        def placed(session: Session, room: Path, /) -> Outcome[object]:
            texts = {"question.txt": f"{lead}\n\n{session.question}\n".encode(), "schema.json": msgspec.json.format(msgspec.json.encode(schema(session.form)))}
            files = (*((name, read_bytes(path)) for name, path in session.files(self.study).items()), *((name, Ok(text)) for name, text in texts.items()))
            return completed(held.bind(partial(atomic_write, room / name)) for name, held in files)

        data = msgspec.json.encode({
            "study": content_hash(Reader, self.study.name, self.name).hex()[:12],
            "questions": {
                room: {
                    "text": session.question,
                    "pictures": {name: (frame.columns, frame.rows) for name, frame in session.pictures.items()},
                    "captions": session.captions,
                    "asked": session.asked,
                    "marks": session.marks,
                    "refused": self.waiting[room][1],
                }
                for room, session in self.shown.items()
            },
            "attributes": {attribute.value: (attribute.label, attribute.question) for attribute in Attribute},
            "severities": {severity.value: severity.found for severity in Severity},
            "grades": tuple((step, SCALE.get(step, "")) for step in reversed(STEPS)),
        }).replace(b"<", b"\\u003c")
        rooms = completed(atomic_write(folder / room, partial(placed, session)) for room, session in self.shown.items() if not (folder / room).is_dir())
        return rooms.bind(lambda _: read_bytes(page)).bind(lambda html: atomic_write(folder / page.name, html.replace(b"{{study}}", data)))

    @override
    def cleared(self) -> Outcome[object]:
        """Takes away the folders of questions nobody asks any more and nobody answered, so that an agent at work keeps its own while a run goes on."""
        shown = self.shown
        return completed(remove_folder(room) for room in Path(self.folder).glob("[0-9]-*") if room.name not in shown and not (room / "answer.json").exists())


# --- [JUDGMENTS]


class Heard(msgspec.Struct, frozen=True, kw_only=True):
    """What became of one question: its answer with the model that gave it and its cost, or why it has none where somebody was asked."""

    session: Session
    answer: Answer | None = None
    model: str = ""
    usage: Usage = Usage()
    refused: str = ""


class Judgment(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """What one judge gave both blind sides of a study, each picture named by its file in the comparison.

    `candidate` and `reference` hold its lowest score of each attribute, and `told` and `wanted` count the pairs by what
    it said both ways round. `missed` counts the spoiled copies it did not tell, and `invented` names the pairs of two real
    pictures in which it saw a made one. `original` is the mean rating of the hidden photograph and `repeat` the root mean
    square change of a rating asked again. `marks` are its blind defects, the most severe on the weakest rating first,
    `differences` those it bore out beside the reference, or one mark at each place until it has `looked`.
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

        def rated(*, again: bool) -> tuple[tuple[Session, Side, Rating], ...]:
            asked = ((session, held.ratings) for session, held in given if isinstance(held, Assessment) and session.again is again)
            return tuple((session, session.sides[rating.position], rating) for session, ratings in asked for rating in ratings)

        first, second = ({(session.about, side, rating.attribute): score for session, side, rating in rated(again=again) if (score := rating.score) is not None} for again in (False, True))
        lowest = {side: {item: min(held) for item, held in grouped((item, score) for (_, own, item), score in first.items() if own is side).items()} for side in Side}
        originals = tuple(score for (_, side, _), score in first.items() if side is Side.REFERENCE and comparison.real_reference)

        blind = ((rating, session.traced(defect, comparison)) for session, side, rating in rated(again=False) if side is Side.CANDIDATE for defect in rating.defects)
        ranked = sorted(blind, key=lambda row: (row[1].severity.leaves, row[0].score or 0.0))
        marks = tuple(Difference(rating.attribute, defect, defect.loss, "", "", "", "") for rating, defect in ranked)
        apart = tuple(held[0] for held in grouped(((mark.defect.picture, mark.defect.x, mark.defect.y), mark) for mark in marks).values())
        looked = tuple((session, held) for session, held in given if isinstance(held, Diagnosis))
        borne = tuple(copy.replace(own, defect=session.traced(own.defect, comparison)) for session, held in looked for own in held.differences) if looked else apart
        return cls(
            model=" and ".join(said) or judge.model,
            models=frozenset(map(str.casefold, (judge.model, *said))),
            candidate=lowest[Side.CANDIDATE],
            reference=lowest[Side.REFERENCE],
            told=dict(Counter(max(before[2], after[2], key=lambda told: told.leaves) if before[1] is after[1] is Side.REFERENCE else Discrimination.NOT_AT_ALL for before, after in turned)),
            wanted={side: sum(before[0] is after[0] is side for before, after in turned) for side in Side},
            called={frame.side: held.substance for session, held in given if isinstance(held, Recognition) for frame in session.pictures.values()},
            missed=sum({wanted, real} - {None} != {Side.REFERENCE} for _, wanted, real, _ in trials.get(Role.DEGRADED, ())),
            invented=frozenset(pair.file for pair, _, real, _ in trials.get(Role.REFERENCE, ()) if real is not None),
            original=statistics.fmean(originals) if originals else None,
            repeat=statistics.pstdev((score - first[key] for key, score in second.items() if key in first), 0.0) if second.keys() & first.keys() else 0.0,
            marks=marks,
            differences=borne,
            strengths=tuple(strength for _, held in looked for strength in held.strengths),
            looked=bool(looked),
            fallen=tuple(
                f"{mark.attribute.label} at {mark.defect.picture} x {mark.defect.x} y {mark.defect.y}: {mark.defect.loss}"
                for mark in apart[:RUN]
                if not any(mark.defect.touches(held.defect, comparison.pictures) for held in borne)
            ),
            usage=Usage(*map(sum, zip(*(msgspec.structs.astuple(held.usage) for held in heard), strict=True))),
            lacking=sum(held.answer is None for held in heard if held.session.form is not Diagnosis),
            refusals=tuple(dict.fromkeys(held.refused for held in heard if held.refused)),
            folder=judge.folder,
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def panel(names: Iterable[str], study: Path, /) -> Outcome[tuple[Judge, ...]]:
    """Gathers the judges named for a study, each `NAME` or `NAME:MODEL`, and refuses a name no folder can carry or two models go by."""

    def seated(text: str, /) -> Judge:
        name, _, model = (part.strip() for part in text.partition(":"))
        if name not in Client:
            return Reader(name=name, model=model or name, study=study, folder=str(study / "judges" / name))
        client = Client(name)
        closed = () if client.key else (Fault.of(Reason.ABSENT, "environment", member=f"{' or '.join(client.credentials)} for {client}"),)
        return Service(name=model or client.model, model=model or client.model, study=study, client=client, closed=[*closed])

    typed = {text: seated(text) for text in names}
    held = {judge.name: judge for judge in typed.values()}
    shared = dict.fromkeys(judge.name for judge in typed.values() if judge.model != held[judge.name].model)
    return accumulated((
        *map(Ok, held.values()),
        *(Error(Fault.of(Reason.INVALID, text, "a judge's name also names its folder")) for text, judge in typed.items() if re.fullmatch(r"\w[\w.:+@ -]*", judge.name) is None),
        *(Error(Fault.of(Reason.INVALID, name, "Two judges go by this name, so give one of them another")) for name in shared),
    ))


async def consulted(comparison: Comparison, judges: tuple[Judge, ...], /) -> Mapping[str, Judgment]:
    """Asks every judge about one comparison, unless its own evidence voids it, and keeps its pictures and answers with the study. What stops one judge stops no other."""
    asked = () if comparison.faults else questions(comparison)

    async def judged(judge: Judge, /) -> Judgment:
        async def heard(sessions: Iterable[Session], /) -> tuple[Heard, ...]:
            return await gathered(*(_heard(comparison, judge, session) for session in sessions))

        whole = await heard(asked)
        seen = ((held.session, held.answer) for held in whole if isinstance(held.answer, Recognition))
        blind = (*whole, *await heard(() if judge.folder or any(held.answer is None for held in whole) else closer(comparison, seen)))
        judgment = Judgment.of(comparison, judge, blind)
        every = (*blind, *await heard(() if judgment.lacking or comparison.anchor else diagnosis(comparison, judgment.differences)))
        left = await to_thread.run_sync(judge.left, tuple((held.session, held.refused) for held in every if held.answer is None), limiter=judge.limiter)
        judgment = Judgment.of(comparison, judge, every)
        return copy.replace(judgment, refusals=(*judgment.refusals, *(fault.message for fault in left.swap().default_value(()))))

    await to_thread.run_sync(drawn, comparison, tuple(chain.from_iterable(judge.unanswered(asked) for judge in judges)))
    return dict(zip((judge.name for judge in judges), await gathered(*(judged(judge) for judge in judges if asked)), strict=False))


async def _heard(comparison: Comparison, judge: Judge, session: Session, /) -> Heard:
    """Reads the answer the study holds, else asks the judge, and keeps an answer that fits its question."""
    record = judge.record(session)

    def flaws(answer: Answer, /) -> str:
        return "; ".join(stated(session.flaws(answer)))

    def read(reply: Reply, /) -> Outcome[Heard]:
        fitting = catch(msgspec.json.Decoder(session.form).decode, exception=msgspec.DecodeError)(reply.answer).filter_with(lambda answer: not flaws(answer), flaws)
        return fitting.map(lambda answer: Heard(session=session, answer=answer, model=reply.model, usage=reply.usage)).map_error(partial(Fault.of, Reason.INVALID, reply.source))

    def kept(reply: Reply, /) -> Outcome[Heard]:
        pictures = {name: (frame.file, frame.native) for name, frame in session.pictures.items()}
        return read(reply).bind(lambda held: record.write(copy.replace(reply, question=session.question, pictures=pictures)).map(lambda _: held))

    async with judge.turns[record.path.name]:
        match await to_thread.run_sync(record.found):
            case Ok(Some(reply)):
                outcome = read(copy.replace(reply, source=str(record.path)))
            case Ok(_):
                ready = await to_thread.run_sync(drawn, comparison, (session,))
                outcome = (await ready.abind(lambda _: judge.replied(session))).bind(lambda found: found.map(kept).default_value(Ok(Heard(session=session))))
            case Error() as refused:
                outcome = refused
    return outcome.default_with(lambda faults: Heard(session=session, refused="; ".join(fault.message for fault in faults)))
