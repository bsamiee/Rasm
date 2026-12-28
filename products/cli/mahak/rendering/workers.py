"""Drawing windows of a surface: here or on another machine, each window by a Blender of its own and once for all that asks for it."""

import ast
from collections.abc import Iterable, Iterator, Mapping
from functools import cache, partial
from importlib.util import find_spec
from itertools import batched, chain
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

from anyio import CapacityLimiter, to_thread
from expression import Error, Ok
import msgspec

from rasm.mahak.rendering.drawings import Drawing, Job, Report
from rasm.mahak.subjects.sources import Evidence
from rasm.mahak.tasks import gathered
from rasm.mahak.views.lights import skies
from rasm.mahak.views.windows import Window
from rasm.records.faults import accumulated, combined, completed, Fault, Faults, Outcome, present, Reason
from rasm.records.files import make_folder, move, RecordFile
from rasm.records.hashes import content_hash
from rasm.records.iterables import grouped, reachable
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


class Renderer(msgspec.Struct, frozen=True, kw_only=True):
    """A place to draw, with the folder drawn windows are kept in by all they follow from.

    `program` draws the request of the folder it starts in, up to `most` windows in one. `words` run a shell line given
    as their last argument on another machine that has Mahak installed (`ssh studio`), and no words mean this machine.
    """

    program: tuple[str, ...]
    words: tuple[str, ...] = ()
    most: int
    limiter: CapacityLimiter
    folder: Path
    worker: Worker | None = None

    @classmethod
    async def open(cls, words: tuple[str, ...], workers: int, folder: Path, blender: Path | None = None, /) -> Outcome[Self]:
        """Asks a place what it draws with, which refuses where its drawing code is another. This machine draws one request at a time whatever `workers` says, as a Blender uses every core."""
        here = str(Path(sys.executable).with_name("mahak")), "draw", *(() if blender is None else ("--blender", str(blender)))
        asked = (
            cls(program=("mahak", "draw"), words=words, most=6, limiter=CapacityLimiter(workers), folder=folder)
            if words
            else cls(program=here, most=1024, limiter=CapacityLimiter(1), folder=folder)
        )
        return (await make_folder(folder / "views").abind(lambda _: asked.sent({}, {}))).map(lambda answer: msgspec.structs.replace(asked, worker=answer[0]))

    async def drawn(self, drawing: Drawing, windows: tuple[Window, ...], /) -> Outcome[Evidence]:
        """Draws the windows of a surface that no earlier run drew.

        A place that fails is asked again for what is left as long as each try brings a window, and once more after one that brings none.

        Returns:
            Every picture with what drawing it found, a refused window among those omitted, or a fault where the surface was never formed.
        """
        folders = {self.folder / "views" / content_hash(Job, drawing.name, window, self.worker).hex(): window for window in windows}
        lacking = {folder: window for folder, window in folders.items() if not (folder / REPORT).is_file()}

        async def tried(files: Mapping[str, bytes | Path], work: Mapping[Path, Mapping[str, bytes | Path]], /, *, spare: bool) -> Outcome[Mapping[Path, Report]]:
            sent = accumulated(await gathered(*(self.sent(files, dict(batch)) for batch in batched(work.items(), self.most))))
            left = {folder: held for folder, held in work.items() if not (folder / REPORT).is_file()}
            if sent.is_error() and (spare or len(left) < len(work)):
                return await tried(files, left, spare=len(left) < len(work))
            return sent.map(lambda answers: {folder: report for _, reports in answers for folder, report in reports.items()})

        def ready(scratch: Path, /) -> Outcome[tuple[Mapping[str, bytes | Path], Mapping[Path, Mapping[str, bytes | Path]]]]:
            shown = skies((frame.rig for window in lacking.values() for frame in window.frames), self.folder)
            return combined(shown, drawing.jobs(lacking, scratch)).map(lambda pictures, jobs: ({**drawing.files, **pictures}, jobs))

        with tempfile.TemporaryDirectory() as scratch:
            work = await to_thread.run_sync(ready, Path(scratch))
            arrived = await work.abind(lambda held: tried(*held, spare=True))
        return await to_thread.run_sync(lambda: arrived.bind(partial(evidence, drawing, folders)))

    async def sent(self, files: Mapping[str, bytes | Path], work: Mapping[Path, Mapping[str, bytes | Path]], /) -> Outcome[tuple[Worker, Mapping[Path, Report]]]:
        """Draws windows sharing the files that form their surface, and keeps each in its folder as it is done. A drawing given up ends its machine with it."""
        jobs = {f"jobs/{folder.name}/{name}": content for folder, held in work.items() for name, content in held.items()}
        request, stopped = {REQUEST: msgspec.json.encode(drawing_code()), **files, **jobs}, threading.Event()

        def exchanged() -> Outcome[tuple[Worker, Mapping[Path, Report]]]:
            workers, reports = list[Worker](), dict[Path, Report]()

            def received(name: str, path: Path, /) -> Outcome[object]:
                match Path(name).name:
                    case place if place == WORKER:
                        return RecordFile(path=path, decoder=msgspec.json.Decoder(Worker)).read().map(workers.append)
                    case place:
                        target = self.folder / "views" / place
                        return kept(path, target).map(lambda report: reports.update({target: report}))

            def told(faults: Faults, /) -> Faults:
                """Says what the machine printed in place of the command that ran it, the script it was sent named alone."""
                match faults[0].cause:
                    case subprocess.CalledProcessError(cmd=(*_, str(script)), returncode=status, output=printed):
                        said = str(printed or "").replace(shlex.quote(script), "the drawing script").replace(script, "the drawing script")
                        return Fault.of(Reason.FAILED, f"drawing on {' '.join(self.words) or 'this machine'}", refusal(said) or f"It printed nothing and ended with status {status}")
                    case _:
                        return faults

            done = run_with_files(self.program, request, received, command=self.words, scratch=self.folder, stopped=stopped).map_error(told)
            return done.bind(lambda _: present("the drawing machine", "answer", next(iter(workers), None))).map(lambda worker: (worker, reports))

        try:
            return await to_thread.run_sync(exchanged, abandon_on_cancel=True, limiter=self.limiter)
        finally:
            stopped.set()


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [DRAWING]


