"""Studies: comparisons kept by a name, each taken from the words that name its sides to a recorded grade."""

from collections.abc import AsyncGenerator, Awaitable, Callable, Mapping
import copy
from dataclasses import dataclass, fields, replace
from datetime import datetime, UTC
from functools import partial
from itertools import starmap
from pathlib import Path
import re
import shlex
import sys
from typing import Annotated, override

from anyio import functools, to_thread
from cyclopts import Parameter, Token
from cyclopts.types import PositiveFloat
from expression import Error, Ok, Option
import msgspec
import structlog

from rasm.cli.folders import Folders
from rasm.mahak.comparisons.comparison import Comparison, named
from rasm.mahak.comparisons.preparation import Prepared, prepared
from rasm.mahak.grades.calibration import Calibration
from rasm.mahak.grades.decisions import Decision
from rasm.mahak.grades.record import appended, Grade, recorded, scales, standing
from rasm.mahak.judging.judges import Client, Judge, panel
from rasm.mahak.judging.panels import consulted, workload
from rasm.mahak.judging.responses import Usage
from rasm.mahak.judging.sessions import questions
from rasm.mahak.rendering.drawings import Drawing
from rasm.mahak.rendering.settings import Machines, Selection, Sources
from rasm.mahak.rendering.shaders import Shaders
from rasm.mahak.rendering.workers import Renderer
from rasm.mahak.rubric.attributes import Attribute
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.catalog import lasting, LIST, owned, spelled
from rasm.mahak.subjects.sources import Evidence, Subject
from rasm.mahak.tasks import finished, gathered
from rasm.mahak.views.frames import Side
from rasm.mahak.views.windows import Window
from rasm.records.faults import combined, completed, Fault, Faults, Outcome, Reason
from rasm.records.files import RecordFile

# --- [TYPES] ----------------------------------------------------------------------------

# --- [OPTIONS]


class Typed(tuple[str, ...]):
    """Judges named on the command line. Those of a variable or a settings file come as a plain tuple, which a study with judges of its own leaves out."""

    __slots__ = ()


def _judges(_kind: object, tokens: tuple[Token, ...], /) -> tuple[str, ...]:
    return (Typed if any(token.source == "cli" for token in tokens) else tuple)(token.value for token in tokens)


def _word(_kind: object, tokens: tuple[Token, ...], /) -> str:
    return lasting(tokens[0].value)


@Parameter(name="*")
@dataclass(frozen=True, slots=True, kw_only=True)
class Settings(Selection):
    """What a study compares by, kept beside its answers so that its name alone resumes it."""

    reference: Annotated[str | None, Parameter(converter=_word, help="What every candidate stands beside, in place of what each names itself.")] = None
    medium: Annotated[Medium | None, Parameter(help="What loose pictures are graded as.")] = None
    width: Annotated[PositiveFloat | None, Parameter(help="Meters across that pictures and map sets span where neither their word nor their file says, ahead of what a camera or scanner notes.")] = (
        None
    )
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


# --- [STUDIES]


class Study(msgspec.Struct, frozen=True, kw_only=True):
    """What a study compares, by words that name it from any folder, and its options. Its answers and accounts lie beside this record."""

    name: str
    candidates: tuple[str, ...]
    settings: Settings
    sources: Sources

    @staticmethod
    def file(home: Path, /) -> "RecordFile[Study]":
        """The record in the folder of a study."""
        return RecordFile(path=home / "study.json", decoder=msgspec.json.Decoder(Study, dec_hook=lambda kind, text: kind(text)), encoder=lambda study: msgspec.json.encode(study, enc_hook=str))

    def opened(self, home: Path, /, *, called: bool) -> "Outcome[Study]":
        """Goes on with the study a folder holds, or begins this one.

        Candidates state what it compares anew. Without them it goes on with those it holds, and every option typed
        takes the place of its own. Judges it was opened with stay in a study `called` by its name until others are typed.

        Returns:
            Study, or `ABSENT` where none is held and no candidate says what to compare.
        """
        judge = self.settings.judge

        def joined(found: Option[Study], /) -> Outcome[Study]:
            held = found.default_value(self)
            settings, sources = (self.settings, self.sources) if self.candidates else (_over(held.settings, self.settings), _over(held.sources, self.sources))
            judges = judge if isinstance(judge, Typed) or not called else held.settings.judge or judge
            study = Study(name=held.name, candidates=self.candidates or held.candidates, settings=replace(settings, judge=(*judges,)), sources=sources)
            near = ", ".join(sorted(file.parent.name for file in home.parent.glob("*/study.json")))
            return Ok(study) if study.candidates else Error(Fault.of(Reason.ABSENT, home.parent, f"It holds {near}" if near else None, member=f"study {home.name}"))

        return self.file(home).found().bind(joined)


