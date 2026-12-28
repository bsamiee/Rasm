"""Judge panels: remote model APIs, browser/folder judges, response caching, and judgment aggregation."""

from abc import ABC, abstractmethod
from base64 import b64encode
from collections import Counter, defaultdict
from collections.abc import Callable, Iterable, Mapping
from contextlib import AsyncExitStack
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

from rasm.cli.tasks import gathered
from rasm.mahak.comparisons import Comparison, Role
from rasm.mahak.judging.questions import (
    active_messages,
    Answer,
    answer_schema,
    Assessment,
    closeup_sessions,
    Diagnosis,
    diagnosis_sessions,
    Difference,
    Preference,
    questions,
    Recognition,
    Session,
    write_session_images,
)
from rasm.mahak.rubric.attributes import Attribute, Discrimination, GRADE_STEPS, SCALE, Severity
from rasm.mahak.views.frames import Side
from rasm.mahak.views.matching import CLIP_RUN
from rasm.records.faults import accumulated, completed, Fault, Faults, Outcome, Reason
from rasm.records.files import atomic_write, read_bytes, RecordFile, remove_folder
from rasm.records.hashes import content_hash
from rasm.records.iterables import grouped
from rasm.records.structs import FieldEnum

# --- [VALUES] ---------------------------------------------------------------------------

_REASONING_EFFORT: Final = "medium"

# --- [TYPES] ----------------------------------------------------------------------------


class Usage(msgspec.Struct, frozen=True, omit_defaults=True):
    """Question, picture, and input/output token counts."""

    questions: int = 0
    pictures: int = 0
    read: int = 0
    written: int = 0

    @classmethod
    def from_sessions(cls, sessions: Iterable[Session], /) -> Self:
        """Counts unique sessions and their total pictures across shared comparisons."""
        asked = {session.identity(): len(session.pictures) for session in sessions}
        return cls(len(asked), sum(asked.values()))

    @override
    def __str__(self) -> str:
        return f"{self.questions} questions with {self.pictures} pictures" if self.questions else "nothing left to ask"


class _Reply(msgspec.Struct, frozen=True, kw_only=True):
    source: str
    model: str
    answer: msgspec.Raw
    usage: Usage
    question: str = ""
    pictures: Mapping[str, tuple[str, tuple[float, float, float, float]]] = {}


@dataclass(frozen=True, eq=False, kw_only=True)
class Judge(ABC):
    """Configured judge in one study run with per-question locks, terminal faults, and optional hand-answer folder."""

    name: str
    model: str
    study: Path
    folder: str = ""
    limiter: anyio.CapacityLimiter = field(default_factory=partial(anyio.CapacityLimiter, 1))
    closed: list[Faults] = field(default_factory=list)
    turns: defaultdict[str, anyio.Lock] = field(default_factory=partial(defaultdict, anyio.Lock))

    def record(self, session: Session, /) -> RecordFile[_Reply]:
        """Answer cache file for `session` keyed by judge name, model, and reasoning effort."""
        return RecordFile(path=self.study / "answers" / self.name / f"{session.identity(self.name, self.model, _REASONING_EFFORT)}.json", decoder=msgspec.json.Decoder(_Reply))

    def unanswered(self, sessions: Iterable[Session], /) -> tuple[Session, ...]:
        """Subset of `sessions` with no stored answer record yet."""
        return tuple(session for session in sessions if not self.record(session).path.is_file())

    @abstractmethod
    async def fetch_reply(self, session: Session, /) -> Outcome[Option[_Reply]]:
        """Fetches or reads a reply to `session`, returning `Nothing` while pending external input."""

    def write_pending(self, _waiting: Iterable[tuple[Session, str]], /) -> Outcome[object]:
        """Publishes pending questions and prior refusal messages for judges answering asynchronously."""
        return Ok(self.folder)

    def prune_pending(self) -> Outcome[object]:
        """Removes stale unanswered question folders once all comparisons have published current prompts."""
        return Ok(self.folder)


# --- [PROVIDERS]


class _ResponsePart(msgspec.Struct, frozen=True):
    type: str
    text: str = ""
    content: tuple["_ResponsePart", ...] = ()


class _ResponseBody(msgspec.Struct, frozen=True):
    model: str
    usage: Mapping[str, object]
    status: str | None = None
    stop_reason: str | None = None
    content: tuple[_ResponsePart, ...] = ()
    output: tuple[_ResponsePart, ...] = ()
    steps: tuple[_ResponsePart, ...] = ()


