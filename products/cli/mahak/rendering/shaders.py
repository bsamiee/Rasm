"""Shader source of one revision, resolved into the files a worker compiles to form a design."""

from collections.abc import Generator, Iterator, Mapping, Sequence
from contextlib import contextmanager
from functools import cached_property, partial
import io
from itertools import chain, groupby, starmap
from pathlib import Path
import re
import shutil
import subprocess
import tarfile
import tempfile
from typing import Final

from expression import Error, Ok
import msgspec

from rasm.mahak.rendering.drawings import Drawing
from rasm.mahak.rendering.workers import refusal
from rasm.mahak.subjects.captures import Provenance, Route
from rasm.mahak.subjects.designs import Design
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.hashes import content_hash
from rasm.records.traversal import reachable

# --- [VALUES] ---------------------------------------------------------------------------

HERE: Final = Path(__file__).parent
FOLDERS: Final = ("data", "graphics")
EMULATION: Final = Path("graphics/emulation")
SYSTEMS: Final = ("darwin", "linux", "windows")

# --- [TYPES] ----------------------------------------------------------------------------


class Shaders(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """The shader source of one revision, or of a folder as it stood when the run began, under an include root of its own."""

    revision: str
    folder: Path
    source: Path

    @property
    def materials(self) -> Path:
        """Folder of the material library."""
        return self.folder / "graphics/materials"

    @cached_property
    def lister(self) -> Path:
        """Script that lists the records of a package."""
        return next(self.folder.rglob("listing.sh"))

    @cached_property
    def units(self) -> Mapping[Path, frozenset[str]]:
        """Source files containing the pointwise stages of this snapshot."""
        return {file: frozenset(re.findall(r"MATERIAL_\w*(?:STAGE|JOIN)\((\w+)\)", file.read_text())) for file in sorted(self.materials.rglob("*.metal"))}

    @cached_property
    def channels(self) -> Outcome[bytes]:
        """Listing of the properties a texel holds."""
        return self.run("bash", self.lister, "/dev/stdout", ".", self.materials / "texel.h")

    @cached_property
    def kernels(self) -> Mapping[str, Path]:
        """Shader source of every kernel by the name a host finds it by."""
        named = re.compile(r'(?:INSTANTIATE|host_name)\("(\w+)"|kernel[^\]]*\]\]\s*(?:void|auto)\s+(\w+)')
        return {hit[1] or hit[2]: file for file in sorted(self.folder.rglob("*.metal")) for hit in named.finditer(file.read_text())}

    def sources(self, host: Path, /) -> Mapping[str, bytes]:
        """Reads all of the library a host unit compiles with, by path under the include root: what it includes, the unit behind each header, the shader of each kernel a plan names and the tools that lower those."""
        emulation = self.folder / EMULATION

        def reached(file: Path, /) -> Iterator[Path]:
            text, unit = file.read_text(encoding="utf-8"), file.with_suffix(".cpp")
            for name in re.findall(r'^\s*#\s*(?:include|import)\s+["<]([^">]+)[">]', text, re.MULTILINE):
                yield from (path for path in (file.parent / name, self.folder / name, emulation / name) if path.is_file())
            yield from (self.kernels[name] for name in re.findall(r'"(\w+)"', text) if file.suffix not in {".h", ".metal"} and name in self.kernels)
            yield from (path for path in (unit, *(file.with_name(f"{system}.cpp") for system in SYSTEMS)) if path.is_file())

        tools = (file for file in emulation.iterdir() if file.suffix in {".sh", ".awk", ".sed", ".rsp"})
        files = (file for file in chain(tools, reachable((host.resolve(),), lambda file: map(Path.resolve, reached(file)))) if file.is_relative_to(self.folder))
        return {str(file.relative_to(self.folder)): file.read_bytes() for file in sorted(files)}

    def run(self, *command: str | Path) -> Outcome[bytes]:
        """Runs one tool on the source, with the toolchain of its checkout where a development shell supplies one, and returns what it printed or why it refused."""
        enter, place = ((), self.folder) if shutil.which("flakenv") is None else (("flakenv", "exec", "--dev-shell", "default", "--", "env", f"--chdir={self.folder}"), self.source)
        done = subprocess.run((*enter, *command), cwd=place, capture_output=True, check=False)
        return Ok(done.stdout) if done.returncode == 0 else Error(Fault.of(Reason.INVALID, "design", refusal(done.stderr)))


# --- [OPERATIONS] -----------------------------------------------------------------------


@contextmanager
def shaders(source: Path, revision: str = "", /) -> Generator[Shaders]:
    """Lends the shader source under an include root, as a revision holds it or as it stands."""

    def git(*words: str, check: bool) -> bytes:
        return subprocess.run(("git", *words), cwd=source, stdout=subprocess.PIPE, stderr=None if check else subprocess.DEVNULL, check=check).stdout

    with tempfile.TemporaryDirectory() as scratch:
        match revision:
            case "":
                for folder in FOLDERS:
                    shutil.copytree(source / folder, Path(scratch, folder))
            case _:
                with tarfile.open(fileobj=io.BytesIO(git("archive", revision, *FOLDERS, check=True))) as archive:
                    archive.extractall(scratch, filter="data")
        described = git("describe", "--always", "--exclude=*", *((revision,) if revision else ("--dirty",)), check=False)
        yield Shaders(revision=described.decode().strip(), folder=Path(scratch).resolve(), source=source)


def designed(design: Design, source: Shaders, subject: str, /) -> Outcome[Drawing]:
    """Resolves a design by the grammar of the material library into one lowered unit a worker compiles, which names all its pixels follow from."""
    listed = source.units
    stages = design.document.stages
    try:
        records, text = chained(stages)
    except (KeyError, ValueError, msgspec.ValidationError) as error:
        return Error(Fault.of(Reason.INVALID, "pointwise material design", error))
    strangers = records.keys() - frozenset[str]().union(*listed.values())
    match records:
        case {"material_weathering": _}:
            return Error(Fault.of(Reason.OUTSIDE, "a design drawn on a processor", "weathering, which reads neighboring texels", member="pointwise stages"))
        case _ if design.document.fields:
            return Error(Fault.of(Reason.OUTSIDE, "a design drawn on a processor", "fields", member="stages alone"))
        case _ if strangers:
            return Error(Fault.of(Reason.ABSENT, "the material library", member=f"stage {', '.join(sorted(strangers))}"))
        case _:
            units = tuple(unit for unit, held in listed.items() if held & records.keys())
    with tempfile.TemporaryDirectory(dir=source.folder) as scratch:
        own = Path(scratch)
        shutil.copy(HERE / "plate.cpp", own)
        own.joinpath("chain.h").write_text(text)
        own.joinpath("design.h").touch()
        own.joinpath("design.json").write_bytes(msgspec.json.encode(records))

        def lowered(_: bytes, /) -> Outcome[bytes]:
            lines = own.joinpath("presets.h").read_text().replace(f"{source.folder}/", "").splitlines()
            own.joinpath("presets.h").write_text("\n".join(line for line in lines if "design.h" not in line and (not line.startswith("PRESET") or "_drawn" in line)))
            return source.run("bash", source.folder / EMULATION / "lower.sh", own / "plate.ii", own / "plate.cpp", "-I.", f"-I{own}", "-P")

        def drawing(_: bytes, channels: bytes, /) -> Drawing:
            emulation = {str(EMULATION / file.name): file.read_bytes() for file in sorted((source.folder / EMULATION).iterdir()) if file.suffix in {".sh", ".sed", ".rsp", ".cpp", ".h", ".hpp"}}
            files = {**emulation, "plate.ii": own.joinpath("plate.ii").read_bytes(), "channels.json": channels, "build.sh": (HERE / "draw.sh").read_bytes()}
            name = content_hash(Drawing, files).hex()
            provenance = Provenance(route=Route.CPU, producer="plate.cpp", revision=source.revision or name, specimen=subject, input=msgspec.json.encode(design.document).decode())
            return Drawing(name=name, provenance=provenance, files=files)

        return source.run("bash", source.lister, own / "presets.h", ".", *units, own / "design.h").bind(lowered).bind(lambda held: source.channels.map(partial(drawing, held)))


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
