"""Drawing windows of a surface: here or on another machine, each window by a Blender of its own and once for all that asks for it."""

import ast
from collections.abc import Iterable, Iterator, Mapping
import copy
from functools import cache, partial
from importlib.util import find_spec
from itertools import batched, chain
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import sysconfig
import tarfile
import tempfile
import threading
from typing import Final, Self
import zlib

from anyio import CapacityLimiter, to_thread
from expression import Error, Ok
import msgspec

from rasm.cli.tasks import gathered
from rasm.mahak.rendering.drawings import Drawing, Files, Job, jobs, most_held, Report
from rasm.mahak.subjects.sources import Evidence
from rasm.mahak.views.frames import Factor, Frame
from rasm.mahak.views.lights import sky_files
from rasm.mahak.views.regions import SurfaceRegion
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

# --- [TYPES] ----------------------------------------------------------------------------


class Renderer(msgspec.Struct, frozen=True, kw_only=True):
    """A place to draw, with the folder pictures are kept in by all they follow from.

    `program` draws the request of the folder it starts in, up to `most` windows in one, by the `words` that run a shell line on another machine (`ssh studio`) or on this one without any. `blender` is the build it answered with.
    """

    program: tuple[str, ...]
    words: tuple[str, ...] = ()
    most: int
    limiter: CapacityLimiter
    folder: Path
    blender: str = ""

    @classmethod
    async def open(cls, words: tuple[str, ...], workers: int, folder: Path, blender: Path | None = None, /) -> Outcome[Self]:
        """Asks a place what it draws with, which refuses where its drawing code is another. This machine draws one request at a time, as a Blender uses every core."""
        here = str(Path(sys.executable).with_name("mahak")), "draw", *(() if blender is None else ("--blender", str(blender)))
        program, most, side = (("mahak", "draw"), 6, workers) if words else (here, 1024, 1)
        asked = cls(program=program, words=words, most=most, limiter=CapacityLimiter(side), folder=folder)
        return (await make_folder(folder).abind(lambda _: asked.sent({}, {}, {}))).map(lambda build: msgspec.structs.replace(asked, blender=build))

    async def drawn(self, drawing: Drawing, windows: tuple[SurfaceRegion, ...], /) -> Outcome[Evidence]:
        """Draws the pictures no earlier run drew, asking again for the windows that are left while each try brings one and once more after one that brings none.

        Returns:
            Every picture with what drawing it found, or a fault where the surface was never formed.
        """
        arrived = dict[Path, Report]()

        def named(window: SurfaceRegion, /) -> Iterator[tuple[Path, SurfaceRegion, Frame]]:
            """Names each picture by the ground it lies on and by all else its pixels follow from, whatever is drawn or said with it."""
            ground = self.folder / "views" / content_hash(SurfaceRegion, drawing.name, copy.replace(window, frames=()), drawing_code(), self.blender).hex()
            for frame in window.frames:
                yield ground / content_hash(Frame, shown(frame)).hex(), window, frame

        async def tried(files: Files, work: Mapping[Path, Files], /, *, spare: bool = True) -> Outcome[tuple[str, ...]]:
            sent = accumulated(await gathered(*(self.sent(files, dict(batch), arrived) for batch in batched(work.items(), self.most))))
            left = {folder: held for folder, held in work.items() if folder not in arrived}
            brought = len(left) < len(work)
            return await tried(files, left, spare=brought) if sent.is_error() and (spare or brought) else sent

        def ready(scratch: Path, /) -> Outcome[tuple[Files, Mapping[Path, Files]]]:
            """States the files of the surface, and those of each window with the pictures it lacks, by the folder they go to."""

            def stated(held: Mapping[Path, tuple[Path, Report]], /) -> Outcome[tuple[Files, Mapping[Path, Files]]]:
                work = dict[Path, SurfaceRegion]()
                for (ground, window), rows in grouped(((place.parent, window), (place.name, frame)) for place, window, frame in pictures if place not in held).items():
                    frames = {name: copy.replace(shown(frame), source=name) for name, frame in rows}
                    folder = ground / content_hash(Job, ground.name, tuple(frames)).hex()
                    if not (folder / REPORT).is_file():
                        work[folder] = copy.replace(window, frames=tuple(frames.values()))
                seen = sky_files((frame.rig for window in work.values() for frame in window.frames), self.folder)
                return combined(seen, jobs(drawing, work, scratch)).map(lambda skies, work: ({**drawing.files, **skies}, work))

            return kept(place.parent for place, _, _ in pictures).bind(stated)

        def found() -> Outcome[Evidence]:
            refused = {folder.parent: report.refused for folder, report in arrived.items()}
            return kept(place.parent for place, _, _ in pictures).map(lambda held: evidence(drawing, pictures, held, refused))

        pictures = tuple(chain.from_iterable(map(named, windows)))
        with tempfile.TemporaryDirectory() as scratch:
            work = await to_thread.run_sync(ready, Path(scratch))
            done = await work.abind(lambda held: tried(*held))
        return await to_thread.run_sync(lambda: done.bind(lambda _: found()))

    async def sent(self, files: Files, work: Mapping[Path, Files], arrived: dict[Path, Report], /) -> Outcome[str]:
        """Draws windows that share the files of their surface, keeps each as it is done, and answers with the build of Blender that drew them. A drawing given up ends its machine with it."""
        asked = {f"jobs/{folder.name}/{name}": content for folder, held in work.items() for name, content in held.items()}
        request, stopped = {REQUEST: msgspec.json.encode(drawing_code()), **files, **asked}, threading.Event()
        builds, folders = list[str](), {folder.name: folder for folder in work}

        def received(_name: str, path: Path, /) -> Outcome[object]:
            if path.name == WORKER:
                return RecordFile(path=path, decoder=msgspec.json.Decoder(str)).read().map(builds.append)
            return present("the request", path.name, folders.get(path.name)).bind(lambda target: stored(path, target).map(lambda report: arrived.update({target: report})))

        def told(faults: Faults, /) -> Faults:
            """Says where drawing ended and what the machine printed, without the script it was sent."""
            match faults[0]:
                case Fault(cause=subprocess.CalledProcessError(cmd=(*_, str(script)), returncode=status, output=printed)):
                    said = refusal(status, str(printed or "").replace(script, "the drawing script"))
                case Fault(cause=ConnectionError() | EOFError() | tarfile.TarError() | zlib.error() as cut):
                    said = f"The connection was lost before all of a window had arrived. {cut}"
                case Fault(reason=Reason.FAILED, cause=OSError() as refused):
                    said = str(refused)
                case _:
                    return faults
            return Fault.of(Reason.FAILED, f"drawing on {' '.join(self.words) or 'this machine'}", said)

        exchanged = partial(run_with_files, self.program, request, received, command=self.words, scratch=self.folder, stopped=stopped)
        try:
            done = await to_thread.run_sync(exchanged, abandon_on_cancel=True, limiter=self.limiter)
        finally:
            stopped.set()
        return done.map_error(told).bind(lambda _: present("the drawing machine", "answer", next(iter(builds), None)))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [DRAWING]


