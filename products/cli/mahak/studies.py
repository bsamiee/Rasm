"""Studies: comparisons kept by a name, each taken from the words that name its sides to a recorded grade."""

from collections.abc import AsyncGenerator, Awaitable, Callable, Collection, Mapping
import copy
from dataclasses import dataclass, fields, replace
from datetime import datetime, UTC
from functools import partial
from itertools import chain
from pathlib import Path
import re
import shlex
import sys
from typing import Annotated, override

from anyio import functools, to_thread
from cyclopts import Parameter
from cyclopts.types import PositiveFloat
from expression import Error, Ok
import msgspec
import structlog

from rasm.cli.folders import Folders
from rasm.cli.tasks import finished, gathered
from rasm.mahak.comparisons import Comparison, content_digest, prepare_comparison, PreparedComparison
from rasm.mahak.grades import Calibration, Decision, Grade, recorded, scales, standing
from rasm.mahak.judging.judges import consult_judges, Judge, Judgment, panel, Provider, Usage
from rasm.mahak.judging.questions import active_messages, questions, Session
from rasm.mahak.options import ConfiguredPath, Machines, Selection, Sources
from rasm.mahak.rendering.workers import Renderer
from rasm.mahak.rubric.attributes import Attribute
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.catalog import COMPARISON_LIST, portable_spec, scope_faults
from rasm.mahak.subjects.sources import portable_path, Subject
from rasm.mahak.views.frames import Side
from rasm.records.faults import combined, completed, Fault, Faults, Outcome, Reason
from rasm.records.files import RecordFile

# --- [TYPES] ----------------------------------------------------------------------------

# --- [OPTIONS]


class Typed(tuple[str, ...]):
    """Judges named on the command line. Those of a variable or a settings file come as a plain tuple, which a study with judges of its own leaves out."""

    __slots__ = ()