class Provider(FieldEnum):
    """Supported remote model APIs with default model, credential env vars, base URL, and API headers."""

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
    def auth_header(self) -> Mapping[str, str]:
        """HTTP authentication header from the first populated environment credential, or empty."""
        return next(({header: f"{scheme}{value}"} for name, (header, scheme) in self.credentials.items() if (value := os.environ.get(name, ""))), {})

    def request(self, model: str, question: str, pictures: Mapping[str, bytes], schema: Mapping[str, object], /) -> Mapping[str, object]:
        """Builds a provider-specific structured-output request carrying full-resolution WebP pictures."""

        def content(kind: str, image: Callable[[bytes], Mapping[str, object]], /) -> tuple[Mapping[str, object], ...]:
            return *(part for name, picture in pictures.items() for part in ({"type": kind, "text": name}, image(picture))), {"type": kind, "text": question}

        match self:
            case Provider.CLAUDE:
                shown = content("text", lambda picture: {"type": "image", "source": {"type": "base64", "media_type": "image/webp", "data": picture}, "transformations": {"oversized_image": "error"}})
                output = {"effort": _REASONING_EFFORT, "format": {"type": "json_schema", "schema": schema}}
                return {"model": model, "max_tokens": 32_000, "thinking": {"type": "adaptive"}, "output_config": output, "messages": [{"role": "user", "content": shown}]}
            case Provider.GPT:
                shown = content("input_text", lambda picture: {"type": "input_image", "image_url": f"data:image/webp;base64,{b64encode(picture).decode()}", "detail": "original"})
                output = {"format": {"type": "json_schema", "name": "answer", "strict": True, "schema": schema}}
                return {"model": model, "store": False, "reasoning": {"effort": _REASONING_EFFORT}, "text": output, "input": [{"role": "user", "content": shown}]}
            case Provider.GEMINI:
                shown = content("text", lambda picture: {"type": "image", "mime_type": "image/webp", "data": picture, "resolution": "ultra_high"})
                output = {"type": "text", "mime_type": "application/json", "schema": schema}
                return {"model": model, "store": False, "generation_config": {"thinking_level": _REASONING_EFFORT}, "response_format": output, "input": shown}


@dataclass(frozen=True, eq=False, kw_only=True)
class _ApiJudge(Judge):
    provider: Provider
    scope: AsyncExitStack
    limiter: anyio.CapacityLimiter = field(default_factory=partial(anyio.CapacityLimiter, 4))

    @cached_property
    def client(self) -> httpx2.AsyncClient:
        client = httpx2.AsyncClient(timeout=httpx2.Timeout(900.0, connect=30.0))
        self.scope.push_async_callback(client.aclose)
        return client

    @override
    async def fetch_reply(self, session: Session, /) -> Outcome[Option[_Reply]]:
        (variable, base, path), transient = self.provider.address, frozenset((408, 409, 429))
        headers = {"content-type": "application/json", **self.provider.version, **self.provider.auth_header}

        def retryable(statuses: frozenset[int], error: BaseException, /) -> bool:
            match error:
                case httpx2.HTTPStatusError(response=response):
                    return response.status_code in statuses or response.is_server_error
                case _:
                    return isinstance(error, httpx2.TransportError) and not isinstance(error, httpx2.ReadTimeout)

        async def post(body: bytes, /) -> bytes:
            answer = await self.client.post(f"{(os.environ.get(variable) or base).rstrip('/')}{path}", content=body, headers=headers)
            return answer.raise_for_status().content

        async with self.limiter:
            if self.closed:
                return Error(self.closed[0])
            shown = {name: await anyio.Path(file).read_bytes() for name, file in session.files(self.study).items()}
            retries = AsyncRetrying(stop=stop_after_attempt(5), wait=wait_exponential_jitter(multiplier=4.0, max=90.0), retry=retry_if_exception(partial(retryable, transient)), reraise=True)
            try:
                raw = await retries(post, msgspec.json.encode(self.provider.request(self.model, session.question, shown, answer_schema(session.form))))
            except httpx2.HTTPError as error:
                detail = f"{error.response.status_code} {error.response.text[-600:]}" if isinstance(error, httpx2.HTTPStatusError) else repr(error)
                refused = Fault.of(Reason.FAILED, self.provider, detail)
                if retryable(transient | {401, 402, 403, 404}, error):
                    self.closed.append(refused)
                return Error(refused)

        def parse_body(body: _ResponseBody, /) -> Outcome[Option[_Reply]]:
            stopped, spoken = body.stop_reason or body.status or "no reason", (item for item in (*body.content, *body.output, *body.steps) if item.type in {"text", "message", "model_output"})
            text = "".join(part.text for item in spoken for part in (item, *item.content))
            asked, written = (
                sum(count for name in names if isinstance(count := body.usage.get(name), int))
                for names in (("input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens", "total_input_tokens"), ("output_tokens", "total_output_tokens", "total_thought_tokens"))
            )
            reply = _Reply(source=self.provider, model=body.model, answer=msgspec.Raw(text.encode()), usage=Usage(1, len(shown), asked, written))
            return Ok(Some(reply)) if stopped in {"end_turn", "completed"} else Error(Fault.of(Reason.FAILED, self.provider, f"its answer ended with {stopped}"))

        return catch(msgspec.json.Decoder(_ResponseBody).decode, exception=msgspec.DecodeError)(raw).map_error(partial(Fault.of, Reason.INVALID, self.provider)).bind(parse_body)


