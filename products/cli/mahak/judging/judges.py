"""Who judges: models asked over their own services, which get the exact pictures and nothing about their maker, and people or agents who answer in a folder or on the page in it."""

from base64 import b64encode
from collections.abc import Callable, Iterable, Mapping
from dataclasses import dataclass, field
from datetime import datetime
from functools import cached_property, partial
import os
from pathlib import Path
import re
from typing import Annotated, Final, Self

import anyio
from anyio import to_thread
from expression import Error, Ok, Option, option
from expression.extra.result import catch
import httpx2
import msgspec
from tenacity import AsyncRetrying, retry_if_exception, stop_after_attempt, wait_exponential_jitter

from rasm.mahak.judging.responses import Usage
from rasm.mahak.judging.sessions import Response, Session
from rasm.mahak.rubric.attributes import Attribute, SCALE, Severity, STEPS
from rasm.records.faults import accumulated, completed, Fault, Faults, Outcome, Reason
from rasm.records.files import atomic_write, copy_files, read_bytes, RecordFile, remove_folder
from rasm.records.hashes import content_hash
from rasm.records.iterables import grouped
from rasm.records.structs import FieldEnum

# --- [VALUES] ---------------------------------------------------------------------------

_EFFORT: Final = "medium"
_PAGE: Final = Path(__file__).with_name("questions.html")
_ANSWER: Final = "answer.json"

# --- [TYPES] ----------------------------------------------------------------------------


