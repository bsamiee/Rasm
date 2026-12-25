"""Judges: fresh processes of three model families that answer the blind pairs of a kit, then search every picture of it for places and grade the ten values."""

from collections.abc import Iterator, Mapping
from enum import StrEnum
from functools import partial
from itertools import chain
from pathlib import Path
import subprocess
from typing import Final, Self

import anyio
from expression import Error, Ok
from expression.extra.result import catch
import msgspec

from rasm.mahak.grading import DOCUMENT, scaled, Size, tables, Value
from rasm.mahak.kits import CACHE, digest, Frame, Half, Kit, Pair, Role, Side
from rasm.mahak.tasks import amap
from rasm.records.faults import Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

PATIENCE: Final = 2400.0
# --- [TYPES] ----------------------------------------------------------------------------


class Judge(StrEnum):
    """One model family behind its command-line program, with the model that judges."""

    CLAUDE = "claude", "claude-opus-5-6"
    CODEX = "codex", "gpt-6.1-sol"
    AGY = "agy", "gemini-4-neon"

    model: str

    def __new__(cls, program: str, model: str) -> Self:
        """Builds a judge named by its program that holds its model."""
        member = str.__new__(cls, program)
        member._value_, member.model = program, model
        return member


class Seen(StrEnum):
    """When a judge saw which half of a pair is real."""

    AT_ONCE = "at once"
    AFTER_A_LOOK = "after a look"
    NOT_AT_ALL = "not at all"