# --- [FOLDERS]


@dataclass(frozen=True, eq=False, kw_only=True)
class _FolderJudge(Judge):
    waiting: dict[str, tuple[Session, str]] = field(default_factory=dict)

    def room(self, session: Session, /) -> str:
        return f"{get_args(Answer.__value__).index(session.form) + 1}-{self.record(session).path.stem[:12]}"

    @cached_property
    def _saved_answers(self) -> Outcome[Mapping[str, tuple[Path, msgspec.Raw]]]:
        form = msgspec.json.Decoder(tuple[Annotated[datetime, msgspec.Meta(tz=True)], dict[str, msgspec.Raw], msgspec.Raw])
        pages = completed(RecordFile(path=path, decoder=form).read().map(lambda page, path=path: (page[0], path, page[1])) for path in Path(self.folder).glob("answers*.json"))
        return pages.map(lambda held: {room: (path.with_name(f"{path.name}#{room}"), answer) for _, path, answers in sorted(held, key=lambda page: page[:2]) for room, answer in answers.items()})

    @property
    def _visible_sessions(self) -> Mapping[str, Session]:
        asked = {room: session for room, (session, _) in sorted(self.waiting.items())}
        return {room: session for room, session in asked.items() if session.form is not Diagnosis} or asked

    @override
    async def fetch_reply(self, session: Session, /) -> Outcome[Option[_Reply]]:
        room = self.room(session)
        beside = RecordFile(path=Path(self.folder, room, "answer.json"), decoder=msgspec.json.Decoder(msgspec.Raw))

        def read_answer() -> Outcome[Option[tuple[Path, msgspec.Raw]]]:
            own = beside.found().map(lambda held: held.map(lambda answer: (beside.path, answer)))
            return own.bind(lambda held: Ok(held) if held.is_some() else self._saved_answers.map(lambda answers: option.of_optional(answers.get(room))))

        given = await to_thread.run_sync(read_answer)
        return given.map(lambda held: held.map(lambda row: _Reply(source=str(row[0]), model=self.model, answer=row[1], usage=Usage(1, len(session.pictures)))))

    @override
    def write_pending(self, waiting: Iterable[tuple[Session, str]], /) -> Outcome[object]:
        folder, page = Path(self.folder), Path(__file__).with_name("questions.html")
        ready = ((session, refused) for session, refused in waiting if all(path.is_file() for path in session.files(self.study).values()))
        self.waiting.update({self.room(session): (session, refused.partition(f"{folder}/")[2]) for session, refused in ready})
        lead = (
            "Look at the pictures of this folder, then write your answer to answer.json beside them in the form schema.json gives. "
            "Answer from these pictures alone, and open nothing outside this folder."
        )

        def write_room(session: Session, room: Path, /) -> Outcome[object]:
            texts = {"question.txt": f"{lead}\n\n{session.question}\n".encode(), "schema.json": msgspec.json.format(msgspec.json.encode(answer_schema(session.form)))}
            files = (*((name, read_bytes(path)) for name, path in session.files(self.study).items()), *((name, Ok(text)) for name, text in texts.items()))
            return completed(held.bind(partial(atomic_write, room / name)) for name, held in files)

        visible = self._visible_sessions
        data = msgspec.json.encode({
            "study": content_hash(Judge, self.study.name, self.name).hex()[:12],
            "questions": {
                room: {
                    "text": session.question,
                    "pictures": {name: frame.size for name, frame in session.pictures.items()},
                    "captions": session.captions,
                    "asked": session.asked,
                    "marks": session.marks,
                    "refused": self.waiting[room][1],
                }
                for room, session in visible.items()
            },
            "attributes": {attribute.value: (attribute.label, attribute.question) for attribute in Attribute},
            "severities": {severity.value: severity.found for severity in Severity},
            "grades": tuple((step, SCALE.get(step, "")) for step in reversed(GRADE_STEPS)),
        }).replace(b"<", b"\\u003c")
        rooms = completed(atomic_write(folder / room, partial(write_room, session)) for room, session in visible.items() if not (folder / room).is_dir())
        return rooms.bind(lambda _: read_bytes(page)).bind(lambda html: atomic_write(folder / page.name, html.replace(b"{{study}}", data)))

    @override
    def prune_pending(self) -> Outcome[object]:
        visible = self._visible_sessions
        return completed(remove_folder(room) for room in Path(self.folder).glob("[0-9]-*") if room.name not in visible and not (room / "answer.json").exists())


