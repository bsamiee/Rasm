"""Studies: candidates beside their references, from what each word names to a recorded grade."""

from collections.abc import AsyncGenerator, Mapping
from contextlib import nullcontext
from dataclasses import dataclass, replace
from datetime import datetime, UTC
from functools import partial
from itertools import chain, starmap
from pathlib import Path
import shlex
import sys
from typing import Annotated, Final, override
from uuid import uuid4

from anyio import CapacityLimiter, to_thread
from cyclopts import Group, Parameter
from cyclopts.types import NonNegativeInt, PositiveFloat, PositiveInt
from expression import Error, Ok, Option, Some
import msgspec

from rasm.cli.folders import Folders
from rasm.mahak.comparisons.comparison import assembled, Comparison
from rasm.mahak.comparisons.measurements import measured
from rasm.mahak.comparisons.pictures import acquired
from rasm.mahak.grades.calibration import Calibration
from rasm.mahak.grades.decisions import Grade, grade, scales
from rasm.mahak.grades.record import appended, recorded, standing
from rasm.mahak.judging.judges import Client
from rasm.mahak.judging.panels import consulted, Panel, workload
from rasm.mahak.judging.responses import Judgment, Usage
from rasm.mahak.rendering.drawings import Drawing, mapped
from rasm.mahak.rendering.shaders import designed, Shaders, shaders
from rasm.mahak.rendering.workers import Renderer
from rasm.mahak.rubric.attributes import Attribute
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.captures import Capture, Captures, Evidence
from rasm.mahak.subjects.catalog import Catalog, Subject
from rasm.mahak.subjects.designs import Design
from rasm.mahak.subjects.maps import Maps
from rasm.mahak.tasks import finished, gathered
from rasm.mahak.views.coverage import Coverage
from rasm.mahak.views.frames import Frame, requested, Side
from rasm.mahak.views.lights import Light
from rasm.mahak.views.shots import View
from rasm.mahak.views.windows import planned, Window
from rasm.records.faults import completed, Fault, Outcome, Reason
from rasm.records.files import RecordFile

# --- [VALUES] ---------------------------------------------------------------------------

DRAWING: Final = Group.create_ordered("Drawing")

# --- [TYPES] ----------------------------------------------------------------------------


@Parameter(name="*")
@dataclass(frozen=True, slots=True, kw_only=True)
class Settings:
    """What a study compares by, kept beside its answers so that its name alone resumes it."""

    reference: Annotated[str | None, Parameter(help="What every candidate stands beside, in place of what each names itself.")] = None
    medium: Annotated[Medium | None, Parameter(help="What loose pictures are graded as.")] = None
    width: Annotated[PositiveFloat | None, Parameter(help="Meters across that pictures and map sets span where neither their word nor their file says, ahead of what a camera or scanner notes.")] = (
        None
    )
    thickness: Annotated[PositiveFloat | None, Parameter(help="Meters light from behind crosses in the substance, which adds its views in that light.")] = None
    rate: Annotated[PositiveFloat | None, Parameter(help="Frames a second of numbered pictures, which makes a folder of them a clip. Without it they are stills of one thing.")] = None
    library: Annotated[tuple[Path, ...], Parameter(consume_multiple=True, help="Folders holding references by title, each a map set or a folder with a `captures.json`.")] = ()
    judge: Annotated[
        tuple[str, ...],
        Parameter(
            consume_multiple=True,
            help="Judges to ask, each `NAME` or `NAME:MODEL`, and nobody when omitted. `claude`, `gpt` and `gemini` are paid models, and any other name is a person, who gets the questions as folders.",
        ),
    ] = ()
    seed: Annotated[NonNegativeInt, Parameter(help="Seed of the places crops and views are taken at, and of the order of trials.")] = 0
    views: Annotated[tuple[View, ...], Parameter(consume_multiple=True, group=DRAWING, show_default=False, help="Views to draw, among those of the medium. All of them when omitted.")] = tuple(View)
    lights: Annotated[tuple[Light, ...], Parameter(consume_multiple=True, group=DRAWING, show_default=False, help="Lights to draw, among those of each view. All of them when omitted.")] = tuple(Light)
    pixels: Annotated[PositiveInt | None, Parameter(group=DRAWING, help="Columns of a drawn still, in place of those of its view.")] = None
    source: Annotated[Path | None, Parameter(group=DRAWING, help="Include root of the material library, which forms preset chains and designs.")] = None
    revision: Annotated[str, Parameter(group=DRAWING, help="Revision of the material library, or the files as they stand.")] = ""

    def catalog(self, cache: Path, /) -> Catalog:
        """Where its words are looked up, photographs a camera wrote in its own format developed into a cache."""
        return Catalog(cache=cache, library=tuple(folder.expanduser() for folder in self.library), presets=self.source is not None, medium=self.medium, width=self.width, rate=self.rate)


