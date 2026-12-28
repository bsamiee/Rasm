"""Who judges: models asked over their own services, which get the exact pictures and nothing about their maker, and people or agents who answer in a folder or on the page in it."""

from abc import ABC, abstractmethod
from base64 import b64encode
from collections import defaultdict
from collections.abc import Callable, Iterable, Mapping
from dataclasses import dataclass, field
from datetime import datetime
from functools import cached_property, partial
import os
from pathlib import Path
import re
from typing import Annotated, Final, override, Self

import anyio
from anyio import to_thread
from expression import Error, Ok, Option, option
from expression.extra.result import catch
import httpx2
import msgspec
from tenacity import AsyncRetrying, retry_if_exception, stop_after_attempt, wait_exponential_jitter

from rasm.mahak.comparisons.comparison import Comparison
from rasm.mahak.judging.responses import Recognition, Usage
from rasm.mahak.judging.sessions import closer, schema, Session
from rasm.mahak.rubric.attributes import Attribute, SCALE, Severity, STEPS
from rasm.records.faults import accumulated, combined, completed, Fault, Faults, Outcome, Reason
from rasm.records.files import atomic_write, copy_files, read_bytes, RecordFile, remove_folder
from rasm.records.hashes import content_hash
from rasm.records.structs import FieldEnum

# --- [VALUES] ---------------------------------------------------------------------------

_EFFORT: Final = "medium"
_PAGE: Final = Path(__file__).with_name("questions.html")
_LATER: Final = frozenset((408, 409, 429))
_NEVER: Final = frozenset((401, 402, 403, 404))

# --- [TYPES] ----------------------------------------------------------------------------


class Reply(msgspec.Struct, frozen=True, kw_only=True):
    """One answer as it came, with what gave it, the question, and behind each neutral picture name the file it comes from with the left, top, width and height it shows."""

    source: str
    model: str
    answer: msgspec.Raw
    usage: Usage
    question: str
    pictures: Mapping[str, tuple[str, tuple[float, float, float, float]]]

    @classmethod
    def to(cls, session: Session, answer: msgspec.Raw, /, *, source: str, model: str, read: int = 0, written: int = 0) -> Self:
        """Puts an answer beside its question, with the tokens it took."""
        parts = {name: (frame.file, frame.native) for name, frame in session.pictures.items()}
        return cls(source=source, model=model, answer=answer, usage=Usage(1, len(parts), read, written), question=session.question, pictures=parts)


@dataclass(frozen=True, eq=False, kw_only=True)
class Judge(ABC):
    """One who judges in one run, by the name its answers are kept under and the model it goes by.

    `limiter` holds the questions it takes at once and `turns` a lock for each, so that one several comparisons share is
    asked once. `closed` says what shut it out for good, and `folder` is where one who answers by hand finds what is open.
    """

    name: str
    model: str
    study: Path
    folder: str = ""
    limiter: anyio.CapacityLimiter = field(default_factory=lambda: anyio.CapacityLimiter(1))
    closed: list[Faults] = field(default_factory=list)
    turns: defaultdict[str, anyio.Lock] = field(default_factory=lambda: defaultdict(anyio.Lock))

    def record(self, session: Session, /) -> RecordFile[Reply]:
        """The file the study keeps its answer to a question in, named by the question and by who is asked."""
        return RecordFile(path=self.study / "answers" / self.name / f"{session.identity(self.name, self.model, _EFFORT)}.json", decoder=msgspec.json.Decoder(Reply))

    def answered(self, session: Session, /) -> bool:
        """Whether the study holds its answer to a question."""
        return self.record(session).path.is_file()

    @abstractmethod
    async def replied(self, session: Session, /) -> Outcome[Option[Reply]]:
        """Its reply to a question, or nothing while that waits."""

    @abstractmethod
    def closer(self, comparison: Comparison, seen: Mapping[str, Recognition], /) -> tuple[Session, ...]:
        """The places it pointed at, shown at full size."""

    @abstractmethod
    def left(self, waiting: Iterable[tuple[Session, str]], /) -> Outcome[object]:
        """Leaves the questions that still wait, with what was wrong with their last answers, for whoever looks for them."""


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

    def reply(self, session: Session, judge: str, /) -> Outcome[Reply]:
        """Joins the text of the message, leaving out what a model thought on its way, and refuses one the service cut short."""
        ended = self.stop_reason or self.status or "no reason"
        spoken = (*self.content, *(part for item in (*self.output, *self.steps) if item.type in {"message", "model_output"} for part in item.content))
        read, written = (
            sum(count for name in names if isinstance(count := self.usage.get(name), int))
            for names in (("input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens", "total_input_tokens"), ("output_tokens", "total_output_tokens", "total_thought_tokens"))
        )
        reply = Reply.to(session, msgspec.Raw("".join(part.text for part in spoken).encode()), source=judge, model=self.model, read=read, written=written)
        return Ok(reply) if ended in {"end_turn", "completed"} else Error(Fault.of(Reason.FAILED, judge, f"its answer ended with {ended}"))


