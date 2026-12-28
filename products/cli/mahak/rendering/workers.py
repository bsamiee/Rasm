"""Local and remote Blender rendering workers, view caching, and command execution."""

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
from rasm.mahak.rendering.drawings import Drawing, FileBundle, Job, peak_memory_gb, Report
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

_SCENE_SCRIPT: Final = Path(__file__).with_name("scene.py")
_REQUEST_FILE: Final = "request.json"
_REPORT_FILE: Final = "report.json"
_WORKER_FILE: Final = "worker.json"

# --- [TYPES] ----------------------------------------------------------------------------


class Renderer(msgspec.Struct, frozen=True, kw_only=True):
    """Local or remote Blender worker pool backed by a content-addressed view cache."""

    program: tuple[str, ...]
    words: tuple[str, ...] = ()
    most: int
    limiter: CapacityLimiter
    folder: Path
    blender: str = ""

    @classmethod
    async def open(cls, words: tuple[str, ...], workers: int, folder: Path, blender: Path | None = None, /) -> Outcome[Self]:
        """The worker build is part of every view cache key."""
        here = str(Path(sys.executable).with_name("mahak")), "draw", *(() if blender is None else ("--blender", str(blender)))
        program, most, side = (("mahak", "draw"), 6, workers) if words else (here, 1024, 1)
        asked = cls(program=program, words=words, most=most, limiter=CapacityLimiter(side), folder=folder)
        return (await make_folder(folder).abind(lambda _: asked._dispatch({}, {}, {}))).map(lambda build: msgspec.structs.replace(asked, blender=build))

    async def render(self, drawing: Drawing, regions: tuple[SurfaceRegion, ...], /) -> Outcome[Evidence]:
        """Renders uncached regions for `drawing`, retrying failed workers while progress continues."""
        arrived = dict[Path, Report]()

        def cache_targets(region: SurfaceRegion, /) -> Iterator[tuple[Path, SurfaceRegion, Frame]]:
            ground = self.folder / "views" / content_hash(SurfaceRegion, drawing.name, copy.replace(region, frames=()), render_code_digest(), self.blender).hex()
            for frame in region.frames:
                yield ground / content_hash(Frame, _render_frame(frame)).hex(), region, frame

        async def retry_batches(files: FileBundle, work: Mapping[Path, FileBundle], /, *, spare: bool = True) -> Outcome[tuple[str, ...]]:
            sent = accumulated(await gathered(*(self._dispatch(files, dict(batch), arrived) for batch in batched(work.items(), self.most))))
            if sent.is_ok():
                return sent
            left = {folder: held for folder, held in work.items() if folder not in arrived}
            progressed = len(left) < len(work)
            return await retry_batches(files, left, spare=progressed) if spare or progressed else sent

        def prepare_work(scratch: Path, /) -> Outcome[tuple[FileBundle, Mapping[Path, FileBundle]]]:
            def plan_missing(held: Mapping[Path, tuple[Path, Report]], /) -> Outcome[tuple[FileBundle, Mapping[Path, FileBundle]]]:
                missing = grouped(((place.parent, region), (place.name, frame)) for place, region, frame in pictures if place not in held)
                jobs = ((ground, region, {name: copy.replace(_render_frame(frame), source=name) for name, frame in rows}) for (ground, region), rows in missing.items())
                work = {
                    folder: copy.replace(region, frames=tuple(frames.values()))
                    for ground, region, frames in jobs
                    if not ((folder := ground / content_hash(Job, ground.name, tuple(frames)).hex()) / _REPORT_FILE).is_file()
                }
                seen = sky_files((frame.rig for region in work.values() for frame in region.frames), self.folder)
                return combined(seen, drawing.jobs(work, scratch)).map(lambda skies, bundles: ({**bundles[0], **skies}, bundles[1]))

            return _cached_reports(place.parent for place, _, _ in pictures).bind(plan_missing)

        def collect_evidence() -> Outcome[Evidence]:
            refused = {folder.parent: f"refused. {report.refused}" for folder, report in arrived.items() if report.refused}
            return _cached_reports(place.parent for place, _, _ in pictures).map(lambda held: _evidence(drawing, pictures, held, refused))

        pictures = tuple(chain.from_iterable(map(cache_targets, regions)))
        with tempfile.TemporaryDirectory() as scratch:
            work = await to_thread.run_sync(prepare_work, Path(scratch))
            done = await work.abind(lambda held: retry_batches(*held))
        return await to_thread.run_sync(lambda: done.bind(lambda _: collect_evidence()))

    async def _dispatch(self, files: FileBundle, work: Mapping[Path, FileBundle], arrived: dict[Path, Report], /) -> Outcome[str]:
        asked = {f"jobs/{folder.name}/{name}": content for folder, held in work.items() for name, content in held.items()}
        request, stopped = {_REQUEST_FILE: msgspec.json.encode(render_code_digest()), **files, **asked}, threading.Event()
        builds, folders = list[str](), {folder.name: folder for folder in work}

        def receive(_name: str, path: Path, /) -> Outcome[object]:
            if path.name == _WORKER_FILE:
                return RecordFile(path=path, decoder=msgspec.json.Decoder(str)).read().map(builds.append)
            return present("the request", path.name, folders.get(path.name)).bind(lambda target: _store_region(path, target).map(lambda report: arrived.update({target: report})))

        def describe_failure(faults: Faults, /) -> Faults:
            match faults[0]:
                case Fault(cause=subprocess.CalledProcessError(cmd=(*_, str(script)), returncode=status, output=printed)):
                    said = _failure(status, str(printed or "").replace(script, "the drawing script"))
                case Fault(cause=ConnectionError() | EOFError() | tarfile.TarError() | zlib.error() as cut):
                    said = f"The connection was lost before all of a window had arrived. {cut}"
                case Fault(reason=Reason.FAILED, cause=OSError() as refused):
                    said = str(refused)
                case _:
                    return faults
            return Fault.of(Reason.FAILED, f"drawing on {' '.join(self.words) or 'this machine'}", said)

        exchanged = partial(run_with_files, self.program, request, receive, command=self.words, scratch=self.folder, stopped=stopped)
        try:
            done = await to_thread.run_sync(exchanged, abandon_on_cancel=True, limiter=self.limiter)
        finally:
            stopped.set()
        return done.map_error(describe_failure).bind(lambda _: present("the drawing machine", "answer", next(iter(builds), None)))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [WORKER]


