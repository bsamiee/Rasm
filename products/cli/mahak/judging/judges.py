"""Who judges: models asked over their own services, which get the exact pictures and nothing about their maker, and people or agents who answer in a folder."""

from base64 import b64encode
from collections.abc import Iterator, Mapping
from enum import StrEnum
from functools import partial
import os
from pathlib import Path
from typing import Final, Self

from expression import Error, Ok
from expression.extra.result import catch
import httpx2
import msgspec
from tenacity import AsyncRetrying, retry_if_exception, stop_after_attempt, wait_exponential_jitter

from rasm.mahak.judging.responses import Usage
from rasm.records.faults import Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

PATIENCE: Final = 900.0
EFFORT: Final = "medium"

# --- [TYPES] ----------------------------------------------------------------------------


class Reply(msgspec.Struct, frozen=True):
    """An answer as it came, with the model that says it gave it and what it cost."""

    model: str
    answer: msgspec.Raw
    usage: Usage = Usage()


class _Part(msgspec.Struct, frozen=True):
    type: str
    text: str = ""
    content: tuple["_Part", ...] = ()


class _Counts(msgspec.Struct, frozen=True):
    input_tokens: int | None = None
    cache_creation_input_tokens: int | None = None
    cache_read_input_tokens: int | None = None
    output_tokens: int | None = None
    total_input_tokens: int | None = None
    total_output_tokens: int | None = None
    total_thought_tokens: int | None = None


class _Body(msgspec.Struct, frozen=True):
    model: str
    usage: _Counts
    status: str | None = None
    stop_reason: str | None = None
    content: tuple[_Part, ...] = ()
    output: tuple[_Part, ...] = ()
    steps: tuple[_Part, ...] = ()

    def reply(self, judge: str, pictures: int, /) -> Outcome[Reply]:
        """Joins the text of the message, leaving out what a model thought on its way, and refuses one the service cut short."""
        ended = self.stop_reason or self.status or ""
        if ended not in {"end_turn", "completed"}:
            return Error(Fault.of(Reason.FAILED, judge, f"its answer ended with {ended or 'no reason'}"))
        spoken = (*self.content, *(part for item in (*self.output, *self.steps) if item.type in {"message", "model_output"} for part in item.content))
        counts = self.usage
        return Ok(
            Reply(
                model=self.model,
                answer=msgspec.Raw("".join(part.text for part in spoken).encode()),
                usage=Usage(
                    questions=1,
                    pictures=pictures,
                    read=sum(filter(None, (counts.input_tokens, counts.cache_creation_input_tokens, counts.cache_read_input_tokens, counts.total_input_tokens))),
                    written=sum(filter(None, (counts.output_tokens, counts.total_output_tokens, counts.total_thought_tokens))),
                ),
            )
        )


