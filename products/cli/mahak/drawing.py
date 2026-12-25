"""Drawing: each patch a kit lacks is one job for a Linux sandbox, sent and fetched through `boatparty` and kept by the content that forms it."""

from collections.abc import Generator, Iterator, Mapping, Sequence
from contextlib import contextmanager
from functools import cached_property, partial
import io
from itertools import starmap
import os
from pathlib import Path
import re
import subprocess
import tarfile
import tempfile
from typing import Final

import anyio
from anyio import to_thread
from expression import Error, Ok
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO

from rasm.mahak.kits import CACHE, digest
from rasm.mahak.patches import Job, Patch, Relief
from rasm.mahak.subjects import Design, Maps
from rasm.mahak.tasks import gathered
from rasm.rasters.analysis.texture import relief
from rasm.records.faults import completed, Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

HERE: Final = Path(__file__).parent
SHADERS: Final = Path("libs/cpp")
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
    def channels(self) -> Outcome[bytes]:
        """Listing of the properties a texel holds."""
        listing = self.folder / "channels.json"
        return self.run("bash", self.materials / "listing.sh", listing, SHADERS, self.materials / "program.h").map(lambda _: listing.read_bytes())

    def run(self, *command: str | Path) -> Outcome[bytes]:
        """Runs one tool on the source and returns what it printed, or the last lines of what it refused."""
        done = subprocess.run(command, cwd=self.folder, capture_output=True, check=False)
        return Ok(done.stdout) if done.returncode == 0 else Error(Fault.of(Reason.INVALID, "design", done.stderr.decode(errors="replace").strip()[-600:]))


class Drawing(msgspec.Struct, frozen=True, kw_only=True):
    """What draws the patches of one surface: the name of its content, and the files a sandbox reads for all of them or for each."""

    name: str
    shared: Mapping[str, bytes] = {}
    maps: Maps | None = None

    def folder(self, patch: Patch, /) -> Path:
        """Folder the frames of a patch are kept in."""
        return CACHE / "views" / digest(self.name, msgspec.json.encode(patch), *(HERE / name for name in ("scene.py", "draw.sh", "grading.py")))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SOURCES]


@contextmanager
def shaders(root: Path, commit: str, /) -> Generator[Shaders]:
    """Lends the shader source of a commit, or of the working tree through a private index that leaves the checkout's own untouched."""
    with tempfile.TemporaryDirectory(dir=CACHE) as scratch:

        def git(*words: str) -> bytes:
            return subprocess.run(("git", *words), cwd=root, stdout=subprocess.PIPE, check=True, env={**os.environ, "GIT_INDEX_FILE": f"{scratch}.index"}).stdout

        def standing() -> str:
            git("read-tree", "HEAD")
            git("add", "--all", "--", *map(str, SNAPSHOT))
            return git("write-tree").decode().strip()

        tree = commit or standing()
        with tarfile.open(fileobj=io.BytesIO(git("archive", tree, "--", *map(str, SNAPSHOT)))) as archive:
            archive.extractall(scratch, filter="data")
        Path(f"{scratch}.index").unlink(missing_ok=True)
        yield Shaders(commit=git("rev-parse", commit or "HEAD").decode().strip(), folder=Path(scratch))


def designed(design: Design, source: Shaders, /) -> Outcome[Drawing]:
    """Resolves a design by the grammar of the material library into the records and the chain a sandbox builds, named by the whole text its compiler reads."""
    listed = {unit: frozenset(re.findall(r"MATERIAL_\w*(?:STAGE|JOIN)\((\w+)\)", unit.read_text())) for unit in source.materials.glob("**/*.metal")}
    records, text = chained(design.stages)
    units = tuple(unit for unit, held in listed.items() if held & records.keys())
    strangers = records.keys() - frozenset[str]().union(*listed.values())
    if strangers:
        return Error(Fault.of(Reason.ABSENT, "material library", member=f"stage {', '.join(sorted(name.removeprefix('material_') for name in strangers))}"))
    with tempfile.TemporaryDirectory(dir=source.folder) as scratch:
        own, listing = Path(scratch), source.materials / "listing.sh"
        own.joinpath("chain.h").write_text(text)
        own.joinpath("design.h").touch()
        own.joinpath("design.json").write_bytes(msgspec.json.encode(records))
        compiler = ("clang++", "-x", "c++", "-std=c++26", "-D__METAL_VERSION__=410", "-fdeclspec", "-w", "-isystem", SNAPSHOT[1], f"-I{SHADERS}", f"-I{own}")

        def kept(_: bytes, /) -> Outcome[bytes]:
            lines = own.joinpath("presets.h").read_text().replace(f"{source.folder.resolve() / SHADERS}/", "").splitlines()
            own.joinpath("presets.h").write_text("\n".join(line for line in lines if "design.h" not in line and (not line.startswith("PRESET") or "_drawn" in line)))
            return source.run(*compiler, "-E", "-P", "-MD", "-MF", own / "headers", HERE / "plate.cpp")

        def packed(whole: bytes, channels: bytes, /) -> Drawing:
            reached = (Path(word) for word in own.joinpath("headers").read_text().replace("\\\n", " ").split()[1:])
            headers = {os.path.normpath(header): (source.folder / header).read_bytes() for header in reached if not header.is_absolute()}
            files = {name: own.joinpath(name).read_bytes() for name in ("chain.h", "presets.h")}
            lowering = f"{SNAPSHOT[1]}/lower.sed"
            return Drawing(
                name=digest(whole), shared={**headers, **files, "channels.json": channels, "plate.cpp": (HERE / "plate.cpp").read_bytes(), lowering: (source.folder / lowering).read_bytes()}
            )

        return source.run("bash", listing, own / "presets.h", SHADERS, *units, own / "design.h").bind(kept).bind(lambda whole: source.channels.map(partial(packed, whole)))