class Client(FieldEnum):
    """A service whose model judges, with the model asked unless one is named, the header each variable with a credential fills, and the variable of its base address with its own base and path."""

    model: str
    credentials: Mapping[str, tuple[str, str]]
    address: tuple[str, str, str]

    CLAUDE = (
        "claude",
        "claude-opus-5-6",
        {"ANTHROPIC_API_KEY": ("x-api-key", ""), "ANTHROPIC_AUTH_TOKEN": ("authorization", "Bearer ")},
        ("ANTHROPIC_BASE_URL", "https://api.anthropic.com", "/v1/messages"),
    )
    GPT = "gpt", "gpt-6.3-astra", {"OPENAI_API_KEY": ("authorization", "Bearer ")}, ("OPENAI_BASE_URL", "https://api.openai.com/v1", "/responses")
    GEMINI = (
        "gemini",
        "gemini-4-carbon",
        {"GEMINI_API_KEY": ("x-goog-api-key", ""), "GOOGLE_API_KEY": ("x-goog-api-key", "")},
        ("GOOGLE_GEMINI_BASE_URL", "https://generativelanguage.googleapis.com", "/v1beta/interactions"),
    )

    @property
    def key(self) -> Mapping[str, str]:
        """The header with the first credential the environment holds, empty without one."""
        return next(({header: f"{scheme}{value}"} for name, (header, scheme) in self.credentials.items() if (value := os.environ.get(name, ""))), {})

    def request(self, model: str, question: str, pictures: Mapping[str, bytes], form: Mapping[str, object], /) -> Mapping[str, object]:
        """Writes one question with its pictures ahead of it, each under its name and at its own size.

        Returns:
            The body of the request. Claude refuses a picture above its limits in place of reducing it, GPT keeps the original size, and Gemini spends the most detail it has on each picture.
        """

        def content(kind: str, image: Callable[[bytes], Mapping[str, object]], /) -> tuple[Mapping[str, object], ...]:
            return *(part for name, picture in pictures.items() for part in ({"type": kind, "text": name}, image(picture))), {"type": kind, "text": question}

        match self:
            case Client.CLAUDE:
                shown = content("text", lambda picture: {"type": "image", "source": {"type": "base64", "media_type": "image/webp", "data": picture}, "transformations": {"oversized_image": "error"}})
                return {
                    "model": model,
                    "max_tokens": 32_000,
                    "thinking": {"type": "adaptive"},
                    "output_config": {"effort": _EFFORT, "format": {"type": "json_schema", "schema": form}},
                    "messages": [{"role": "user", "content": shown}],
                }
            case Client.GPT:
                shown = content("input_text", lambda picture: {"type": "input_image", "image_url": f"data:image/webp;base64,{b64encode(picture).decode()}", "detail": "original"})
                return {
                    "model": model,
                    "store": False,
                    "reasoning": {"effort": _EFFORT},
                    "text": {"format": {"type": "json_schema", "name": "answer", "strict": True, "schema": form}},
                    "input": [{"role": "user", "content": shown}],
                }
            case Client.GEMINI:
                return {
                    "model": model,
                    "store": False,
                    "generation_config": {"thinking_level": _EFFORT},
                    "response_format": {"type": "text", "mime_type": "application/json", "schema": form},
                    "input": content("text", lambda picture: {"type": "image", "mime_type": "image/webp", "data": picture, "resolution": "ultra_high"}),
                }

    async def posted(self, body: bytes, /) -> bytes:
        """Sends one request, up to five times while the service is busy, in a connection of its own so that it carries nothing over from another."""
        variable, base, path = self.address
        headers = {"content-type": "application/json", **({"anthropic-version": "2023-06-01"} if self is Client.CLAUDE else {}), **self.key}

        async def sent() -> bytes:
            async with httpx2.AsyncClient(timeout=httpx2.Timeout(900.0, connect=30.0)) as service:
                answer = await service.post(f"{(os.environ.get(variable) or base).rstrip('/')}{path}", content=body, headers=headers)
                return answer.raise_for_status().content

        busy = retry_if_exception(partial(_ended, _LATER))
        return await AsyncRetrying(stop=stop_after_attempt(5), wait=wait_exponential_jitter(multiplier=4.0, max=90.0), retry=busy, reraise=True)(sent)