def draw(folder: Path, blender: Path | None = None, /) -> Outcome[None]:
    """Draws the request a folder holds, and prints the path of each finished window on a line of its own."""
    asked = folder.resolve()
    read = RecordFile(path=asked / REQUEST, decoder=msgspec.json.Decoder(str)).found().bind(partial(present, asked, "drawing request, and no subject was named"))
    other = Fault.of(Reason.UNMET, "the Mahak of the drawing machine", "Install the same one on both", member="the drawing code of the one that asks")
    return read.filter_with(lambda code: code == drawing_code(), lambda _: other).bind(lambda _: found(blender)).bind(partial(answered, asked))


def answered(folder: Path, program: str, /) -> Outcome[None]:
    """Forms the surface of a request once, then draws each window by a Blender of its own."""
    script, out = folder / "build.sh", folder / "out"
    add = f"import site; site.addsitedir({sysconfig.get_path('purelib')!r})"

    def finished(name: str, content: Report | str, place: Path, /) -> None:
        place.write_bytes(msgspec.json.encode(content))
        sys.stdout.write(f"\n{out.name}/{name}\n")
        sys.stdout.flush()

    def drawn(build: bytes, _: bytes, /) -> None:
        out.mkdir()
        finished(WORKER, build.decode().strip(), out / WORKER)
        for job in sorted((folder / "jobs").glob("*")):
            target = out / job.name
            target.mkdir()
            said = ran(program, "--background", "--factory-startup", "--console-crash-handler", "--python-exit-code", "1", "--python-expr", add, "--python", SCENE, "--", job, target)
            lost = Report(refused=said.map(lambda printed: refusal(0, printed.decode(errors="replace"))).map_error(lambda faults: faults[0].message).merge())
            finished(job.name, reported(target).default_value(lost), target / REPORT)

    return combined(ran(program, "--version"), ran("bash", script, folder) if script.is_file() else Ok(b"")).map(drawn)


