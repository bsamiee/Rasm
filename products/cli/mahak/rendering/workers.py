"""Drawing windows of a surface: here or on another machine, each window by a Blender of its own and once for all that asks for it."""

import ast
from collections.abc import Iterable, Mapping
from functools import cache
from importlib.util import find_spec
from itertools import batched, starmap
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import sysconfig
import tempfile
import threading
from typing import Final, Self

import anyio
from anyio import to_thread
from expression import Error, Ok, Some
import msgspec
import OpenImageIO

from rasm.mahak.rendering.drawings import Drawing, Job, Report
from rasm.mahak.subjects.captures import Evidence
from rasm.mahak.tasks import gathered
from rasm.mahak.views.frames import Frame
from rasm.mahak.views.windows import Window
from rasm.records.faults import accumulated, completed, Fault, Faults, Outcome, Reason
from rasm.records.files import make_folder, move, RecordFile
from rasm.records.hashes import content_hash
from rasm.records.iterables import reachable
from rasm.render_jobs.workers.processes import run_with_files

# --- [VALUES] ---------------------------------------------------------------------------

SCENE: Final = Path(__file__).with_name("scene.py")
REQUEST: Final = "request.json"
REPORT: Final = "report.json"
WORKER: Final = "worker.json"
OUT: Final = "out"

# --- [TYPES] ----------------------------------------------------------------------------


class Worker(msgspec.Struct, frozen=True, kw_only=True):
    """What draws somewhere: the drawing code by its content, and the build of Blender it starts."""

    code: str
    blender: str


class Work(msgspec.Struct, frozen=True, kw_only=True):
    """A window to draw, its maps by their names beside it and the folder its pictures are kept in."""

    job: Job
    maps: Mapping[str, Path]
    folder: Path


class Renderer(msgspec.Struct, frozen=True, kw_only=True):
    """A place to draw, with the folder drawn windows are kept in by all they follow from.

    `words` run a shell line given as their last argument on another machine that has Mahak installed (`ssh studio`).
    Without words this machine draws, one window at a time whatever the limit, as a Blender uses every core.
    """

    words: tuple[str, ...]
    limiter: anyio.CapacityLimiter
    folder: Path
    blender: Path | None = None
    worker: Worker | None = None

    @classmethod
    async def open(cls, words: tuple[str, ...], limiter: anyio.CapacityLimiter, folder: Path, blender: Path | None = None, /) -> Outcome[Self]:
        """Asks a place what it draws with, which refuses where its drawing code is another."""
        asked = cls(words=words, limiter=limiter if words else anyio.CapacityLimiter(1), folder=folder, blender=blender)
        return (await make_folder(folder).abind(lambda _: asked.sent({}, ()))).map(lambda answer: msgspec.structs.replace(asked, worker=answer[0]))

    async def drawn(self, drawing: Drawing, windows: tuple[Window, ...], /) -> Outcome[Evidence]:
        """Draws the windows of a surface that no earlier run drew.

        A place that fails is asked again for what is left as long as each try brings a window, and once more after one that brings none.

        Returns:
            Every picture with what drawing it found, a refused window among those omitted, or a fault where the surface was never formed.
        """
        folders = tuple(self.folder / "views" / content_hash(Job, drawing.name, window, self.worker).hex() for window in windows)
        lacking = {folder: window for folder, window in zip(folders, windows, strict=True) if not (folder / REPORT).is_file()}
        with tempfile.TemporaryDirectory() as scratch:
            jobs = await to_thread.run_sync(drawing.jobs, tuple(lacking.values()), Path(scratch))
            match make_folder(self.folder / "views").bind(lambda _: jobs):
                case Ok(held):
                    sent = await self.tried(drawing.files, tuple(Work(job=job, maps=maps, folder=folder) for folder, (job, maps) in zip(lacking, held, strict=True)), spare=True)
                case Error() as refused:
                    return refused
        return await to_thread.run_sync(lambda: sent.bind(lambda answers: evidence(drawing, windows, folders, {folder: said for _, left in answers for folder, said in left.items()})))

    async def tried(self, files: Mapping[str, bytes | Path], work: tuple[Work, ...], /, *, spare: bool) -> Outcome[tuple[tuple[Worker, Mapping[Path, tuple[str, ...]]], ...]]:
        """Sends windows side by side, and those a failure left again."""
        sent = accumulated(await gathered(*(self.sent(files, batch) for batch in batched(work, 6 if self.words else max(len(work), 1)))))
        left = tuple(held for held in work if not (held.folder / REPORT).is_file())
        match sent:
            case Error() if spare or len(left) < len(work):
                return await self.tried(files, left, spare=len(left) < len(work))
            case _:
                return sent

    async def sent(self, files: Mapping[str, bytes | Path], work: tuple[Work, ...], /) -> Outcome[tuple[Worker, Mapping[Path, tuple[str, ...]]]]:
        """Draws windows sharing the files that form their surface and keeps each as it is done, with what refused the rest by their folder. A drawing given up ends its machine with it."""
        jobs = {f"jobs/{at:03}/{name}": content for at, held in enumerate(work) for name, content in (("job.json", msgspec.json.encode(held.job)), *held.maps.items())}
        request = {REQUEST: msgspec.json.encode(drawing_code()), **files, **jobs}
        stopped = threading.Event()
        here = (str(Path(sys.executable).with_name("mahak")), "draw", *(("--blender", str(self.blender)) if self.blender is not None else ()))

        def exchanged() -> Outcome[tuple[Worker, Mapping[Path, tuple[str, ...]]]]:
            workers, refused = list[Worker](), dict[Path, tuple[str, ...]]()

            def received(name: str, path: Path, /) -> Outcome[object]:
                match Path(name).name:
                    case place if place == WORKER:
                        return RecordFile(path=path, decoder=msgspec.json.Decoder(Worker)).read().map(workers.append)
                    case place:
                        target = work[int(place)].folder
                        return kept(path, target).map(lambda said: refused.update({target: said} if said else {}))

            def told(faults: Faults, /) -> Faults:
                """Says what the machine printed in place of the command that ran it, the script it was sent named alone."""
                match faults[0].cause:
                    case subprocess.CalledProcessError(cmd=(*_, str(script)), returncode=status, output=printed):
                        said = str(printed or "").replace(shlex.quote(script), "the drawing script").replace(script, "the drawing script")
                        return Fault.of(Reason.FAILED, f"drawing on {' '.join(self.words) or 'this machine'}", refusal(said) or f"It printed nothing and ended with status {status}")
                    case _:
                        return faults

            done = run_with_files(("mahak", "draw") if self.words else here, request, received, command=self.words, scratch=self.folder, stopped=stopped)
            return done.map_error(told).bind(lambda _: Ok((workers[0], refused)) if workers else Error(Fault.of(Reason.ABSENT, "the drawing machine", member="answer")))

        try:
            return await to_thread.run_sync(exchanged, abandon_on_cancel=True, limiter=self.limiter)
        finally:
            stopped.set()


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [DRAWING]