class Plan(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """One comparison before anything is drawn: what both words were read as, how many pictures each side brings, which attributes they settle and what keeps the grade from being complete.

    `pairs` says which file stands beside which. `judges` holds what each judge still has to be asked and `each` all that any one judge gets.
    """

    subject: str
    medium: Medium
    candidate: str
    reference: str = ""
    captured: int = 0
    drawn: int = 0
    pairs: tuple[str, ...] = ()
    judges: Mapping[str, Usage] = {}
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
            *(f"{judge}: {usage}" for judge, usage in self.judges.items()),
            f"settles: {', '.join(self.settles) or 'nothing'}",
            *(f"lacks: {item}" for item in self.lacking),
        ))


class Round(msgspec.Struct, frozen=True, kw_only=True):
    """One run of a study: its folder, the accounts it holds, the latest first, its judges, the grades given before and the records the next go to, the cache of drawn views and what opens the machine that draws them.

    Each comparison is `Prepared` until its pictures are there, a `Comparison` until its judges were asked, then a
    `Decision` and at last a `Grade`.
    """

    study: Study
    home: Path
    accounts: tuple[Comparison, ...]
    judges: tuple[Judge, ...]
    history: tuple[Grade, ...]
    records: tuple[Path, ...]
    cache: Path
    machine: Callable[[], Awaitable[Outcome[Renderer]]]

    # --- [PLANS]

    async def planned(self) -> tuple[tuple[tuple[Plan, Comparison | Prepared], ...], tuple[Faults, ...]]:
        """Plans what is left to do for every comparison that can go on, one whose pictures are not on this machine from the account the study holds of it, and gives the faults of the rest."""
        settings, words = self.study.settings, self.study.candidates
        catalog = self.study.sources.catalog(self.cache, medium=settings.medium, width=settings.width, rate=settings.rate)

        def foreseen(library: Outcome[Shaders], subject: Subject, /) -> Outcome[tuple[Plan, Comparison | Prepared]]:
            return prepared(catalog, subject, library, settings, study=self.study.name, home=self.home, reference=settings.reference).map(self.resumed)

        async def reached(library: Outcome[Shaders], word: str, found: Outcome[Subject], /) -> tuple[str, Outcome[tuple[Plan, Comparison | Prepared]]]:
            step = await found.abind(lambda subject: _apart(subject.name, partial(to_thread.run_sync, foreseen, library, subject)))
            return found.map(lambda subject: subject.word).default_value(word), step

        read = await gathered(*(to_thread.run_sync(catalog.subjects, word) for word in words))
        with self.study.sources.snapshot() as library:
            steps = await gathered(*(reached(library, word, found) for word, several in zip(words, read, strict=True) for found in several))
        rows = {word: outcome.ok for word, outcome in steps if isinstance(outcome, Ok)}
        refused = tuple((word, outcome.error) for word, outcome in steps if isinstance(outcome, Error))
        lost = {own.word: own for own in reversed(self.accounts) if own.word not in rows and any(f"{own.word}#".startswith((f"{word}#", f"{word}/")) for word, _ in refused)}
        unread = {Side.CANDIDATE: "as this study showed it, its pictures not being on this machine"}
        return (*rows.values(), *((self.plan(own, unread, own.lacking), own) for own in lost.values())), tuple({tuple(fault.message for fault in faults): faults for _, faults in refused}.values())

    def resumed(self, row: Prepared, /) -> tuple[Plan, Comparison | Prepared]:
        """Goes on with the account the study holds of the same thing, where it can, under a plan of what is left to do.

        Returns:
            The account once nobody has a question left or all its pictures are on this machine. Where some are gone, it
            serves as long as the study holds those a judge is still to see and this version of the program would draw
            others, since another drawing is another picture. Else the comparison is prepared anew.
        """

        def holds(own: Comparison, /) -> bool:
            waiting = tuple(session for judge in self.judges for session in questions(own) if not judge.answered(session))
            gone = {source for source, file in own.rasters.items() if not Path(file).is_file()}
            kept = all(path.is_file() for session in waiting for path in session.files(self.home).values())
            return not (waiting and gone) or (kept and not gone <= row.comparison.rasters.keys())

        step = next(filter(holds, (row.resumed(own) for own in self.accounts if own.digest == row.comparison.digest)), row)
        return self.plan(step, row.described, row.lacking, captured=sum(len(own.frames) for own in row.captured.values())), step

    def plan(self, step: Comparison | Prepared, described: Mapping[Side, str], lacking: tuple[str, ...], /, *, captured: int = 0) -> Plan:
        """Says what is known of a comparison, what is left to draw of its sides and what is left to ask."""
        match step:
            case Prepared(comparison=shown):
                drawn = sum(len(window.frames) for _, windows in step.drawings.values() for window in windows)
            case shown:
                drawn = 0
        left, independent = {judge.name: workload((shown,), judge.answered) for judge in self.judges}, len({judge.model.casefold() for judge in self.judges})
        return Plan(
            subject=shown.subject,
            medium=shown.medium,
            candidate=described[Side.CANDIDATE],
            reference=described.get(Side.REFERENCE, ""),
            captured=captured,
            drawn=drawn,
            pairs=shown.beside,
            judges=left,
            each=workload((shown,)),
            settles=tuple(attribute.label.casefold() for attribute in Attribute if attribute in shown.coverage.settled),
            lacking=(
                *((f"{shown.medium.judges} judges, each a person or a model of its own, and {independent} named",) if 0 < independent < shown.medium.judges else ()),
                *self.unable(left),
                *lacking,
            ),
        )

    def unable(self, left: Mapping[str, Usage], /) -> tuple[str, ...]:
        """Says why judges with questions left cannot be asked."""
        return tuple(fault.message for judge in self.judges if left[judge.name].questions for faults in judge.closed for fault in faults)

    def opening(self, rows: tuple[tuple[Plan, Comparison | Prepared], ...], /) -> tuple[str, ...]:
        """Says before anything is drawn or anybody is asked what a run will do and what its judges will get."""
        drawn, shown = sum(plan.drawn for plan, _ in rows), tuple(step.comparison if isinstance(step, Prepared) else step for _, step in rows)
        left = {judge.name: workload(shown, judge.answered) for judge in self.judges}
        nobody = f"nobody is asked without --judge: {' or '.join((*(client for client in Client if client.key), 'anyone you name'))} would get {workload(shown)}"
        return (
            f"{self.study.name} in {self.home}: {len(rows)} comparison{'' if len(rows) == 1 else 's'}, {drawn} picture{'' if drawn == 1 else 's'} to draw",
            *(tuple(f"{judge}: {usage}" for judge, usage in left.items()) or (nobody,)),
            *self.unable(left),
        )

    # --- [GRADES]

    async def graded(self, step: Comparison | Prepared, /) -> Outcome[Grade]:
        """Takes one comparison to its grade: drawn where it has to be, kept, judged and recorded, or given no number and kept nowhere where nobody judges."""

        async def judged(own: Comparison, /) -> Outcome[Grade]:
            decision = Decision(comparison=own, judges=await consulted(own, self.judges), history=self.history)
            return await to_thread.run_sync(self.settled, decision)

        match step:
            case Prepared(drawings=drawings):
                evidence = completed(await gathered(*starmap(self.drawn, drawings.values())))
                return await (await to_thread.run_sync(lambda: evidence.bind(step.completed))).abind(judged)
            case own:
                return await judged(own)

    async def drawn(self, drawing: Drawing, windows: tuple[Window, ...], /) -> Outcome[Evidence]:
        """Has windows of a surface drawn, by a machine opened for the first one."""
        return await (await self.machine()).abind(lambda renderer: renderer.drawn(drawing, windows))

    def settled(self, decision: Decision, /) -> Outcome[Grade]:
        """Records a grade unless the study already gave the same one."""
        own = decision.grade(datetime.now(UTC))
        match tuple(earlier for earlier in self.history if (earlier.study, earlier.digest) == (own.study, own.digest))[-1:]:
            case (Grade(at=at) as earlier,) if earlier == copy.replace(own, at=at):
                return Ok(earlier)
            case _:
                return appended(own, *self.records)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [COMMAND]