def ran(*command: str | Path, folder: Path | None = None) -> Outcome[bytes]:
    """Runs a tool to its end, and answers what it printed or why it refused."""
    try:
        done = subprocess.run(command, stdin=subprocess.DEVNULL, capture_output=True, cwd=folder, check=False)
    except OSError as error:
        return Error(Fault.of(Reason.FAILED, Path(command[0]).name, error))
    if done.returncode == 0:
        return Ok(done.stdout)
    said = refusal(done.returncode, (done.stdout + done.stderr).decode(errors="replace"))
    return Error(Fault.of(Reason.FAILED, Path(command[0]).name, f"{said}{starved(done.returncode)}"))


def starved(status: int, /) -> str:
    """Says how much memory a tool held that the system ended for want of it, beside what this machine has."""
    if sys.platform == "win32" or status not in {-signal.SIGKILL, 128 + signal.SIGKILL}:
        return ""
    room = os.sysconf("SC_PAGE_SIZE") * os.sysconf("SC_PHYS_PAGES") / 1e9
    return f" It held {most_held(children=True):.3g} GB of the {room:.3g} GB here. Draw on a machine with more, or with fewer `--pixels`"


def refusal(status: int, printed: str, /) -> str:
    """Says how a tool ended and why by what it printed: lines that name an error, the last ones, and all of the report a crash of Blender leaves. A shell adds 128 to the signal that ended a program, where Python takes it below 0."""
    lines, number = printed.strip().splitlines(), -status if status < 0 else status - 128
    crash = lines.index("# backtrace") if "# backtrace" in lines else len(lines)
    told = dict.fromkeys((*[line for line in lines[:crash] if "error" in line.casefold()][:8], *lines[:crash][-8:], *lines[crash:]))
    ending = f"was ended by {signal.Signals(number).name}, {signal.strsignal(number)}" if number in signal.valid_signals() else f"ended with status {status}"
    return "\n".join((f"It {ending}{'.' if told else ' and printed nothing.'}", *filter(None, told)))[:8000]


def found(blender: Path | None, /) -> Outcome[str]:
    """Finds Blender where the caller says, else by `BLENDER_BIN`, on `PATH` or among a Mac's applications."""
    places = (str(blender),) if blender is not None else tuple(filter(None, (os.environ.get("BLENDER_BIN"), "blender", "/Applications/Blender.app/Contents/MacOS/Blender")))
    absent = Fault.of(Reason.ABSENT, "this machine", f"Looked for {', '.join(places)}", member="Blender")
    return next(map(Ok, filter(None, map(shutil.which, places))), Error(absent))


@cache
def drawing_code() -> str:
    """Identifies the code a window is drawn by, the scene and every module of this namespace it reaches, without the strings that only explain it."""
    namespace, explained = f"{__name__.partition('.')[0]}.", (ast.Module, ast.ClassDef, ast.FunctionDef, ast.AsyncFunctionDef)

    @cache
    def parsed(file: Path, /) -> ast.Module:
        return ast.parse(file.read_bytes())

    def named(node: ast.AST, /) -> tuple[str, ...]:
        match node:
            case ast.ImportFrom(module=str(module), names=names):
                return (module, *(f"{module}.{held.name}" for held in names))
            case ast.Import(names=names):
                return tuple(held.name for held in names)
            case _:
                return ()

    def located(name: str, /) -> Iterator[Path]:
        """File of a module, nothing for a name a module holds."""
        parent, _, leaf = name.rpartition(".")
        package = find_spec(parent)
        folders = () if package is None else package.submodule_search_locations or ()
        return (place for folder in folders for place in (Path(folder, f"{leaf}.py"), Path(folder, leaf, "__init__.py")) if place.is_file())

    def imported(file: Path, /) -> Iterator[Path]:
        names = chain.from_iterable(map(named, ast.walk(parsed(file))))
        return chain.from_iterable(located(name) for name in names if name.startswith(namespace))

    def told(file: Path, /) -> str:
        for node in ast.walk(parsed(file)):
            if isinstance(node, explained):
                node.body = [held for held in node.body if not (isinstance(held, ast.Expr) and isinstance(held.value, ast.Constant))]
        return ast.dump(parsed(file))

    return content_hash(Renderer, *sorted(map(told, reachable((SCENE,), imported)))).hex()


