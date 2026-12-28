"""CLI `compare` command: study persistence, resumption, parallel rendering/judging, and grade recording."""

from collections.abc import AsyncGenerator, Awaitable, Callable, Collection, Mapping
from contextlib import AsyncExitStack
import copy
from dataclasses import dataclass, fields, replace
from datetime import datetime, UTC
from functools import partial
from itertools import chain
from pathlib import Path
import re
import shlex
import sys
from typing import Annotated, override, Self

from anyio import functools, to_thread
from cyclopts import Parameter
from cyclopts.types import PositiveFloat
from expression import Error, Ok
import msgspec
from structlog.stdlib import get_logger

from rasm.cli.folders import Folders
from rasm.cli.tasks import finished, gathered
from rasm.mahak.comparisons import Comparison
from rasm.mahak.grades import Calibration, Decision, Grade, latest_standings, load_grades, settled_calibrations
from rasm.mahak.judging.judges import consult_judges, Judge, Judgment, panel, Provider, Usage
from rasm.mahak.judging.questions import active_messages, questions, Session
from rasm.mahak.options import ConfiguredPath, Machines, Selection, Sources
from rasm.mahak.planning import ComparisonPlan, content_digest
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


class _CliJudges(tuple[str, ...]):
    __slots__ = ()


@Parameter(name="*")
@dataclass(frozen=True, slots=True, kw_only=True)
class _StudyOptions(Selection):
    reference: Annotated[str | None, Parameter(converter=lambda _, tokens: portable_spec(tokens[0].value), help="What every candidate stands beside, in place of what each names itself.")] = None
    medium: Annotated[Medium | None, Parameter(help="What loose pictures are graded as.")] = None
    width: Annotated[PositiveFloat | None, Parameter(help="Meters across that pictures and map sets span where neither their word nor file says, ahead of a camera or scanner.")] = None
    rate: Annotated[PositiveFloat | None, Parameter(help="Frames per second for numbered pictures. Consecutive frames of films, effects and interfaces also play by number without a rate.")] = None
    judge: Annotated[
        tuple[str, ...],
        Parameter(
            consume_multiple=True,
            show_default=False,
            converter=lambda _, tokens: (_CliJudges if any(token.source == "cli" for token in tokens) else tuple)(token.value for token in tokens),
            help="Judges to ask, each `NAME` or `NAME:MODEL`, and nobody when omitted. `claude`, `gpt` and `gemini` are paid models, and any other name is a person or an agent who answers in a folder.",
        ),
    ] = ()


# --- [STUDIES]


class _Study(msgspec.Struct, frozen=True, kw_only=True):
    name: str
    candidates: tuple[str, ...]
    settings: _StudyOptions
    sources: Sources
    materials: str = ""

    @classmethod
    def record_file(cls, home: Path, /) -> RecordFile[Self]:
        return RecordFile(path=home / "study.json", decoder=msgspec.json.Decoder(cls, dec_hook=lambda kind, text: kind(text)), encoder=lambda study: msgspec.json.encode(study, enc_hook=str))

    def merged_over(self, held: Self, /, *, named_study: bool) -> Self:
        def overlay[S: (_StudyOptions, Sources)](typed: S, own: S, /) -> S:
            plain = type(typed)()
            return replace(own, **{option.name: value for option in fields(typed) if (value := getattr(typed, option.name)) != getattr(plain, option.name)})

        explicit_source = self.sources.source is not None and not isinstance(self.sources.source, ConfiguredPath)
        typed = self.sources if explicit_source or held.sources.source is None else replace(self.sources, source=held.sources.source)
        earlier = replace(held.sources, revision="") if explicit_source else held.sources
        settings, sources = (self.settings, typed) if self.candidates else (overlay(self.settings, held.settings), overlay(typed, earlier))
        judge = self.settings.judge if isinstance(self.settings.judge, _CliJudges) or not named_study else held.settings.judge or self.settings.judge
        return type(self)(
            name=held.name, candidates=self.candidates or held.candidates, settings=replace(settings, judge=(*judge,)), sources=sources, materials="" if explicit_source else held.materials
        )