async def compare(
    *candidates: Annotated[str, Parameter(converter=_word)],
    settings: Settings = Settings(),
    sources: Sources | None = None,
    study: str | None = None,
    plan: bool = False,
    record: Path | None = None,
    machines: Machines | None = None,
    folders: Folders,
) -> AsyncGenerator[Outcome[Grade | Calibration | Plan]]:
    """Compare made things with real ones, have judges grade both without their names, and record each grade.

    Nobody is asked without `--judge`. A run then prints how far the numbers of both stand apart and what each judge would get.
    The same command, or `--study` with the name it printed, goes on where a run stopped. `mahak` alone lists the latest
    grade of each subject and what each judge's scale is worth.

    Args:
        candidates: Pictures, clips, folders holding the pictures or maps of one thing, capture manifests, comparison lists, titles of the library, presets or design JSON.
            `stone#granite` is one row of a list, and `oak.jpg#80cm,photograph,raking` says what a person knows of a picture: its length across, what it is, its light, its view, and `pieces` where each picture of a folder shows another piece.
        settings: What the study compares by.
        sources: Where a word is looked up.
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
                for line in (*standing(held), *scales(held)):
                    yield Ok(line)
            case Error() as refused:
                yield refused
        return
    home, call = _called(folders.state / "studies", study, candidates, settings.reference)
    beside = home / "grades.jsonl"

    @functools.cache
    async def machine() -> Outcome[Renderer]:
        return await (machines or Machines()).opened(folders.cache)

    def seated(history: tuple[Grade, ...], opened: Study, /) -> Outcome[Round]:
        """Seats the judges. A run without one records nothing, and holds nothing earlier judges gave against a comparison."""
        judges = panel(opened.settings.judge, home).map_error(partial(_followed, "`--judge` names others in their place"))
        saved = judges.bind(lambda held: Ok(held) if plan else Study.file(home).write(opened).map(lambda _: held))
        earlier, records = (history, (given, beside)) if opened.settings.judge else ((), ())
        return saved.map(lambda held: Round(study=opened, home=home, accounts=_accounts(home), judges=held, history=earlier, records=records, cache=folders.cache, machine=machine))

    typed = Study(name=home.name, candidates=candidates, settings=settings, sources=sources or Sources())
    match combined(recorded(own, given, beside), typed.opened(home, called=study is not None)).bind(seated):
        case Error() as stopped:
            yield stopped
            return
        case Ok(run):
            to_thread.current_default_thread_limiter().total_tokens = 8

    halted = partial(_followed, f"Once that is mended, `mahak --study {call}` goes on with it")
    rows, refused = await run.planned()
    for faults in refused:
        yield Error(faults if plan else halted(faults))
    sys.stderr.writelines(f"{line}\n" for line in run.opening(rows) if rows)
    if plan:
        for foreseen, _ in rows:
            yield Ok(foreseen)
        return

    async def reached(name: str, step: Comparison | Prepared, /) -> tuple[str, Outcome[Grade]]:
        return name, (await _apart(name, partial(run.graded, step))).map_error(halted)

    left: list[str] = []
    async with finished(partial(reached, foreseen.subject, step) for foreseen, step in rows) as results:
        async for name, outcome in results:
            left.extend((name,) if isinstance(outcome, Error) or any(judgment.lacking for judgment in outcome.ok.judges.values()) else ())
            yield outcome  # ruff: ignore[yield-in-context-manager-in-async-generator]
    ends = ((left, f"`mahak --study {call}` goes on with {', '.join(left)}"), (rows and not run.judges, f"`mahak --study {call} --judge NAME` has it judged"))
    sys.stderr.writelines(f"{line}\n" for applies, line in ends if applies)


async def _apart[T](name: str, step: Callable[[], Awaitable[Outcome[T]]], /) -> Outcome[T]:
    """Runs a step of one comparison so that whatever stops it stops no other, a defect leaving its trace in the log."""
    try:
        outcome = await step()
    except Exception as error:  # ruff: ignore[catch-exception-or-base-exception]
        structlog.get_logger(__name__).error("Comparison stopped", subject=name, exc_info=error)
        outcome = Error(Fault.of(Reason.FAILED, name, repr(error)))
    return outcome.map_error(partial(owned, name))


def _followed(advice: str, faults: Faults, /) -> Faults:
    """Ends some faults with what to do next."""
    first, *rest = (*faults[:-1], copy.replace(faults[-1], cause=". ".join(filter(None, (str(faults[-1].cause or "").rstrip(". "), advice)))))
    return first, *rest


# --- [WORDS]


def _called(studies: Path, study: str | None, words: tuple[str, ...], reference: str | None, /) -> tuple[Path, str]:
    """Finds the folder of a study and what calls it again: a name in the state folder, a folder by its path or, where nobody names one, a name every run of the same words comes back to."""
    match study:
        case str() if len(Path(study).parts) > 1 or Study.file(Path(study)).path.is_file():
            home = Path(study).expanduser().resolve()
            return home, shlex.quote(spelled(home))
        case str():
            return studies / study, shlex.quote(study)
        case None:
            first = Path(words[0].partition("#")[0])
            title = re.sub(r"[^\w+.]+", "-", first.parent.name if first.name == LIST else first.stem).strip("-.")[:40]
            name = "-".join(filter(None, (title, named(words, reference)[:6])))
            return studies / name, name


def _accounts(home: Path, /) -> tuple[Comparison, ...]:
    """Reads the accounts a study holds of its comparisons, the latest first, without those another version of the program wrote in a form of its own."""
    files = sorted(home.glob("comparisons/*/comparison.json"), key=lambda file: file.stat().st_mtime, reverse=True)
    return tuple(copy.replace(own, home=str(home)) for file in files for own in Comparison.account(file.parent).read().to_option().to_list())


def _over[S: (Settings, Sources)](held: S, typed: S, /) -> S:
    """Lays the options typed over those a study holds."""
    plain = type(typed)()
    return replace(held, **{option.name: value for option in fields(typed) if (value := getattr(typed, option.name)) != getattr(plain, option.name)})
