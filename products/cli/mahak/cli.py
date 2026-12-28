"""Compare captured or formed visual work with a reference and keep each study."""

from collections.abc import AsyncIterable
from contextlib import nullcontext
from importlib import metadata
from itertools import chain
from pathlib import Path
import shlex
import sys
from typing import Annotated, Final
from uuid import uuid4

import anyio
from anyio import CapacityLimiter, run_process
from cyclopts import App, config, Parameter
from cyclopts.types import NonNegativeInt, PositiveFloat, PositiveInt
from expression import Error, Ok
from expression.extra.result import catch
import msgspec
import platformdirs

from rasm.mahak.judges import Judge
from rasm.mahak.record import appended, Grade, recorded, standing
from rasm.mahak.rendering.shaders import shaders
from rasm.mahak.rendering.workers import Renderer
from rasm.mahak.rounds import compare, Study
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.catalog import Catalog, Subject
from rasm.mahak.subjects.designs import Design
from rasm.mahak.subjects.maps import Maps
from rasm.mahak.tasks import gathered
from rasm.mahak.views.lights import Light
from rasm.mahak.views.shots import View
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Name

# --- [VALUES] ---------------------------------------------------------------------------

RECORD: Final = Path("tests/libs/cpp/graphics/materials/grades.jsonl")

# --- [OPERATIONS] -----------------------------------------------------------------------


def written(outcomes: AsyncIterable[Outcome[object]] | None, /) -> int:
    """Writes each result as one JSON line and each fault as one line of its own as they arrive, and answers 1 after a fault."""

    async def lines(outcomes: AsyncIterable[Outcome[object]], /) -> int:
        status = 0
        async for outcome in outcomes:
            match outcome:
                case Ok(value):
                    sys.stdout.buffer.write(msgspec.json.encode(value, enc_hook=str) + b"\n")
                    sys.stdout.flush()
                case Error(faults):
                    sys.stderr.writelines(f"{fault.message}\n" for fault in faults)
                    status = 1
        return status

    return 0 if outcomes is None else anyio.run(lines, outcomes)


# --- [COMPOSITION] ----------------------------------------------------------------------

_DISTRIBUTION: Final = metadata.distribution(__name__.rpartition(".")[0])
(_CONSOLE,) = _DISTRIBUTION.entry_points.select(group="console_scripts", module=__name__)
app = App(
    name=_CONSOLE.name, help=_DISTRIBUTION.metadata["Summary"], version=_DISTRIBUTION.version, default_parameter=Parameter(negative=()), config=config.Env(f"{_CONSOLE.name.upper()}_", command=False)
)
app.command(f"{__name__.rpartition('.')[0]}.rendering.pictures:draw", help="Draw subjects square on at any width and light.", result_action=(written, "sys_exit"))

# --- [ENTRY_POINTS] ---------------------------------------------------------------------


@app.default
async def graded(
    *words: str,
    reference: str | None = None,
    medium: Medium | None = None,
    width: PositiveFloat | None = None,
    judges: Annotated[tuple[Judge, ...] | None, Parameter(consume_multiple=True)] = tuple(Judge),
    models: dict[str, str] | None = None,
    views: Annotated[tuple[View, ...], Parameter(consume_multiple=True)] = tuple(View),
    lights: Annotated[tuple[Light, ...], Parameter(consume_multiple=True)] = tuple(Light),
    pixels: PositiveInt | None = None,
    rate: PositiveFloat | None = None,
    worker: str = "",
    sandboxes: PositiveInt = 1,
    blender: Path | None = None,
    library: Annotated[tuple[Path, ...], Parameter(consume_multiple=True)] = (),
    commit: str = "",
    seed: NonNegativeInt = 0,
    study: str | None = None,
    record: Path | None = None,
) -> int:
    """Grades each subject, or lists the latest study of each subject and route.

    Args:
        words: Stills, clips, folders of frames or material maps, capture manifests, comparison lists, titles of the library, preset chains or design JSON.
        reference: What every word stands beside, in place of what each names itself.
        medium: What loose pictures are graded as.
        width: Meters across that loose pictures and map sets span where nothing states it.
        judges: Model families to ask, or none to prepare anonymous review packets.
        models: Explicit model for a family, for example --models.codex MODEL.
        views: Physical views to draw for both planned surfaces.
        lights: Lights to draw among those of each planned view.
        pixels: Native still width to evaluate for shader views.
        rate: Frames per second of loose numbered sequences. Omit to retain their order without assuming a cadence.
        worker: Words that run a shell line on another machine that has Mahak installed, such as `ssh studio`. This one draws without them.
        sandboxes: Workers drawing side by side.
        blender: Blender that draws on this machine.
        library: Folders holding references by title, each a map set or a folder with a `captures.json`.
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

    catalog = Catalog(library=tuple(path.expanduser() for path in library), presets=True, medium=medium, width=width, rate=rate)

    async def shown(plan: Study, subject: Subject, chosen: Subject | None, /) -> bool:
        outcome = await (catalog.opposite(subject) if chosen is None else Ok(chosen)).abind(lambda real: compare(plan, subject, real))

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
    comparison = catalog.subject(reference) if reference is not None and words else Ok(None)
    found = tuple(chain.from_iterable(map(catalog.subjects, words)))
    sys.stderr.writelines(f"{fault.message}\n" for outcome in found if isinstance(outcome, Error) for fault in outcome.error)
    match recorded(book), panel, comparison:
        case Ok(history), Ok(), Ok() if not words:
            sys.stdout.writelines(f"{grade.line}\n" for grade in standing(history))
            return 0
        case Ok(history), Ok(selected_models), Ok(real):
            work = tuple({outcome.ok.word: outcome.ok for outcome in found if isinstance(outcome, Ok)}.values())
            sources = tuple(subject.source for subject in (*work, real) if subject is not None)
            cache = platformdirs.user_cache_path(_CONSOLE.name, ensure_exists=True)
            drawing = any(isinstance(source, Design | Maps) for source in sources) or any(subject.reference is not None or subject.title for subject in work)
            opened = await Renderer.open(tuple(shlex.split(worker)), CapacityLimiter(sandboxes), cache, blender) if drawing else Ok(None)
            sys.stderr.writelines(f"{fault.message}\n" for fault in (opened.error if isinstance(opened, Error) else ()))
            with shaders(root / "libs/cpp", commit) if any(isinstance(source, Design) for source in sources) else nullcontext() as source:
                plan = Study(
                    shaders=source,
                    views=views,
                    lights=frozenset(lights),
                    pixels=pixels,
                    seed=seed,
                    identifier=study or uuid4().hex,
                    judges={judge: (selected_models.get(judge, judge.model), CapacityLimiter(4)) for judge in judges or ()},
                    history=history,
                    cache=cache,
                    renderer=opened.default_value(None),
                )
                done = await gathered(*(shown(plan, subject, real) for subject in work))
            return int(not all(done) or any(isinstance(outcome, Error) for outcome in found))
        case refused:
            sys.stderr.writelines(f"{fault.message}\n" for outcome in refused if isinstance(outcome, Error) for fault in outcome.error)
            return 1


# --- [EXPORTS] --------------------------------------------------------------------------


__all__ = ["app"]
