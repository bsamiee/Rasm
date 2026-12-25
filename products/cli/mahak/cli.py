"""The `mahak` command: draws what is missing of each subject, measures it, has it judged blind, appends its grade to the record and prints one line a subject."""

import asyncio
from collections.abc import Awaitable, Callable
from datetime import datetime, UTC
from importlib import metadata
import os
from pathlib import Path
import subprocess
import sys
from typing import Annotated, Final

from anyio import CapacityLimiter, to_thread
from cyclopts import App, config, Parameter
from expression import Error, Ok

from rasm.mahak.drawing import drawn
from rasm.mahak.grading import Channel, Kind, View
from rasm.mahak.judges import Judge, judged
from rasm.mahak.kits import Kit, pictured
from rasm.mahak.measures import measured
from rasm.mahak.record import appended, decided, Grade, standing
from rasm.mahak.subjects import every, Material, Picture, Subject
from rasm.records.faults import Faults, Outcome

# --- [VALUES] ---------------------------------------------------------------------------

RECORD: Final = Path("tests/libs/cpp/graphics/materials/grades.jsonl")
ASKED_AT_ONCE: Final = 8
DRAWN_AT_ONCE: Final = 16

# --- [COMPOSITION] ----------------------------------------------------------------------

_DISTRIBUTION: Final = metadata.distribution(__name__.rpartition(".")[0])
(_CONSOLE,) = _DISTRIBUTION.entry_points.select(group="console_scripts", module=__name__)
app = App(name=_CONSOLE.name, help=_DISTRIBUTION.metadata["Summary"], version=_DISTRIBUTION.version, default_parameter=Parameter(negative=()), config=config.Env(f"{_CONSOLE.name.upper()}_", command=False))

# --- [ENTRY_POINTS] ---------------------------------------------------------------------


@app.default
async def graded(
    *subjects: str,
    panels: Annotated[tuple[View | Channel, ...], Parameter(consume_multiple=True)] = (),
    across: Annotated[tuple[float, ...], Parameter(consume_multiple=True)] = (),
    kind: Kind | None = None,
    judges: Annotated[tuple[Judge, ...] | None, Parameter(consume_multiple=True)] = tuple(Judge),
    views: Annotated[tuple[View, ...], Parameter(consume_multiple=True)] = tuple(view for view in View if view.still),
    sets: Path | None = None,
    commit: str = "",
    seed: int = 0,
    record: Path | None = None,
) -> int:
    """Grades each subject and prints one line for it, or without subjects where everything stands, the worst first.

    Args:
        subjects: Design documents, chains of stages, match lists with `#row`, folders of maps, or pictures and folders of them.
        panels: Columns of a picture that is a sheet, each a view or a map, with one row a side: ours, the reference, photographs.
        across: Meters each column of such a sheet spans.
        kind: What the subjects are graded as, a material where they are drawn or laid out as a sheet and a film otherwise.
        judges: Families that judge, `none` to stop after the pairs.
        views: Views a material is drawn in.
        sets: Folder holding the sets materials are judged against, each in a folder named by its title.
        commit: Commit whose shaders are drawn, the working tree without one.
        seed: Draws the places of crops and the sides of pairs.
        record: File the grades are appended to, by default the record of the repository the command runs in.

    Returns:
        0 once every subject has a line, 1 where one was refused.
    """
    os.setpriority(os.PRIO_PROCESS, 0, 19)
    root, head = subprocess.run(("git", "rev-parse", "--show-toplevel", "HEAD"), capture_output=True, text=True, check=True).stdout.split()
    book, asking, sandboxes = record or Path(root) / RECORD, {judge: CapacityLimiter(ASKED_AT_ONCE) for judge in Judge}, CapacityLimiter(DRAWN_AT_ONCE)
    known = {grade.subject: grade for grade in standing(book)}

    async def kit(subject: Subject, /) -> Outcome[Kit]:
        match subject:
            case Picture(name=name, path=path):
                return await to_thread.run_sync(lambda: pictured(path, name, kind or (Kind.MATERIAL if panels else Kind.FILM), panels=panels, across=across, seed=seed))
            case Material():
                return await drawn(subject, Path(root), views=views, sets=sets, commit=commit, seed=seed, limiter=sandboxes)

    async def one(subject: Subject, /) -> Outcome[Grade]:
        async def rounded(held: Kit, /) -> Outcome[Grade]:
            asked = () if held.faults or judges is None else judges
            prior = known.get(held.subject)
            if prior is not None and prior.digest == held.digest and {judge.judge for judge in prior.judges if judge.rows} >= set(asked):
                return Ok(prior)
            measures, own = await to_thread.run_sync(measured, held)
            async with asyncio.TaskGroup() as group:
                answers = tuple(group.create_task(judged(judge, held, asking[judge])) for judge in asked)
            grade = decided(held, subject.token, tuple(answer.result() for answer in answers), measures, own, at=datetime.now(UTC), commit=held.commit or head)
            return appended(book, grade)

        return await _bound(await kit(subject), rounded)

    async def shown(subject: Subject, /) -> bool:
        match await one(subject):
            case Ok(grade):
                print(grade.line, flush=True)
                return True
            case Error(faults):
                sys.stderr.writelines(f"{subject.name}: {fault.message}\n" for fault in faults)
                return False

    match every(subjects):
        case Ok(()):
            print("\n".join(grade.line for grade in known.values()))
            return 0
        case Ok(held):
            async with asyncio.TaskGroup() as group:
                lines = tuple(group.create_task(shown(subject)) for subject in held)
            return int(not all(line.result() for line in lines))
        case Error(faults):
            sys.stderr.writelines(f"{fault.message}\n" for fault in faults)
            return 1


# --- [OPERATIONS] -----------------------------------------------------------------------


async def _bound[T, R](outcome: Outcome[T], step: Callable[[T], Awaitable[Outcome[R]]], /) -> Outcome[R]:
    match outcome:
        case Ok(value):
            return await step(value)
        case Error(faults):
            failed: Faults = faults
            return Error(failed)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["app"]