def draw(folder: Path, blender: Path | None = None, /) -> Outcome[None]:
    """Draws the request a folder holds, all `mahak draw` does without subjects, and prints the path of each finished window on a line of its own."""
    asked, code = folder.resolve(), drawing_code()
    match RecordFile(path=asked / REQUEST, decoder=msgspec.json.Decoder(str)).found():
        case Ok(Some(held)) if held == code:
            return found(blender).bind(lambda program: answered(asked, program))
        case Ok(Some(_)):
            return Error(Fault.of(Reason.UNMET, "the Mahak of the drawing machine", "Install the same one on both", member="the drawing code of the one that asks"))
        case Ok():
            return Error(Fault.of(Reason.ABSENT, asked, member="drawing request, and no subject was named"))
        case refused:
            return refused.map(lambda _: None)


def answered(folder: Path, program: str, /) -> Outcome[None]:
    """Forms the surface of a request once, then draws each window by a Blender of its own, so all it held is free before the next."""

    def spoken(*command: str | Path) -> tuple[int, bytes]:
        done = subprocess.run(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, check=False)
        return done.returncode, done.stdout

    def finished(name: str, content: msgspec.Struct, /) -> None:
        (folder / OUT / name).write_bytes(msgspec.json.encode(content))

    def named(name: str, /) -> None:
        sys.stdout.write(f"\n{OUT}/{name}\n")
        sys.stdout.flush()

    script, add = folder / "build.sh", f"import site; site.addsitedir({sysconfig.get_path('purelib')!r})"
    (folder / OUT).mkdir()
    match spoken(program, "--version"), spoken("bash", script, folder) if script.is_file() else (0, b""):
        case (0, build), (0, _):
            finished(WORKER, Worker(code=drawing_code(), blender=build.decode().strip()))
            named(WORKER)
        case (0, _), (_, said):
            return Error(Fault.of(Reason.FAILED, "forming the surface", refusal(said)))
        case (_, said), _:
            return Error(Fault.of(Reason.FAILED, program, refusal(said)))
    for job in sorted((folder / "jobs").glob("*")):
        target = folder / OUT / job.name
        target.mkdir()
        status, printed = spoken(program, "--background", "--factory-startup", "--python-exit-code", "1", "--python-expr", add, "--python", SCENE, "--", job, target)
        if not (target / REPORT).is_file():
            finished(f"{job.name}/{REPORT}", Report(refused=(f"Blender ended with status {status}. {refusal(printed)}",)))
        named(job.name)
    return Ok(None)


def refusal(printed: str | bytes, /, *, most: int = 8) -> str:
    """Tells why a tool refused by what it printed, the first lines that name an error before the last ones, few enough to pass whole through a machine's own report."""
    lines = (printed if isinstance(printed, str) else printed.decode(errors="replace")).strip().splitlines()
    return "\n".join(dict.fromkeys((*[line for line in lines if "error" in line.casefold()][:most], *lines[-most:])))[:2000]