def draw(folder: Path, blender: Path | None = None, /) -> Outcome[None]:
    """Draws the request a folder holds, all `mahak draw` does without subjects, and prints the path of each finished window on a line of its own."""
    asked = folder.resolve()
    return (
        RecordFile(path=asked / REQUEST, decoder=msgspec.json.Decoder(str))
        .found()
        .bind(partial(present, asked, "drawing request, and no subject was named"))
        .filter_with(
            lambda code: code == drawing_code(),
            lambda _: Fault.of(Reason.UNMET, "the Mahak of the drawing machine", "Install the same one on both", member="the drawing code of the one that asks"),
        )
        .bind(lambda _: found(blender))
        .bind(partial(answered, asked))
    )


def answered(folder: Path, program: str, /) -> Outcome[None]:
    """Forms the surface of a request once, then draws each window by a Blender of its own, so all it held is free before the next."""
    script, out = folder / "build.sh", folder / OUT
    add = f"import site; site.addsitedir({sysconfig.get_path('purelib')!r})"

    def finished(name: str, content: msgspec.Struct, place: Path, /) -> None:
        place.write_bytes(msgspec.json.encode(content))
        sys.stdout.write(f"\n{OUT}/{name}\n")
        sys.stdout.flush()

    def drawn(build: bytes, _: bytes, /) -> None:
        out.mkdir()
        finished(WORKER, Worker(code=drawing_code(), blender=build.decode().strip()), out / WORKER)
        for job in sorted((folder / "jobs").glob("*")):
            target = out / job.name
            target.mkdir()
            said = ran(program, "--background", "--factory-startup", "--python-exit-code", "1", "--python-expr", add, "--python", SCENE, "--", job, target)
            lost = Report(refused=(said.map(refusal).map_error(lambda faults: faults[0].message).merge(),))
            report = RecordFile(path=target / REPORT, decoder=msgspec.json.Decoder(Report)).read().default_value(lost)
            finished(job.name, report, target / REPORT)

    return combined(ran(program, "--version"), ran("bash", script, folder) if script.is_file() else Ok(b"")).map(drawn)


def ran(*command: str | Path, folder: Path | None = None) -> Outcome[bytes]:
    """Runs a tool to its end, and answers what it printed or why it refused."""
    done = subprocess.run(command, stdin=subprocess.DEVNULL, capture_output=True, cwd=folder, check=False)
    refused = f"It ended with status {done.returncode}. {refusal(done.stdout + done.stderr)}"
    return Ok(done.stdout) if done.returncode == 0 else Error(Fault.of(Reason.FAILED, Path(command[0]).name, refused))


def refusal(printed: str | bytes, /, *, most: int = 8) -> str:
    """Tells why a tool refused by what it printed, the first lines that name an error before the last ones, few enough to pass whole through a machine's own report."""
    lines = (printed if isinstance(printed, str) else printed.decode(errors="replace")).strip().splitlines()
    return "\n".join(dict.fromkeys((*[line for line in lines if "error" in line.casefold()][:most], *lines[-most:])))[:2000]