class Client(StrEnum):
    """A service whose model judges, with the model asked unless one is named, the variables holding its credentials and where it answers."""

    CLAUDE = "claude", "claude-opus-5-6", ("ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN"), "ANTHROPIC_BASE_URL", "https://api.anthropic.com", "/v1/messages"
    GPT = "gpt", "gpt-6.3-astra", ("OPENAI_API_KEY",), "OPENAI_BASE_URL", "https://api.openai.com/v1", "/responses"
    GEMINI = "gemini", "gemini-4-carbon", ("GEMINI_API_KEY", "GOOGLE_API_KEY"), "GOOGLE_GEMINI_BASE_URL", "https://generativelanguage.googleapis.com", "/v1beta/interactions"

    model: str
    credentials: tuple[str, ...]
    address: tuple[str, str, str]

    def __new__(cls, name: str, model: str, credentials: tuple[str, ...], variable: str, base: str, path: str) -> Self:
        """Builds a service that holds its default model, its credentials and its address."""
        member = str.__new__(cls, name)
        member._value_, member.model, member.credentials, member.address = name, model, credentials, (variable, base, path)
        return member

    @property
    def key(self) -> tuple[str, str] | None:
        """The first variable that holds a credential, with its value."""
        return next(((name, value) for name in self.credentials if (value := os.environ.get(name, ""))), None)

    @property
    def url(self) -> str:
        """Where the service answers, at the base the environment names or its own."""
        variable, base, path = self.address
        return f"{(os.environ.get(variable) or base).rstrip('/')}{path}"

    def headers(self, variable: str, credential: str, /) -> Mapping[str, str]:
        """How the service takes a credential."""
        match self, variable:
            case Client.CLAUDE, "ANTHROPIC_API_KEY":
                return {"anthropic-version": "2023-06-01", "x-api-key": credential}
            case Client.CLAUDE, _:
                return {"anthropic-version": "2023-06-01", "authorization": f"Bearer {credential}"}
            case Client.GPT, _:
                return {"authorization": f"Bearer {credential}"}
            case Client.GEMINI, _:
                return {"x-goog-api-key": credential}

    def request(self, model: str, question: str, pictures: Mapping[str, bytes], schema: Mapping[str, object], /) -> Mapping[str, object]:
        """Writes one question with its pictures ahead of it, each under its name and at its own size.

        Returns:
            The body of the request. Claude refuses a picture above its limits in place of reducing it, GPT keeps the original size, and Gemini spends the most detail it has on each picture.
        """
        match self:
            case Client.CLAUDE:
                shown: Iterator[Mapping[str, object]] = (
                    part
                    for name, picture in pictures.items()
                    for part in (
                        {"type": "text", "text": name},
                        {"type": "image", "source": {"type": "base64", "media_type": "image/webp", "data": picture}, "transformations": {"oversized_image": "error"}},
                    )
                )
                return {
                    "model": model,
                    "max_tokens": 32_000,
                    "thinking": {"type": "adaptive"},
                    "output_config": {"effort": EFFORT, "format": {"type": "json_schema", "schema": schema}},
                    "messages": [{"role": "user", "content": [*shown, {"type": "text", "text": question}]}],
                }
            case Client.GPT:
                shown: Iterator[Mapping[str, object]] = (
                    part
                    for name, picture in pictures.items()
                    for part in ({"type": "input_text", "text": name}, {"type": "input_image", "image_url": f"data:image/webp;base64,{b64encode(picture).decode()}", "detail": "original"})
                )
                return {
                    "model": model,
                    "store": False,
                    "reasoning": {"effort": EFFORT},
                    "text": {"format": {"type": "json_schema", "name": "answer", "strict": True, "schema": schema}},
                    "input": [{"role": "user", "content": [*shown, {"type": "input_text", "text": question}]}],
                }
            case Client.GEMINI:
                shown: Iterator[Mapping[str, object]] = (
                    part for name, picture in pictures.items() for part in ({"type": "text", "text": name}, {"type": "image", "mime_type": "image/webp", "data": picture, "resolution": "ultra_high"})
                )
                return {
                    "model": model,
                    "store": False,
                    "generation_config": {"thinking_level": EFFORT},
                    "response_format": {"type": "text", "mime_type": "application/json", "schema": schema},
                    "input": [*shown, {"type": "text", "text": question}],
                }

    async def answered(self, model: str, question: str, pictures: Mapping[str, bytes], schema: Mapping[str, object], /) -> Outcome[Reply]:
        """Puts one question to a model in a request of its own, so it carries nothing over from another."""
        headers = {"content-type": "application/json", **self.headers(*(self.key or (self.credentials[0], "")))}
        body = msgspec.json.encode(self.request(model, question, pictures, schema))
        tries = AsyncRetrying(stop=stop_after_attempt(5), wait=wait_exponential_jitter(initial=4.0, max=90.0), retry=retry_if_exception(_busy), reraise=True)

        async def sent() -> bytes:
            async with httpx2.AsyncClient(timeout=httpx2.Timeout(PATIENCE, connect=30.0)) as service:
                answer = await service.post(self.url, content=body, headers=headers)
                return answer.raise_for_status().content

        try:
            raw = await tries(sent)
        except httpx2.HTTPStatusError as error:
            return Error(Fault.of(Reason.FAILED, self, f"{error.response.status_code} {error.response.text[-600:]}"))
        except httpx2.RequestError as error:
            return Error(Fault.of(Reason.FAILED, self, repr(error)))
        held = catch(msgspec.json.Decoder(_Body).decode, exception=msgspec.DecodeError)(raw).map_error(partial(Fault.of, Reason.INVALID, self))
        return held.bind(lambda reply: reply.reply(self, len(pictures)))


class Judge(msgspec.Struct, frozen=True):
    """One voice of a panel: a model this product asks itself, or any other name, which gets its questions in a folder."""

    name: str
    model: str
    client: Client | None = None

    @classmethod
    def of(cls, text: str, /) -> Outcome[Self]:
        """Reads `NAME` or `NAME:MODEL`, refusing a service without its credentials and a name no folder can carry.

        Returns:
            The judge, a service asked for a model of the caller's choice under the name of that model, so two models of one service can sit side by side.
        """
        name, _, model = text.strip().partition(":")
        match next((client for client in Client if client == name), None):
            case None if name and Path(name).name == name:
                return Ok(cls(name, model or name))
            case None:
                return Error(Fault.of(Reason.INVALID, text, "a judge's name also names its folder"))
            case client if client.key is None:
                return Error(Fault.of(Reason.ABSENT, "environment", member=f"{' or '.join(client.credentials)} for {name}"))
            case client:
                return Ok(cls(model or name, model or client.model, client))


# --- [OPERATIONS] -----------------------------------------------------------------------


def _busy(error: BaseException, /) -> bool:
    """Whether the service or the way to it may answer the same question later."""
    match error:
        case httpx2.HTTPStatusError(response=response):
            return response.status_code in {408, 409, 429} or response.status_code >= 500
        case _:
            return isinstance(error, httpx2.TransportError) and not isinstance(error, httpx2.ReadTimeout)
