"""The `mahak` command: draws what is missing of each subject, measures it, has it judged blind, appends its grade to the record and prints one line a subject."""

from datetime import datetime, UTC
from importlib import metadata
import os
from pathlib import Path
import sys
from typing import Annotated, Final

from anyio import CapacityLimiter, run_process, to_thread
from cyclopts import App, config, Parameter
from expression import Error, Ok
import msgspec

from rasm.mahak.drawing import drawn
from rasm.mahak.grading import Channel, Kind, Light, View
from rasm.mahak.judges import Judge, judged
from rasm.mahak.kits import Kit, pictured
from rasm.mahak.measures import measured
from rasm.mahak.record import appended, decided, Grade, standing
from rasm.mahak.subjects import every, Material, Picture, Subject
from rasm.mahak.tasks import amap
from rasm.records.faults import Outcome

# --- [VALUES] ---------------------------------------------------------------------------

RECORD: Final = Path("tests/libs/cpp/graphics/materials/grades.jsonl")
ASKED_AT_ONCE: Final = 8
DRAWN_AT_ONCE: Final = 16

# --- [COMPOSITION] ----------------------------------------------------------------------

_DISTRIBUTION: Final = metadata.distribution(__name__.rpartition(".")[0])
(_CONSOLE,) = _DISTRIBUTION.entry_points.select(group="console_scripts", module=__name__)
app = App(
    name=_CONSOLE.name, help=_DISTRIBUTION.metadata["Summary"], version=_DISTRIBUTION.version, default_parameter=Parameter(negative=()), config=config.Env(f"{_CONSOLE.name.upper()}_", command=False)
)

# --- [ENTRY_POINTS] ---------------------------------------------------------------------


@app.default
async def graded(
    *subjects: str,
    panels: Annotated[tuple[View | Channel, ...], Parameter(consume_multiple=True)] = (),
    across: Annotated[tuple[float, ...], Parameter(consume_multiple=True)] = (),
    kind: Kind | None = None,
    judges: Annotated[tuple[Judge, ...] | None, Parameter(consume_multiple=True)] = tuple(Judge),
    views: Annotated[tuple[View, ...], Parameter(consume_multiple=True)] = tuple(view for view in View if view.still),
    lights: Annotated[tuple[Light, ...], Parameter(consume_multiple=True)] = tuple(Light),
    resolution: int | None = None,
    sandboxes: int = DRAWN_AT_ONCE,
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
        lights: Lights among those of each view that it is drawn in.
        resolution: Pixels a side of each still, those of its view without one.
        sandboxes: Sandboxes that draw side by side, one view each.
        sets: Folder holding the sets materials are judged against, each in a folder named by its title.
        commit: Commit whose shaders are drawn, the working tree without one.
        seed: Draws the places of crops and the sides of pairs.
        record: File the grades are appended to, by default the record of the repository the command runs in.

    Returns:
        0 once every subject has a line, 1 where one was refused.
    """
    os.setpriority(os.PRIO_PROCESS, 0, 19)
    root, head = (await run_process(("git", "rev-parse", "--show-toplevel", "HEAD"))).stdout.decode().split()
    book, asking, drawing = record or Path(root) / RECORD, {judge: CapacityLimiter(ASKED_AT_ONCE) for judge in Judge}, CapacityLimiter(sandboxes)
    known = {grade.subject: grade for grade in standing(book)}

    async def kit(subject: Subject, /) -> Outcome[Kit]:
        match subject:
            case Picture(name=name, path=path):
                return await to_thread.run_sync(lambda: pictured(path, name, kind or (Kind.MATERIAL if panels else Kind.FILM), panels=panels, across=across, seed=seed))
            case Material():
                return await drawn(subject, Path(root), views=views, lights=lights, pixels=resolution, sets=sets, commit=commit, seed=seed, limiter=drawing)

    async def one(subject: Subject, /) -> Outcome[Grade]:
        async def rounded(held: Kit, /) -> Outcome[Grade]:
            asked = () if held.faults or judges is None else judges
            measures, own = await to_thread.run_sync(measured, held)
            answers = await amap(lambda judge: judged(judge, held, asking[judge]), asked)
            grade = decided(held, subject.token, answers, measures, own, at=datetime.now(UTC), commit=held.commit or head)
            prior = known.get(held.subject)
            return Ok(prior) if prior is not None and prior == msgspec.structs.replace(grade, at=prior.at) else appended(book, grade)

        return await (await kit(subject)).abind(rounded)

    async def shown(subject: Subject, /) -> bool:
        match await one(subject):
            case Ok(grade):
                sys.stdout.write(f"{grade.line}\n")
                sys.stdout.flush()
                return True
            case Error(faults):
                sys.stderr.writelines(f"{subject.name}: {fault.message}\n" for fault in faults)
                return False

    match every(subjects):
        case Ok(()):
            sys.stdout.writelines(f"{grade.line}\n" for grade in known.values())
            return 0
        case Ok(held):
            return int(not all(await amap(shown, held)))
        case Error(faults):
            sys.stderr.writelines(f"{fault.message}\n" for fault in faults)
            return 1


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["app"]
