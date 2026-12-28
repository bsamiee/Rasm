"""Anonymous recognition, comparison and independent scoring, followed by attributed criticism."""

from collections import Counter
from collections.abc import Iterator, Mapping
from enum import StrEnum
from functools import cached_property, partial
from itertools import batched, chain, groupby, product, starmap
from pathlib import Path
import subprocess
import tempfile
from typing import Annotated, Final, Self

import anyio
from anyio import to_thread
from expression import Error, Ok, Some
from expression.extra.result import catch
import msgspec
import numpy

from rasm.mahak.comparisons.comparison import Comparison
from rasm.mahak.comparisons.pairs import degraded, Position, Role
from rasm.mahak.comparisons.pictures import Codes, displayed
from rasm.mahak.rubric.attributes import Attribute, Discrimination, scaled, Severity, tables, TRIALS
from rasm.mahak.rubric.media import Medium
from rasm.mahak.tasks import gathered
from rasm.mahak.views.frames import Frame, Side
from rasm.mahak.views.shots import CROP, View
from rasm.rasters.files.images import write_codes
from rasm.records.faults import completed, Fault, Outcome, Reason
from rasm.records.files import atomic_write, RecordFile
from rasm.records.hashes import content_hash

# --- [VALUES] ---------------------------------------------------------------------------

PATIENCE: Final = 1200.0

# --- [TYPES] ----------------------------------------------------------------------------


class Judge(StrEnum):
    """The installed client and its default model."""

    CLAUDE = "claude", "claude-opus-5-6"
    CODEX = "codex", "gpt-6.1-sol"
    AGY = "agy", "gemini-4-neon"

    model: str

    def __new__(cls, program: str, model: str) -> Self:
        """Binds a provider to the model used unless the caller selects one."""
        member = str.__new__(cls, program)
        member._value_, member.model = program, model
        return member

    def command(self, model: str, prompt: str, schema: Path, pictures: tuple[Path, ...], answer: Path, /) -> tuple[str, ...]:
        """Starts one new session with exactly the images and question of one task."""
        match self:
            case Judge.CLAUDE:
                return (
                    self,
                    "-p",
                    prompt,
                    "--model",
                    model,
                    "--effort",
                    "medium",
                    "--tools",
                    "Read",
                    "--allowedTools",
                    "Read",
                    "--no-session-persistence",
                    "--setting-sources",
                    "",
                    "--strict-mcp-config",
                    "--output-format",
                    "json",
                    "--json-schema",
                    schema.read_text(encoding="utf-8"),
                )
            case Judge.CODEX:
                shown = chain.from_iterable(("-i", str(picture)) for picture in pictures)
                return (
                    self,
                    "exec",
                    "--skip-git-repo-check",
                    "--ephemeral",
                    "--ignore-user-config",
                    "--ignore-rules",
                    "--no-read-memories",
                    "--no-subagents",
                    "-s",
                    "read-only",
                    "-m",
                    model,
                    "--effort",
                    "medium",
                    *shown,
                    "--output-schema",
                    str(schema),
                    "-o",
                    str(answer),
                    prompt,
                )
            case Judge.AGY:
                return (
                    self,
                    "-p",
                    prompt,
                    "--model",
                    model,
                    "--effort",
                    "medium",
                    "--disable-slash-commands",
                    "--no-server",
                    "--print-timeout",
                    f"{PATIENCE:.0f}s",
                    "--output-format",
                    "json",
                    "--json-schema",
                    str(schema),
                )


