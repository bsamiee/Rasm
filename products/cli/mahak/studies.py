"""Studies: comparisons kept by a name, each taken from the words that name its sides to a recorded grade."""

from collections.abc import AsyncGenerator, Awaitable, Callable, Iterable, Mapping
from dataclasses import dataclass, field, fields, replace
from datetime import datetime, UTC
from functools import partial
from itertools import starmap
from pathlib import Path
import re
import shlex
import sys
from typing import Annotated, Final, override

from anyio import to_thread
from cyclopts import Parameter, Token
from cyclopts.types import NonNegativeInt, PositiveFloat, PositiveInt
from expression import Error, Ok, Option, Some
import msgspec
import structlog

from rasm.cli.folders import Folders
from rasm.mahak.comparisons.comparison import Comparison, named
from rasm.mahak.comparisons.measurements import Measurement
from rasm.mahak.comparisons.preparation import opposed, Prepared, prepared
from rasm.mahak.grades.calibration import Calibration
from rasm.mahak.grades.decisions import grade
from rasm.mahak.grades.record import appended, Grade, recorded, scales, standing
from rasm.mahak.judging.judges import Client
from rasm.mahak.judging.panels import consulted, Panel, workload
from rasm.mahak.judging.responses import Judgment, Usage
from rasm.mahak.rendering.settings import DRAWING, Machines, Sources
from rasm.mahak.rendering.workers import Renderer
from rasm.mahak.rubric.attributes import Attribute
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.catalog import LIST, owned, spelled, Subject
from rasm.mahak.tasks import finished, gathered
from rasm.mahak.views.lights import Light
from rasm.mahak.views.shots import View
from rasm.records.faults import combined, completed, Fault, Faults, Outcome, Reason
from rasm.records.files import RecordFile
from rasm.records.iterables import grouped

# --- [VALUES] ---------------------------------------------------------------------------

READERS: Final = 8

# --- [TYPES] ----------------------------------------------------------------------------

# --- [OPTIONS]


class Typed(tuple[str, ...]):
    """Judges named on the command line. Those of a variable or a settings file come as a plain tuple, which a study with judges of its own leaves out."""

    __slots__ = ()


def _judges(_kind: object, tokens: tuple[Token, ...], /) -> tuple[str, ...]:
    return (Typed if any(token.source == "cli" for token in tokens) else tuple)(token.value for token in tokens)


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
    judge: Annotated[
        tuple[str, ...],
        Parameter(
            consume_multiple=True,
            show_default=False,
            converter=_judges,
            help="Judges to ask, each `NAME` or `NAME:MODEL`, and nobody when omitted. `claude`, `gpt` and `gemini` are paid models, and any other name is a person or an agent who answers in a folder.",
        ),
    ] = ()
    seed: Annotated[NonNegativeInt, Parameter(help="Seed of the places crops and views are taken at, and of the order of trials.")] = 0
    view: Annotated[tuple[View, ...], Parameter(consume_multiple=True, show_default=False, group=DRAWING, help="Views to draw, among those of the medium. All of them when omitted.")] = ()
    light: Annotated[tuple[Light, ...], Parameter(consume_multiple=True, show_default=False, group=DRAWING, help="Lights to draw in, among those of each view. All of them when omitted.")] = ()
    pixels: Annotated[PositiveInt | None, Parameter(group=DRAWING, help="Columns and rows of a drawn still, those of its view when omitted.")] = None
    sources: Sources = field(default_factory=Sources)

    @property
    def lasting(self) -> "Settings":
        """The same settings with every path spelled so that it holds from any folder."""
        sources = self.sources
        return replace(
            self,
            reference=None if self.reference is None else _lasting(self.reference),
            judge=tuple(self.judge),
            sources=replace(sources, library=tuple(map(_placed, sources.library)), source=None if sources.source is None else _placed(sources.source)),
        )


# --- [STUDIES]