def found(blender: Path | None, /) -> Outcome[str]:
    """Finds Blender where the caller says it is, else by `BLENDER_BIN`, on `PATH` or among a Mac's applications."""
    places = (str(blender),) if blender is not None else tuple(filter(None, (os.environ.get("BLENDER_BIN"), "blender", "/Applications/Blender.app/Contents/MacOS/Blender")))
    absent = Fault.of(Reason.ABSENT, "this machine", f"Looked for {', '.join(places)}", member="Blender")
    return next(map(Ok, filter(None, map(shutil.which, places))), Error(absent))


@cache
def drawing_code() -> str:
    """Identifies the code a window is drawn by: the scene and every module of this namespace it reaches, wherever they are installed."""
    namespace = f"{__name__.partition('.')[0]}."

    def named(node: ast.AST, /) -> tuple[str, ...]:
        match node:
            case ast.ImportFrom(module=str(module), names=names):
                return (module, *(f"{module}.{held.name}" for held in names))
            case ast.Import(names=names):
                return tuple(held.name for held in names)
            case _:
                return ()

    def imported(file: Path, /) -> Iterator[Path]:
        names = chain.from_iterable(map(named, ast.walk(ast.parse(file.read_bytes()))))
        return chain.from_iterable(located(name) for name in names if name.startswith(namespace))

    return content_hash(Worker, *sorted(file.read_bytes() for file in reachable((SCENE,), imported))).hex()


def located(name: str, /) -> Iterator[Path]:
    """File of a module, nothing for a name a module holds."""
    parent, _, leaf = name.rpartition(".")
    package = find_spec(parent)
    folders = () if package is None else package.submodule_search_locations or ()
    return (place for folder in folders for place in (Path(folder, f"{leaf}.py"), Path(folder, leaf, "__init__.py")) if place.is_file())


# --- [EVIDENCE]


def kept(source: Path, target: Path, /) -> Outcome[Report]:
    """Keeps a drawn window and answers its report. One that was refused stays out, so the next run asks for it again."""

    def moved(report: Report, /) -> Outcome[Report]:
        match Ok(target) if report.refused else move(source, target):
            case Error((Fault(cause=FileExistsError()),)):
                return Ok(report)
            case outcome:
                return outcome.map(lambda _: report)

    return RecordFile(path=source / REPORT, decoder=msgspec.json.Decoder(Report)).read().bind(moved)


def evidence(drawing: Drawing, folders: Mapping[Path, Window], arrived: Mapping[Path, Report], /) -> Outcome[Evidence]:
    """States the pictures of drawn windows with what drawing each found, those that just arrived by their report and the rest by the one kept, and names what is missing."""

    def told(reports: tuple[Report, ...], /) -> Evidence:
        rows = tuple((window, frame, folder / frame.file, report) for (folder, window), report in zip(folders.items(), reports, strict=True) for frame in window.frames)
        missing = ((frame.match, " ".join(report.refused)) for _, frame, _, report in rows if frame.file not in report.pictures)
        origin, settings = drawing.provenance, grouped(chain.from_iterable(report.settings.items() for report in reports))
        earlier = {"source renderer": origin.renderer, "source transform": origin.output_transform}
        return Evidence(
            frames=tuple((drawing.shown(window, frame, report.pictures[frame.file]), file) for window, frame, file, report in rows if frame.file in report.pictures),
            identity=drawing.name,
            provenance=msgspec.structs.replace(
                origin,
                renderer=listed(report.renderer for report in reports),
                output_transform=listed(report.output_transform for report in reports),
                settings={**origin.settings, **{name: listed(values) for name, values in settings.items()}, **{name: value for name, value in earlier.items() if value}},
            ),
            faults=tuple(dict.fromkeys(chain.from_iterable(report.faults for report in reports))),
            omitted=(*(f"{match} was refused. {said}" if said else f"{match} was not drawn" for match, said in missing), *(f"unused map {file.name}" for file in drawing.unused)),
            motion={name: max(shares) for name, shares in grouped(chain.from_iterable(report.motion.items() for report in reports)).items()},
        )

    read = (Ok(arrived[folder]) if folder in arrived else RecordFile(path=folder / REPORT, decoder=msgspec.json.Decoder(Report)).read() for folder in folders)
    return completed(read).map(told)


def listed(values: Iterable[str], /) -> str:
    """Lists each value once."""
    return ", ".join(sorted(dict.fromkeys(filter(None, values))))