# --- [EVIDENCE]


def shown(frame: Frame, /) -> Frame:
    """Keeps of a frame what its pixels follow from, without where it comes from and how sure anyone is of it."""
    return copy.replace(frame, source="", content="", specimen="", unknown=frozenset[Factor](), estimated=frozenset[Factor]())


def reported(folder: Path, /) -> Outcome[Report]:
    """Reads the report beside the pictures of a window."""
    return RecordFile(path=folder / REPORT, decoder=msgspec.json.Decoder(Report)).read()


def stored(source: Path, target: Path, /) -> Outcome[Report]:
    """Keeps a drawn window and answers its report. A refused one stays out, so the next run asks for it again."""

    def moved(report: Report, /) -> Outcome[Report]:
        match Ok(target) if report.refused else make_folder(target.parent).bind(lambda _: move(source, target)):
            case Error((Fault(cause=FileExistsError()),)):
                return Ok(report)
            case outcome:
                return outcome.map(lambda _: report)

    return reported(source).bind(moved)


def kept(grounds: Iterable[Path], /) -> Outcome[Mapping[Path, tuple[Path, Report]]]:
    """Finds the pictures every run drew on some grounds, each by the ground and its name, with its file and what was found with it."""

    def read(folder: Path, /) -> Outcome[tuple[tuple[Path, tuple[Path, Report]], ...]]:
        return reported(folder).map(lambda report: tuple((folder.with_name(name), (folder / f"{name}.png", report)) for name in report.pictures))

    return completed(read(path.parent) for ground in dict.fromkeys(grounds) for path in ground.glob(f"*/{REPORT}")).map(lambda rows: dict(chain.from_iterable(rows)))


def evidence(drawing: Drawing, pictures: Iterable[tuple[Path, SurfaceRegion, Frame]], held: Mapping[Path, tuple[Path, Report]], refused: Mapping[Path, str], /) -> Evidence:
    """States the pictures of drawn windows with what drawing each found, and names those that are missing once for each reason."""

    def listed(values: Iterable[str], /) -> str:
        return ", ".join(sorted(dict.fromkeys(filter(None, values))))

    rows = tuple((place, window, frame, held.get(place)) for place, window, frame in pictures)
    drawn = tuple((window, frame, place.name, *found) for place, window, frame, found in rows if found is not None)
    reports = tuple(report for *_, report in drawn)
    missing = grouped((refused.get(place.parent, ""), frame.match_label) for place, _, frame, found in rows if found is None)
    origin, settings = drawing.provenance, grouped(chain.from_iterable(report.settings.items() for report in reports))
    earlier = {"source renderer": origin.renderer, "source transform": origin.output_transform}
    return Evidence(
        frames=tuple((drawing.framed(window, frame, report.pictures[name]), file) for window, frame, name, file, report in drawn),
        identity=drawing.name,
        provenance=msgspec.structs.replace(
            origin,
            renderer=listed(report.renderer for report in reports),
            output_transform=listed(report.output_transform for report in reports),
            settings={**origin.settings, **{name: listed(values) for name, values in settings.items()}, **{name: value for name, value in earlier.items() if value}},
        ),
        faults=tuple(dict.fromkeys(chain.from_iterable(report.faults for report in reports))),
        omitted=tuple(f"{', '.join(matches)}: {f'refused. {said}' if said else 'not drawn'}" for said, matches in missing.items()),
        motion={name: max(shares) for name, shares in grouped(chain.from_iterable(report.motion.items() for report in reports)).items()},
    )