class Study(msgspec.Struct, frozen=True, kw_only=True):
    """What a study compares, by words that name it from any folder, and its settings. Its answers and accounts lie beside this record."""

    name: str
    candidates: tuple[str, ...]
    settings: Settings

    @staticmethod
    def file(home: Path, /) -> "RecordFile[Study]":
        """The record in the folder of a study."""
        return RecordFile(path=home / "study.json", decoder=msgspec.json.Decoder(Study, dec_hook=lambda kind, text: kind(text)), encoder=lambda study: msgspec.json.encode(study, enc_hook=str))

    @classmethod
    def opened(cls, home: Path, candidates: tuple[str, ...], settings: Settings, /, *, called: bool) -> "Outcome[Study]":
        """Opens the study of a folder with what is typed now, or begins one.

        Candidates state what it compares anew. Without them it goes on with those it holds, and every option typed
        takes the place of its own. Judges it was opened with stay in a study `called` by its name until others are typed.

        Returns:
            Study, or `ABSENT` where none is held and no candidate says what to compare.
        """
        typed = cls(name=home.name, candidates=tuple(map(_lasting, candidates)), settings=settings.lasting)

        def joined(held: Option[Study], /) -> Outcome[Study]:
            match held:
                case Some(own):
                    judges = settings.judge if isinstance(settings.judge, Typed) or not called else own.settings.judge or settings.judge
                    base = typed.settings if candidates else _over(own.settings, typed.settings)
                    return Ok(cls(name=own.name, candidates=typed.candidates or own.candidates, settings=replace(base, judge=tuple(judges))))
                case _ if candidates:
                    return Ok(typed)
                case _:
                    near = sorted(file.parent.name for file in home.parent.glob("*/study.json"))
                    return Error(Fault.of(Reason.ABSENT, home.parent, f"It holds {', '.join(near)}" if near else None, member=f"study {home.name}"))

        return cls.file(home).found().bind(joined)


class Plan(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """One comparison before anything is drawn: what both words were read as, how many pictures each side brings, which attributes they settle and what keeps the grade from being complete.

    `judges` holds what each judge still has to be asked, `available` the services that could be asked where nobody is, and `each` all that any one judge gets.
    """

    subject: str
    medium: Medium
    candidate: str
    reference: str = ""
    captured: int = 0
    drawn: int = 0
    judges: Mapping[str, Usage] = {}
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
            *_asking((self,)),
            f"settles: {', '.join(self.settles) or 'nothing'}",
            *(f"lacks: {item}" for item in self.lacking),
        ))


class Listed(Grade, frozen=True, kw_only=True, omit_defaults=True):
    """A grade among others, which reads as one line."""

    @override
    def __str__(self) -> str:
        return self.headline


