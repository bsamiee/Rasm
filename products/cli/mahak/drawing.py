"""Drawing: each window a kit lacks is one job for a Linux sandbox, sent and fetched through `navgan` and kept by the content that forms it."""

from collections.abc import Generator, Iterator, Mapping, Sequence
from contextlib import contextmanager
from functools import cache, cached_property, partial
import hashlib
import io
from itertools import batched, chain, groupby, starmap
import os
from pathlib import Path
import re
import subprocess
import sys
import tarfile
import tempfile
from typing import BinaryIO, Final

import anyio
from anyio import to_thread
from expression import Error, Ok
from expression.collections import seq
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
import platformdirs

from rasm.mahak.rendering.drawings import Job, Relief
from rasm.mahak.subjects.captures import Provenance, Route
from rasm.mahak.subjects.designs import Design
from rasm.mahak.subjects.maps import Maps
from rasm.mahak.tasks import gathered
from rasm.mahak.views.frames import Frame
from rasm.mahak.views.windows import Window
from rasm.rasters.analysis.texture import relief
from rasm.rasters.files.images import read_display, write_codes
from rasm.records.faults import accumulated, completed, Fault, Outcome, Reason
from rasm.records.files import make_folder, move
from rasm.textures.materials.channels import MapKind

# --- [VALUES] ---------------------------------------------------------------------------

CACHE: Final = platformdirs.user_cache_path("mahak", ensure_exists=True)
HERE: Final = Path(__file__).parent
SHADERS: Final = Path("libs/cpp")
LISTING: Final = Path("graphics/shading/listing/listing.sh")
SNAPSHOT: Final = (SHADERS / "graphics", Path("tests/support/cpp/msl"))
TRUSTED: Final = 0.5

# --- [TYPES] ----------------------------------------------------------------------------