# --- [JUDGMENTS]


class _QuestionOutcome(msgspec.Struct, frozen=True, kw_only=True):
    session: Session
    answer: Answer | None = None
    model: str = ""
    usage: Usage = Usage()
    refused: str = ""


class Judgment(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """Aggregated ratings, pair choices, control checks, defects, and token usage from one judge."""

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
    def from_outcomes(cls, comparison: Comparison, judge: Judge, outcomes: tuple[_QuestionOutcome, ...], /) -> Self:
        """Summarizes all collected session `outcomes` for `judge` on `comparison`."""
        given, said = tuple((held.session, held.answer) for held in outcomes), tuple(dict.fromkeys(held.model for held in outcomes if held.model))
        choices = {session.about: (session.sides.get(held.wanted), session.sides.get(held.real), held.told) for session, held in given if isinstance(held, Preference)}
        trials = grouped((pair.role, (pair, *choices[pair.file])) for pair in comparison.pairs if pair.file in choices)
        turned = tuple((choices[pair.twin], choices[pair.file]) for pair, *_ in trials.get(Role.SWAPPED, ()) if pair.twin in choices)

        rated = tuple((session, session.sides[rating.position], rating) for session, held in given if isinstance(held, Assessment) for rating in held.ratings)
        first, second = (
            {(session.about, side, rating.attribute): score for session, side, rating in rated if session.again is again and (score := rating.score) is not None} for again in (False, True)
        )
        lowest = {side: {item: min(held) for item, held in grouped((item, score) for (_, own, item), score in first.items() if own is side).items()} for side in Side}
        originals = tuple(score for (_, side, _), score in first.items() if side is Side.REFERENCE and (comparison.anchor is not None or comparison.reference_provenance.route.recorded))
        blind = ((rating, session.map_defect(defect, comparison)) for session, side, rating in rated if side is Side.CANDIDATE and not session.again for defect in rating.defects)
        ranked = sorted(blind, key=lambda row: (row[1].severity.leaves, row[0].score or 0.0))
        marks = tuple(Difference(rating.attribute, defect, defect.loss, "", "", "", "") for rating, defect in ranked)
        apart = tuple(held[0] for held in grouped(((mark.defect.picture, mark.defect.x, mark.defect.y), mark) for mark in marks).values())
        looked = tuple((session, held) for session, held in given if isinstance(held, Diagnosis))
        borne = tuple(copy.replace(own, defect=session.map_defect(own.defect, comparison)) for session, held in looked for own in held.differences) if looked else apart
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
                for mark in apart[:CLIP_RUN]
                if not any(mark.defect.overlaps(held.defect, comparison.pictures) for held in borne)
            ),
            usage=Usage(*map(sum, zip(*(msgspec.structs.astuple(held.usage) for held in outcomes), strict=True))),
            lacking=sum(held.answer is None for held in outcomes if held.session.form is not Diagnosis),
            refusals=tuple(dict.fromkeys(held.refused for held in outcomes if held.refused)),
            folder=judge.folder,
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def panel(names: Iterable[str], study: Path, scope: AsyncExitStack, /) -> Outcome[tuple[Judge, ...]]:
    """Resolves `NAME` or `NAME:MODEL` judge specifications, rejecting invalid folder names and model collisions."""

    def judge_for(text: str, /) -> Judge:
        name, _, model = (part.strip() for part in text.partition(":"))
        if name not in Provider:
            return _FolderJudge(name=name, model=model or name, study=study, folder=str(study / "judges" / name))
        provider = Provider(name)
        closed = () if provider.auth_header else (Fault.of(Reason.ABSENT, "environment", member=f"{' or '.join(provider.credentials)} for {provider}"),)
        selected = model or provider.model
        return _ApiJudge(name=selected, model=selected, study=study, provider=provider, closed=[*closed], scope=scope)

    typed = {text: judge_for(text) for text in names}
    held = {judge.name: judge for judge in typed.values()}
    shared = dict.fromkeys(judge.name for judge in typed.values() if judge.model != held[judge.name].model)
    return accumulated((
        *map(Ok, held.values()),
        *(Error(Fault.of(Reason.INVALID, text, "a judge's name also names its folder")) for text, judge in typed.items() if re.fullmatch(r"\w[\w.:+@ -]*", judge.name) is None),
        *(Error(Fault.of(Reason.INVALID, name, "Two judges go by this name, so give one of them another")) for name in shared),
    ))