@dataclass(frozen=True, eq=False, kw_only=True)
class Service(Judge):
    """A model this product asks itself, called by the name of that model. One without credentials is asked nothing, and what it answered before still holds."""

    client: Client
    limiter: anyio.CapacityLimiter = field(default_factory=lambda: anyio.CapacityLimiter(4))

    def __post_init__(self) -> None:
        """Shuts out a service without credentials."""
        self.closed.extend(() if self.client.key else (Fault.of(Reason.ABSENT, "environment", member=f"{' or '.join(self.client.credentials)} for {self.client}"),))

    @override
    async def replied(self, session: Session, /) -> Outcome[Option[Reply]]:
        """Asks the service, and no more once it refused what no wait can mend."""
        async with self.limiter:
            if self.closed:
                return Error(self.closed[0])
            shown = {name: await anyio.Path(path).read_bytes() for name, path in session.files(self.study).items()}
            try:
                raw = await self.client.posted(msgspec.json.encode(self.client.request(self.model, session.question, shown, schema(session.form))))
            except httpx2.HTTPError as error:
                said = f"{error.response.status_code} {error.response.text[-600:]}" if isinstance(error, httpx2.HTTPStatusError) else repr(error)
                refused = Fault.of(Reason.FAILED, self.client, said)
                self.closed.extend((refused,) if _ended(_LATER | _NEVER, error) else ())
                return Error(refused)
        body = catch(msgspec.json.Decoder(_Body).decode, exception=msgspec.DecodeError)(raw).map_error(partial(Fault.of, Reason.INVALID, self.client))
        return body.bind(lambda held: held.reply(session, self.client)).map(option.of_optional)

    @override
    def closer(self, comparison: Comparison, seen: Mapping[str, Recognition], /) -> tuple[Session, ...]:
        return closer(comparison, seen)

    @override
    def left(self, _waiting: Iterable[tuple[Session, str]], /) -> Outcome[object]:
        return Ok(None)


# --- [FOLDERS]


class Saved(msgspec.Struct, frozen=True):
    """What a page saves at a moment: every finished answer by the folder of its question."""

    saved: Annotated[datetime, msgspec.Meta(tz=True)]
    answers: Mapping[str, msgspec.Raw]


