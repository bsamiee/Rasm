"""The `mahak` command: draws what is missing of each subject, has it told apart blind and searched, measures it, appends its grade to the record and prints one line a subject."""

import ctypes
from importlib import metadata
import os
from pathlib import Path
import sys
from typing import Annotated, Final

from anyio import CapacityLimiter, run_process
from cyclopts import App, config, Parameter
from expression import Error, Ok
import msgspec

from rasm.mahak.drawing import shaders
from rasm.mahak.grading import Kind, Light, View
from rasm.mahak.judges import Judge
from rasm.mahak.kits import swept
from rasm.mahak.record import appended, Grade, standing
from rasm.mahak.rounds import rounded, Studio
from rasm.mahak.subjects import Maps, Source, Subject, subjects, titles
from rasm.mahak.tasks import gathered
from rasm.records.faults import accumulated, Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

RECORD: Final = Path("tests/libs/cpp/graphics/materials/grades.jsonl")
LIBRARY: Final = min(Path.home().glob("Library/CloudStorage/GoogleDrive-*/My Drive/03.Digital Asset Database/03.Design Assets/02.Texture Assets/02.PBR Textures"), default=Path())

# --- [COMPOSITION] ----------------------------------------------------------------------

_DISTRIBUTION: Final = metadata.distribution(__name__.rpartition(".")[0])
(_CONSOLE,) = _DISTRIBUTION.entry_points.select(group="console_scripts", module=__name__)
app = App(
    name=_CONSOLE.name, help=_DISTRIBUTION.metadata["Summary"], version=_DISTRIBUTION.version, default_parameter=Parameter(negative=()), config=config.Env(f"{_CONSOLE.name.upper()}_", command=False)
)

# --- [ENTRY_POINTS] ---------------------------------------------------------------------


@app.default
async def graded(
    *words: str,
    reference: str | None = None,
    kind: Kind | None = None,
    judges: Annotated[tuple[Judge, ...] | None, Parameter(consume_multiple=True)] = tuple(Judge),
    views: Annotated[tuple[View, ...], Parameter(consume_multiple=True)] = tuple(View),
    lights: Annotated[tuple[Light, ...], Parameter(consume_multiple=True)] = tuple(Light),
    pixels: int | None = None,
    sandboxes: int = 48,
    library: Path = LIBRARY,
    commit: str = "",
    seed: int = 0,
    record: Path | None = None,
) -> int:
    """Grades each subject and prints one line for it, or without subjects where everything stands, the worst first.

    The family `calibration` holds sets with a settled grade, which tell how far each judge strays from it.

    Args:
        words: Families, rows, chains of presets as `stage/preset+stage/preset`, design documents, lists with `#row`, folders of maps, pictures, films and folders of them.
        reference: The real thing each subject stands beside, in place of the set its row names: a folder of maps, a picture or a film.
        kind: What the subjects are graded as, a material where they are drawn and a film otherwise.
        judges: Families that judge, `none` to stop after the pairs.
        views: Views a surface is drawn in.
        lights: Lights among those of each view that it is drawn in.
        pixels: Pixels a side of each still that is shown in crops.
        sandboxes: Sandboxes that draw side by side, one patch each.
        library: Folder holding the sets surfaces are judged against, each in a folder named by its title.
        commit: Commit whose shaders are drawn, the working tree without one.
        seed: Draws the places of crops and the sides of pairs.
        record: File the grades are appended to, by default the record of the repository the command runs in.

    Returns:
        0 once every subject has a line, 1 where one was refused.
    """
    if sys.platform != "win32":
        os.setpriority(os.PRIO_PROCESS, 0, 19)
    if sys.platform == "darwin":
        ctypes.CDLL(None).setiopolicy_np(3, 0, 2)
    root = Path((await run_process(("git", "rev-parse", "--show-toplevel"))).stdout.decode().strip())
    book = record or root / RECORD

    def known(token: str, grades: dict[str, Grade], /) -> dict[Judge, float]:
        settled = {subject.name: subject.known for subject in subjects(token, library).default_value(()) if subject.known is not None}
        apart = [(judge, grades[name].judges[judge], grade) for name, grade in settled.items() if name in grades for judge in grades[name].judges]
        means = {judge: [sum(heard.grades.values()) / len(heard.grades) - grade for own, heard, grade in apart if own is judge and heard.grades] for judge in Judge}
        return {judge: sum(held) / len(held) for judge, held in means.items() if held}

    def beside(subject: Subject, /) -> Outcome[Source | None]:
        if reference is not None:
            return subjects(reference, library).map(lambda held: held[0].source)
        folder = titles(library).get(subject.title)
        return Ok(None) if not subject.title else Maps.of(folder, subject.width) if folder is not None else Error(Fault.of(Reason.ABSENT, library, member=subject.title))

    async def shown(studio: Studio, grades: dict[str, Grade], subject: Subject, /) -> bool:
        outcome = await beside(subject).abind(lambda real: rounded(studio, subject, real))
        prior = grades.get(subject.name)
        match outcome.bind(lambda grade: Ok(prior) if prior is not None and prior == msgspec.structs.replace(grade, at=prior.at, commit=prior.commit) else appended(book, grade)):
            case Ok(grade):
                sys.stdout.write(f"{grade.line}\n")
                sys.stdout.flush()
                return True
            case Error(faults):
                sys.stderr.writelines(f"{subject.name}: {fault.message}\n" for fault in faults)
                return False

    match standing(book), accumulated(subjects(word, library) for word in words):
        case Ok(grades), Ok(()):
            sys.stdout.writelines(f"{grade.line}\n" for grade in grades.values())
            return 0
        case Ok(grades), Ok(groups):
            with shaders(root, commit) as source:
                studio = Studio(
                    root=root,
                    shaders=source,
                    views=views,
                    lights=frozenset(lights),
                    pixels=pixels,
                    seed=seed,
                    kind=kind,
                    judges={judge: CapacityLimiter(12) for judge in judges or ()},
                    strays=known("calibration", dict(grades)),
                    drawing=CapacityLimiter(sandboxes),
                )
                done = await gathered(*(shown(studio, dict(grades), subject) for group in groups for subject in group))
            swept(grade.digest for grade in standing(book).default_value({}).values())
            return int(not all(done))
        case refused, unread:
            sys.stderr.writelines(f"{fault.message}\n" for outcome in (refused, unread) if isinstance(outcome, Error) for fault in outcome.error)
            return 1


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["app"]
