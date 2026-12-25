"""Judges: fresh processes of three model families that name and tell apart what they are shown blind, then search one view each for places and grade the values it shows."""

from collections import Counter
from collections.abc import Iterator, Mapping
from enum import StrEnum
from functools import partial
from itertools import chain
from pathlib import Path
import subprocess
import tempfile
from typing import Final, Self

import anyio
from anyio import to_thread
from expression import Error, Ok
from expression.extra.result import catch
import msgspec

from rasm.mahak.grading import DOCUMENT, Kind, scaled, Seen, Size, tables, Value, View
from rasm.mahak.kits import CACHE, digest, Half, Kit, Role
from rasm.mahak.patches import Frame, Side
from rasm.mahak.subjects import Substance
from rasm.mahak.tasks import gathered
from rasm.records.faults import completed, Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

PATIENCE: Final = 1200.0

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

    def command(self, prompt: str, schema: Path, pictures: tuple[Path, ...], answer: Path, /) -> tuple[str, ...]:
        """Returns the command line that asks once, reads alone, takes no setting of its user and keeps no session where the program allows it."""
        match self:
            case Judge.CLAUDE:
                reading = ("--tools", "Read", "--allowedTools", "Read", "--strict-mcp-config", "--no-session-persistence", "--setting-sources", "")
                return (self, "-p", prompt, "--model", self.model, "--effort", "medium", *reading, "--output-format", "json", "--json-schema", schema.read_text(encoding="utf-8"))
            case Judge.CODEX:
                own = ("--skip-git-repo-check", "--ephemeral", "--ignore-user-config", "--ignore-rules", "-s", "read-only")
                shown = chain.from_iterable(("-i", str(picture)) for picture in pictures)
                return (self, "exec", *own, "-m", self.model, "--effort", "medium", *shown, "--output-schema", str(schema), "-o", str(answer), prompt)
            case Judge.AGY:
                reading = msgspec.json.encode({"permissions": {"deny": ["write_file(*)", "command(*)"]}}).decode()
                own = ("--disable-slash-commands", "--no-server", "--settings", reading, "--print-timeout", f"{PATIENCE:.0f}s")
                return (self, "-p", prompt, "--model", self.model, "--effort", "medium", *own, "--output-format", "json", "--json-schema", str(schema))