def run_worker(folder: Path, blender: Path | None = None, /) -> Outcome[None]:
    """Executes the staged render request in `folder`, printing each finished output path."""
    asked = folder.resolve()
    read = RecordFile(path=asked / _REQUEST_FILE, decoder=msgspec.json.Decoder(str)).found().bind(partial(present, asked, "drawing request, and no subject was named"))
    other = Fault.of(Reason.UNMET, "the Mahak of the drawing machine", "Install the same one on both", member="the drawing code of the one that asks")
    return read.filter_with(lambda code: code == render_code_digest(), lambda _: other).bind(lambda _: _blender(blender)).bind(partial(_execute_request, asked))


def _execute_request(folder: Path, program: str, /) -> Outcome[None]:
    script, out = folder / "build.sh", folder / "out"
    add = f"import site; site.addsitedir({sysconfig.get_path('purelib')!r})"

    def emit(name: str, content: Report | str, place: Path, /) -> None:
        place.write_bytes(msgspec.json.encode(content))
        sys.stdout.write(f"\n{out.name}/{name}\n")
        sys.stdout.flush()

    def run_jobs(build: bytes, _: bytes, /) -> None:
        out.mkdir()
        emit(_WORKER_FILE, build.decode().strip(), out / _WORKER_FILE)
        for job in sorted((folder / "jobs").glob("*")):
            target = out / job.name
            target.mkdir()
            said = run_command(program, "--background", "--factory-startup", "--console-crash-handler", "--python-exit-code", "1", "--python-expr", add, "--python", _SCENE_SCRIPT, "--", job, target)
            lost = Report(refused=said.map(lambda printed: _failure(0, printed.decode(errors="replace"))).map_error(lambda faults: faults[0].message).merge())
            emit(job.name, _read_report(target).default_value(lost), target / _REPORT_FILE)

    return combined(run_command(program, "--version"), run_command("bash", script, folder) if script.is_file() else Ok(b"")).map(run_jobs)