def chained(stages: Sequence[Mapping[str, object]], /) -> tuple[Mapping[str, Mapping[str, object]], str]:
    """Writes a chain of stages by the grammar of preset documents.

    A stage stands on the one before it or the one it names in `on`. One that joins two surfaces takes
    the chain of the second, or the name of a stage, in `with`.

    Returns:
        Values of each record by its name, and the function that forms a surface through them.
    """

    def placed(steps: Sequence[Mapping[str, object]], prefix: str, /) -> Iterator[tuple[str, str, Mapping[str, object]]]:
        for nth, step in enumerate(steps):
            second = step.get("with")
            own = f"{prefix}{nth}"
            if isinstance(second, list | tuple):
                yield from placed(msgspec.convert(second, tuple[dict[str, object], ...]), f"{own}_")
            yield own, f"at{prefix}{nth - 1}" if nth else "held", {**step, **({"with": f"at{own}_{len(second) - 1}"} if isinstance(second, list | tuple) else {})}

    steps = tuple(placed(stages, ""))
    names = {str(step["name"]): f"at{own}" for own, _, step in steps if "name" in step}

    def line(own: str, before: str, step: Mapping[str, object], /) -> str:
        record, start, second = f"{prefixed(step)}_drawn{own}", names.get(str(step.get("on")), before), str(step.get("with"))
        joined = f"{record}({start}, {names.get(second, second)}, Dual<2>({record}.share))" if "with" in step else f"{start} >> {record}"
        return f"    const Surface_state at{own} = {joined};\n"

    def prefixed(step: Mapping[str, object], /) -> str:
        return f"material_{str(step['stage']).removeprefix('material_')}"

    values = tuple((prefixed(step), f"drawn{own}", {key: value for key, value in step.items() if key not in {"stage", "name", "on", "with"}}) for own, _, step in steps)
    records = {record: {name: node for held, name, node in values if held == record} for record, _, _ in values}
    return records, f"static auto formed(const Surface_state held) -> Surface_state {{\n{''.join(starmap(line, steps))}    return at{len(stages) - 1};\n}}\n"


def measured(maps: Maps, /) -> tuple[int, Relief]:
    """Reads how many texels a set of maps holds along its shorter side, and the relief its height map stands for: as stated or as its normal map implies, none where both disagree."""

    def plane(file: Path, /) -> NDArray[numpy.float32]:
        image = OpenImageIO.ImageBuf(str(file))
        spec = image.spec()
        side = min(spec.width, spec.height, 2048)
        return numpy.asarray(image.get_pixels(OpenImageIO.FLOAT, OpenImageIO.ROI(0, side, 0, side)), numpy.float32)

    widest = OpenImageIO.ImageBuf(str(maps.named("color", "albedo", "diffuse") or maps.files[0])).spec()
    texels, height, normal = min(widest.width, widest.height), maps.named("height", "displacement"), maps.named("normal")
    if height is None:
        return texels, Relief()
    level = plane(height)[..., 0]
    meters, agreement = relief(level, plane(normal), (maps.width or 1.0) * len(level) / texels) if normal is not None else (maps.relief or 0.0, 1.0)
    return texels, Relief(meters=(maps.relief or meters) if agreement > TRUSTED else 0.0, datum=float(numpy.percentile(level, 99.8)))