async def consult_judges(comparison: Comparison, judges: tuple[Judge, ...], /) -> Mapping[str, Judgment]:
    """Runs blind, closeup, and post-reveal sessions across `judges` independently, caching pictures and answers."""
    if comparison.faults or not judges or not (asked := questions(comparison)):
        return {}

    async def judge_one(judge: Judge, /) -> Judgment:
        async def ask_all(sessions: Iterable[Session], /) -> tuple[_QuestionOutcome, ...]:
            return await gathered(*(_ask_question(comparison, judge, session) for session in sessions))

        whole = await ask_all(asked)
        seen = ((held.session, held.answer) for held in whole if isinstance(held.answer, Recognition))
        blind = (*whole, *await ask_all(() if judge.folder or any(held.answer is None for held in whole) else closeup_sessions(comparison, seen)))
        judgment = Judgment.from_outcomes(comparison, judge, blind)
        diagnoses = () if judgment.lacking or comparison.anchor else await ask_all(diagnosis_sessions(comparison, judgment.differences))
        every = (*blind, *diagnoses)
        pending = await to_thread.run_sync(judge.write_pending, tuple((held.session, held.refused) for held in every if held.answer is None), limiter=judge.limiter)
        if diagnoses:
            judgment = Judgment.from_outcomes(comparison, judge, every)
        return copy.replace(judgment, refusals=(*judgment.refusals, *(fault.message for fault in pending.swap().default_value(()))))

    await to_thread.run_sync(write_session_images, comparison, tuple(chain.from_iterable(judge.unanswered(asked) for judge in judges)))
    return dict(zip((judge.name for judge in judges), await gathered(*(judge_one(judge) for judge in judges)), strict=True))


async def _ask_question(comparison: Comparison, judge: Judge, session: Session, /) -> _QuestionOutcome:
    record = judge.record(session)

    def decode_reply(reply: _Reply, /) -> Outcome[_QuestionOutcome]:
        decoded = catch(msgspec.json.Decoder(session.form).decode, exception=msgspec.DecodeError)(reply.answer)

        def accept(answer: Answer, /) -> Outcome[_QuestionOutcome]:
            errors = active_messages(session.contradictions(answer))
            if errors:
                return Error(Fault.of(Reason.INVALID, reply.source, "; ".join(errors)))
            return Ok(_QuestionOutcome(session=session, answer=answer, model=reply.model, usage=reply.usage))

        return decoded.map_error(partial(Fault.of, Reason.INVALID, reply.source)).bind(accept)

    def persist_reply(reply: _Reply, /) -> Outcome[_QuestionOutcome]:
        pictures = {name: (frame.file, frame.source_bounds) for name, frame in session.pictures.items()}
        return decode_reply(reply).bind(lambda held: record.write(copy.replace(reply, question=session.question, pictures=pictures)).map(lambda _: held))

    async with judge.turns[record.path.name]:
        match await to_thread.run_sync(record.found):
            case Ok(Some(reply)):
                outcome = decode_reply(copy.replace(reply, source=str(record.path)))
            case Ok(_):
                ready = await to_thread.run_sync(write_session_images, comparison, (session,))
                outcome = (await ready.abind(lambda _: judge.fetch_reply(session))).bind(lambda found: found.map(persist_reply).default_value(Ok(_QuestionOutcome(session=session))))
            case Error() as refused:
                outcome = refused
    return outcome.default_with(lambda faults: _QuestionOutcome(session=session, refused="; ".join(fault.message for fault in faults)))