def run_command(*command: str | Path, folder: Path | None = None) -> Outcome[bytes]:
    """Runs an external command and returns stdout bytes, or a failure fault with formatted diagnostics."""
    try:
        return Ok(subprocess.run(command, stdin=subprocess.DEVNULL, capture_output=True, cwd=folder, check=True).stdout)
    except OSError as error:
        return Error(Fault.of(Reason.FAILED, Path(command[0]).name, error))
    except subprocess.CalledProcessError as stopped:
        said = _failure(stopped.returncode, (stopped.stdout + stopped.stderr).decode(errors="replace"))
        return Error(Fault.of(Reason.FAILED, Path(command[0]).name, f"{said}{_oom_hint(stopped.returncode)}"))


def _oom_hint(status: int, /) -> str:
    if sys.platform == "win32" or status not in {-signal.SIGKILL, 128 + signal.SIGKILL}:
        return ""
    room = os.sysconf("SC_PAGE_SIZE") * os.sysconf("SC_PHYS_PAGES") / 1e9
    return f" It held {peak_memory_gb(children=True):.3g} GB of the {room:.3g} GB here. Draw on a machine with more, or with fewer `--pixels`"


def _failure(status: int, printed: str, /) -> str:
    lines, number = printed.strip().splitlines(), -status if status < 0 else status - 128
    crash = next((at for at, line in enumerate(lines) if line == "# backtrace"), len(lines))
    excerpt = dict.fromkeys((*[line for line in lines[:crash] if "error" in line.casefold()][:8], *lines[:crash][-8:], *lines[crash:]))
    name = next((item.name for item in signal.Signals if item == number), str(number))
    ending = f"was ended by {name}, {signal.strsignal(number)}" if number in signal.valid_signals() else f"ended with status {status}"
    return "\n".join((f"It {ending}{'.' if excerpt else ' and printed nothing.'}", *filter(None, excerpt)))[:8000]


def _blender(blender: Path | None, /) -> Outcome[str]:
    places = (str(blender),) if blender is not None else tuple(filter(None, (os.environ.get("BLENDER_BIN"), "blender", "/Applications/Blender.app/Contents/MacOS/Blender")))
    absent = Fault.of(Reason.ABSENT, "this machine", f"Looked for {', '.join(places)}", member="Blender")
    return next((Ok(path) for path in map(shutil.which, places) if path is not None), Error(absent))


@cache
def render_code_digest() -> str:
    """AST digest (ignoring docstrings) of `scene.py` and every first-party module it reaches."""
    namespace, documented = f"{__name__.partition('.')[0]}.", (ast.Module, ast.ClassDef, ast.FunctionDef, ast.AsyncFunctionDef)

    @cache
    def parse_file(file: Path, /) -> ast.Module:
        return ast.parse(file.read_bytes())

    def imported_names(node: ast.AST, /) -> tuple[str, ...]:
        match node:
            case ast.ImportFrom(module=str(module), names=names):
                return (module, *(f"{module}.{held.name}" for held in names))
            case ast.Import(names=names):
                return tuple(held.name for held in names)
            case _:
                return ()

    def resolve_module(name: str, /) -> Iterator[Path]:
        parent, _, leaf = name.rpartition(".")
        package = find_spec(parent)
        folders = () if package is None else package.submodule_search_locations or ()
        return (place for folder in folders for place in (Path(folder, f"{leaf}.py"), Path(folder, leaf, "__init__.py")) if place.is_file())

    def dependencies(file: Path, /) -> Iterator[Path]:
        names = chain.from_iterable(map(imported_names, ast.walk(parse_file(file))))
        return chain.from_iterable(resolve_module(name) for name in names if name.startswith(namespace))

    def strip_docstrings(file: Path, /) -> str:
        for node in ast.walk(parse_file(file)):
            if isinstance(node, documented):
                node.body = [held for held in node.body if not (isinstance(held, ast.Expr) and isinstance(held.value, ast.Constant))]
        return ast.dump(parse_file(file))

    return content_hash(Renderer, *sorted(map(strip_docstrings, reachable((_SCENE_SCRIPT,), dependencies)))).hex()


