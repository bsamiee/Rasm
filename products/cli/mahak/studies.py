"""Studies: comparisons kept by a name, each taken from the words that name its sides to a recorded grade."""

from collections import ChainMap
from collections.abc import AsyncGenerator, Awaitable, Callable, Mapping
import copy
from dataclasses import dataclass, field, fields, replace
from datetime import datetime, UTC
from functools import partial
from itertools import starmap
from pathlib import Path
import re
import shlex
import sys
from typing import Annotated, override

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
from rasm.mahak.grades.decisions import Decision
from rasm.mahak.grades.record import appended, Grade, recorded, scales, standing
from rasm.mahak.judging.judges import Client, Judge, panel
from rasm.mahak.judging.panels import consulted, workload
from rasm.mahak.judging.responses import Judgment, Usage
from rasm.mahak.judging.sessions import Questions
from rasm.mahak.rendering.settings import DRAWING, Machines, Sources
from rasm.mahak.rendering.workers import Renderer
from rasm.mahak.rubric.attributes import Attribute
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.catalog import LIST, owned, spelled, Subject
from rasm.mahak.tasks import finished, gathered
from rasm.mahak.views.frames import Side
from rasm.mahak.views.lights import Light
from rasm.mahak.views.shots import View
from rasm.records.faults import combined, completed, Fault, Faults, Outcome, Reason
from rasm.records.files import RecordFile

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

    `pairs` says which file stands beside which. `judges` holds what each judge still has to be asked, `available` the services that could be asked where nobody is, and `each` all that any one judge gets.
    """

    subject: str
    medium: Medium
    candidate: str
    reference: str = ""
    captured: int = 0
    drawn: int = 0
    pairs: tuple[str, ...] = ()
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
            *(f"beside: {pair}" for pair in self.pairs),
            *(f"{judge}: {_load(usage)}" for judge, usage in self.judges.items()),
            f"settles: {', '.join(self.settles) or 'nothing'}",
            *(f"lacks: {item}" for item in self.lacking),
        ))


class Round(msgspec.Struct, frozen=True, kw_only=True):
    """One run of a study: its folder and how it is called again, its judges, the grades given so far, the records the next go to and the cache of drawn views.

    A comparison whose pictures are not on this machine takes part as the account the study holds of it, in place of the sides it was made from.
    """

    study: Study
    home: Path
    call: str
    judges: tuple[Judge, ...]
    history: tuple[Grade, ...]
    records: tuple[Path, ...]
    cache: Path

    # --- [PLANS]

    async def prepared(self) -> tuple[tuple[tuple[Prepared | Comparison, Plan], ...], tuple[Faults, ...]]:
        """Reads both sides of each comparison and plans what is left to do for it.

        Returns:
            Every comparison that can go on with its plan, and the faults of the rest.
        """
        settings = self.study.settings
        catalog = settings.sources.catalog(self.cache, medium=settings.medium, width=settings.width, rate=settings.rate)
        read = await gathered(*(to_thread.run_sync(catalog.subjects, word) for word in self.study.candidates))
        found = tuple((word, outcome) for word, outcomes in zip(self.study.candidates, read, strict=True) for outcome in outcomes)
        subjects = {outcome.ok.word: outcome.ok for _, outcome in found if isinstance(outcome, Ok)}

        files = sorted(self.home.glob("comparisons/*/comparison.json"), key=lambda file: file.stat().st_mtime)
        accounts = {outcome.ok.word: copy.replace(outcome.ok, home=str(self.home)) for file in files if isinstance(outcome := Comparison.account(file.parent).read(), Ok)}

        def foreseen(subject: Subject, /) -> Outcome[tuple[Prepared | Comparison, Plan]]:
            views, lights = frozenset(settings.view or View), frozenset(settings.light or Light)
            stated = partial(prepared, study=self.study.name, home=self.home, seed=settings.seed, thickness=settings.thickness, views=views, lights=lights, pixels=settings.pixels)
            read = opposed(catalog, subject, settings.reference).bind(lambda held: stated(*held, library))
            return read.map(lambda row: _resumed(row, accounts.get(subject.word))).map(lambda row: (row, self.planned(row)))

        with settings.sources.snapshot() as library:
            ready = tuple(zip(subjects, await gathered(*(_apart(subject.name, partial(to_thread.run_sync, foreseen, subject)) for subject in subjects.values())), strict=True))
        rows = {word: outcome.ok for word, outcome in ready if isinstance(outcome, Ok)}
        refused = tuple((word, outcome.error) for word, outcome in (*found, *ready) if isinstance(outcome, Error))
        lost = tuple(own for word, own in accounts.items() if word not in rows and any(word == other or word.startswith((f"{other}#", f"{other}/")) for other, _ in refused))
        return (*rows.values(), *((own, self.planned(own)) for own in lost)), tuple({tuple(fault.message for fault in faults): faults for _, faults in refused}.values())

    def planned(self, row: Prepared | Comparison, /) -> Plan:
        """Says what is known of a comparison, what is left to draw of it and what is left to ask."""
        match row:
            case Prepared(candidate=candidate, reference=reference, shown=shown, lacking=lacking):
                sides = candidate.source.description, "" if reference is None else reference.source.description
                captured = sum(len(held.frames) for held in row.captured.values())
                drawn = sum(len(window.frames) for _, windows in row.drawings.values() for window in windows) if self.draws(row) else 0
            case shown:
                sides, captured, drawn, lacking = ("as this study showed it, its pictures not being on this machine", ""), 0, 0, shown.lacking
        left, independent = {judge.name: workload((shown,), judge) for judge in self.judges}, len({judge.model.casefold() for judge in self.judges})
        return Plan(
            subject=shown.subject,
            medium=shown.medium,
            candidate=sides[0],
            reference=sides[1],
            captured=captured,
            drawn=drawn,
            pairs=shown.beside,
            judges=left,
            available=self.available,
            each=workload((shown,)),
            settles=tuple(attribute.label.casefold() for attribute in Attribute if attribute in shown.coverage.settled),
            lacking=(
                *((f"{shown.medium.judges} judges, each a person or a model of its own, and {independent} named",) if 0 < independent < shown.medium.judges else ()),
                *self.unable(left),
                *lacking,
            ),
        )

    @property
    def available(self) -> tuple[str, ...]:
        """The services that could be asked where nobody is."""
        return () if self.judges else tuple(client for client in Client if client.key)

    def unable(self, left: Mapping[str, Usage], /) -> tuple[str, ...]:
        """Says why judges with questions left cannot be asked."""
        return tuple(fault.message for judge in self.judges if left[judge.name].questions for faults in judge.closed for fault in faults)

    def opening(self, rows: tuple[tuple[Prepared | Comparison, Plan], ...], /) -> tuple[str, ...]:
        """Says before anything is drawn or anybody is asked what a run will do and what its judges will get, nothing where no comparison reads."""
        drawn, shown = sum(plan.drawn for _, plan in rows), tuple(row.shown if isinstance(row, Prepared) else row for row, _ in rows)
        left = {judge.name: workload(shown, judge) for judge in self.judges}
        nobody = f"nobody is asked without --judge: {' or '.join((*self.available, 'anyone you name'))} would get {_load(workload(shown))}"
        lines = (
            f"{self.study.name} in {self.home}: {len(rows)} comparison{'' if len(rows) == 1 else 's'}, {drawn} picture{'' if drawn == 1 else 's'} to draw",
            *(tuple(f"{judge}: {_load(usage)}" for judge, usage in left.items()) or (nobody,)),
            *self.unable(left),
        )
        return lines if rows else ()

    # --- [GRADES]

    def draws(self, row: Prepared | Comparison, /) -> bool:
        """Whether a machine has to draw for it: nobody has yet, or pictures somebody is still to be asked about are gone."""
        match row:
            case Prepared(drawings=drawings) if drawings:
                return row.kept is None or (not row.whole and any(workload((row.kept,), judge).questions for judge in self.judges))
            case _:
                return False

    async def graded(self, row: Prepared | Comparison, machine: Outcome[Renderer | None], /) -> Outcome[Grade | Measurement]:
        """Takes one comparison to its grade: drawn where it has to be, kept, judged and recorded, or measured alone where nobody judges."""
        match row, machine:
            case Comparison(), _:
                return await self.judged(row)
            case Prepared(kept=Comparison() as kept), _ if not self.draws(row):
                return await self.judged(kept)
            case Prepared(drawings=drawings), Error(faults) if drawings:
                return Error(faults)
            case Prepared(drawings=drawings), Ok(Renderer() as renderer):
                drawn = completed(await gathered(*starmap(renderer.drawn, drawings.values())))
            case _:
                drawn = Ok(())
        return await (await to_thread.run_sync(drawn.bind, row.completed)).abind(self.judged)

    async def judged(self, comparison: Comparison, /) -> Outcome[Grade | Measurement]:
        """Asks the judges what they have not answered yet and records the grade, or says without a judge how far the numbers stand apart."""
        if not self.judges:
            return Ok(Measurement.of(comparison, f"mahak --study {self.call} --judge NAME"))
        return await to_thread.run_sync(self.settled, comparison, await consulted(comparison, self.judges))

    def settled(self, comparison: Comparison, judgments: tuple[Judgment, ...], /) -> Outcome[Grade]:
        """Records a grade unless the study already gave the same one."""
        own = Decision(comparison=comparison, judgments=judgments, history=self.history).grade(datetime.now(UTC))
        match next((earlier for earlier in reversed(self.history) if (earlier.study, earlier.digest) == (own.study, own.digest)), None):
            case Grade(at=at) as prior if prior == copy.replace(own, at=at):
                return Ok(prior)
            case _:
                return appended(own, *self.records)

    def halted(self, faults: Faults, /) -> Faults:
        """Ends what keeps a comparison from its grade with what to type once that is mended."""
        return _followed(faults, f"Once that is mended, `mahak --study {self.call}` goes on with it")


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
        candidates: Pictures, clips, folders holding the pictures or maps of one thing, capture manifests, comparison lists, titles of the library, presets or design JSON.
            `stone#granite` is one row of a list, and `oak.jpg#80cm,photograph,raking` says what a person knows of a picture: its length across, what it is, its light, its view, and `pieces` where each picture of a folder shows another piece.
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
    given = record or own
    if not candidates and study is None:
        match recorded(own, given):
            case Ok(()):
                yield Error(Fault.of(Reason.ABSENT, own, "Compare with `mahak CANDIDATE --reference REFERENCE`", member="grade"))
            case Ok(held):
                for line in (*standing(held), *scales(held).values()):
                    yield Ok(line)
            case Error(faults):
                yield Error(faults)
        return
    home, call = _called(folders.state / "studies", study, candidates, settings.reference)
    beside = home / "grades.jsonl"

    def seated(history: tuple[Grade, ...], opened: Study, /) -> Outcome[Round]:
        judges = panel(opened.settings.judge, home).map_error(lambda faults: _followed(faults, "`--judge` names others in their place"))
        saved = judges.bind(lambda held: Ok(held) if plan else Study.file(home).write(opened).map(lambda _: held))
        return saved.map(lambda held: Round(study=opened, home=home, call=call, judges=held, history=history, records=(given, beside), cache=folders.cache))

    match combined(recorded(own, given, beside), Study.opened(home, candidates, settings, called=study is not None)).bind(seated):
        case Error(stopped):
            yield Error(stopped)
            return
        case Ok(run):
            to_thread.current_default_thread_limiter().total_tokens = 8

    rows, refused = await run.prepared()
    for faults in refused:
        yield Error(faults if plan else run.halted(faults))
    sys.stderr.writelines(f"{line}\n" for line in run.opening(rows))
    if plan:
        for _, foreseen in rows:
            yield Ok(foreseen)
        return

    machine = await (machines or Machines()).opened(folders.cache) if any(run.draws(row) for row, _ in rows) else Ok(None)

    async def reached(row: Prepared | Comparison, name: str, /) -> tuple[str, Outcome[Grade | Measurement]]:
        return name, (await _apart(name, partial(run.graded, row, machine))).map_error(run.halted)

    left: list[str] = []
    async with finished(partial(reached, row, foreseen.subject) for row, foreseen in rows) as results:
        async for name, outcome in results:
            waits = any(scores.lacking for scores in outcome.ok.judges.values()) if isinstance(outcome, Ok) and isinstance(outcome.ok, Grade) else isinstance(outcome, Error)
            left.extend((name,) if waits else ())
            yield outcome  # ruff: ignore[yield-in-context-manager-in-async-generator]
    sys.stderr.writelines(f"`mahak --study {call}` goes on with {names}\n" for names in (", ".join(left),) if names)


# --- [ACCOUNTS]


def _resumed(row: Prepared, held: Comparison | None, /) -> Prepared:
    """Goes on with what a study showed before while both sides are still the same things, though this version of the program plans or draws them another way, so that no answer is lost to it.

    Captured files have to be the same and stated the same, and a drawn side made of the same files, or of the same
    design at the same revision. What a judge sees also has to be on this machine, as another drawing is another picture.

    Returns:
        The row over the account the study holds, with nothing left to draw, or the row as it was planned anew.
    """
    now, made = row.comparison, {side: drawing.provenance for (side, _), (drawing, _) in reversed(row.drawings.items())}

    def stated(comparison: Comparison, /) -> tuple[object, ...]:
        return comparison.medium, comparison.seed, comparison.thickness, comparison.anchor, comparison.sources.keys()

    def shown(comparison: Comparison, /) -> frozenset[object]:
        return frozenset((frame.file, frame.columns, frame.rows) if frame.side in made else copy.replace(frame, gain=1.0) for frame in comparison.frames if not frame.crop)

    def same(side: Side, own: Comparison, /) -> bool:
        origins = tuple((origin.input, origin.revision) for origin in (made.get(side), own.origins[side]) if origin is not None and origin.revision)
        return own.sources[side] == now.sources[side] or (len(origins) == len(Side) and origins[0] == origins[1])

    if row.kept is not None or held is None or stated(held) != stated(now) or not shown(now) <= shown(held) or not all(same(side, held) for side in now.sources):
        return row
    origins = {**held.origins, **{side: now.origins[side] for side in row.captured}}
    kept = copy.replace(
        held, subject=now.subject, families=now.families, missing=now.missing, origins=origins, rasters={**held.rasters, **ChainMap(*(evidence.rasters for evidence in row.captured.values()))}
    )
    seen = all(path.is_file() for session in Questions.of(kept).blind for path in session.files(Path(kept.home) / "pictures").values())
    resumed = copy.replace(row, comparison=kept, kept=kept, drawings={})
    return resumed if seen or resumed.whole else row


# --- [LINES]


def _load(usage: Usage, /) -> str:
    """Says how much is left to ask."""
    return f"{usage.questions} questions with {usage.pictures} pictures" if usage.questions else "nothing left to ask"


def _followed(faults: Faults, advice: str, /) -> Faults:
    """Ends some faults with what to do next."""
    *most, last = faults
    first, *rest = *most, copy.replace(last, cause=advice if last.cause is None else f"{str(last.cause).rstrip('. ')}. {advice}")
    return first, *rest


async def _apart[T](name: str, step: Callable[[], Awaitable[Outcome[T]]], /) -> Outcome[T]:
    """Runs a step of one comparison so that whatever stops it stops no other, a defect leaving its trace in the log."""
    try:
        outcome = await step()
    except Exception as error:  # ruff: ignore[catch-exception-or-base-exception]
        structlog.get_logger(__name__).error("Comparison stopped", subject=name, exc_info=error)
        outcome = Error(Fault.of(Reason.FAILED, name, repr(error)))
    return outcome.map_error(partial(owned, name))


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