def found(blender: Path | None, /) -> Outcome[str]:
    """Finds Blender where the caller says it is, else by `BLENDER_BIN`, on `PATH` or among a Mac's applications."""
    places = (str(blender),) if blender is not None else (os.environ.get("BLENDER_BIN", ""), "blender", "/Applications/Blender.app/Contents/MacOS/Blender")
    program = next((held for place in places if place and (held := shutil.which(place)) is not None), None)
    return Ok(program) if program is not None else Error(Fault.of(Reason.ABSENT, "this machine", f"Looked for {', '.join(filter(None, places))}", member="Blender"))


@cache
def drawing_code() -> str:
    """Identifies the code a window is drawn by: the scene and every module of this namespace it reaches, wherever they are installed."""
    namespace = f"{__name__.partition('.')[0]}."

    def imported(file: Path, /) -> Iterable[Path]:
        names = (
            name
            for node in ast.walk(ast.parse(file.read_bytes()))
            for name in (
                (node.module or "", *(f"{node.module}.{held.name}" for held in node.names))
                if isinstance(node, ast.ImportFrom)
                else (held.name for held in node.names)
                if isinstance(node, ast.Import)
                else ()
            )
        )
        return (path for name in names if name.startswith(namespace) and (path := located(name)) is not None)

    files = reachable((SCENE,), imported)
    return content_hash(Worker, *sorted(file.read_bytes() for file in files)).hex()


def located(name: str, /) -> Path | None:
    """File of a module, None for a name a module holds."""
    parent, _, leaf = name.rpartition(".")
    package = find_spec(parent)
    folders = tuple(package.submodule_search_locations or ()) if package is not None else ()
    places = (Path(folder) / place for folder in folders for place in (f"{leaf}.py", f"{leaf}/__init__.py"))
    return next((place for place in places if place.is_file()), None)


# --- [EVIDENCE]


def kept(source: Path, target: Path, /) -> Outcome[tuple[str, ...]]:
    """Keeps a drawn window, or says what refused it."""

    def moved(report: Report, /) -> Outcome[tuple[str, ...]]:
        match Ok(target) if report.refused else move(source, target):
            case Error((Fault(cause=FileExistsError()),)):
                return Ok(())
            case outcome:
                return outcome.map(lambda _: report.refused)

    return RecordFile(path=source / REPORT, decoder=msgspec.json.Decoder(Report)).read().bind(moved)


def evidence(drawing: Drawing, windows: tuple[Window, ...], folders: tuple[Path, ...], refused: Mapping[Path, tuple[str, ...]], /) -> Outcome[Evidence]:
    """Reads the pictures of drawn windows with what drawing each found, and names the frames of refused ones."""
    lying = tuple((window, folder) for window, folder in zip(windows, folders, strict=True) if folder not in refused)
    asked = tuple((window, frame, folder / frame.file, at) for at, (window, folder) in enumerate(lying) for frame in window.frames)
    left = tuple(f"{frame.match} was refused. {' '.join(refused[folder])}" for window, folder in zip(windows, folders, strict=True) if folder in refused for frame in window.frames)

    def told(reports: tuple[Report, ...], /) -> Evidence:
        def shown(window: Window, frame: Frame, file: Path, report: Report, /) -> tuple[Frame, Path]:
            spec = OpenImageIO.ImageBuf(str(file)).spec()
            return drawing.shown(window, frame, (spec.width, spec.height), report.whites.get(frame.file)), file

        def stated(values: Iterable[str], /) -> str:
            return ", ".join(sorted(dict.fromkeys(filter(None, values))))

        present = tuple((window, frame, file, reports[at]) for window, frame, file, at in asked if file.is_file())
        origin = drawing.provenance
        earlier = {"source renderer": origin.renderer, "source transform": origin.output_transform}
        settings = {name: stated(report.settings.get(name, "") for report in reports) for report in reports for name in report.settings}
        return Evidence(
            frames=tuple(starmap(shown, present)),
            identity=drawing.name,
            provenance=msgspec.structs.replace(
                origin,
                renderer=stated(report.renderer for report in reports),
                output_transform=stated(report.output_transform for report in reports),
                settings={**origin.settings, **settings, **{name: value for name, value in earlier.items() if value}},
            ),
            faults=tuple(dict.fromkeys(fault for report in reports for fault in report.faults)),
            omitted=(
                *left,
                *(f"unused map {file.name}" for file in (drawing.textures.unmatched if drawing.textures is not None else ())),
                *(f"{frame.match} was not drawn" for _, frame, file, _ in asked if not file.is_file()),
            ),
            motion={name: max(report.motion.get(name, 0.0) for report in reports) for report in reports for name in report.motion},
        )

    return completed(RecordFile(path=folder / REPORT, decoder=msgspec.json.Decoder(Report)).read() for _, folder in lying).map(told)