@Parameter(name="*")
@dataclass(frozen=True, slots=True, kw_only=True)
class Settings(Selection):
    """What a study compares by, kept beside its answers so that its name alone resumes it."""

    reference: Annotated[str | None, Parameter(converter=lambda _, tokens: portable_spec(tokens[0].value), help="What every candidate stands beside, in place of what each names itself.")] = None
    medium: Annotated[Medium | None, Parameter(help="What loose pictures are graded as.")] = None
    width: Annotated[PositiveFloat | None, Parameter(help="Meters across that pictures and map sets span where neither their word nor file says, ahead of a camera or scanner.")] = None
    rate: Annotated[PositiveFloat | None, Parameter(help="Frames per second for numbered pictures. Consecutive frames of films, effects and interfaces also play by number without a rate.")] = None
    judge: Annotated[
        tuple[str, ...],
        Parameter(
            consume_multiple=True,
            show_default=False,
            converter=lambda _, tokens: (Typed if any(token.source == "cli" for token in tokens) else tuple)(token.value for token in tokens),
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
    materials: str = ""

    @staticmethod
    def file(home: Path, /) -> "RecordFile[Study]":
        """The record in the folder of a study."""
        return RecordFile(path=home / "study.json", decoder=msgspec.json.Decoder(Study, dec_hook=lambda kind, text: kind(text)), encoder=lambda study: msgspec.json.encode(study, enc_hook=str))

    def over(self, held: "Study", /, *, called: bool) -> "Study":
        """Lays what is typed over the study a folder holds, candidates in place of all of it, and judges in place of its own where they are typed or nobody `called` the study by its name.

        It goes on by the library it was drawn by until a source is typed. One a variable names stands in only where it has none.

        Returns:
            The study a run goes on with.
        """

        def laid[S: (Settings, Sources)](typed: S, own: S, /) -> S:
            plain = type(typed)()
            return replace(own, **{option.name: value for option in fields(typed) if (value := getattr(typed, option.name)) != getattr(plain, option.name)})

        named = self.sources.source is not None and not isinstance(self.sources.source, ConfiguredPath)
        typed = self.sources if named or held.sources.source is None else replace(self.sources, source=held.sources.source)
        earlier = replace(held.sources, revision="") if named else held.sources
        settings, sources = (self.settings, typed) if self.candidates else (laid(self.settings, held.settings), laid(typed, earlier))
        judge = self.settings.judge if isinstance(self.settings.judge, Typed) or not called else held.settings.judge or self.settings.judge
        return Study(name=held.name, candidates=self.candidates or held.candidates, settings=replace(settings, judge=(*judge,)), sources=sources, materials="" if named else held.materials)


class Plan(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """One comparison before anything is drawn. `pairs` says which file stands beside which, `judges` what each still has to be asked and `each` all that any one judge gets."""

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
            *self.pairs,
            *(f"{judge}: {usage}" for judge, usage in self.judges.items()),
            f"shows: {', '.join(self.settles) or 'nothing'}",
            *(f"lacks: {item}" for item in self.lacking),
        ))


class Step(msgspec.Struct, frozen=True, kw_only=True):
    """One comparison of a run: its plan, what it shows and, until its pictures are there, what has them drawn."""

    plan: Plan
    shown: Comparison
    pending: PreparedComparison | None = None


class Round(msgspec.Struct, frozen=True, kw_only=True):
    """One run of a study. The `accounts` it holds come the latest first."""

    study: Study
    home: Path
    accounts: tuple[Comparison, ...]
    judges: tuple[Judge, ...]
    history: tuple[Grade, ...]
    records: tuple[Path, ...]
    cache: Path
    machine: Callable[[], Awaitable[Outcome[Renderer]]]

    # --- [PLANS]

    async def planned(self, *, plan: bool) -> tuple[tuple[Step, ...], tuple[Faults, ...]]:
        """Plans what is left to do for every comparison that can go on, one whose pictures are not on this machine from the account the study holds of it, and gives the faults of the rest."""
        settings, words = self.study.settings, self.study.candidates

        def remember(revision: str, /) -> Outcome[object]:
            return Ok(None) if plan else Study.file(self.home).write(copy.replace(self.study, materials=revision))

        with self.study.sources.open_catalog(self.cache, medium=settings.medium, width=settings.width, rate=settings.rate, materials=self.study.materials, remember=remember) as catalog:
            read = await gathered(*(to_thread.run_sync(catalog.resolve_all, word) for word in words))

            def foreseen(subject: Subject, /) -> Outcome[Step]:
                return prepare_comparison(catalog, subject, settings, study=self.study.name, home=self.home, reference=settings.reference).map(self.resumed)

            async def reached(word: str, found: Outcome[Subject], /) -> tuple[str, Outcome[Step]]:
                step = await found.abind(lambda subject: _apart(subject.name, partial(to_thread.run_sync, foreseen, subject)))
                return found.map(lambda subject: subject.word).default_value(word), step

            steps = await gathered(*(reached(word, found) for word, several in zip(words, read, strict=True) for found in several))
        rows = {word: outcome.ok for word, outcome in steps if isinstance(outcome, Ok)}
        refused = tuple((word, outcome.error) for word, outcome in steps if isinstance(outcome, Error))
        lost = {own.word: own for own in reversed(self.accounts) if own.word not in rows and any(f"{own.word}#".startswith((f"{word}#", f"{word}/")) for word, _ in refused)}
        unread = {Side.CANDIDATE: "as this study showed it, its pictures not being on this machine"}
        return (*rows.values(), *(self.step(own, unread) for own in lost.values())), tuple({tuple(fault.message for fault in faults): faults for _, faults in refused}.values())

    def resumed(self, row: PreparedComparison, /) -> Step:
        """Resumes a comparison with the same evidence and color. Draws missing pictures again when a judge needs them and the study lacks a copy."""

        def holds(own: Comparison, /) -> bool:
            previous, current = ({frame.source for frame in shown.frames if frame.side in row.captured and frame.gray is not None} for shown in (own, row.comparison))
            if previous != current or own.omitted != row.comparison.omitted:
                return False
            asked = questions(own)
            waiting = tuple(chain.from_iterable(judge.unanswered(asked) for judge in self.judges))
            gone = {source for source, file in own.rasters.items() if not Path(file).is_file()}
            kept = all(path.is_file() for session in waiting for path in session.files(self.home).values())
            return not (waiting and gone) or (kept and not gone <= row.comparison.rasters.keys())

        held = next(filter(holds, (row.resume_from(own) for own in self.accounts if own.digest == row.comparison.digest)), None)
        return self.step(held or row.comparison, row.described, captured=sum(len(own.frames) for own in row.captured.values()), pending=row if held is None else None)

    def step(self, shown: Comparison, described: Mapping[Side, str], /, *, captured: int = 0, pending: PreparedComparison | None = None) -> Step:
        """Says what is known of a comparison, what is left to draw of its sides and what is left to ask."""
        asked, independent, drawings = questions(shown), len({judge.model.casefold() for judge in self.judges}), {} if pending is None else pending.drawings
        left, unable = self.waiting(asked)
        few = 0 < independent < shown.medium.judges, f"{shown.medium.judges} judges, each a person or a model of its own, and {independent} named"
        plan = Plan(
            subject=shown.subject,
            medium=shown.medium,
            candidate=described[Side.CANDIDATE],
            reference=described.get(Side.REFERENCE, ""),
            captured=captured,
            drawn=sum(len(window.frames) for _, windows in drawings.values() for window in windows),
            pairs=shown.pair_labels,
            judges=left,
            each=Usage.from_sessions(asked),
            settles=tuple(attribute.label.casefold() for attribute in Attribute if attribute in shown.coverage.settled),
            lacking=(*active_messages((few,)), *unable, *shown.missing_requirements),
        )
        return Step(plan=plan, shown=shown, pending=pending)

    def waiting(self, asked: Collection[Session], /) -> tuple[Mapping[str, Usage], tuple[str, ...]]:
        """Counts what each judge has left of some questions, and says why one with any cannot be asked."""
        left = {judge.name: Usage.from_sessions(judge.unanswered(asked)) for judge in self.judges}
        return left, tuple(fault.message for judge in self.judges if left[judge.name].questions for faults in judge.closed for fault in faults)

    def opening(self, steps: tuple[Step, ...], /) -> tuple[str, ...]:
        """Says before anything is drawn or anybody is asked what a run will do and what its judges will get."""
        drawn, asked = sum(step.plan.drawn for step in steps), tuple(chain.from_iterable(questions(step.shown) for step in steps))
        left, unable = self.waiting(asked)
        nobody = f"nobody is asked without --judge: {' or '.join((*(provider for provider in Provider if provider.auth_header), 'anyone you name'))} would get {Usage.from_sessions(asked)}"
        return (
            f"{self.study.name} in {self.home}: {len(steps)} comparison{'' if len(steps) == 1 else 's'}, {drawn} picture{'' if drawn == 1 else 's'} to draw",
            *(tuple(f"{judge}: {usage}" for judge, usage in left.items()) or (nobody,)),
            *unable,
        )

    # --- [GRADES]

    async def graded(self, step: Step, /) -> Outcome[Grade]:
        """Takes one comparison to its grade: drawn where it has to be, kept, judged and recorded, or given no number and kept nowhere where nobody judges."""

        async def judged(own: Comparison, /) -> Outcome[Grade]:
            return await to_thread.run_sync(self.settled, own, await consult_judges(own, self.judges))

        ready = Ok(step.shown) if step.pending is None else await step.pending.render(self.machine)
        return await ready.abind(judged)

    def settled(self, comparison: Comparison, judges: Mapping[str, Judgment], /) -> Outcome[Grade]:
        """Records a grade unless the study already gave the same one."""
        own = Decision(comparison=comparison, judges=judges, history=self.history).grade(datetime.now(UTC))
        match {(earlier.study, earlier.digest): earlier for earlier in self.history}.get((own.study, own.digest)):
            case Grade(at=at) as earlier if earlier == copy.replace(own, at=at):
                return Ok(earlier)
            case _:
                files = (RecordFile(path=path, decoder=bytes, encoder=bytes) for path in dict.fromkeys(self.records))
                return completed(file.update(lambda held: Ok(held + msgspec.json.encode(own) + b"\n"), initial=b"") for file in files).map(lambda _: own)


# --- [OPERATIONS] -----------------------------------------------------------------------


async def compare(
    *candidates: Annotated[str, Parameter(converter=lambda _, tokens: portable_spec(tokens[0].value))],
    settings: Settings = Settings(),
    sources: Sources | None = None,
    study: str | None = None,
    plan: bool = False,
    record: Path | None = None,
    machines: Machines | None = None,
    folders: Folders,
) -> AsyncGenerator[Outcome[Grade | Calibration | Plan]]:
    """Compare a candidate with a reference, have judges grade both without their names, and record each grade.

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
        none = Fault.of(Reason.ABSENT, own, "Compare with `mahak CANDIDATE --reference REFERENCE`", member="grade")
        match recorded(own, given).filter_with(bool, lambda _: none):
            case Error() as empty:
                yield empty
            case Ok(held):
                for line in (*standing(held), *scales(held)):
                    yield Ok(line)
        return
    home, call = _called(folders.state / "studies", study, candidates, settings.reference)
    typed, beside = Study(name=home.name, candidates=candidates, settings=settings, sources=sources or Sources()), home / "grades.jsonl"

    @functools.cache
    async def machine() -> Outcome[Renderer]:
        return await (machines or Machines()).open_renderer(folders.cache)

    def seated(history: tuple[Grade, ...], opened: Study, /) -> Outcome[Round]:
        """Seats the judges. A run without one records nothing, and holds nothing earlier judges gave against a comparison."""
        judges = panel(opened.settings.judge, home).map_error(partial(_followed, "`--judge` names others in their place"))
        saved = judges.bind(lambda held: Ok(held) if plan else Study.file(home).write(opened).map(lambda _: held))
        files = sorted(home.glob("comparisons/*/comparison.json"), key=lambda file: file.stat().st_mtime, reverse=True)
        accounts = tuple(copy.replace(own, home=str(home)) for file in files for own in Comparison.account(file.parent).read().to_option().to_list())
        earlier, records = (history, (given, beside)) if opened.settings.judge else ((), ())
        return saved.map(lambda held: Round(study=opened, home=home, accounts=accounts, judges=held, history=earlier, records=records, cache=folders.cache, machine=machine))

    near = ", ".join(sorted(file.parent.name for file in home.parent.glob("*/study.json")))
    none = Fault.of(Reason.ABSENT, home.parent, f"It holds {near}" if near else None, member=f"study {home.name}")
    found = Study.file(home).found().map(lambda held: typed.over(held.default_value(typed), called=study is not None)).filter_with(lambda opened: opened.candidates != (), lambda _: none)
    match combined(recorded(own, given, beside), found).bind(seated):
        case Error() as stopped:
            yield stopped
            return
        case Ok(run):
            to_thread.current_default_thread_limiter().total_tokens = 8

    halted = partial(_followed, f"Once that is mended, `mahak --study {call}` goes on with it")
    steps, refused = await run.planned(plan=plan)
    for faults in refused:
        yield Error(faults if plan else halted(faults))
    sys.stderr.writelines(f"{line}\n" for line in run.opening(steps) if steps)
    if plan:
        for step in steps:
            yield Ok(step.plan)
        return

    async def reached(step: Step, /) -> tuple[str, Outcome[Grade]]:
        return step.plan.subject, (await _apart(step.plan.subject, partial(run.graded, step))).map_error(halted)

    ended: list[tuple[str, Outcome[Grade]]] = []
    async with finished(partial(reached, step) for step in steps) as results:
        async for name, outcome in results:
            ended.append((name, outcome))
            yield outcome  # ruff: ignore[yield-in-context-manager-in-async-generator]
    left = [name for name, outcome in ended if isinstance(outcome, Error) or any(judgment.lacking for judgment in outcome.ok.judges.values())]
    if not refused and all(isinstance(outcome, Ok) for _, outcome in ended):
        for cleared in await gathered(*(to_thread.run_sync(judge.prune_pending) for judge in run.judges)):
            if isinstance(cleared, Error):
                yield cleared
    ends = (left, f"`mahak --study {call}` goes on with {', '.join(left)}"), (steps and not run.judges, f"`mahak --study {call} --judge NAME` has it judged")
    sys.stderr.writelines(f"{line}\n" for line in active_messages(ends))


async def _apart[T](name: str, step: Callable[[], Awaitable[Outcome[T]]], /) -> Outcome[T]:
    """Runs a step of one comparison so that whatever stops it stops no other, a defect leaving its trace in the log."""
    try:
        outcome = await step()
    except Exception as error:  # ruff: ignore[catch-exception-or-base-exception]
        structlog.get_logger(__name__).error("Comparison stopped", subject=name, exc_info=error)
        outcome = Error(Fault.of(Reason.FAILED, name, repr(error)))
    return outcome.map_error(partial(scope_faults, name))


def _followed(advice: str, faults: Faults, /) -> Faults:
    """Ends some faults with what to do next."""
    first, *rest = (*faults[:-1], copy.replace(faults[-1], cause=". ".join(filter(None, (str(faults[-1].cause or "").rstrip(". "), advice)))))
    return first, *rest


def _called(studies: Path, study: str | None, words: tuple[str, ...], reference: str | None, /) -> tuple[Path, str]:
    """Finds the folder of a study and what calls it again: a name in the state folder, a folder by its path or, where nobody names one, a name every run of the same words comes back to."""
    match study:
        case str() if len(Path(study).parts) > 1 or Study.file(Path(study)).path.is_file():
            home = Path(study).expanduser().resolve()
            return home, shlex.quote(portable_path(home))
        case str():
            return studies / study, shlex.quote(study)
        case None:
            first = Path(words[0].partition("#")[0])
            title = re.sub(r"[^\w+.]+", "-", first.parent.name if first.name == COMPARISON_LIST else first.stem).strip("-.")[:40]
            name = "-".join(filter(None, (title, content_digest(words, reference)[:6])))
            return studies / name, name