class Shaders(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """The shader source of one commit, or of the working tree as it stood when the run began, in a folder of its own."""

    commit: str
    folder: Path

    @property
    def materials(self) -> Path:
        """Folder of the material library."""
        return self.folder / SHADERS / "graphics/materials"

    @cached_property
    def units(self) -> Mapping[Path, frozenset[str]]:
        """Source files containing the pointwise stages of this snapshot."""
        return {file: frozenset(re.findall(r"MATERIAL_\w*(?:STAGE|JOIN)\((\w+)\)", file.read_text())) for file in sorted(self.materials.rglob("*.metal"))}

    @cached_property
    def channels(self) -> Outcome[bytes]:
        """Listing of the properties a texel holds."""
        return self.run("bash", self.folder / SHADERS / LISTING, "/dev/stdout", SHADERS, self.materials / "texel.h")

    def run(self, *command: str | Path) -> Outcome[bytes]:
        """Runs one tool on the source and returns what it printed, or the last lines of what it refused."""
        done = subprocess.run(command, cwd=self.folder, capture_output=True, check=False)
        return Ok(done.stdout) if done.returncode == 0 else Error(Fault.of(Reason.INVALID, "design", done.stderr.decode(errors="replace").strip()[-600:]))


class Drawing(msgspec.Struct, frozen=True, kw_only=True):
    """The source, physical extent and sampling density of a prepared surface."""

    name: str
    provenance: Provenance
    shared: Mapping[str, bytes] = {}
    maps: Maps | None = None
    bounds: tuple[float, float] | None = None
    native: tuple[int, int] | None = None
    relief: Relief | None = None

    @property
    def texel(self) -> float:
        """Largest native spacing in meters, zero for a procedural surface."""
        return max((meters / pixels for meters, pixels in zip(self.bounds or (), self.native or (), strict=True)), default=0.0)

    def sampled(self, window: Window, frame: Frame, /) -> Frame:
        """Carries the rounded source window and its effective resolution into the image."""
        match self.bounds, self.native:
            case (dx, dy), (columns, rows):
                left, top, wide, high = window.region((columns, rows), (dx, dy))
                resolution = min(frame.columns, round(min(wide, high) * (frame.width or window.across) / window.across))
                match frame.origin:
                    case None:
                        return msgspec.structs.replace(frame, resolution=resolution)
                    case _:
                        return msgspec.structs.replace(frame, resolution=resolution, bounds=(left, top, wide, high), origin=(left * dx / columns, top * dy / rows), width=wide * dx / columns)
            case _:
                return frame


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [IDENTITY]


def digest(*parts: bytes | str | Path) -> str:
    """Identifies an ordered collection by the bytes of each part."""

    def fingerprint(part: bytes | str | Path, /) -> bytes:
        match part:
            case Path():
                with part.open("rb") as stream:
                    return hashlib.file_digest(stream, "sha256").digest()
            case _:
                return hashlib.sha256(part.encode() if isinstance(part, str) else part).digest()

    return hashlib.sha256(b"".join(map(fingerprint, parts))).hexdigest()[:24]


# --- [SOURCES]


@contextmanager
def shaders(root: Path, commit: str, /) -> Generator[Shaders]:
    """Lends the shader source of a commit, or of the working tree through a private index that leaves the checkout's own untouched."""
    with tempfile.TemporaryDirectory(dir=CACHE) as scratch:

        def git(*words: str) -> bytes:
            return subprocess.run(("git", *words), cwd=root, stdout=subprocess.PIPE, check=True, env={**os.environ, "GIT_INDEX_FILE": str(Path(scratch, ".index"))}).stdout

        def standing() -> str:
            git("read-tree", "HEAD")
            git("add", "--all", "--", *map(str, SNAPSHOT))
            return git("write-tree").decode().strip()

        tree = commit or standing()
        with tarfile.open(fileobj=io.BytesIO(git("archive", tree, "--", *map(str, SNAPSHOT)))) as archive:
            archive.extractall(scratch, filter="data")
        yield Shaders(commit=git("rev-parse", tree).decode().strip(), folder=Path(scratch))


def designed(design: Design, source: Shaders, subject: str, /) -> Outcome[Drawing]:
    """Resolves a design by the grammar of the material library into the records and the chain a sandbox builds, named by the whole text its compiler reads."""
    listed = source.units
    try:
        records, text = chained(design.document.stages)
    except (KeyError, ValueError, msgspec.ValidationError) as error:
        return Error(Fault.of(Reason.INVALID, "pointwise material design", error))
    strangers = records.keys() - frozenset[str]().union(*listed.values())
    match records:
        case {"material_weathering": _}:
            return Error(Fault.of(Reason.OUTSIDE, "neighborhood weathering", member="a native Metal capture"))
        case _ if strangers:
            return Error(Fault.of(Reason.ABSENT, "material library", member=f"stage {', '.join(sorted(strangers))}"))
        case _:
            units = tuple(unit for unit, held in listed.items() if held & records.keys())
    with tempfile.TemporaryDirectory(dir=source.folder) as scratch:
        own, listing = Path(scratch), source.folder / SHADERS / LISTING
        plate = (HERE / "plate.cpp").read_bytes()
        own.joinpath("plate.cpp").write_bytes(plate)
        own.joinpath("chain.h").write_text(text)
        own.joinpath("design").mkdir()
        own.joinpath("design/design.h").touch()
        own.joinpath("design/design.json").write_bytes(msgspec.json.encode(records))
        compiler = ("clang++", "-x", "c++", "-std=c++26", "-D__METAL_VERSION__=410", "-fdeclspec", "-w", "-isystem", SNAPSHOT[1], f"-I{SHADERS}", f"-I{own}")

        def kept(_: bytes, /) -> Outcome[bytes]:
            lines = own.joinpath("presets.h").read_text().replace(f"{source.folder.resolve() / SHADERS}/", "").splitlines()
            own.joinpath("presets.h").write_text("\n".join(line for line in lines if "design.h" not in line and (not line.startswith("PRESET") or "_drawn" in line)))
            return source.run(*compiler, "-E", "-P", "-MD", "-MF", own / "headers", own / "plate.cpp")

        def packed(whole: bytes, channels: bytes, /) -> Drawing:
            reached = (Path(word) for word in own.joinpath("headers").read_text().replace("\\\n", " ").split()[1:])
            headers = {os.path.normpath(header): (source.folder / header).read_bytes() for header in reached if not header.is_absolute()}
            files = {name: own.joinpath(name).read_bytes() for name in ("chain.h", "presets.h")}
            lowering = f"{SNAPSHOT[1]}/lower.sed"
            lowered = (source.folder / lowering).read_bytes()
            name = digest(whole, channels, plate, lowered)
            return Drawing(
                name=name,
                provenance=Provenance(route=Route.CPU, producer="plate.cpp", revision=name, specimen=subject, input=msgspec.json.encode(design.document).decode()),
                shared={**headers, **files, "channels.json": channels, "plate.cpp": plate, lowering: lowered},
            )

        return source.run("bash", listing, own / "presets.h", SHADERS, own / "design", *units, "graphics/shading").bind(kept).bind(lambda whole: source.channels.map(partial(packed, whole)))


def chained(stages: Sequence[Mapping[str, object]], /) -> tuple[Mapping[str, Mapping[str, object]], str]:
    """Writes a chain of stages by the grammar of preset documents.

    Each of `on` and `with` can refer to an earlier result or contain its own chain.
    Without `on`, a stage starts from the preceding result in the same chain.

    Returns:
        Values of each record by its name, and the function that forms a surface through them.
    """

    def placed(steps: Sequence[Mapping[str, object]], prefix: str, /) -> Iterator[tuple[str, str, Mapping[str, object]]]:
        def branch(nth: int, step: Mapping[str, object], /) -> Iterator[tuple[str, str, Mapping[str, object]]]:
            own = f"{prefix}{nth}"
            yield from (row for key in ("on", "with") if isinstance(nested := step.get(key), list | tuple) for row in placed(msgspec.convert(nested, tuple[dict[str, object], ...]), f"{own}_{key}_"))
            yield own, f"at{prefix}{nth - 1}" if nth else "held", step

        return chain.from_iterable(starmap(branch, enumerate(steps)))

    steps = tuple(placed(stages, ""))
    names = {str(step["name"]): f"at{own}" for own, _, step in steps if "name" in step}

    def line(own: str, before: str, step: Mapping[str, object], /) -> str:
        def surface(key: str, default: str, /) -> str:
            match step.get(key):
                case [_, *_] as nested:
                    return f"at{own}_{key}_{len(nested) - 1}"
                case []:
                    return "held" if key == "on" else ""
                case str(name):
                    return names[name]
                case None:
                    return default
                case _:
                    raise ValueError(f"{key} takes a named stage or a chain of stages")

        record = f"{step['stage']}_drawn{own}"
        start, other = surface("on", before), surface("with", "")
        joined = f"{record}({start}, {other}, Dual<2>({record}.share))" if other else f"{start} >> {record}"
        return f"    const Surface_state at{own} = {joined};\n"

    values = ((str(step["stage"]), f"drawn{own}", {key: value for key, value in step.items() if key not in {"stage", "name", "on", "with"}}) for own, _, step in steps)
    records = {record: {name: node for _, name, node in group} for record, group in groupby(sorted(values, key=lambda row: row[0]), key=lambda row: row[0])}
    result = f"at{len(stages) - 1}" if stages else "held"
    return records, f"static auto formed(const Surface_state held) -> Surface_state {{\n{''.join(starmap(line, steps))}    return {result};\n}}\n"


def sampled(image: OpenImageIO.ImageBuf, window: Window, bounds: tuple[float, float], /) -> OpenImageIO.ImageBuf:
    """Samples one physical window at no more than its available native density."""
    spec = image.spec()
    x, y, width, height = window.region((spec.width, spec.height), bounds)
    left, top = spec.x + x, spec.y + y
    part = OpenImageIO.ImageBufAlgo.cut(image, OpenImageIO.ROI(left, left + width, top, top + height))
    side = min(width, height, window.texels)
    return part if width == height == side else OpenImageIO.ImageBufAlgo.resize(part, roi=OpenImageIO.ROI(0, side, 0, side))


def mapped(maps: Maps, /) -> Outcome[Drawing]:
    """Measures a finite map set using its least detailed supporting raster."""
    try:
        match maps.files:
            case ():
                return Error(Fault.of(Reason.ABSENT, maps.folder, member="material maps"))
            case files:
                channels = maps.channels
                color = channels.get(MapKind.BASE_COLOR, files[0])
        height = channels.get(MapKind.DISPLACEMENT)
        normal = channels.get(MapKind.NORMAL) or channels.get(MapKind.NORMAL_DX)
        images = {path: OpenImageIO.ImageBuf(str(path)) for path in dict.fromkeys((color, *channels.values()))}
        sizes = {path: (image.spec().width, image.spec().height) for path, image in images.items()}
        match next((path for path, size in sizes.items() if min(size) < 1), None):
            case None:
                columns, rows = sizes[color]
            case invalid:
                return Error(Fault.of(Reason.UNREADABLE, invalid, images[invalid].geterror()))
        span = maps.width or 1.0
        bounds = maps.size or (span * columns / min(columns, rows), span * rows / min(columns, rows))
        native = min(size[0] for size in sizes.values()), min(size[1] for size in sizes.values())
        texel = max(bounds[0] / native[0], bounds[1] / native[1])
        across = min(*bounds, 2048 * texel)
        side = max(1, round(across / texel))
        sample = Window(across=across, texels=side, origin=(0.0, 0.0), frames=())

        def plane(file: Path, /) -> NDArray[numpy.float32]:
            return numpy.asarray(sampled(images[file], sample, bounds).get_pixels(OpenImageIO.FLOAT), numpy.float32)

        match height:
            case None:
                depth = Relief()
            case _:
                level = plane(height)[..., 0]
                match normal:
                    case Path() if side > 1:
                        facing = plane(normal)[..., :2]
                        slopes = numpy.stack((facing[..., 0], 1.0 - facing[..., 1]), -1) if normal == channels.get(MapKind.NORMAL_DX) else facing
                        meters, agreement = relief(level, slopes, across)
                    case _:
                        meters, agreement = 0.0, 1.0
                scale = maps.relief if maps.relief is not None else meters
                depth = Relief(meters=scale if agreement > TRUSTED else 0.0, datum=float(numpy.percentile(level, 99.8)))
        provenance = maps.origin
        name = digest(msgspec.json.encode((bounds, depth)), *(part for file in files for part in (file.name, file)))
        return Ok(Drawing(name=name, maps=maps, bounds=bounds, native=native, relief=depth, provenance=provenance))
    except (OSError, IndexError, ValueError) as error:
        return Error(Fault.of(Reason.UNREADABLE, maps.folder, error))


def cut(maps: Maps, bounds: tuple[float, float], windows: Sequence[Window], scratch: Path, /) -> Outcome[tuple[Mapping[str, Path], ...]]:
    """Cuts the square each window covers out of every map of a set, each map read once and no square enlarged."""

    def squares(file: Path, /) -> Iterator[Outcome[Path]]:
        image = OpenImageIO.ImageBuf(str(file))

        def cutout(at: int, window: Window, /) -> Outcome[Path]:
            sized = sampled(image, window, bounds)
            target = scratch / f"{at}" / f"{file.stem}.tif"
            target.parent.mkdir(exist_ok=True)
            return Ok(target) if sized.write(str(target)) else Error(Fault.of(Reason.UNREADABLE, file, sized.geterror() or image.geterror()))

        return starmap(cutout, enumerate(windows))

    return completed(outcome for file in maps.files for outcome in squares(file)).map(
        lambda files: tuple({f"maps/{held.name}": held for held in files[at :: len(windows)]} for at in range(len(windows)))
    )


# --- [SANDBOXES]


async def sent(root: Path, jobs: tuple[tuple[Job, Mapping[str, Path], Path], ...], shared: Mapping[str, bytes], limiter: anyio.CapacityLimiter, /) -> Outcome[None]:
    """Draws a group sharing one compiler output, and publishes every completed window."""

    def packed() -> bytes:
        held = io.BytesIO()
        with tarfile.open(fileobj=held, mode="w:gz", compresslevel=1) as archive:
            records = {f"jobs/{at}/job.json": msgspec.json.encode(job) for at, (job, _, _) in enumerate(jobs)}
            files = {f"jobs/{at}/{name}": file for at, (_, inputs, _) in enumerate(jobs) for name, file in inputs.items()}

            def add(item: tuple[str, bytes | Path], /) -> None:
                name, content = item
                match content:
                    case bytes():
                        entry = tarfile.TarInfo(name)
                        entry.size = len(content)
                        archive.addfile(entry, io.BytesIO(content))
                    case Path():
                        archive.add(content, arcname=name)

            seq.iter(add)(chain(shared.items(), records.items(), files.items()))
        return held.getvalue()

    def unpacked(pictures: BinaryIO, /) -> Outcome[None]:
        pictures.seek(0)
        with tempfile.TemporaryDirectory(dir=CACHE) as scratch, tarfile.open(fileobj=pictures) as archive:
            archive.extractall(scratch, filter="data")
            folders = tuple((Path(scratch, str(at)), target) for at, (_, _, target) in enumerate(jobs))

            def placed(source: Path, target: Path, /) -> Outcome[Path]:
                match make_folder(target.parent).bind(lambda _: move(source, target)):
                    case Error((Fault(cause=FileExistsError()),)):
                        return Ok(target)
                    case outcome:
                        return outcome

            written_all = completed(read_display(file).bind(partial(write_codes, file)) for source, _ in folders for file in source.glob("*.png"))
            return written_all.bind(lambda _: completed(starmap(placed, folders))).map(lambda _: None)

    line = """set -e; job=$(mktemp -d); trap 'rm -rf "$job"' EXIT; tar -xz -C "$job"; flakenv exec --dev-shell blender -- bash "$job/draw.sh" "$job" 1>&2; tar -c -C "$job/out" ."""
    try:
        async with limiter:
            with tempfile.TemporaryFile(dir=CACHE) as pictures:
                load = await to_thread.run_sync(packed)
                await anyio.run_process(("navgan", "run", "--sh", line), input=load, cwd=root, stdout=pictures, stderr=subprocess.PIPE)
                return await to_thread.run_sync(unpacked, pictures)
    except subprocess.CalledProcessError as error:
        return Error(Fault.of(Reason.FAILED, jobs[0][0].window.frames[0].file, error.stderr.decode(errors="replace")[-1200:]))
    except (OSError, tarfile.TarError) as error:
        return Error(Fault.of(Reason.FAILED, "Cycles rendering", error))


@cache
def renderer(pins: tuple[Path, ...], /) -> tuple[str, Mapping[str, bytes]]:
    """Ships and identifies the scene and its library sources together, `pins` the files stating the versions a worker runs."""
    namespace, package, _ = __name__.split(".")
    sources = sorted((path for portion in sys.modules[namespace].__path__ for path in Path(portion).iterdir() if path.is_dir() and path.name != package), key=lambda path: path.name)
    files = {
        "draw.sh": (HERE / "draw.sh").read_bytes(),
        **{
            f"python/{namespace}/{package}/{name}": (HERE / name).read_bytes()
            for name in ("__init__.py", "scene.py", *(str(file.relative_to(HERE)) for part in ("rubric", "views", "rendering") for file in sorted((HERE / part).glob("*.py"))))
        },
        **{f"python/{namespace}/{module.name}/{file.relative_to(module)}": file.read_bytes() for module in sources for file in sorted(module.rglob("*.py"))},
    }
    return digest(*files, *files.values(), *pins, Path(__file__)), files


async def drawn(root: Path, pins: tuple[Path, ...], drawing: Drawing, windows: Sequence[Window], limiter: anyio.CapacityLimiter, /) -> Outcome[tuple[Path, ...]]:
    """Reuses produced views, source preparation and compilation across compatible jobs."""
    runner, package = renderer(pins)
    requested = tuple(Job(window=window, relief=drawing.relief) for window in windows)
    folders = tuple(CACHE / "views" / digest(drawing.name, msgspec.json.encode(job), runner) for job in requested)
    lacking = tuple({folder: job for folder, job in zip(folders, requested, strict=True) if not folder.is_dir()}.items())
    match lacking:
        case ():
            return Ok(folders)
        case _:
            shared = {**drawing.shared, **package}
    with tempfile.TemporaryDirectory(dir=CACHE) as scratch:
        files: Outcome[tuple[Mapping[str, Path], ...]] = (
            await to_thread.run_sync(cut, drawing.maps, drawing.bounds, tuple(job.window for _, job in lacking), Path(scratch))
            if drawing.maps is not None and drawing.bounds is not None
            else Ok(({},) * len(lacking))
        )
        match files:
            case Ok(held):
                jobs = tuple((job, inputs, folder) for (folder, job), inputs in zip(lacking, held, strict=True))
                sending = (sent(root, batch, shared, limiter) for batch in batched(jobs, 6))
                return accumulated(await gathered(*sending)).map(lambda _: folders)
            case Error() as refused:
                return refused


# --- [EXPORTS] --------------------------------------------------------------------------


__all__ = ()