class Answer(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """Answer to one pair: its file, the half that is real, the half that is wanted, when it was seen and what gave it away."""

    pair: str
    real: Half
    wanted: Half
    seen: Seen
    tell: str


class Answers(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """Answers to every pair, in the order of their files."""

    pairs: tuple[Answer, ...]


class Place(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """A spot that tells the made thing from the real one.

    `picture` is its file, `x` and `y` its middle in pixels from the top left of that file and
    `across` the pixels it spans. `ours` says what is seen there, `real` what the real thing does
    there with a size, share or angle a maker can aim for, and `cause` why they differ.
    """

    picture: str
    x: int
    y: int
    across: int
    size: Size
    ours: str
    real: str
    cause: str


class Row(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """Grade of one value with the places it rests on, the worst first."""

    value: Value
    grade: float
    places: tuple[Place, ...]


class Verdict(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """One row for each of the ten values, and up to three things that must stay."""

    rows: tuple[Row, ...]
    keep: tuple[str, ...]


class Judged(msgspec.Struct, frozen=True, kw_only=True):
    """Everything one judge returned for a kit, `replaced` the reason its grades do not count."""

    judge: Judge
    model: str
    answers: tuple[Answer, ...] = ()
    rows: tuple[Row, ...] = ()
    keep: tuple[str, ...] = ()
    replaced: str = ""


class _Envelope(msgspec.Struct, frozen=True):
    """What a program wraps a structured answer in."""

    structured_output: msgspec.Raw


_ENVELOPE: Final = msgspec.json.Decoder(_Envelope)


# --- [OPERATIONS] -----------------------------------------------------------------------


def schema(form: type[msgspec.Struct], /) -> bytes:
    """Writes the JSON schema of an answer with an object at its root, every field required and no other allowed."""
    (_,), components = msgspec.json.schema_components((form,), ref_template="#/$defs/{name}")
    return msgspec.json.encode({**components[form.__name__], "$defs": components})


def command(judge: Judge, prompt: str, form: Path, pictures: tuple[Path, ...], answer: Path, /) -> tuple[str, ...]:
    """Returns the command line that asks one judge once, reading alone."""
    match judge:
        case Judge.CLAUDE:
            return (judge, "-p", prompt, "--model", judge.model, "--output-format", "json", "--json-schema", form.read_text(encoding="utf-8"), "--allowedTools", "Read", "--setting-sources", "")
        case Judge.CODEX:
            shown = chain.from_iterable(("-i", str(picture)) for picture in pictures)
            return (judge, "exec", "--skip-git-repo-check", "--ephemeral", "-s", "read-only", "-m", judge.model, *shown, "--output-schema", str(form), "-o", str(answer), prompt)
        case Judge.AGY:
            reading = msgspec.json.encode({"permissions": {"deny": ["write_file(*)", "command(*)"]}}).decode()
            return (
                judge,
                "-p",
                prompt,
                "--disable-slash-commands",
                "--model",
                judge.model,
                "--effort",
                "high",
                "--settings",
                reading,
                "--output-format",
                "json",
                "--json-schema",
                str(form),
                "--print-timeout",
                f"{PATIENCE:.0f}s",
            )


def structured(judge: Judge, printed: bytes, answer: Path, /) -> Outcome[bytes]:
    """Returns the structured answer of a finished run, from the file a judge wrote or from the envelope it printed."""
    match judge:
        case Judge.CODEX:
            return catch(Path.read_bytes, exception=OSError)(answer).map_error(partial(Fault.of, Reason.UNREADABLE, answer))
        case Judge.CLAUDE | Judge.AGY:
            return (
                catch(_ENVELOPE.decode, exception=msgspec.DecodeError)(printed)
                .map(lambda envelope: bytes(envelope.structured_output))
                .map_error(partial(Fault.of, Reason.INVALID, f"answer of {judge}"))
            )


async def asked[T: msgspec.Struct](judge: Judge, kit: Kit, stage: str, prompt: str, form: type[T], files: Mapping[str, Path], limiter: anyio.CapacityLimiter, /) -> Outcome[T]:
    """Asks one judge one question in a fresh process inside a folder holding the pictures and `grading.md` alone, once per kit, question and model."""
    key = digest(judge, judge.model, prompt, schema(form), DOCUMENT.read_bytes())
    stored, room = kit.folder / "answers" / f"{judge}-{stage}-{key}.json", CACHE / "rounds" / f"{kit.digest}-{stage}"
    decode = catch(msgspec.json.Decoder(form).decode, exception=msgspec.DecodeError)

    def kept(answer: T, /) -> T:
        stored.write_bytes(msgspec.json.encode(answer))
        return answer

    async def answered() -> Outcome[T]:
        room.mkdir(parents=True, exist_ok=True)
        stored.parent.mkdir(exist_ok=True)
        for name, source in {**files, DOCUMENT.name: Path(str(DOCUMENT))}.items():
            (room / name).write_bytes(source.read_bytes())
        (room / f"{form.__name__}.json").write_bytes(schema(form))
        written = stored.with_suffix(".out")
        line = command(judge, prompt, room / f"{form.__name__}.json", tuple(room / name for name in files), written)
        async with limiter:
            with anyio.move_on_after(PATIENCE):
                run = await anyio.run_process(line, cwd=room, check=False, stdin=subprocess.DEVNULL, stderr=subprocess.PIPE)
                failed = Error(Fault.of(Reason.FAILED, f"{judge} on {kit.subject}", run.stderr.decode(errors="replace")[-400:]))
                return (
                    failed
                    if run.returncode
                    else structured(judge, run.stdout, written).bind(lambda raw: decode(raw).map_error(partial(Fault.of, Reason.INVALID, f"answer of {judge} on {kit.subject}"))).map(kept)
                )
        return Error(Fault.of(Reason.FAILED, f"{judge} on {kit.subject}", f"no answer in {PATIENCE:.0f} s"))

    match catch(Path.read_bytes, exception=OSError)(stored), files:
        case _, files if not files:
            return Error(Fault.of(Reason.ABSENT, kit.subject, member=f"pictures for the {stage} question"))
        case Ok(answer), _:
            return decode(answer).map_error(partial(Fault.of, Reason.INVALID, stored))
        case _:
            return await answered()


async def judged(judge: Judge, kit: Kit, limiter: anyio.CapacityLimiter, /) -> Judged:
    """Asks one judge both questions of a round side by side: the blind pairs, and the search with the ten rows."""
    brief = (
        f"You judge pictures of {kit.subject}, graded as a {kit.kind}. You made none of them. Read grading.md beside the pictures. Open every image at full size, one at a time. "
        "Your work is to find what is wrong. Open no file outside this folder and ask nobody for earlier grades."
    )
    frames = {frame.file: kit.folder / frame.file for frame in kit.frames}
    pairs = {pair.file: kit.folder / pair.file for pair in kit.pairs}
    blind = (
        f"{brief}\n\nEach of the {len(pairs)} files pair-NN.png holds two pictures side by side, cut where its halves meet. In most pairs one half shows the real thing and one is made. "
        "Two pairs hold two real pictures and one holds a known bad one. For every pair answer which half is real, which half you would want on your own wall, screen or building, "
        "and when you saw which one is real. Answer every pair before you compare any two of them."
    )
    search = (
        f"{brief}\n\n{tables()}\n\n{index(kit.frames)}\n\nFiles named ours-* show the made thing, reference-* the real thing or the strongest set there is, and photograph-* photographs of it. "
        "Search every picture for places and grade the ten values from them by sections 02 and 03 of grading.md, and by section 09 for a thing that is no material. "
        "A place counts only with its file, its position in pixels from the top left of that file and the pixels it spans. "
        "Write one row a value with at most five places, the worst first, and up to three things no judge could fault."
    )
    questions = (partial(asked, judge, kit, "blind", blind, Answers, pairs, limiter), partial(asked, judge, kit, "search", search, Verdict, frames, limiter))
    paired, verdict = await amap(lambda question: question(), questions)
    answers = paired if pairs else Ok(Answers(pairs=()))
    match answers, verdict:
        case Ok(Answers() as held), Ok(Verdict() as found) if {row.value for row in found.rows} == set(Value):
            rows = tuple(msgspec.structs.replace(row, grade=scaled(row.grade)) for row in sorted(found.rows, key=lambda row: tuple(Value).index(row.value)))
            return Judged(judge=judge, model=judge.model, answers=held.pairs, rows=rows, keep=found.keep)
        case Ok(_), Ok(Verdict() as found):
            return Judged(judge=judge, model=judge.model, replaced=f"graded {len(found.rows)} rows, not the ten values")
        case _:
            faults = chain.from_iterable(outcome.error for outcome in (answers, verdict) if isinstance(outcome, Error))
            return Judged(judge=judge, model=judge.model, replaced="; ".join(fault.message for fault in faults))


def index(frames: tuple[Frame, ...], /) -> str:
    """Lists what each picture shows and its scale, for the search."""

    def shown(frame: Frame, /) -> Iterator[str]:
        yield from filter(None, (frame.view, frame.light, frame.channel))
        yield from (f"crop {frame.crop} at full size" for _ in range(frame.crop > 0))
        yield from ("the whole, reduced" for _ in range(frame.reduced))
        yield from (f"{frame.width:g} m across" for _ in range(frame.width is not None))

    return "\n".join(f"- `{frame.file}`: {', '.join(shown(frame))}" for frame in frames)


def certain(pairs: tuple[Pair, ...], answers: tuple[Answer, ...], /) -> frozenset[str]:
    """Names the pairs of two real pictures in which a judge saw a made half."""
    real = {pair.file for pair in pairs if pair.role is Role.PHOTOGRAPHS}
    return frozenset(answer.pair for answer in answers if answer.pair in real and answer.seen is not Seen.NOT_AT_ALL)


def unreliable(pairs: tuple[Pair, ...], answers: tuple[Answer, ...], doubted: frozenset[str], /) -> str:
    """Returns why a judge is replaced: it followed the side through exchanged pairs, saw a made half among two real pictures, or missed the bad one.

    `doubted` names pairs of two real pictures every judge of the round saw a made half in, which speak against the reference and against no judge.
    """
    said = {answer.pair: answer for answer in answers}
    exchanged = [pair for pair in pairs if pair.role is Role.EXCHANGED and {pair.file, pair.twin} <= said.keys()]
    followed = sum(said[pair.file].real is said[pair.twin].real for pair in exchanged)
    missed = [pair.file for pair in pairs if pair.role is Role.BAD and (pair.file not in said or said[pair.file].real is pair.made or said[pair.file].seen is Seen.NOT_AT_ALL)]
    reasons = (
        *(f"followed the side in {followed} of {len(exchanged)} exchanged pairs" for _ in range(bool(exchanged) and 8 * followed >= 3 * len(exchanged))),
        *(f"saw a made half among two real pictures in {name}" for name in sorted(certain(pairs, answers) - doubted)),
        *(f"missed the bad picture in {name}" for name in missed),
        *(f"answered {len(said)} of {len(pairs)} pairs" for _ in range(len(said) < len(pairs))),
    )
    return "; ".join(reasons)


def told(pairs: tuple[Pair, ...], judges: tuple[Judged, ...], /) -> tuple[int, int, int]:
    """Counts over the blind pairs of every counted judge: how often ours was told from the real thing, how often ours was wanted, and the answers."""
    blind = {pair.file: pair for pair in pairs if pair.role is Role.BLIND}
    answers = [(blind[answer.pair], answer) for judge in judges if not judge.replaced for answer in judge.answers if answer.pair in blind]
    return sum(answer.real is not pair.made and answer.seen is not Seen.NOT_AT_ALL for pair, answer in answers), sum(answer.wanted is pair.made for pair, answer in answers), len(answers)


def ours(frames: tuple[Frame, ...], /) -> frozenset[str]:
    """Names the files a place may lie in: the frames that show the made thing."""
    return frozenset(frame.file for frame in frames if frame.side is Side.OURS)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Answer", "Answers", "Judge", "Judged", "Place", "Row", "Seen", "Verdict", "certain", "judged", "ours", "told", "unreliable"]