# --- [CACHE]


def _render_frame(frame: Frame, /) -> Frame:
    return copy.replace(frame, source="", content="", specimen="", unknown=frozenset[Factor](), estimated=frozenset[Factor]())


def _read_report(folder: Path, /) -> Outcome[Report]:
    return RecordFile(path=folder / _REPORT_FILE, decoder=msgspec.json.Decoder(Report)).read()


def _store_region(source: Path, target: Path, /) -> Outcome[Report]:
    def move_if_valid(report: Report, /) -> Outcome[Report]:
        match Ok(target) if report.refused else make_folder(target.parent).bind(lambda _: move(source, target)):
            case Error((Fault(cause=FileExistsError()),)):
                return Ok(report)
            case outcome:
                return outcome.map(lambda _: report)

    return _read_report(source).bind(move_if_valid)


def _cached_reports(grounds: Iterable[Path], /) -> Outcome[Mapping[Path, tuple[Path, Report]]]:
    def read_ground(folder: Path, /) -> Outcome[tuple[tuple[Path, tuple[Path, Report]], ...]]:
        return _read_report(folder).map(lambda report: tuple((folder.with_name(name), (folder / f"{name}.png", report)) for name in report.pictures))

    return completed(read_ground(path.parent) for ground in dict.fromkeys(grounds) for path in ground.glob(f"*/{_REPORT_FILE}")).map(lambda rows: dict(chain.from_iterable(rows)))


def _evidence(drawing: Drawing, pictures: Iterable[tuple[Path, SurfaceRegion, Frame]], held: Mapping[Path, tuple[Path, Report]], refused: Mapping[Path, str], /) -> Evidence:
    def unique_joined(values: Iterable[str], /) -> str:
        return ", ".join(sorted(dict.fromkeys(filter(None, values))))

    rows = tuple((place, region, frame, held.get(place)) for place, region, frame in pictures)
    rendered = tuple((region, frame, place.name, *found) for place, region, frame, found in rows if found is not None)
    reports = tuple(report for *_, report in rendered)
    missing = grouped((refused.get(place.parent, "not drawn"), frame.match_label) for place, _, frame, found in rows if found is None)
    origin, settings = drawing.provenance, grouped(chain.from_iterable(report.settings.items() for report in reports))
    earlier = {"source renderer": origin.renderer, "source transform": origin.output_transform}
    return Evidence(
        frames=tuple((drawing.describe_frame(region, frame, report.pictures[name]), file) for region, frame, name, file, report in rendered),
        identity=drawing.name,
        provenance=msgspec.structs.replace(
            origin,
            renderer=unique_joined(report.renderer for report in reports),
            output_transform=unique_joined(report.output_transform for report in reports),
            settings={**origin.settings, **{name: unique_joined(values) for name, values in settings.items()}, **{name: value for name, value in earlier.items() if value}},
        ),
        faults=tuple(dict.fromkeys(chain.from_iterable(report.faults for report in reports))),
        omitted=tuple(f"{', '.join(matches)}: {said}" for said, matches in missing.items()),
        motion={name: max(shares) for name, shares in grouped(chain.from_iterable(report.motion.items() for report in reports)).items()},
    )