class Round(msgspec.Struct, frozen=True, kw_only=True):
    """One run of a study: its folder and how it is called again, its judges, the grades given so far and where the next go."""

    study: Study
    home: Path
    call: str
    panel: Panel
    history: tuple[Grade, ...]
    record: Path
    cache: Path

    # --- [SOURCES]

    async def prepared(self) -> tuple[tuple[tuple[Prepared | Comparison, Plan], ...], tuple[Faults, ...]]:
        """Reads both sides of each comparison and plans what is left to do for it.

        Returns:
            Every comparison that can go on with its plan, and the faults of the rest. One whose pictures are not on this machine goes on from the account its study holds.
        """
        settings = self.study.settings
        catalog = settings.sources.catalog(self.cache, medium=settings.medium, width=settings.width, rate=settings.rate)
        named_by = await gathered(*(to_thread.run_sync(catalog.subjects, word) for word in self.study.candidates))
        found = tuple((word, outcome) for word, outcomes in zip(self.study.candidates, named_by, strict=True) for outcome in outcomes)
        subjects = tuple({outcome.ok.word: outcome.ok for _, outcome in found if isinstance(outcome, Ok)}.values())

        def paired(candidate: Subject, reference: Subject | None, medium: Medium, /) -> Outcome[Prepared]:
            return prepared(
                candidate,
                reference,
                medium,
                library,
                study=self.study.name,
                home=self.home,
                seed=settings.seed,
                thickness=settings.thickness,
                views=frozenset(settings.view or View),
                lights=frozenset(settings.light or Light),
                pixels=settings.pixels,
            )

        def foreseen(row: Prepared | Comparison, /) -> tuple[Prepared | Comparison, Plan]:
            return row, self.planned(row)

        def read(subject: Subject, /) -> Outcome[tuple[Prepared | Comparison, Plan]]:
            try:
                return opposed(catalog, subject, settings.reference).bind(lambda held: paired(*held)).map(foreseen).map_error(partial(owned, subject.name))
            except Exception as error:  # ruff: ignore[catch-exception-or-base-exception]
                return Error(_defect(subject.name, error))

        with settings.sources.snapshot() as library:
            ready = tuple(zip((subject.word for subject in subjects), await gathered(*(to_thread.run_sync(read, subject) for subject in subjects)), strict=True))
        refused = tuple((word, outcome.error) for word, outcome in (*found, *ready) if isinstance(outcome, Error))
        held = frozenset(word for word, outcome in ready if isinstance(outcome, Ok))
        lost = tuple(own for own in (self.accounts() if refused else ()) if own.word not in held and any(own.word == word or own.word.startswith((f"{word}#", f"{word}/")) for word, _ in refused))
        rows = (*(outcome.ok for _, outcome in ready if isinstance(outcome, Ok)), *map(foreseen, lost))
        return rows, tuple({tuple(fault.message for fault in faults): faults for _, faults in refused}.values())

    def accounts(self) -> tuple[Comparison, ...]:
        """The newest account the study holds of each comparison."""
        files = sorted(self.home.glob("comparisons/*/comparison.json"), key=lambda file: file.stat().st_mtime)
        held = (Comparison.account(file.parent).read() for file in files)
        return tuple({outcome.ok.word: msgspec.structs.replace(outcome.ok, home=str(self.home)) for outcome in held if isinstance(outcome, Ok)}.values())

    # --- [PLANS]

    def planned(self, row: Prepared | Comparison, /) -> Plan:
        """Says what is known of a comparison, what is left to draw of it and what is left to ask."""
        match row:
            case Prepared(candidate=candidate, reference=reference, shown=shown, lacking=lacking):
                read, beside = candidate.source.description, "" if reference is None else reference.source.description
                captured, drawn = (
                    sum(len(held.frames) for held in row.captured.values()),
                    sum(len(window.frames) for _, windows in row.drawings.values() for window in windows) if self.draws(row) else 0,
                )
            case shown:
                read, beside, captured, drawn, lacking = "as this study showed it, its pictures not being on this machine", "", 0, 0, shown.coverage.lacking
        return Plan(
            subject=shown.subject,
            medium=shown.medium,
            candidate=read,
            reference=beside,
            captured=captured,
            drawn=drawn,
            judges=self.panel.planned(shown),
            available=() if self.panel.members else tuple(client for client in Client if client.key is not None),
            each=workload(shown),
            settles=tuple(attribute.label.casefold() for attribute in Attribute if attribute in shown.coverage.settled),
            lacking=(
                *((f"{shown.medium.judges} judges, each a person or a model of its own, and {self.panel.independent} named",) if 0 < self.panel.independent < shown.medium.judges else ()),
                *lacking,
            ),
        )

    def draws(self, row: Prepared | Comparison, /) -> bool:
        """Whether a machine has to draw for it: nobody has yet, or pictures somebody is still to be asked about are gone."""
        match row:
            case Prepared(kept=None, drawings=drawings):
                return bool(drawings)
            case Prepared(shown=shown, whole=False, drawings=drawings) if drawings:
                return any(usage.questions > 0 for usage in self.panel.planned(shown).values())
            case _:
                return False

    # --- [GRADES]

    async def graded(self, row: Prepared | Comparison, machine: Outcome[Renderer | None], /) -> Outcome[Grade | Measurement]:
        """Takes one comparison to its grade: drawn where it has to be, kept, judged and recorded."""
        match row, machine:
            case Comparison() as shown, _:
                return await self.judged(shown)
            case Prepared(kept=Comparison() as shown), _ if not self.draws(row):
                return await self.judged(shown)
            case Prepared(drawings=drawings), Error(faults) if drawings:
                return Error(faults)
            case Prepared() as held, Ok(Renderer() as renderer):
                drawn, finish = completed(await gathered(*starmap(renderer.drawn, held.drawings.values()))), held.completed
            case Prepared() as held, _:
                drawn, finish = Ok(()), held.completed
        match await to_thread.run_sync(drawn.bind, finish):
            case Ok(comparison):
                return await self.judged(comparison)
            case Error(faults):
                return Error(faults)

    async def judged(self, comparison: Comparison, /) -> Outcome[Grade | Measurement]:
        """Asks the judges what they have not answered yet and records the grade, or says without a judge how far the numbers stand apart."""
        match self.panel.members:
            case ():
                return Ok(Measurement.of(comparison, f"mahak --study {self.call} --judge NAME"))
            case _:
                return await to_thread.run_sync(self.settled, comparison, await consulted(comparison, self.panel))

    def settled(self, comparison: Comparison, judgments: tuple[Judgment, ...], /) -> Outcome[Grade]:
        """Records a grade unless the study already gave the same one."""

        def kept(own: Grade, /) -> Outcome[Grade]:
            match next((earlier for earlier in reversed(self.history) if earlier.study == own.study and earlier.digest == own.digest), None):
                case Grade(at=at) as prior if prior == msgspec.structs.replace(own, at=at):
                    return Ok(prior)
                case _:
                    return appended(self.record, own)

        return grade(comparison, judgments, self.history, at=datetime.now(UTC)).bind(kept)

    # --- [RUNS]

    def alone(self, name: str, step: Callable[[], Awaitable[Outcome[Grade | Measurement]]], /) -> Callable[[], Awaitable[tuple[str, Outcome[Grade | Measurement]]]]:
        """Sets one comparison apart from the others, so that whatever stops it stops nothing else."""

        async def run() -> tuple[str, Outcome[Grade | Measurement]]:
            try:
                outcome = await step()
            except Exception as error:  # ruff: ignore[catch-exception-or-base-exception]
                outcome = Error(_defect(name, error))
            return name, outcome.map_error(lambda faults: self.halted(owned(name, faults)))

        return run

    def halted(self, faults: Faults, /) -> Faults:
        """Ends what keeps a comparison from its grade with what to type once that is mended."""
        return _followed(faults, f"Once that is mended, `mahak --study {self.call}` goes on with it")

    def opening(self, plans: tuple[Plan, ...], /) -> tuple[str, ...]:
        """Says before anything is drawn or anybody is asked what a run will do and what its judges will get, nothing where no comparison reads."""
        drawn = sum(plan.drawn for plan in plans)
        lines = (f"{self.study.name} in {self.home}: {len(plans)} comparison{'' if len(plans) == 1 else 's'}, {drawn} picture{'' if drawn == 1 else 's'} to draw", *_asking(plans))
        return lines if plans else ()


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [COMMAND]


