"""Compare captured or formed visual work with a reference and keep each study."""

from contextlib import nullcontext
from importlib import metadata
from pathlib import Path
import sys
from typing import Annotated, Final
from uuid import uuid4

from anyio import CapacityLimiter, run_process
from cyclopts import App, config, Parameter
from cyclopts.types import NonNegativeInt, PositiveFloat, PositiveInt
from expression import Error, Ok
from expression.extra.result import catch
import msgspec

from rasm.mahak.drawing import shaders
from rasm.mahak.judges import Judge
from rasm.mahak.record import appended, Grade, recorded, standing
from rasm.mahak.rounds import compare, Study
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects import Design, mapped, Subject, subjects
from rasm.mahak.tasks import gathered
from rasm.mahak.views.lights import Light
from rasm.mahak.views.shots import View
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.fields import Name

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
    kind: Medium | None = None,
    judges: Annotated[tuple[Judge, ...] | None, Parameter(consume_multiple=True)] = tuple(Judge),
    models: dict[str, str] | None = None,
    views: Annotated[tuple[View, ...], Parameter(consume_multiple=True)] = tuple(View),
    lights: Annotated[tuple[Light, ...], Parameter(consume_multiple=True)] = tuple(Light),
    pixels: PositiveInt | None = None,
    rate: PositiveFloat | None = None,
    sandboxes: PositiveInt = 48,
    pins: Annotated[tuple[Path, ...], Parameter(consume_multiple=True)] = (),
    library: Path = LIBRARY,
    commit: str = "",
    seed: NonNegativeInt = 0,
    study: str | None = None,
    record: Path | None = None,
) -> int:
    """Grades each subject, or lists the latest study of each subject and route.

    Args:
        words: Subjects, material families, preset chains, design JSON, stills, clips, frame folders or capture manifests.
        reference: One reference subject, such as a design, material maps, a still, a clip or a capture manifest.
        kind: The category of a loose picture, clip or frame folder.
        judges: Model families to ask, or none to prepare anonymous review packets.
        models: Explicit model for a family, for example --models.codex MODEL.
        views: Physical views to draw for both planned surfaces.
        lights: Lights to draw among those of each planned view.
        pixels: Native still width to evaluate for shader views.
        rate: Frames per second of loose numbered sequences. Omit to retain their order without assuming a cadence.
        sandboxes: Concurrent Cycles drawing workers.
        pins: Files stating the versions a drawing worker runs, such as lock files, so its views are drawn again once they change.
        library: Folder holding the titled reference map sets.
        commit: Revision supplying the CPU-lowered shader source, using the working tree when omitted.
        seed: Controls the deterministic sampling of physical or pixel positions.
        study: Study to resume, using a fresh identifier when omitted.
        record: Ledger to append, rooted in the repository when omitted.

    Returns:
        0 for a completed round, including an open result. 1 if acquisition was refused.
    """
    checkout = await run_process(("git", "rev-parse", "--show-toplevel"), check=False)
    root = Path(checkout.stdout.decode().strip())
    book = (record or root / RECORD).resolve()

    def opponent(held: tuple[Subject, ...], /) -> Outcome[Subject]:
        match held:
            case (only,):
                return Ok(only)
            case _:
                return Error(Fault.of(Reason.INVALID, reference or "", member="one reference subject"))

    async def shown(plan: Study, subject: Subject, chosen: Subject | None, /) -> bool:
        beside = mapped(library, subject.title, subject.width).map(lambda maps: Subject(name=subject.title, token=subject.title, source=maps)) if chosen is None and subject.title else Ok(chosen)
        outcome = await beside.abind(lambda real: compare(plan, subject, real))

        def logged(grade: Grade, /) -> Outcome[Grade]:
            prior = next((held for held in reversed(plan.history) if held.study == grade.study and held.digest == grade.digest), None)
            return Ok(prior) if prior is not None and prior == msgspec.structs.replace(grade, at=prior.at) else appended(book, grade)

        match outcome.bind(logged):
            case Ok(grade):
                sys.stdout.write(f"{grade.line}\n")
                sys.stdout.flush()
                return True
            case Error(faults):
                sys.stderr.writelines(f"{subject.name}: {fault.message}\n" for fault in faults)
                return False

    def selected() -> dict[Judge, Name]:
        return msgspec.convert({key: model.strip() for key, model in (models or {}).items()}, dict[Judge, Name])

    panel = catch(selected, exception=msgspec.ValidationError)().map_error(lambda error: Fault.of(Reason.INVALID, "models", error))
    comparison = subjects(reference, library, rate=rate).bind(opponent) if reference is not None and words else Ok(None)
    match recorded(book), accumulated(subjects(word, library, rate=rate) for word in words), panel, comparison:
        case Ok(history), Ok(()), Ok(), Ok():
            sys.stdout.writelines(f"{grade.line}\n" for grade in standing(history))
            return 0
        case Ok(history), Ok(groups), Ok(selected_models), Ok(real):
            work = tuple({(subject.token, subject.name, subject.kind): subject for group in groups for subject in group}.values())
            owns_design = any(isinstance(subject.source, Design) for subject in (*work, real) if subject is not None)
            with shaders(root, commit) if owns_design else nullcontext() as source:
                plan = Study(
                    root=root,
                    pins=tuple(path.resolve() for path in pins),
                    shaders=source,
                    views=views,
                    lights=frozenset(lights),
                    pixels=pixels,
                    seed=seed,
                    kind=kind,
                    identifier=study or uuid4().hex,
                    judges={judge: (selected_models.get(judge, judge.model), CapacityLimiter(4)) for judge in judges or ()},
                    history=history,
                    drawing=CapacityLimiter(sandboxes),
                )
                done = await gathered(*(shown(plan, subject, real) for subject in work))
            return int(not all(done))
        case refused:
            sys.stderr.writelines(f"{fault.message}\n" for outcome in refused if isinstance(outcome, Error) for fault in outcome.error)
            return 1


# --- [EXPORTS] --------------------------------------------------------------------------


__all__ = ["app"]