class _PlanSummary(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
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


class _StudyItem(msgspec.Struct, frozen=True, kw_only=True):
    plan: _PlanSummary
    shown: Comparison
    pending: ComparisonPlan | None = None


class _StudyRun(msgspec.Struct, frozen=True, kw_only=True):
    study: _Study
    home: Path
    accounts: tuple[Comparison, ...]
    judges: tuple[Judge, ...]
    history: tuple[Grade, ...]
    records: tuple[Path, ...]
    cache: Path
    machine: Callable[[], Awaitable[Outcome[Renderer]]]

    # --- [PLANS]

    async def plan(self, *, plan: bool) -> tuple[tuple[_StudyItem, ...], tuple[Faults, ...]]:
        settings, words = self.study.settings, self.study.candidates

        def remember(revision: str, /) -> Outcome[object]:
            return Ok(None) if plan else _Study.record_file(self.home).write(copy.replace(self.study, materials=revision))

        with self.study.sources.open_catalog(self.cache, medium=settings.medium, width=settings.width, rate=settings.rate, materials=self.study.materials, remember=remember) as catalog:
            read = await gathered(*(to_thread.run_sync(catalog.resolve_all, word) for word in words))

            def plan_subject(subject: Subject, /) -> Outcome[_StudyItem]:
                return ComparisonPlan.for_subject(catalog, subject, settings, study=self.study.name, home=self.home, reference=settings.reference).map(self.resume)

            async def plan_candidate(word: str, found: Outcome[Subject], /) -> tuple[str, Outcome[_StudyItem]]:
                step = await found.abind(lambda subject: _isolate_comparison(subject.name, partial(to_thread.run_sync, plan_subject, subject)))
                return found.map(lambda subject: subject.word).default_value(word), step

            steps = await gathered(*(plan_candidate(word, found) for word, several in zip(words, read, strict=True) for found in several))
        rows = {word: outcome.ok for word, outcome in steps if isinstance(outcome, Ok)}
        refused = tuple((word, outcome.error) for word, outcome in steps if isinstance(outcome, Error))
        lost = {own.word: own for own in reversed(self.accounts) if own.word not in rows and any(f"{own.word}#".startswith((f"{word}#", f"{word}/")) for word, _ in refused)}
        unread = {Side.CANDIDATE: "as this study showed it, its pictures not being on this machine"}
        return (*rows.values(), *(self.item(own, unread) for own in lost.values())), tuple({tuple(fault.message for fault in faults): faults for _, faults in refused}.values())

    def resume(self, plan: ComparisonPlan, /) -> _StudyItem:
        current = plan.comparison

        def tinted(shown: Comparison, /) -> set[str]:
            return {frame.source for frame in shown.frames if frame.side in plan.captured and frame.gray is not None}

        def reusable(previous: Comparison, /) -> bool:
            if previous.omitted != current.omitted or tinted(previous) != tinted(current):
                return False
            gone = {source for source, file in previous.rasters.items() if not Path(file).is_file()}
            if not gone:
                return True
            asked = questions(previous)
            waiting = tuple(session for judge in self.judges for session in judge.unanswered(asked))
            return not waiting or (not gone <= current.rasters.keys() and all(path.is_file() for session in waiting for path in session.files(self.home).values()))

        stored = (plan.resume_from(earlier) for earlier in self.accounts if earlier.digest == current.digest)
        held = next(filter(reusable, stored), None)
        return self.item(held or current, plan.descriptions, captured=sum(len(own.frames) for own in plan.captured.values()), pending=None if held else plan)

    def item(self, shown: Comparison, described: Mapping[Side, str], /, *, captured: int = 0, pending: ComparisonPlan | None = None) -> _StudyItem:
        asked, independent = questions(shown), len({judge.model.casefold() for judge in self.judges})
        left, unable = self.pending_usage(asked)
        few = 0 < independent < shown.medium.judges, f"{shown.medium.judges} judges, each a person or a model of its own, and {independent} named"
        plan = _PlanSummary(
            subject=shown.subject,
            medium=shown.medium,
            candidate=described[Side.CANDIDATE],
            reference=described.get(Side.REFERENCE, ""),
            captured=captured,
            drawn=sum(len(region.frames) for _, _, regions in pending.drawings for region in regions) if pending else 0,
            pairs=shown.pair_labels,
            judges=left,
            each=Usage.from_sessions(asked),
            settles=tuple(attribute.label.casefold() for attribute in Attribute if attribute in shown.coverage.settled),
            lacking=(*active_messages((few,)), *unable, *shown.missing_requirements),
        )
        return _StudyItem(plan=plan, shown=shown, pending=pending)

    def pending_usage(self, asked: Collection[Session], /) -> tuple[Mapping[str, Usage], tuple[str, ...]]:
        left = {judge.name: Usage.from_sessions(judge.unanswered(asked)) for judge in self.judges}
        return left, tuple(fault.message for judge in self.judges if left[judge.name].questions for faults in judge.closed for fault in faults)

    def summary_lines(self, steps: tuple[_StudyItem, ...], /) -> tuple[str, ...]:
        drawn, asked = sum(step.plan.drawn for step in steps), tuple(chain.from_iterable(questions(step.shown) for step in steps))
        left, unable = self.pending_usage(asked)
        nobody = f"nobody is asked without --judge: {' or '.join((*(provider for provider in Provider if provider.auth_header), 'anyone you name'))} would get {Usage.from_sessions(asked)}"
        return (
            f"{self.study.name} in {self.home}: {len(steps)} comparison{'' if len(steps) == 1 else 's'}, {drawn} picture{'' if drawn == 1 else 's'} to draw",
            *(tuple(f"{judge}: {usage}" for judge, usage in left.items()) or (nobody,)),
            *unable,
        )

    # --- [GRADES]

    async def execute_step(self, step: _StudyItem, /) -> Outcome[Grade]:
        async def judge_and_record(own: Comparison, /) -> Outcome[Grade]:
            return await to_thread.run_sync(self.record_grade, own, await consult_judges(own, self.judges))

        ready = Ok(step.shown) if step.pending is None else await step.pending.render(self.machine)
        return await ready.abind(judge_and_record)

    def record_grade(self, comparison: Comparison, judges: Mapping[str, Judgment], /) -> Outcome[Grade]:
        own = Decision(comparison=comparison, judges=judges, history=self.history).build_grade(datetime.now(UTC))
        match next((grade for grade in reversed(self.history) if (grade.study, grade.digest) == (own.study, own.digest)), None):
            case Grade(at=at) as earlier if earlier == copy.replace(own, at=at):
                return Ok(earlier)
            case _:
                line = msgspec.json.encode(own) + b"\n"
                files = (RecordFile(path=path, decoder=bytes, encoder=bytes) for path in dict.fromkeys(self.records))
                return completed(file.update(lambda held: Ok(held + line), initial=b"") for file in files).map(lambda _: own)


# --- [OPERATIONS] -----------------------------------------------------------------------


async def compare(
    *candidates: Annotated[str, Parameter(converter=lambda _, tokens: portable_spec(tokens[0].value))],
    settings: _StudyOptions = _StudyOptions(),
    sources: Sources | None = None,
    study: str | None = None,
    plan: bool = False,
    record: Path | None = None,
    machines: Machines | None = None,
    folders: Folders,
) -> AsyncGenerator[Outcome[Grade | Calibration | _PlanSummary]]:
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
        match load_grades(own, given).filter_with(bool, lambda _: none):
            case Error() as empty:
                yield empty
            case Ok(held):
                for line in (*latest_standings(held), *settled_calibrations(held)):
                    yield Ok(line)
        return
    home, call = _study_folder(folders.state / "studies", study, candidates, settings.reference)
    typed, beside = _Study(name=home.name, candidates=candidates, settings=settings, sources=sources or Sources()), home / "grades.jsonl"

    @functools.cache
    async def open_renderer() -> Outcome[Renderer]:
        return await (machines or Machines()).open_renderer(folders.cache)

    clients = AsyncExitStack()

    def seat_run(history: tuple[Grade, ...], opened: _Study, /) -> Outcome[_StudyRun]:
        judges = panel(opened.settings.judge, home, clients).map_error(partial(_append_advice, "`--judge` names others in their place"))
        saved = judges.bind(lambda held: Ok(held) if plan else _Study.record_file(home).write(opened).map(lambda _: held))
        files = sorted(home.glob("comparisons/*/comparison.json"), key=lambda file: file.stat().st_mtime, reverse=True)
        accounts = tuple(copy.replace(own, home=str(home)) for file in files for own in Comparison.account(file.parent).read().to_option().to_list())
        earlier, records = (history, (given, beside)) if opened.settings.judge else ((), ())
        return saved.map(lambda held: _StudyRun(study=opened, home=home, accounts=accounts, judges=held, history=earlier, records=records, cache=folders.cache, machine=open_renderer))

    near = ", ".join(sorted(file.parent.name for file in home.parent.glob("*/study.json")))
    none = Fault.of(Reason.ABSENT, home.parent, f"It holds {near}" if near else None, member=f"study {home.name}")
    found = (
        _Study
        .record_file(home)
        .found()
        .map(lambda held: typed.merged_over(held.default_value(typed), named_study=study is not None))
        .filter_with(lambda opened: opened.candidates != (), lambda _: none)
    )
    match combined(load_grades(own, given, beside), found).bind(seat_run):
        case Error() as stopped:
            yield stopped
            return
        case Ok(run):
            to_thread.current_default_thread_limiter().total_tokens = 8

    halted = partial(_append_advice, f"Once that is mended, `mahak --study {call}` goes on with it")
    steps, refused = await run.plan(plan=plan)
    for faults in refused:
        yield Error(faults if plan else halted(faults))
    sys.stderr.writelines(f"{line}\n" for line in run.summary_lines(steps) if steps)
    if plan:
        for step in steps:
            yield Ok(step.plan)
        return

    async def run_step(step: _StudyItem, /) -> tuple[str, Outcome[Grade]]:
        return step.plan.subject, (await _isolate_comparison(step.plan.subject, partial(run.execute_step, step))).map_error(halted)

    ended: list[tuple[str, Outcome[Grade]]] = []
    scope = AsyncExitStack()
    try:
        await scope.enter_async_context(clients)
        results = await scope.enter_async_context(finished(partial(run_step, step) for step in steps))
        async for name, outcome in results:
            ended.append((name, outcome))
            yield outcome
    finally:
        await scope.aclose()
    left = [name for name, outcome in ended if isinstance(outcome, Error) or any(judgment.lacking for judgment in outcome.ok.judges.values())]
    if not refused and all(isinstance(outcome, Ok) for _, outcome in ended):
        for cleared in await gathered(*(to_thread.run_sync(judge.prune_pending) for judge in run.judges)):
            if isinstance(cleared, Error):
                yield cleared
    ends = (left, f"`mahak --study {call}` goes on with {', '.join(left)}"), (steps and not run.judges, f"`mahak --study {call} --judge NAME` has it judged")
    sys.stderr.writelines(f"{line}\n" for line in active_messages(ends))


async def _isolate_comparison[T](name: str, step: Callable[[], Awaitable[Outcome[T]]], /) -> Outcome[T]:
    try:
        outcome = await step()
    except Exception as error:
        log = get_logger(__name__)
        log.exception("Comparison stopped", subject=name)
        outcome = Error(Fault.of(Reason.FAILED, name, repr(error)))
    return outcome.map_error(partial(scope_faults, name))


def _append_advice(advice: str, faults: Faults, /) -> Faults:
    first, *rest = (*faults[:-1], copy.replace(faults[-1], cause=". ".join(filter(None, (str(faults[-1].cause or "").rstrip(". "), advice)))))
    return first, *rest


def _study_folder(studies: Path, study: str | None, words: tuple[str, ...], reference: str | None, /) -> tuple[Path, str]:
    match study:
        case str() if len(Path(study).parts) > 1 or _Study.record_file(Path(study)).path.is_file():
            home = Path(study).expanduser().resolve()
            return home, shlex.quote(portable_path(home))
        case str():
            return studies / study, shlex.quote(study)
        case None:
            first = Path(words[0].partition("#")[0])
            title = re.sub(r"[^\w+.]+", "-", first.parent.name if first.name == COMPARISON_LIST else first.stem).strip("-.")[:40]
            name = "-".join(filter(None, (title, content_digest(words, reference)[:6])))
            return studies / name, name