async def compare(
    *candidates: str, settings: Settings = Settings(), study: str | None = None, plan: bool = False, record: Path | None = None, machines: Machines | None = None, folders: Folders
) -> AsyncGenerator[Outcome[Grade | Calibration | Plan | Measurement]]:
    """Compare made things with real ones, have judges grade both without their names, and record each grade.

    Nobody is asked without `--judge`. A run then prints how far the numbers of both stand apart and what each judge would get.
    The same command, or `--study` with the name it printed, goes on where a run stopped. `mahak` alone lists the latest
    grade of each subject and what each judge's scale is worth.

    Args:
        candidates: Pictures, clips, folders holding the pictures or maps of one thing, capture manifests, comparison lists, titles of the library, presets or design JSON. `list.json#name` is one row, `wall.jpg#0.8` a picture 0.8 m across.
        settings: What the study compares by.
        study: Name of the study, or its folder where somebody sent it. A name already used goes on with what it compares and with its judges, and each option typed beside it takes the place of its own.
        plan: Say what each candidate is read as, what will be drawn and what a complete grade lacks, and stop there.
        record: File each grade is added to and read from, beside `grades.jsonl` in the state folder.
        machines: What draws.
        folders: Folders the grades, the studies and drawn views lie in.

    Yields:
        Each grade as it is reached, or in one line what keeps a comparison from it while the others go on.
    """
    own = folders.state / "grades.jsonl"
    read = recorded(own) if record is None else combined(recorded(own), recorded(record)).map(lambda held, others: (*held, *others))
    match candidates, study:
        case (), None:
            for line in _listed(read, own):
                yield line
            return
        case _:
            home, call = _called(folders.state / "studies", study, candidates, settings.reference)

    def seated(history: tuple[Grade, ...], opened: Study, /) -> Outcome[Round]:
        seats = Panel.of(opened.settings.judge).map_error(lambda faults: _followed(faults, "`--judge` names others in their place"))
        return seats.map(lambda panel: Round(study=opened, home=home, call=call, panel=panel, history=history, record=record or own, cache=folders.cache))

    def saved(held: Round, /) -> Outcome[Round]:
        return Ok(held) if plan else Study.file(home).write(held.study).map(lambda _: held)

    match combined(read, Study.opened(home, candidates, settings, called=study is not None)).bind(seated).bind(saved):
        case Error(stopped):
            yield Error(stopped)
            return
        case Ok(run):
            to_thread.current_default_thread_limiter().total_tokens = READERS

    rows, refused = await run.prepared()
    plans = tuple(foreseen for _, foreseen in rows)
    for faults in refused:
        yield Error(faults if plan else run.halted(faults))
    sys.stderr.writelines(f"{line}\n" for line in run.opening(plans))
    if plan:
        for foreseen in plans:
            yield Ok(foreseen)
        return

    machine = await (machines or Machines()).opened(folders.cache) if any(run.draws(row) for row, _ in rows) else Ok(None)
    left: list[str] = []
    async with finished(run.alone(foreseen.subject, partial(run.graded, row, machine)) for row, foreseen in rows) as results:
        async for name, outcome in results:
            left.extend((name,) if _unanswered(outcome) else ())
            yield outcome  # ruff: ignore[yield-in-context-manager-in-async-generator]
    sys.stderr.writelines(f"`mahak --study {call}` goes on with {names}\n" for names in (", ".join(left),) if names)