class Look(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """A substance named from a neutral still and the position a judge wants to look closer at."""

    picture: str
    substance: str
    x: int
    y: int


class Responses[T](msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """One response per requested item in an anonymous task."""

    rows: tuple[T, ...]


class Answer(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """Recognition and preference on one blind pair, allowing uncertainty and indifference."""

    pair: str
    real: Position | None
    wanted: Position | None
    seen: Discrimination
    tell: str


class Rating(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """An absolute score for one anonymous side, or an abstention for missing evidence."""

    side: Position
    value: Attribute
    grade: Annotated[float, msgspec.Meta(ge=1.0, le=10.0)] | None
    picture: str
    observation: str
    defects: tuple[Severity, ...]

    @property
    def score(self) -> float | None:
        """The observed grade limited by defect severity, absent on abstention."""
        return scaled(self.grade, self.defects) if self.grade is not None else None


class Place(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """A labelled diagnostic location in pixel coordinates from the displayed image's top left."""

    picture: str
    x: int
    y: int
    across: int
    size: Severity
    ours: str
    real: str
    cause: str

    def located(self, frame: Frame, /) -> bool:
        """Whether this comparison locates an observable difference in the cited image."""
        return 0 <= self.x < frame.columns and 0 <= self.y < frame.rows and 0 < self.across <= max(frame.columns, frame.rows) and all(text.strip() for text in (self.ours, self.real, self.cause))


class Observation(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """One value with precisely located comparisons and possible causes."""

    value: Attribute
    places: tuple[Place, ...]


class Diagnosis(msgspec.Struct, frozen=True, forbid_unknown_fields=True):
    """A qualitative account of defects and what should be preserved."""

    rows: tuple[Observation, ...]
    keep: tuple[str, ...]


class _Envelope(msgspec.Struct, frozen=True):
    structured_output: msgspec.Raw
    conversation_id: str = ""


class Judged(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """The two blind sides and any later criticism from the same model family."""

    judge: Judge
    model: str
    recognition: tuple[Look, ...] = ()
    blind: tuple[Answer, ...] = ()
    ratings: tuple[Rating, ...] = ()
    reference: tuple[Rating, ...] = ()
    diagnosis: Diagnosis = Diagnosis(rows=(), keep=())
    replaced: str = ""
    open: tuple[str, ...] = ()

    @cached_property
    def grades(self) -> Mapping[Attribute, float]:
        """The weakest supported blind grade of each value."""
        return scores(self.ratings)

    @cached_property
    def opponent(self) -> Mapping[Attribute, float]:
        """The same scoring rule applied to the other anonymous side."""
        return scores(self.reference)


class Packet[T: msgspec.Struct](msgspec.Struct, frozen=True, kw_only=True):
    """An independent question and the private map from anonymous files to their originals."""

    name: str
    form: type[T]
    files: Mapping[str, str]
    prompt: str
    candidate: Position = Position.LEFT
    values: tuple[Attribute, ...] = ()
    sides: tuple[Position, ...] = tuple(Position)
    regions: Mapping[str, tuple[int, int, int]] = {}

    @property
    def question(self) -> str:
        """Gives every client the same image order and file identifiers."""
        crops = "".join(f"\n{name} is a {size} px square starting at ({x}, {y}) in the source." for name, (x, y, size) in self.regions.items())
        return f"Inspect every image in order. Open the files in this directory if they are not attached. Use only these images.\n{' '.join(self.files)}{crops}\n\n{self.prompt}"

    @property
    def schema(self) -> bytes:
        """Derives the response format for both exported and live tasks."""
        (root,), components = msgspec.json.schema_components((self.form,))
        return msgspec.json.encode({**components[root["$ref"].rsplit("/", 1)[-1]], "$defs": components})

    @property
    def assignment(self) -> Mapping[str, object]:
        """Private source mapping needed to reconstruct an anonymous or follow-up question."""
        return {"candidate": self.candidate, "files": self.files, "regions": self.regions, "question": self.question, "schema": msgspec.Raw(self.schema)}

    def staged(self, kit: Comparison, folder: Path, /) -> Outcome[tuple[Path, ...]]:
        """Copies only the visible images, instructions and response schema."""

        def copied(name: str, /) -> Outcome[Path]:
            file = self.files[name]
            pair = next((pair for pair in kit.pairs if pair.file == file), None)
            shown = (kit.pictures[file],) if pair is None else (kit.pictures[pair.left], kit.pictures[pair.right])

            def codes(position: Position, frame: Frame, /) -> Outcome[Codes]:
                x, y, size = self.regions.get(name, (0, 0, 0))
                part = displayed(frame.cut((x, y, size, size), (size, size)) if size else frame, kit.source(frame))
                return part.map(degraded) if pair is not None and pair.role is Role.DEGRADED and position is pair.made else part

            return completed(starmap(codes, zip(Position, shown, strict=False))).bind(lambda held: write_codes(folder / name, numpy.concatenate(held, axis=1)))

        try:
            folder.mkdir(parents=True, exist_ok=True)
            folder.joinpath("schema.json").write_bytes(self.schema)
            folder.joinpath("question.txt").write_text(self.question, encoding="utf-8")
            return completed(map(copied, self.files))
        except OSError as error:
            return Error(Fault.of(Reason.UNWRITABLE, folder, error))


# --- [OPERATIONS] -----------------------------------------------------------------------


def stills_of(kit: Comparison, /) -> Mapping[str, Frame]:
    """Anonymous names of the neutral stills a judge recognizes the substance by."""
    return {f"still-{index:03}.png": frame for index, frame in enumerate(kit.neutral, 1)}


def scores(ratings: tuple[Rating, ...], /) -> Mapping[Attribute, float]:
    """Applies the observed severity limits before selecting the weakest supported view."""
    return {value: min(given) for value in Attribute if (given := tuple(score for row in ratings if row.value is value and (score := row.score) is not None))}


async def asked[T: msgspec.Struct](judge: Judge, model: str, kit: Comparison, packet: Packet[T], limiter: anyio.CapacityLimiter, /) -> Outcome[T]:
    """Resumes an answer for this study or opens a fresh process with its assigned evidence."""
    pairs = {pair.file: (pair.left, pair.right) for pair in kit.pairs}
    images = tuple(kit.pictures[name].identity for file in packet.files.values() for name in pairs.get(file, (file,)))
    identity = content_hash(Packet, judge, model, packet.question, packet.schema, images).hex()
    decoder = msgspec.json.Decoder(packet.form)
    stored = RecordFile(path=kit.folder / "answers" / packet.name / f"{judge}-{identity}.json", decoder=decoder)
    subject = f"{judge} {packet.name} on {kit.subject}"
    refused = partial(Fault.of, Reason.INVALID, subject)

    def kept(value: T, /) -> Outcome[T]:
        assignment = atomic_write(stored.path.with_suffix(".task.json"), msgspec.json.encode({"model": model, **packet.assignment})) if packet.regions or packet.form is Diagnosis else Ok(stored.path)
        return assignment.bind(lambda _: stored.written(value)).map(lambda _: value)

    async def ran(room: Path, /) -> Outcome[T]:
        answer = room / "answer.json"
        match await to_thread.run_sync(packet.staged, kit, room):
            case Error() as failed:
                return failed
            case Ok(pictures):
                line = judge.command(model, packet.question, room / "schema.json", pictures, answer)
        run = await anyio.run_process(line, cwd=room, check=False, stdin=subprocess.DEVNULL)
        match judge:
            case _ if run.returncode:
                return Error(Fault.of(Reason.FAILED, subject, (run.stderr or run.stdout).decode(errors="replace").strip()[-800:]))
            case Judge.CODEX:
                raw = answer.read_bytes()
            case Judge.CLAUDE | Judge.AGY:
                envelope = catch(msgspec.json.Decoder(_Envelope).decode, exception=msgspec.DecodeError)(run.stdout)
                match envelope:
                    case Error():
                        raw = run.stdout
                    case Ok(reply) if judge is Judge.AGY and reply.conversation_id:
                        await anyio.run_process((judge, "conversations", "clean", "--yes", reply.conversation_id), cwd=room, check=False)
                        raw = bytes(reply.structured_output)
                    case Ok(reply):
                        raw = bytes(reply.structured_output)
        return catch(decoder.decode, exception=msgspec.DecodeError)(raw).map_error(refused).bind(kept)

    try:
        match stored.found():
            case Ok(Some(value)):
                return Ok(value)
            case Ok():
                async with limiter:
                    with tempfile.TemporaryDirectory() as room, anyio.fail_after(PATIENCE):
                        return await ran(Path(room))
            case Error(faults):
                return Error(faults)
    except (OSError, TimeoutError) as error:
        return Error(Fault.of(Reason.FAILED, subject, error))


# --- [ASSIGNMENTS]


def recognition_packets(kit: Comparison, /) -> tuple[Packet[Responses[Look]], ...]:
    """Asks for a location on every still without revealing its producer or opponent."""
    images = tuple(stills_of(kit).items())
    neutral = 1 + int(Side.REFERENCE in kit.origins)
    return tuple(
        Packet(
            name=f"recognition-{index:02}",
            form=Responses[Look],
            files={name: frame.file for name, frame in group},
            prompt="Name the physical substance in each still with the most specific ordinary noun you can support. Say uncertain when you cannot recognize it. "
            "Return one look per file with its exact name and the center of one place worth closer inspection in pixels from the top left. Assess each image on its own.",
        )
        for index, group in enumerate((images[:neutral], *batched(images[neutral:], TRIALS)), 1)
        if group
    )


def comparison_packet(kit: Comparison, /) -> Packet[Responses[Answer]]:
    """The anonymous preference and discrimination round, in shuffled order."""
    return Packet(
        name="comparison",
        form=Responses[Answer],
        files={pair.file: pair.file for pair in kit.pairs},
        prompt="Each file has two equal-width halves. Complete one answer per file. Which half would you choose for visual quality and coherence? "
        "Use null if indifferent. Say which half looks like an actual photograph or recording, if you can tell, and whether this is evident at once or after a look. "
        "If both appear equally real, equally made, or you cannot tell, record null and 'not at all'. Cite the visible reason for each answer.",
    )


def assessment_packets(kit: Comparison, choices: tuple[Look, ...] = (), /) -> tuple[Packet[Responses[Rating]], ...]:
    """Presents each native image in order, keeping adjacent frames together."""
    paired = Side.REFERENCE in kit.origins
    sides = tuple(Position) if paired else (Position.LEFT,)

    def packet(index: int, pairs: tuple[tuple[Frame, ...], ...], spots: tuple[Look, ...] = (), /) -> Packet[Responses[Rating]]:
        name = f"detail-{index:04}" if spots else f"assessment-{index:04}"
        first = sides[content_hash(Packet, kit.digest, kit.study, name)[0] % len(sides)]
        sample = pairs[0][0]
        motion = not spots and ((sample.moving and len(pairs) >= 2) or (kit.medium in {Medium.PRINT, Medium.PATTERN} and sample.view is View.TILTED))
        applicable = sample.view.shot.attributes if sample.view is not None else tuple(Attribute)
        values = tuple(value for value in applicable if value is not Attribute.MOTION or motion)
        files = {f"{side}-{at:02}.png": pair[side is not first].file for at, pair in enumerate(pairs, 1) for side in sides}
        regions = {f"{side}-{at:02}.png": sample.region(look.x, look.y) for at, look in enumerate(spots, 1) for side in sides}
        context = "\n".join(f"{index:02}  {pair[0].description}" for index, pair in enumerate(pairs, 1))
        instructions = (
            "Left and right are anonymous sources. Grade them independently on the same scale. Matching numbers show the same condition."
            if paired
            else "There is a single anonymous source. Use left for every answer."
        )
        return Packet(
            name=name,
            form=Responses[Rating],
            files=files,
            candidate=first,
            values=values,
            sides=sides,
            regions=regions,
            prompt=f"{instructions} The numbers follow presentation order. Infer motion only from adjacent times or a change of viewing angle.\n{context}\n"
            f"{kit.medium.context(values)}\nReturn one rating per side for each of {' '.join(values)}. Cite one exact filename from that side and concrete visible evidence for each rating. "
            "Give null and the missing evidence for a value you cannot judge. List the sizes of distinct visible defects for that value once each. "
            "An empty list means no observed defect. Avoid counting the same feature in successive frames.\n\n" + tables(values),
        )

    def batches(group: tuple[tuple[Frame, ...], ...], /) -> Iterator[tuple[tuple[Frame, ...], ...]]:
        overlap = int(group[0][0].moving)
        return (group[max(start - overlap, 0) : start + TRIALS] for start in range(0, len(group), TRIALS))

    match choices:
        case ():
            ordered = sorted(kit.views, key=lambda pair: (pair[0].track, pair[0].time or pair[0].index or 0))
            groups = (batch for _, group in groupby(ordered, key=lambda pair: pair[0].track) for batch in batches(tuple(group)))
            return tuple(starmap(packet, enumerate(groups, 1)))
        case _:
            locations = {stills_of(kit)[look.picture].file: look for look in choices}
            return tuple(
                packet(index, (pair,) * len(spots), spots)
                for index, pair in enumerate(kit.views, 1)
                if (spots := tuple({(look.x, look.y): look for frame in pair if (look := locations.get(frame.file)) is not None}.values()))
            )


# --- [ASSESSMENTS]


async def assessed(
    judge: Judge,
    model: str,
    kit: Comparison,
    recognize: tuple[Packet[Responses[Look]], ...],
    compare: Packet[Responses[Answer]],
    assess: tuple[Packet[Responses[Rating]], ...],
    limiter: anyio.CapacityLimiter,
    /,
) -> Judged:
    """Collects independent responses and accounts for every requested rating."""
    recognition = await gathered(*(asked(judge, model, kit, packet, limiter) for packet in recognize))
    seen = tuple((packet, answer.ok.rows) for packet, answer in zip(recognize, recognition, strict=True) if isinstance(answer, Ok))
    looks = tuple(look for _, rows in seen for look in rows)
    stills = stills_of(kit)
    choices = tuple(look for look in looks if (image := stills.get(look.picture)) is not None and min(image.rows, image.columns) > CROP and 0 <= look.x < image.columns and 0 <= look.y < image.rows)
    assess = (*assess, *assessment_packets(kit, choices)) if choices else assess
    blind = await asked(judge, model, kit, compare, limiter) if compare.files else Ok(Responses[Answer](rows=()))
    assessments = await gathered(*(asked(judge, model, kit, packet, limiter) for packet in assess))
    blocked = tuple(fault.message for outcome in (*recognition, blind, *assessments) if isinstance(outcome, Error) for fault in outcome.error)
    answered = tuple((packet, answer.ok.rows) for packet, answer in zip(assess, assessments, strict=True) if isinstance(answer, Ok))
    missing = (
        *(f"{packet.name} omitted or repeated recognition" for packet, rows in seen if Counter(look.picture for look in rows) != Counter(packet.files.keys())),
        *(
            f"invalid recognition of {look.picture}"
            for look in looks
            if (frame := stills.get(look.picture)) is None or not look.substance.strip() or not (0 <= look.x < frame.columns and 0 <= look.y < frame.rows)
        ),
        *(f"{packet.name} omitted or repeated ratings" for packet, rows in answered if Counter((row.side, row.value) for row in rows) != Counter(product(packet.sides, packet.values))),
        *(
            f"{packet.name} has no supporting {row.side} image or observation for {row.value}"
            for packet, rows in answered
            for row in rows
            if not row.observation.strip() or row.picture not in packet.files or not row.picture.startswith(f"{row.side}-")
        ),
    )

    def ratings(side: Side, /) -> tuple[Rating, ...]:
        return tuple(
            msgspec.structs.replace(row, picture=packet.files.get(row.picture, row.picture)) for packet, rows in answered for row in rows if (row.side is packet.candidate) == (side is Side.CANDIDATE)
        )

    return Judged(
        judge=judge,
        model=model,
        recognition=looks,
        blind=blind.map(lambda held: held.rows).default_value(()),
        ratings=ratings(Side.CANDIDATE),
        reference=ratings(Side.REFERENCE),
        replaced="; ".join((*blocked, *missing)),
        open=tuple(f"{packet.name} {row.side} {row.value} abstained on {row.picture}" for packet, rows in answered for row in rows if row.grade is None),
    )


async def critiqued(kit: Comparison, judged: Judged, limiter: anyio.CapacityLimiter, /) -> Judged:
    """Follows a judge's own observations back to the matched native pictures after scoring."""
    match judged:
        case Judged(replaced="", ratings=(_, *_)):
            weakest = tuple(min(rows, key=lambda row: row.score or 11) for value in Attribute if (rows := tuple(row for row in judged.ratings if row.value is value)))
        case _:
            return judged
    matches = {own.file: real for own, real in kit.matched}
    stills = stills_of(kit)
    spots = {stills[look.picture].file: (look.x, look.y) for look in judged.recognition if stills[look.picture].side is Side.CANDIDATE}
    selected = dict.fromkeys((*tuple(spots)[:1], *(row.picture for row in weakest)))
    originals = {file: kit.pictures[file] for file in selected}
    files = {name: name for name in (*originals, *(matches[file].file for file in originals if file in matches))}
    index = "\n".join(f"{file}  {frame.description}  paired with {matches[file].file if file in matches else 'no reference'}" for file, frame in originals.items())
    observed = "\n".join(f"{row.value} on {row.picture}  {row.observation}" for row in weakest)
    locations = "\n".join(f"Inspect ({x}, {y}) on {file}." for file, (x, y) in spots.items() if file in selected)
    packet = Packet(
        name="diagnosis",
        form=Diagnosis,
        files=files,
        prompt=f"Critique {kit.subject}. Files starting with candidate show the candidate. The scores are settled. {kit.medium.context()}\n{index}\n{observed}\n{locations}\n"
        "Describe specific strengths to preserve. For each material difference give the value, candidate filename, center x and y from its top left, "
        "span in pixels and severity. Describe what is visible on both sides, including proportions, scale or changes with light and time. "
        "Where no reference is present, state that limit. For each plausible cause give an alternative and the observation that would distinguish them. "
        "Identify information only the maker could supply. Do not suggest code changes or new grades.\n" + tables(),
    )
    match await asked(judged.judge, judged.model, kit, packet, limiter):
        case Error(failures):
            return msgspec.structs.replace(judged, open=(*judged.open, *(fault.message for fault in failures)))
        case Ok(diagnosis):
            findings = {row.value for row in diagnosis.rows if row.places}
            issues = (
                *("no strengths recorded" for strengths in (diagnosis.keep,) if not any(item.strip() for item in strengths)),
                *(f"no location for the reported {row.value} defect" for row in weakest if row.defects and row.value not in findings),
                *(f"unlocated observation on {place.picture}" for row in diagnosis.rows for place in row.places if (frame := originals.get(place.picture)) is None or not place.located(frame)),
            )
            return msgspec.structs.replace(judged, diagnosis=diagnosis, open=(*judged.open, *issues))


async def consulted(kit: Comparison, panel: Mapping[Judge, tuple[str, anyio.CapacityLimiter]], /) -> Outcome[tuple[Judged, ...]]:
    """Publishes the anonymous study and collects all blind decisions before any attribution."""
    recognize, compare, packets = recognition_packets(kit), comparison_packet(kit), assessment_packets(kit)

    def exported() -> Outcome[Path]:
        tasks = tuple(packet for packet in (*recognize, compare, *packets) if packet.files)
        key = {task.name: task.assignment for task in tasks}
        return atomic_write(kit.folder / "assignments.json", msgspec.json.encode(key)).bind(
            lambda path: completed(task.staged(kit, kit.folder / "blind" / task.name) for task in tasks if not panel).map(lambda _: path)
        )

    async def reviewed(_: Path, /) -> tuple[Judged, ...]:
        blind = await gathered(*(assessed(judge, model, kit, recognize, compare, packets, limiter) for judge, (model, limiter) in panel.items() if packets and not kit.faults))
        return await gathered(*(critiqued(kit, result, panel[result.judge][1]) for result in blind))

    return await (await to_thread.run_sync(exported)).amap(reviewed)


# --- [COMPARISONS]


def certain(kit: Comparison, blind: tuple[Answer, ...], /) -> frozenset[str]:
    """Names real/real controls a judge identified as having an artificial half."""
    real = {pair.file for pair in kit.pairs if pair.role is Role.REFERENCE}
    return frozenset(answer.pair for answer in blind if answer.pair in real and answer.real is not None and answer.seen is not Discrimination.NOT_AT_ALL)


def unreliable(kit: Comparison, blind: tuple[Answer, ...], doubted: frozenset[str], /) -> str:
    """Detects missing answers and control errors without counting controls as judgments."""
    said = {answer.pair: answer for answer in blind}
    exchanged = tuple(pair for pair in kit.pairs if pair.role is Role.SWAPPED and {pair.file, pair.twin} <= said.keys())
    telling = tuple(pair for pair in exchanged if said[pair.file].real is not None and said[pair.twin].real is not None)
    followed = sum(said[pair.file].real is said[pair.twin].real for pair in telling)
    missed = tuple(pair.file for pair in kit.pairs if pair.role is Role.DEGRADED and (pair.file not in said or said[pair.file].real is pair.made or said[pair.file].seen is Discrimination.NOT_AT_ALL))
    faults = (
        (len(telling) >= 4 and 8 * followed >= 3 * len(telling), f"followed the side in {followed} of {len(telling)} decisive swaps"),
        (Counter(answer.pair for answer in blind) != Counter(pair.file for pair in kit.pairs), "omitted or duplicated comparisons"),
    )
    return "; ".join((
        *(reason for applies, reason in faults if applies),
        *(f"unexplained or inconsistent decision on {answer.pair}" for answer in blind if not answer.tell.strip() or (answer.real is None) != (answer.seen is Discrimination.NOT_AT_ALL)),
        *(f"saw a made half among real pictures in {name}" for name in sorted(certain(kit, blind) - doubted)),
        *(f"missed the degraded picture in {name}" for name in missed),
    ))


def told(kit: Comparison, judges: tuple[Judged, ...], /) -> tuple[Counter[Discrimination], int, int]:
    """Separates genuine discrimination and preference from the number of independent decisions."""
    made = {pair.file: pair.made for pair in kit.pairs if pair.role is Role.TEST}
    answers = tuple(answer for judged in judges for answer in judged.blind if answer.pair in made)
    evidence = Counter(answer.seen if answer.real is not None and answer.real is not made[answer.pair] else Discrimination.NOT_AT_ALL for answer in answers if kit.real_reference)
    return evidence, sum(answer.wanted is made[answer.pair] for answer in answers), len(answers)


def named(kit: Comparison, recognized: tuple[Look, ...], side: Side, /) -> str | None:
    """Substance independently assigned to the side's anonymous still."""
    looks = {look.picture: look.substance for look in recognized}
    return next((looks[name] for name, frame in stills_of(kit).items() if frame.side is side and name in looks), None)


# --- [EXPORTS] --------------------------------------------------------------------------


__all__ = ()