class Study(msgspec.Struct, frozen=True, kw_only=True):
    """A named study: its candidates by the words that name them again, and its settings."""

    candidates: tuple[str, ...]
    settings: Settings

    @staticmethod
    def file(folder: Path, name: str, /) -> "RecordFile[Study]":
        """The file a study is kept in."""
        decoder = msgspec.json.Decoder(Study, dec_hook=lambda kind, text: kind(text))
        return RecordFile(path=folder / name / "study.json", decoder=decoder, encoder=lambda study: msgspec.json.encode(study, enc_hook=str))


class Plan(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """One comparison before anything is drawn: what both words were read as, how many pictures each side brings, which attributes they settle and what keeps the grade from being complete.

    `judges` are those asked, `available` the services that could be where nobody is, and `each` what every one of them gets.
    """

    subject: str
    medium: Medium
    candidate: str
    reference: str = ""
    captured: int = 0
    drawn: int = 0
    judges: tuple[str, ...] = ()
    available: tuple[str, ...] = ()
    each: Usage = Usage()
    settles: tuple[str, ...] = ()
    lacking: tuple[str, ...] = ()

    @override
    def __str__(self) -> str:
        return "\n  ".join((
            f"{self.subject}, a {self.medium}",
            f"candidate: {self.candidate}",
            f"reference: {self.reference or 'none'}",
            f"pictures: {self.captured} to read, {self.drawn} to draw",
            *_asking(self.judges, self.available, self.each),
            f"settles: {', '.join(self.settles) or 'nothing'}",
            *(f"lacks: {item}" for item in self.lacking),
        ))


class Shown(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """One picture a complete study holds: the entry its manifest takes, the columns and rows to take it at and the seconds a clip lasts."""

    capture: Capture
    pixels: tuple[int, int]
    seconds: float | None = None

    @override
    def __str__(self) -> str:
        capture, (columns, rows) = self.capture, self.pixels
        amounts = ((capture.width, "m across"), (capture.elevation, "degrees above the surface"), (capture.thickness, "m thick"), (self.seconds, "s"), (capture.rate, "frames a second"))
        return f"{capture.file}: {', '.join((f'{columns} by {rows} px', *(f'{amount:g} {unit}' for amount, unit in amounts if amount is not None)))}"


class Prepared(msgspec.Struct, frozen=True, kw_only=True):
    """Both sides of a comparison with every picture known: those captured, and those still to draw."""

    subject: Subject
    reference: Subject | None
    medium: Medium
    thickness: float | None
    captured: Mapping[Side, Evidence]
    drawings: Mapping[Side, tuple[Drawing, tuple[Window, ...]]]

    def assembled(self, study: str, seed: int, drawn: Mapping[Side, Evidence], cache: Path, /) -> Outcome[Comparison]:
        """Brings the captured side and the drawn one together."""
        subject = self.subject
        return assembled(subject.name, self.medium, study, seed, {**self.captured, **drawn}, cache=cache, anchor=subject.anchor, missing=subject.missing)

    def coverage(self, comparison: Comparison, /) -> Coverage:
        """What its matched pictures settle and lack."""
        return Coverage.of(self.medium, comparison.matching, thickness=self.thickness)

    def planned(self, panel: Panel, study: str, seed: int, cache: Path, /) -> Outcome[Plan]:
        """Says what it will do from the pictures planned, before any is drawn."""
        drawn = {
            side: Evidence(
                frames=tuple((msgspec.structs.replace(frame, source=f"{drawing.name}-{frame.match}"), Path()) for window in windows for frame in window.frames),
                identity=drawing.name,
                provenance=drawing.provenance,
            )
            for side, (drawing, windows) in self.drawings.items()
        }
        sides = ((Side.CANDIDATE, self.subject), (Side.REFERENCE, self.reference))
        unsaid = (f"{side} states no {', '.join(held.lacking)}" for side, held in sides if held is not None and held.lacking)

        def stated(comparison: Comparison, /) -> Plan:
            coverage = self.coverage(comparison)
            return Plan(
                subject=self.subject.name,
                medium=self.medium,
                candidate=self.subject.description,
                reference="" if self.reference is None else self.reference.description,
                captured=sum(len(evidence.frames) for evidence in self.captured.values()),
                drawn=sum(len(evidence.frames) for evidence in drawn.values()),
                judges=tuple(judge.name for judge in panel.seats),
                available=() if panel.seats else tuple(client for client in Client if client.key is not None),
                each=workload(comparison),
                settles=tuple(attribute.label.casefold() for attribute in Attribute if attribute in coverage.settled),
                lacking=(*unsaid, *coverage.lacking),
            )

        return self.assembled(study, seed, drawn, cache).map(stated)


class Round(msgspec.Struct, frozen=True, kw_only=True):
    """What the comparisons of one command share while they run."""

    name: str
    settings: Settings
    catalog: Catalog
    panel: Panel
    history: tuple[Grade, ...]
    record: Path
    folder: Path
    cache: Path

    # --- [SOURCES]

    async def prepared(self, subjects: tuple[Subject, ...], /) -> tuple[Outcome[Prepared], ...]:
        """Reads what both sides of each comparison hold and plans what is left to draw, without drawing it."""
        source = self.settings.source
        with nullcontext() if source is None else shaders(source.expanduser(), self.settings.revision) as snapshot:
            return await gathered(*(to_thread.run_sync(self._opposed, snapshot, subject) for subject in subjects))

    def _opposed(self, source: Shaders | None, subject: Subject, /) -> Outcome[Prepared]:
        def beside(reference: Subject | None, /) -> Outcome[Prepared]:
            match subject.medium, None if reference is None else reference.medium:
                case None, None:
                    return Error(Fault.of(Reason.UNMET, subject.name, member=f"--medium, one of {', '.join(Medium)}"))
                case None, Medium() as medium:
                    return msgspec.structs.replace(self.catalog, medium=medium).subject(subject.word).bind(lambda own: self._paired(source, own, reference, medium))
                case Medium() as medium, other if other in {None, medium}:
                    return self._paired(source, subject, reference, medium)
                case medium, other:
                    return Error(Fault.of(Reason.INVALID, subject.name, f"It is a {medium} and its reference a {other}"))

        return self.catalog.opposite(subject, self.settings.reference).bind(beside)

    def _paired(self, source: Shaders | None, subject: Subject, reference: Subject | None, medium: Medium, /) -> Outcome[Prepared]:
        items = {side: item for side, item in ((Side.CANDIDATE, subject), (Side.REFERENCE, reference)) if item is not None}
        thickness = next((own for own in (self.settings.thickness, *(item.thickness for item in items.values())) if own is not None), None)

        def read(side: Side, item: Subject, /) -> Outcome[Evidence | Drawing]:
            match item.source:
                case Captures() as captures:
                    return acquired(side, captures)
                case Maps() as maps:
                    return mapped(maps)
                case Design() as design if source is not None:
                    return designed(design, source, item.name)
                case Design():
                    return Error(Fault.of(Reason.UNMET, item.name, member="--source, the material library that forms it"))

        def held(sources: tuple[Evidence | Drawing, ...], /) -> Prepared:
            captured = {side: own for side, own in zip(items, sources, strict=True) if isinstance(own, Evidence)}
            drawings = {side: own for side, own in zip(items, sources, strict=True) if isinstance(own, Drawing)}
            spans = tuple(drawing.bounds for drawing in drawings.values() if drawing.bounds is not None)
            windows = partial(
                planned,
                lights=frozenset(self.settings.lights),
                bounds=(min(wide for wide, _ in spans), min(high for _, high in spans)) if spans else None,
                texel=max(drawing.texel for drawing in drawings.values()) if len(drawings) == len(Side) else 0.0,
                thickness=thickness,
                pixels=self.settings.pixels,
                opposite=tuple(frame for evidence in captured.values() for frame, _ in evidence.frames),
            )
            views = tuple(view for view in medium.views if view in self.settings.views)
            return Prepared(
                subject=subject,
                reference=reference,
                medium=medium,
                thickness=thickness,
                captured=captured,
                drawings={side: (drawing, windows(side, views, self.settings.seed)) for side, drawing in drawings.items()},
            )

        return completed(starmap(read, items.items())).map(held)

    # --- [GRADES]

    async def graded(self, held: Prepared, renderer: Renderer | None, /) -> Outcome[Grade]:
        """Draws what is left, brings both sides together, asks the judges, and measures and grades once they have answered."""

        async def judged(comparison: Comparison, /) -> Outcome[Grade]:
            judgments = await consulted(comparison, self.panel, self.folder / comparison.digest[:8])
            return await to_thread.run_sync(self._settled, held, comparison, judgments)

        def shown(sides: tuple[Evidence, ...], /) -> Outcome[Comparison]:
            joined = held.assembled(self.name, self.settings.seed, dict(zip(held.drawings, sides, strict=True)), self.cache)
            return joined.bind(Comparison.exposed).bind(Comparison.written)

        drawn = completed(await gathered(*(worker.drawn(*drawing) for worker in (renderer,) if worker is not None for drawing in held.drawings.values())))
        comparison = await to_thread.run_sync(drawn.bind, shown)
        return await comparison.abind(judged)

    def _settled(self, held: Prepared, comparison: Comparison, judgments: tuple[Judgment, ...], /) -> Outcome[Grade]:
        """Measures only once every judge has answered, and records a grade unless the same study already gave it or nobody was asked for one."""
        subject, coverage = held.subject, held.coverage(comparison)
        families = subject.families if held.reference is None else subject.families | held.reference.families

        def given(numbers: tuple[Mapping[str, float], Mapping[str, float]], /) -> Outcome[Grade]:
            return grade(comparison, coverage, subject.word, families, judgments, *numbers, self.history, at=datetime.now(UTC))

        def kept(own: Grade, /) -> Outcome[Grade]:
            prior = next((earlier for earlier in reversed(self.history) if earlier.study == own.study and earlier.digest == own.digest), None)
            match prior:
                case Grade(at=at) if prior == msgspec.structs.replace(own, at=at):
                    return Ok(prior)
                case _:
                    return appended(self.record, own) if self.panel.seats else Ok(own)

        return measured(comparison).bind(given).bind(kept)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _asking(judges: tuple[str, ...], available: tuple[str, ...], each: Usage, /) -> tuple[str, ...]:
    share = f"{each.questions} questions with {each.pictures} pictures"
    return tuple(f"{judge}: {share}" for judge in judges) or (f"nobody is asked without --judge: {' or '.join((*available, 'anyone you name'))} would get {share}",)


def _announced(name: str, earlier: Outcome[Option[Study]], plans: tuple[Plan, ...], /) -> tuple[str, ...]:
    """Says before anybody is asked who gets how much over every comparison, and which study chose them."""
    total = sum((plan.each for plan in plans), Usage())
    match plans, earlier:
        case (), _:
            return ()
        case (Plan(judges=(), available=available), *_), _:
            return (*_asking((), available, total), f"`mahak --study {name} --judge NAME` has it judged")
        case (Plan(judges=judges), *_), Ok(Some(Study(settings=Settings(judge=(_, *_))))):
            return (f"{name} keeps the judges it was opened with", *_asking(judges, (), total))
        case (Plan(judges=judges), *_), _:
            return _asking(judges, (), total)


async def compare(
    *candidates: str,
    settings: Settings = Settings(),
    study: str | None = None,
    plan: bool = False,
    record: Path | None = None,
    worker: Annotated[str, Parameter(group=DRAWING)] = "",
    workers: Annotated[PositiveInt, Parameter(group=DRAWING)] = 1,
    blender: Annotated[Path | None, Parameter(group=DRAWING)] = None,
    folders: Folders,
) -> AsyncGenerator[Outcome[Grade | Calibration | Plan]]:
    """Compare made things with real ones, have judges grade both without their names, and record each grade.

    Nobody is asked without `--judge`, and the grade stays provisional. Without candidates it resumes `--study`, or lists the latest grade of each subject and what each judge's scale is worth.

    Args:
        candidates: Pictures, clips, folders holding the pictures or maps of one thing, capture manifests, comparison lists, titles of the library, preset chains or design JSON. `list.json#name` is one row, `wall.jpg#0.8` a picture 0.8 m across.
        settings: What the study compares by.
        study: Name of the study. A name already used resumes it with the judges it was opened with, and answers already given are read.
        plan: Say what each candidate is read as, what will be drawn and what a complete grade lacks, and stop there.
        record: File each grade is added to, `grades.jsonl` in the state folder when omitted.
        worker: Words put before `mahak draw` to draw on another machine.
        workers: Workers drawing side by side.
        blender: Blender that draws.
        folders: Folders the grades, the studies and drawn views lie in.

    Yields:
        Each grade as it is reached, or the faults that kept a candidate from one while the others go on.
    """
    book, name = record or folders.state / "grades.jsonl", study or uuid4().hex
    kept, given = Study.file(folders.state / "studies", name), Study(candidates=candidates, settings=settings)
    earlier = kept.found()

    def resumed(own: Study, /) -> Study:
        """Joins an earlier study with what is typed now, whose judges sit only where it has none."""
        base = given if candidates else own
        return msgspec.structs.replace(base, settings=replace(base.settings, judge=own.settings.judge or given.settings.judge))

    asked = kept.read().map(resumed) if study is not None and not candidates else earlier.map(lambda own: own.map(resumed).default_value(given))
    begun = asked.bind(lambda held: (Panel.of(held.settings.judge) if held.candidates else Ok(None)).map(lambda panel: (held, panel)))
    match recorded(book), begun:
        case Ok(history), Ok((Study(candidates=words, settings=settings), Panel() as panel)):
            pass
        case Ok(()), Ok(_):
            yield Error(Fault.of(Reason.ABSENT, book, "Compare with `mahak CANDIDATE --reference REFERENCE`", member="grade"))
            return
        case Ok(history), Ok(_):
            for line in (*standing(history), *scales(history).values()):
                yield Ok(line)
            return
        case refused:
            for outcome in refused:
                if isinstance(outcome, Error):
                    yield Error(outcome.error)
            return
    catalog = settings.catalog(folders.cache)
    found = tuple(chain.from_iterable(map(catalog.subjects, words)))
    subjects = tuple({outcome.ok.word: outcome.ok for outcome in found if isinstance(outcome, Ok)}.values())
    held = Round(name=name, settings=settings, catalog=catalog, panel=panel, history=history, record=book, folder=folders.state / "studies" / name, cache=folders.cache)
    ready = await held.prepared(subjects)
    prepared = tuple(outcome.ok for outcome in ready if isinstance(outcome, Ok))
    plans = await gathered(*(to_thread.run_sync(comparison.planned, panel, name, settings.seed, folders.cache) for comparison in prepared))
    for refused in (*found, *ready, *plans):
        if isinstance(refused, Error):
            yield Error(refused.error)
    if plan:
        for outcome in plans:
            if isinstance(outcome, Ok):
                yield outcome
        return
    sys.stderr.writelines(f"{line}\n" for line in _announced(name, earlier, tuple(outcome.ok for outcome in plans if isinstance(outcome, Ok))))
    drawing = any(comparison.drawings for comparison in prepared)
    opening = await Renderer.open(tuple(shlex.split(worker)), CapacityLimiter(workers), folders.cache, blender) if drawing else Ok(None)
    beside = next((comparison.reference.word for comparison in prepared if comparison.reference is not None and settings.reference is not None), None)
    lasting = replace(settings, reference=beside, library=tuple(folder.expanduser().resolve() for folder in settings.library), source=settings.source and settings.source.expanduser().resolve())
    saved = kept.write(Study(candidates=tuple(subject.word for subject in subjects), settings=lasting)) if prepared else Ok(book)
    match opening, saved:
        case Ok(renderer), Ok(_):
            async with finished(partial(held.graded, comparison, renderer) for comparison in prepared) as results:
                async for outcome in results:
                    yield outcome  # ruff: ignore[yield-in-context-manager-in-async-generator]
        case stopped:
            for outcome in stopped:
                if isinstance(outcome, Error):
                    yield Error(outcome.error)


def shots(medium: Medium, /, *, thickness: PositiveFloat | None = None) -> tuple[Shown, ...]:
    """Print every picture a complete grade of a medium needs, each as the entry a capture manifest takes.

    Args:
        medium: What the pictures are graded as.
        thickness: Meters light from behind crosses in the substance, which adds its views in that light.

    Returns:
        One entry for each still and each clip, its file named for what it shows.
    """

    def shown(frame: Frame, /) -> Shown:
        clip = frame.rate is not None
        still = msgspec.structs.replace(frame, index=None, time=None)
        capture = Capture(
            file=f"{still.match}.{'mov' if clip else 'png'}",
            view=frame.view,
            light=frame.light,
            rig=frame.lighting,
            channel=frame.channel,
            setting=frame.setting,
            place=frame.place,
            rate=frame.rate,
            form=frame.form,
            width=frame.width,
            elevation=frame.elevation,
            thickness=frame.thickness,
        )
        return Shown(capture=capture, pixels=(frame.columns, frame.rows), seconds=(frame.view.shot.seconds if frame.view is not None else 0.0) or None)

    return tuple(shown(frame) for frame in requested(Side.CANDIDATE, medium.views, thickness=thickness) if frame.index in {None, 0})