# --- [LINES]


def _listed(history: Outcome[tuple[Grade, ...]], file: Path, /) -> tuple[Outcome[Grade | Calibration], ...]:
    """The latest grade of each subject and the scale of each judge, or how to come by one."""
    match history:
        case Error(faults):
            return (Error(faults),)
        case Ok(()):
            return (Error(Fault.of(Reason.ABSENT, file, "Compare with `mahak CANDIDATE --reference REFERENCE`", member="grade")),)
        case Ok(held):
            return tuple(map(Ok, (*(msgspec.convert(grade, Listed, from_attributes=True) for grade in standing(held)), *scales(held).values())))


def _asking(plans: tuple[Plan, ...], /) -> tuple[str, ...]:
    """Says who is asked how much over some comparisons, or what asking somebody would take."""

    def load(usages: Iterable[Usage], /) -> str:
        total = sum(usages, Usage())
        return f"{total.questions} questions with {total.pictures} pictures" if total.questions else "nothing left to ask"

    asked = grouped(held for plan in plans for held in plan.judges.items())
    available = dict.fromkeys(client for plan in plans for client in plan.available)
    return tuple(f"{judge}: {load(usages)}" for judge, usages in asked.items()) or (
        f"nobody is asked without --judge: {' or '.join((*available, 'anyone you name'))} would get {load(plan.each for plan in plans)}",
    )


def _followed(faults: Faults, advice: str, /) -> Faults:
    """Ends some faults with what to do next."""

    def ended(fault: Fault, /) -> Fault:
        return msgspec.structs.replace(fault, cause=advice if fault.cause is None else f"{str(fault.cause).rstrip('. ')}. {advice}")

    first, *rest = (ended(fault) if at == len(faults) else fault for at, fault in enumerate(faults, 1))
    return first, *rest


def _defect(name: str, error: Exception, /) -> Faults:
    """Names the comparison a defect stopped, and leaves its trace in the log."""
    structlog.get_logger(__name__).error("Comparison stopped", subject=name, exc_info=error)
    return Fault.of(Reason.FAILED, name, repr(error))


def _unanswered(outcome: Outcome[Grade | Measurement], /) -> bool:
    """Whether another run can bring a comparison further: it was stopped, or a judge still has questions to answer."""
    match outcome:
        case Ok(Grade(judges=judges)):
            return any(scores.lacking for scores in judges.values())
        case Ok(_):
            return False
        case Error(_):
            return True


# --- [WORDS]


def _called(studies: Path, study: str | None, candidates: tuple[str, ...], reference: str | None, /) -> tuple[Path, str]:
    """Finds the folder of a study and what calls it again: a name in the state folder, a folder by its path or, where nobody names one, a name every run of the same words comes back to."""
    match study:
        case str() if len(Path(study).parts) > 1 or Study.file(Path(study)).path.is_file():
            home = Path(study).expanduser().resolve()
            return home, shlex.quote(spelled(home))
        case str():
            return studies / study, shlex.quote(study)
        case None:
            words = tuple(map(_lasting, candidates))
            first = Path(words[0].partition("#")[0])
            title = re.sub(r"[^\w+.]+", "-", first.parent.name if first.name == LIST else first.stem).strip("-.")[:40]
            name = "-".join(filter(None, (title, named(words, None if reference is None else _lasting(reference))[:6])))
            return studies / name, name


def _lasting(word: str, /) -> str:
    """Spells a word that names a file so that it names it from any folder, with the row or the size behind it."""
    place, mark, said = (word, "", "") if Path(word).expanduser().exists() else word.partition("#")
    path = Path(place).expanduser()
    return f"{spelled(path.resolve())}{mark}{said}" if path.exists() else word


def _placed(folder: Path, /) -> Path:
    return Path(spelled(folder.expanduser().resolve()))


def _over[S: (Settings, Sources)](held: S, typed: S, /) -> S:
    """Lays the options typed over those a study holds."""
    plain = type(typed)()
    stated = {option.name: value for option in fields(typed) if (value := getattr(typed, option.name)) != getattr(plain, option.name)}
    return replace(held, **{name: _over(getattr(held, name), value) if isinstance(value, Sources) else value for name, value in stated.items()})