class Reply(msgspec.Struct, frozen=True):
    """An answer as it came, with the model that says it gave it and what it cost."""

    model: str
    answer: msgspec.Raw
    usage: Usage = Usage()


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

    def reply(self, judge: str, pictures: int, /) -> Outcome[Reply]:
        """Joins the text of the message, leaving out what a model thought on its way, and refuses one the service cut short."""
        ended = self.stop_reason or self.status or "no reason"
        spoken = (*self.content, *(part for item in (*self.output, *self.steps) if item.type in {"message", "model_output"} for part in item.content))
        read, written = (
            sum(count for name in names if isinstance(count := self.usage.get(name), int))
            for names in (("input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens", "total_input_tokens"), ("output_tokens", "total_output_tokens", "total_thought_tokens"))
        )
        reply = Reply(self.model, msgspec.Raw("".join(part.text for part in spoken).encode()), Usage(questions=1, pictures=pictures, read=read, written=written))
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

    def request(self, model: str, question: str, pictures: Mapping[str, bytes], schema: Mapping[str, object], /) -> Mapping[str, object]:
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
                    "output_config": {"effort": _EFFORT, "format": {"type": "json_schema", "schema": schema}},
                    "messages": [{"role": "user", "content": shown}],
                }
            case Client.GPT:
                shown = content("input_text", lambda picture: {"type": "input_image", "image_url": f"data:image/webp;base64,{b64encode(picture).decode()}", "detail": "original"})
                return {
                    "model": model,
                    "store": False,
                    "reasoning": {"effort": _EFFORT},
                    "text": {"format": {"type": "json_schema", "name": "answer", "strict": True, "schema": schema}},
                    "input": [{"role": "user", "content": shown}],
                }
            case Client.GEMINI:
                return {
                    "model": model,
                    "store": False,
                    "generation_config": {"thinking_level": _EFFORT},
                    "response_format": {"type": "text", "mime_type": "application/json", "schema": schema},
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

        return await AsyncRetrying(stop=stop_after_attempt(5), wait=wait_exponential_jitter(multiplier=4.0, max=90.0), retry=retry_if_exception(_busy), reraise=True)(sent)


# --- [FOLDERS]


class Saved(msgspec.Struct, frozen=True):
    """What a page saves at a moment: every finished answer by the folder of its question."""

    saved: Annotated[datetime, msgspec.Meta(tz=True)]
    answers: Mapping[str, msgspec.Raw]


@dataclass(frozen=True, eq=False)
class Questionnaire:
    """All that one judge who answers by hand is given in one run, across every comparison. The folder names no subject, no side and no other judge."""

    folder: Path
    questions: dict[str, Mapping[str, object]] = field(default_factory=dict)

    @cached_property
    def saved(self) -> Outcome[Mapping[str, tuple[Path, msgspec.Raw]]]:
        """The latest answer to each question the page of this folder saved, with the file that holds it."""

        def page(path: Path, /) -> Outcome[tuple[Saved, Path]]:
            return RecordFile(path=path, decoder=msgspec.json.Decoder(Saved)).read().map(lambda saved: (saved, path))

        return completed(map(page, sorted(self.folder.glob("answers*.json")))).map(
            lambda held: {room: (path.with_name(f"{path.name}#{room}"), answer) for page, path in sorted(held, key=lambda row: row[0].saved) for room, answer in page.answers.items()}
        )

    def given(self, room: str, /) -> Outcome[Option[tuple[Path, msgspec.Raw]]]:
        """Finds the answer to the question of a room with the file that holds it: the one written beside it, or the latest a page saved."""
        beside = RecordFile(path=self.folder / room / _ANSWER, decoder=msgspec.json.Decoder(msgspec.Raw))
        return beside.found().bind(lambda held: self.saved.map(lambda answers: option.of_optional(answers.get(room))) if held.is_none() else Ok(held.map(lambda answer: (beside.path, answer))))

    def left(self, waiting: Iterable[tuple[str, Session[Response], str]], pictures: Path, /) -> Outcome[Path]:
        """Leaves every question of one comparison that still waits, by its room and with what was wrong with the last answer, and takes away those of earlier runs nobody answered.

        Returns:
            The page over every question of this run. A browser keeps drafts by the name of the study as it is hashed here, so another study of the same pictures starts empty.
        """

        def placed(room: Path, session: Session[Response], /) -> Outcome[Path]:
            copies = copy_files((path, room / name) for name, path in session.files(pictures).items())
            form = msgspec.json.format(msgspec.json.encode(session.schema))
            lead = (
                "Look at the pictures of this folder, then write your answer to answer.json beside them in the form schema.json gives. "
                "Answer from these pictures alone. A person can open questions.html one folder up in a browser instead, which asks every question in turn."
            )
            return copies.bind(lambda _: atomic_write(room / "schema.json", form)).bind(lambda _: atomic_write(room / "question.txt", f"{lead}\n\n{session.question}\n".encode()))

        rows = tuple(waiting)
        self.questions.update({
            room: {
                "matter": session.matter,
                "text": session.question,
                "pictures": {name: (frame.columns, frame.rows) for name, frame in session.pictures.items()},
                "captions": session.captions,
                "started": session.started,
                "refused": refused,
            }
            for room, session, refused in rows
        })
        stale = tuple(room for room in self.folder.glob("[0-9]-*") if room.name not in self.questions and not (room / _ANSWER).exists())
        data = msgspec.json.encode({
            "study": content_hash(Questionnaire, self.folder.parent.parent.name, self.folder.name).hex()[:12],
            "questions": dict(sorted(self.questions.items())),
            "attributes": {attribute.value: (attribute.label, attribute.question) for attribute in Attribute},
            "severities": {severity.value: severity.found for severity in Severity},
            "grades": tuple((step, SCALE.get(step, "")) for step in reversed(STEPS)),
        }).replace(b"<", b"\\u003c")
        return (
            completed(placed(self.folder / room, session) for room, session, _ in rows if not (self.folder / room / "question.txt").is_file())
            .bind(lambda _: completed(map(remove_folder, stale)))
            .bind(lambda _: read_bytes(_PAGE))
            .bind(lambda page: atomic_write(self.folder / _PAGE.name, page.replace(b"{{study}}", data)))
        )


# --- [JUDGES]


@dataclass(frozen=True, slots=True, eq=False)
class Judge:
    """One judge at work in one run: a model this product asks itself, called by the name of that model, or anyone else by a name of their own.

    `limiter` holds the questions it takes at once across every comparison and `turns` one lock for each question, so
    that a question several comparisons share is asked once. `closed` says what its service refused for good.
    """

    name: str
    model: str
    source: Client | Questionnaire
    limiter: anyio.CapacityLimiter
    closed: list[Faults]
    turns: dict[str, anyio.Lock] = field(default_factory=dict)

    @classmethod
    def of(cls, text: str, study: Path, /) -> Outcome[Self]:
        """Reads `NAME` or `NAME:MODEL`, refusing a name no folder of a study can carry.

        Returns:
            The judge. Whoever answers in a folder and names no model is a person, whose own name stands for one. A service without credentials is asked nothing, and what it answered before still holds.
        """
        name, _, model = (part.strip() for part in text.partition(":"))
        client = next((client for client in Client if client == name), None)
        asked = model or (name if client is None else client.model)
        called = name if client is None else asked
        closed = [Fault.of(Reason.ABSENT, "environment", member=f"{' or '.join(client.credentials)} for {name}")] if client is not None and not client.key else []
        judge = cls(called, asked, client or Questionnaire(study / "judges" / called), anyio.CapacityLimiter(1 if client is None else 4), closed)
        return Error(Fault.of(Reason.INVALID, text, "a judge's name also names its folder")) if re.fullmatch(r"\w[\w.:+@ -]*", called) is None else Ok(judge)

    def identity[T: Response](self, session: Session[T], /) -> str:
        """Names a question together with who is asked, by which its answer is found again."""
        return session.identity(self.name, self.model, _EFFORT)

    async def replied[T: Response](self, session: Session[T], pictures: Path, /) -> Outcome[Option[tuple[object, Reply]]]:
        """Asks the service of the judge, and no more once it refused what no wait can mend, or looks into the folder of one who answers by hand.

        Returns:
            The reply with what holds it, or nothing where a question still waits in its folder.
        """
        match self.source:
            case Questionnaire() as hand:
                given = await to_thread.run_sync(hand.given, session.room(self.identity(session)))
                return given.map(lambda held: held.map(lambda row: (row[0], Reply(self.model, row[1], Usage(questions=1, pictures=len(session.pictures))))))
            case client:
                pass
        async with self.limiter:
            if self.closed:
                return Error(self.closed[0])
            shown = {name: await anyio.Path(path).read_bytes() for name, path in session.files(pictures).items()}
            try:
                raw = await client.posted(msgspec.json.encode(client.request(self.model, session.question, shown, session.schema)))
            except httpx2.HTTPError as error:
                status, said = (error.response.status_code, error.response.text[-600:]) if isinstance(error, httpx2.HTTPStatusError) else (0, repr(error))
                refused = Fault.of(Reason.FAILED, client, f"{status} {said}" if status else said)
                self.closed.extend((refused,) if status in {401, 402, 403, 404} or _busy(error) else ())
                return Error(refused)
        body = catch(msgspec.json.Decoder(_Body).decode, exception=msgspec.DecodeError)(raw).map_error(partial(Fault.of, Reason.INVALID, client))
        return body.bind(lambda held: held.reply(client, len(shown))).map(lambda reply: option.of_optional((self.name, reply)))


# --- [OPERATIONS] -----------------------------------------------------------------------


def panel(names: Iterable[str], study: Path, /) -> Outcome[tuple[Judge, ...]]:
    """Gathers the judges named for a study, and nobody where none is. Two models under one name are refused, as they would share a folder."""

    def distinct(judges: tuple[Judge, ...], /) -> Outcome[tuple[Judge, ...]]:
        held = {(judge.name, judge.model): judge for judge in judges}
        twice = next((name for name, models in grouped(held).items() if len(models) > 1), None)
        return Ok(tuple(held.values())) if twice is None else Error(Fault.of(Reason.INVALID, twice, "Two judges go by this name, so give one of them another"))

    return accumulated(Judge.of(name, study) for name in names).bind(distinct)


def _busy(error: BaseException, /) -> bool:
    """Whether the service or the way to it may answer the same question later."""
    match error:
        case httpx2.HTTPStatusError(response=response):
            return response.status_code in {408, 409, 429} or response.status_code >= 500
        case _:
            return isinstance(error, httpx2.TransportError) and not isinstance(error, httpx2.ReadTimeout)