class Look(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """What one still shows: its file, the substance it is made of, and the middle of the spot to see closer, in pixels from the top left."""

    picture: str
    substance: Substance
    x: int
    y: int


class Answer(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """Answer to one pair: its file, the half that is real, the half that is wanted, when it was seen and what gave it away."""

    pair: str
    real: Half
    wanted: Half
    seen: Seen
    tell: str


class Blind(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """Everything a judge says before it knows what the subject is: a look at every still and an answer to every pair."""

    looks: tuple[Look, ...]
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


class Graded(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """Grade of one value with the places it rests on, the worst first."""

    value: Value
    grade: float
    places: tuple[Place, ...]


class Search(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """One row for each value a view shows, and up to three things that must stay."""

    rows: tuple[Graded, ...]
    keep: tuple[str, ...]


class _Envelope(msgspec.Struct, frozen=True):
    structured_output: msgspec.Raw
    conversation_id: str = ""


class Judged(msgspec.Struct, frozen=True, kw_only=True):
    """Everything one judge returned for a kit, `replaced` the reason its grades do not count."""

    judge: Judge
    blind: Blind = Blind(looks=(), pairs=())
    rows: tuple[Graded, ...] = ()
    keep: tuple[str, ...] = ()
    replaced: str = ""

    @property
    def grades(self) -> Mapping[Value, float]:
        """Grade of each value: the lowest any view gave it, held to what its places in all views leave."""
        found = {value: tuple(row for row in self.rows if row.value is value) for value in Value}
        return {value: scaled(min(row.grade for row in rows), (place.size for row in rows for place in row.places)) for value, rows in found.items() if rows}


# --- [OPERATIONS] -----------------------------------------------------------------------


async def asked[T: msgspec.Struct](judge: Judge, kit: Kit, prompt: str, form: type[T], files: Mapping[str, Path], limiter: anyio.CapacityLimiter, /) -> Outcome[T]:
    """Asks one judge one question in a fresh process, inside a folder that holds its files alone and goes with the answer, once per picture, question and model."""
    (_,), components = msgspec.json.schema_components((form,), ref_template="#/$defs/{name}")
    schema = msgspec.json.encode({**components[form.__name__], "$defs": components})
    pictures = await to_thread.run_sync(lambda: digest(*files, *files.values()))
    stored = kit.folder / "answers" / f"{judge}-{digest(judge.model, prompt, schema, pictures)}.json"
    decode = catch(msgspec.json.Decoder(form).decode, exception=msgspec.DecodeError)
    refused = partial(Fault.of, Reason.INVALID, f"answer of {judge} on {kit.subject}")

    def answered(printed: bytes, answer: Path, /) -> Outcome[tuple[T, str]]:
        envelope = (
            catch(Path.read_bytes, exception=OSError)(answer)
            .map(lambda raw: _Envelope(structured_output=msgspec.Raw(raw)))
            .or_else_with(lambda _: catch(msgspec.json.Decoder(_Envelope).decode, exception=msgspec.DecodeError)(printed))
        )
        return envelope.bind(lambda held: decode(bytes(held.structured_output)).map(lambda found: (found, held.conversation_id))).map_error(refused)

    async def ran(room: Path, /) -> Outcome[T]:
        for name, source in files.items():
            room.joinpath(name).hardlink_to(source)
        room.joinpath("schema.json").write_bytes(schema)
        line = judge.command(prompt, room / "schema.json", tuple(room / name for name in files if name.endswith(".png")), room / "answer.json")
        run = await anyio.run_process(line, cwd=room, check=False, stdin=subprocess.DEVNULL)
        if run.returncode:
            return Error(Fault.of(Reason.FAILED, f"{judge} on {kit.subject}", run.stderr.decode(errors="replace")[-400:]))
        match answered(run.stdout, room / "answer.json"):
            case Ok((found, conversation)):
                stored.parent.mkdir(parents=True, exist_ok=True)
                stored.write_bytes(msgspec.json.encode(found))
                if conversation:
                    await anyio.run_process((judge, "conversations", "clean", "--yes", conversation), check=False)
                return Ok(found)
            case Error() as failed:
                return failed

    match catch(Path.read_bytes, exception=OSError)(stored):
        case Ok(raw):
            return decode(raw).map_error(refused)
        case _:
            async with limiter:
                with tempfile.TemporaryDirectory(dir=CACHE) as room, anyio.move_on_after(PATIENCE):
                    return await ran(Path(room))
            return Error(Fault.of(Reason.FAILED, f"{judge} on {kit.subject}", f"no answer in {PATIENCE:.0f} s"))


async def blinded(judge: Judge, kit: Kit, limiter: anyio.CapacityLimiter, /) -> Outcome[Blind]:
    """Asks one judge what the stills are made of and which half of every pair is real, without a word on what they show."""
    stills = {f"still-{at}.png": kit.path(frame.file) for at, frame in enumerate(stilled(kit), 1)}
    pairs = {pair.file: kit.path(pair.file) for pair in kit.pairs}
    prompt = (
        "You look at pictures and say what you see. You made none of them. Open every image of this folder at full size, one at a time, and no file outside it.\n\n"
        f"Each of the {len(stills)} files still-N.png shows one surface. For each write the substance you would call it by, from the picture alone, and the middle of the one spot you would "
        "step closer to, to find out whether it is real.\n\n"
        f"Each of the {len(pairs)} files pair-NN.png holds two pictures side by side, cut where its halves meet. In most pairs one half shows the real thing and one is made. Some hold two real "
        "pictures and one holds a known bad one. For every pair write which half is real, which half you would want on your own wall, screen or building, when you saw which one is real, and what "
        "gave it away. Answer every pair before you compare any two of them."
    )
    return await asked(judge, kit, prompt, Blind, stills | pairs, limiter) if stills or pairs else Ok(Blind(looks=(), pairs=()))


def stilled(kit: Kit, /) -> tuple[Frame, ...]:
    """Frames a judge names the substance of: the whole of each side that stands beside the other, or of ours where nothing does."""
    beside = tuple(frame for frame in kit.frames if frame.view is None and not frame.crop and frame.time in {None, 0.0})
    return (beside or tuple(frame for frame in kit.frames if frame.view is View.ARM and not frame.crop and frame.light is not None))[: len(Side)] if kit.kind is Kind.MATERIAL else ()


async def searched(judge: Judge, kit: Kit, limiter: anyio.CapacityLimiter, /) -> Outcome[Search]:
    """Asks one judge for the places and grades of every view, each view a process of its own beside the frames that show the real thing."""
    real = tuple(frame for frame in kit.frames if frame.side is Side.REFERENCE and frame.crop < 5 and frame.channel is None)
    shown = {view: tuple(frame for frame in kit.frames if frame.side is Side.OURS and frame.view is view) for view in (*View, None)}

    def question(view: View | None, frames: tuple[Frame, ...], /) -> str:
        values = " ".join(view.shot.values if view is not None else Value)
        return (
            f"You judge pictures of {kit.subject.replace('/', ', ')}, graded as a {kit.kind}. You made none of them. Read grading.md beside the pictures. Open every image at full size, one at a "
            f"time, and no file outside this folder.\n\n{tables()}\n\n{index((*frames, *real))}\n\nFiles named ours-* show the made thing and reference-* the real thing or the strongest set there "
            f"is. Your work is to find what is wrong with ours. Search every picture for places and grade the values {values} from them, by sections 02 and 03 of grading.md, or by section 09 for a "
            "thing that is no material. A place counts only with its file, its position in pixels from the top left of that file and the pixels it spans. Write one row for each of these values with "
            "at most five places, the worst first, and up to three things no judge could fault."
        )

    asking = (
        asked(judge, kit, question(view, frames), Search, {DOCUMENT.name: Path(str(DOCUMENT)), **{frame.file: kit.path(frame.file) for frame in (*frames, *real)}}, limiter)
        for view, frames in shown.items()
        if frames and (view is not None or kit.kind is not Kind.MATERIAL)
    )
    return completed(await gathered(*asking)).map(
        lambda held: Search(rows=tuple(row for search in held for row in search.rows), keep=tuple(dict.fromkeys(thing for search in held for thing in search.keep)))
    )


def index(frames: tuple[Frame, ...], /) -> str:
    """Lists what each picture shows and its scale, for the search."""

    def shown(frame: Frame, /) -> Iterator[str]:
        yield from filter(None, (frame.view, frame.light, frame.channel))
        yield f"crop {frame.crop} at full size" if frame.crop else "the whole"
        yield from (f"another place {frame.place}" for _ in range(frame.place > 0))
        yield from (f"{frame.time:.3f} s into the film" for _ in range(frame.time is not None))
        yield from (f"{frame.width:g} m across" for _ in range(frame.width is not None))

    return "\n".join(f"- `{frame.file}`: {', '.join(shown(frame))}" for frame in frames)


# --- [EVIDENCE]


def certain(kit: Kit, blind: Blind, /) -> frozenset[str]:
    """Names the pairs of two real pictures in which a judge saw a made half."""
    real = {pair.file for pair in kit.pairs if pair.role is Role.REAL}
    return frozenset(answer.pair for answer in blind.pairs if answer.pair in real and answer.seen is not Seen.NOT_AT_ALL)


def unreliable(kit: Kit, blind: Blind, doubted: frozenset[str], /) -> str:
    """Returns why a judge is replaced: it followed the side through exchanged pairs, saw a made half among two real pictures, or missed the bad one.

    `doubted` names pairs of two real pictures every judge of the round saw a made half in, which speak against the reference and against no judge.
    """
    said = {answer.pair: answer for answer in blind.pairs}
    exchanged = [pair for pair in kit.pairs if pair.role is Role.EXCHANGED and {pair.file, pair.twin} <= said.keys()]
    followed = sum(said[pair.file].real is said[pair.twin].real for pair in exchanged)
    missed = [pair.file for pair in kit.pairs if pair.role is Role.BAD and (pair.file not in said or said[pair.file].real is pair.made or said[pair.file].seen is Seen.NOT_AT_ALL)]
    reasons = (
        *(f"followed the side in {followed} of {len(exchanged)} exchanged pairs" for _ in range(bool(exchanged) and 8 * followed >= 3 * len(exchanged))),
        *(f"saw a made half among two real pictures in {name}" for name in sorted(certain(kit, blind) - doubted)),
        *(f"missed the bad picture in {name}" for name in missed),
        *(f"answered {len(said)} of {len(kit.pairs)} pairs" for _ in range(len(said) < len(kit.pairs))),
    )
    return "; ".join(reasons)


def told(kit: Kit, judges: tuple[Judged, ...], /) -> tuple[Counter[Seen], int]:
    """Counts the blind pairs of the judges that count by when ours was told from the real thing, and those in which ours was wanted."""
    made = {pair.file: pair.made for pair in kit.pairs if pair.role is Role.BLIND}
    answers = [answer for judged in judges for answer in judged.blind.pairs if answer.pair in made]
    return Counter(answer.seen if answer.real is not made[answer.pair] else Seen.NOT_AT_ALL for answer in answers), sum(answer.wanted is made[answer.pair] for answer in answers)


def named(kit: Kit, blind: Blind, side: Side, /) -> str | None:
    """Substance a judge called a side by, `None` where it saw no still of it."""
    stills = {f"still-{at}.png": frame.side for at, frame in enumerate(stilled(kit), 1)}
    return next((look.substance for look in blind.looks if stills.get(look.picture) is side), None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Answer", "Blind", "Graded", "Judge", "Judged", "Look", "Place", "Search", "blinded", "certain", "named", "searched", "told", "unreliable"]