def mapped(maps: Maps) -> Drawing:
    """Names a set of maps by its files as they stand on disk."""
    return Drawing(name=digest(str(maps.width), str(maps.relief), *(f"{file.name} {file.stat().st_size} {file.stat().st_mtime_ns}" for file in maps.files)), maps=maps)


def cut(maps: Maps, patches: Sequence[Patch], /) -> Outcome[tuple[Mapping[str, bytes], ...]]:
    """Cuts the square each patch covers out of every map of a set, each map read once and no square enlarged."""
    span = maps.width or 1.0

    def squares(file: Path, scratch: Path, /) -> Iterator[Outcome[Path]]:
        image = OpenImageIO.ImageBuf(str(file))
        wide, high = image.spec().width, image.spec().height
        for at, patch in enumerate(patches):
            side = max(8, min(wide, high, round(wide * patch.across / span)))
            left, top = (min(max(round(share / span * wide), 0), extent - side) for share, extent in zip(patch.origin, (wide, high), strict=True))
            part = OpenImageIO.ImageBufAlgo.cut(image, OpenImageIO.ROI(left, left + side, top, top + side))
            sized = OpenImageIO.ImageBufAlgo.resize(part, roi=OpenImageIO.ROI(0, patch.texels, 0, patch.texels)) if side > patch.texels else part
            target = scratch / f"{at}" / f"{file.stem}.tif"
            target.parent.mkdir(exist_ok=True)
            yield Ok(target) if sized.write(str(target)) else Error(Fault.of(Reason.UNREADABLE, file, sized.geterror() or image.geterror()))

    with tempfile.TemporaryDirectory(dir=CACHE) as scratch:
        written = completed(outcome for file in maps.files for outcome in squares(file, Path(scratch)))
        return written.map(lambda _: tuple({f"maps/{held.name}": held.read_bytes() for held in Path(scratch, f"{at}").iterdir()} for at in range(len(patches))))


# --- [SANDBOXES]


async def sent(root: Path, job: Job, files: Mapping[str, bytes], target: Path, limiter: anyio.CapacityLimiter, /) -> Outcome[Path]:
    """Sends one job to a sandbox and keeps the pictures it returns in `target`, whole or not at all."""

    def packed() -> bytes:
        held = io.BytesIO()
        with tarfile.open(fileobj=held, mode="w:gz", compresslevel=1) as archive:
            for name, content in {"job.json": msgspec.json.encode(job), "draw.sh": (HERE / "draw.sh").read_bytes(), **files}.items():
                entry = tarfile.TarInfo(name)
                entry.size = len(content)
                archive.addfile(entry, io.BytesIO(content))
        return held.getvalue()

    def unpacked(pictures: bytes, /) -> Path:
        """Moves the pictures of a sandbox in place at once."""
        target.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=CACHE) as scratch, tarfile.open(fileobj=io.BytesIO(pictures)) as archive:
            archive.extractall(f"{scratch}/out", filter="data")
            Path(scratch, "out").replace(target)
        return target

    line = "set -e; job=$(mktemp -d); trap 'rm -rf $job' EXIT; tar -xz -C $job; flakenv exec -- bash $job/draw.sh $job 1>&2; tar -c -C $job/out ."
    load = await to_thread.run_sync(packed)
    async with limiter:
        run = await anyio.run_process(("boatparty", "run", "--sh", line), input=load, cwd=root, check=False, stderr=subprocess.PIPE)
    if run.returncode:
        return Error(Fault.of(Reason.FAILED, job.patch.renders[0].frame.file, run.stderr.decode(errors="replace")[-1200:]))
    return await to_thread.run_sync(lambda: catch(unpacked, exception=OSError)(run.stdout).map_error(partial(Fault.of, Reason.UNWRITABLE, target)))


async def drawn(root: Path, drawing: Drawing, patches: Sequence[Patch], relief_of: Relief | None, limiter: anyio.CapacityLimiter, /) -> Outcome[tuple[Path, ...]]:
    """Draws the patches the cache lacks, each in a sandbox, and returns the folder of every one."""
    jobs = tuple(job for patch in patches for job in patch.jobs)
    lacking = tuple(job for job in jobs if not drawing.folder(job).exists())
    files = await to_thread.run_sync(cut, drawing.maps, lacking) if drawing.maps is not None and lacking else Ok((drawing.shared,) * len(lacking))
    match files:
        case Ok(held):
            sending = (sent(root, Job(patch=patch, relief=relief_of), own, drawing.folder(patch), limiter) for patch, own in zip(lacking, held, strict=True))
            return completed(await gathered(*sending)).map(lambda _: tuple(map(drawing.folder, jobs)))
        case Error() as refused:
            return refused


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Drawing", "Shaders", "designed", "drawn", "mapped", "measured", "shaders"]