@dataclass(frozen=True, eq=False, kw_only=True)
class Reader(Judge):
    """A person, whose own name stands for a model, or an agent, who answers in one folder that names no subject, no side and no other judge."""

    questions: dict[str, Mapping[str, object]] = field(default_factory=dict)

    @cached_property
    def saved(self) -> Outcome[Mapping[str, tuple[Path, msgspec.Raw]]]:
        """The latest answer to each question the page of this folder saved, with the file that holds it."""
        pages = completed(RecordFile(path=path, decoder=msgspec.json.Decoder(Saved)).read().map(lambda page: (page, path)) for path in sorted(Path(self.folder).glob("answers*.json")))
        return pages.map(lambda held: {room: (path.with_name(f"{path.name}#{room}"), answer) for page, path in sorted(held, key=lambda row: row[0].saved) for room, answer in page.answers.items()})

    def room(self, session: Session, /) -> str:
        """Names the folder of a question by its matter and its record, so that names come in the order to answer and tell nothing else."""
        return f"{session.matter}-{self.record(session).path.stem[:12]}"

    @override
    async def replied(self, session: Session, /) -> Outcome[Option[Reply]]:
        """Looks for the answer beside its question, or for the latest a page saved."""
        room = self.room(session)
        beside = RecordFile(path=Path(self.folder, room, "answer.json"), decoder=msgspec.json.Decoder(msgspec.Raw))

        def found() -> Outcome[Option[tuple[Path, msgspec.Raw]]]:
            return combined(beside.found(), self.saved).map(lambda held, answers: held.map(lambda answer: (beside.path, answer)).or_else(option.of_optional(answers.get(room))))

        return (await to_thread.run_sync(found)).map(lambda held: held.map(lambda row: Reply.to(session, row[1], source=str(row[0]), model=self.model)))

    @override
    def closer(self, _comparison: Comparison, _seen: Mapping[str, Recognition], /) -> tuple[Session, ...]:
        """Asks nothing more, as every blind question lies in the folder at once and nobody waits for a second one."""
        return ()

    @override
    def left(self, waiting: Iterable[tuple[Session, str]], /) -> Outcome[object]:
        """Leaves each question in a room of its own and all of this run on one page, and takes away the rooms of earlier runs nobody answered."""
        folder, rooms = Path(self.folder), {self.room(session): (session, refused) for session, refused in waiting}

        def placed(room: Path, session: Session, /) -> Outcome[object]:
            lead = (
                "Look at the pictures of this folder, then write your answer to answer.json beside them in the form schema.json gives. "
                "Answer from these pictures alone. A person can open questions.html one folder up in a browser instead, which asks every question in turn."
            )
            copies, form = copy_files((path, room / name) for name, path in session.files(self.study).items()), msgspec.json.format(msgspec.json.encode(schema(session.form)))
            return copies.bind(lambda _: atomic_write(room / "schema.json", form)).bind(lambda _: atomic_write(room / "question.txt", f"{lead}\n\n{session.question}\n".encode()))

        self.questions.update({
            room: {
                "matter": session.matter,
                "text": session.question,
                "pictures": {name: (frame.columns, frame.rows) for name, frame in session.pictures.items()},
                "captions": session.captions,
                "asked": session.asked,
                "marks": session.marks,
                "refused": refused,
            }
            for room, (session, refused) in rooms.items()
        })
        stale = tuple(room for room in folder.glob("[0-9]-*") if room.name not in self.questions and not (room / "answer.json").exists())
        data = msgspec.json.encode({
            "study": content_hash(Reader, self.study.name, self.name).hex()[:12],
            "questions": dict(sorted(self.questions.items())),
            "attributes": {attribute.value: (attribute.label, attribute.question) for attribute in Attribute},
            "severities": {severity.value: severity.found for severity in Severity},
            "grades": tuple((step, SCALE.get(step, "")) for step in reversed(STEPS)),
        }).replace(b"<", b"\\u003c")
        return (
            completed(placed(folder / room, session) for room, (session, _) in rooms.items() if not (folder / room / "question.txt").is_file())
            .bind(lambda _: completed(map(remove_folder, stale)))
            .bind(lambda _: read_bytes(_PAGE))
            .bind(lambda page: atomic_write(folder / _PAGE.name, page.replace(b"{{study}}", data)))
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def panel(names: Iterable[str], study: Path, /) -> Outcome[tuple[Judge, ...]]:
    """Gathers the judges named for a study, each `NAME` or `NAME:MODEL`, and refuses a name no folder can carry or two models go by."""

    def seated(text: str, /) -> Outcome[Judge]:
        name, _, model = (part.strip() for part in text.partition(":"))
        judge: Judge = (
            Service(name=model or Client(name).model, model=model or Client(name).model, study=study, client=Client(name))
            if name in Client
            else Reader(name=name, model=model or name, study=study, folder=str(study / "judges" / name))
        )
        return Ok(judge).filter_with(lambda held: re.fullmatch(r"\w[\w.:+@ -]*", held.name) is not None, lambda _: Fault.of(Reason.INVALID, text, "a judge's name also names its folder"))

    def distinct(judges: tuple[Judge, ...], /) -> Outcome[tuple[Judge, ...]]:
        held = {judge.name: judge for judge in judges}
        twice = next((judge.name for judge in judges if judge.model != held[judge.name].model), None)
        return Ok(tuple(held.values())) if twice is None else Error(Fault.of(Reason.INVALID, twice, "Two judges go by this name, so give one of them another"))

    return accumulated(map(seated, names)).bind(distinct)


def _ended(statuses: frozenset[int], error: BaseException, /) -> bool:
    """Whether the way to a service or the service itself failed, or answered with one of some statuses, whatever it was asked."""
    match error:
        case httpx2.HTTPStatusError(response=response):
            return response.status_code in statuses or response.is_server_error
        case _:
            return isinstance(error, httpx2.TransportError) and not isinstance(error, httpx2.ReadTimeout)
