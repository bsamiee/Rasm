"""Shader source of one revision, resolved into the files a worker compiles to form a design."""

from collections import ChainMap
from collections.abc import Container, Generator, Iterator, Mapping, Sequence
from contextlib import contextmanager
from difflib import get_close_matches
from functools import cached_property, partial
import io
from itertools import chain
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
from rasm.mahak.subjects.sources import Provenance, Route
from rasm.mahak.subjects.surfaces import Design
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.hashes import content_hash
from rasm.records.iterables import reachable

# --- [VALUES] ---------------------------------------------------------------------------

HERE: Final = Path(__file__).parent
FOLDERS: Final = ("data", "graphics")
EMULATION: Final = Path("graphics/emulation")
SYSTEMS: Final = ("darwin", "linux", "windows")

# --- [TYPES] ----------------------------------------------------------------------------


class Finished(msgspec.Struct, frozen=True):
    """A finished material: its stages from the first one laid, the meters it shows itself over and the words people have for it."""

    stages: tuple[Mapping[str, object], ...]
    width: float | None = None
    synonyms: tuple[str, ...] = ()

    @classmethod
    def named(cls, chains: Mapping[str, object], /) -> "Mapping[str, Finished]":
        """Reads the chains of a document by name, each stated in full or as its stages alone."""
        return {name: msgspec.convert(held if isinstance(held, Mapping) else {"stages": held}, cls) for name, held in chains.items()}


class _Shipped(msgspec.Struct, frozen=True):
    chains: Mapping[str, object]


class Shaders(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """The shader source of one revision, or of a folder as it stood when the run began, under an include root of its own."""

    revision: str
    folder: Path
    source: Path

    @property
    def materials(self) -> Path:
        """Folder of the material library."""
        return self.folder / "graphics/materials"

    @property
    def surfaces(self) -> Path:
        """Folder of the pigments, metals and conversions that materials and their texels name."""
        return self.folder / "graphics/shading/surfaces"

    @cached_property
    def lister(self) -> Path:
        """Script that lists the records of a package."""
        return next(self.folder.rglob("listing.sh"))

    @cached_property
    def units(self) -> Mapping[Path, frozenset[str]]:
        """Source files containing the pointwise stages of this snapshot."""
        return {file: frozenset(re.findall(r"MATERIAL_\w*(?:STAGE|JOIN|LOSS)\((\w+)", file.read_text())) for file in sorted(self.materials.rglob("*.metal"))}

    @cached_property
    def losses(self) -> frozenset[str]:
        """Stages that take matter off before they change what is left."""
        return frozenset(stage for file in self.units for stage in re.findall(r"MATERIAL_LOSS\((\w+)", file.read_text()))

    @cached_property
    def finished(self) -> Mapping[str, Finished]:
        """Finished materials the library ships by name."""
        documents = (msgspec.json.decode(file.read_bytes(), type=_Shipped) for file in sorted(self.materials.rglob("chains.json")))
        return {name: held for document in documents for name, held in Finished.named(document.chains).items()}

    @cached_property
    def channels(self) -> Outcome[bytes]:
        """Listing of the properties a texel holds."""
        return self.run("bash", self.lister, "/dev/stdout", ".", self.materials / "texel.h", self.surfaces)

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
        records, text = chained(stages, {**source.finished, **Finished.named(design.document.chains)}, source.losses)
    except (KeyError, ValueError, msgspec.ValidationError) as error:
        return Error(Fault.of(Reason.INVALID, "pointwise material design", error))
    strangers = records.keys() - frozenset[str]().union(*listed.values())
    match records:
        case {"material_weathering": _}:
            return Error(Fault.of(Reason.OUTSIDE, "a design drawn on a processor", "weathering, which reads neighboring texels", member="pointwise stages"))
        case _ if design.document.fields or design.document.variants:
            return Error(Fault.of(Reason.OUTSIDE, "a design drawn on a processor", "fields" if design.document.fields else "variants", member="stages and chains alone"))
        case _ if strangers:
            return Error(Fault.of(Reason.ABSENT, "the material library", member=f"stage {', '.join(sorted(strangers))}"))
        case _:
            folders = sorted({unit.parent for unit, held in listed.items() if held & records.keys()})
    with tempfile.TemporaryDirectory(dir=source.folder) as scratch:
        own = Path(scratch)
        shutil.copy(HERE / "plate.cpp", own)
        own.joinpath("chain.h").write_text(text)
        own.joinpath("design").mkdir()
        own.joinpath("design/design.h").write_text("".join(f'#include "{header.relative_to(source.folder)}"\n' for folder in folders for header in sorted(folder.glob("*.h"))))
        own.joinpath("design/design.json").write_bytes(msgspec.json.encode(records))

        def lowered(_: bytes, /) -> Outcome[bytes]:
            presets = own / "presets.h"
            constants = presets.read_text()
            unstated = tuple(f"{record} {name}" for record, held in records.items() for name in held if f" {record}_{name} = " not in constants)
            if unstated:
                return Error(Fault.of(Reason.OUTSIDE, "a design drawn on a processor", f"a control that follows a field, or a picture, in {', '.join(unstated)}", member="stages and chains alone"))
            presets.write_text(re.sub(r"^#(?:ifndef __METAL_VERSION__|endif)\n", "", constants, flags=re.MULTILINE))
            return source.run("bash", source.folder / EMULATION / "lower.sh", own / "plate.ii", own / "plate.cpp", "-I.", f"-I{own}")

        def drawing(_: bytes, channels: bytes, /) -> Drawing:
            emulation = {str(EMULATION / file.name): file.read_bytes() for file in sorted((source.folder / EMULATION).iterdir()) if file.suffix in {".sh", ".sed", ".rsp", ".cpp", ".h", ".hpp"}}
            files = {
                **emulation,
                "plate.ii": re.sub(rf"{re.escape(str(source.folder))}/|{re.escape(own.name)}/".encode(), b"", own.joinpath("plate.ii").read_bytes()),
                "channels.json": channels,
                "build.sh": (HERE / "draw.sh").read_bytes(),
            }
            name = content_hash(Drawing, files).hex()
            provenance = Provenance(route=Route.CPU, producer="plate.cpp", revision=source.revision or name, specimen=subject, input=msgspec.json.encode(design.document).decode())
            return Drawing(name=name, provenance=provenance, files=files)

        return (
            source
            .run("bash", source.lister, own / "presets.h", ".", own / "design/design.h", *folders, source.folder / "graphics/shading")
            .bind(lowered)
            .bind(lambda held: source.channels.map(partial(drawing, held)))
        )


def chained(stages: Sequence[Mapping[str, object]], finished: Mapping[str, Finished], losses: Container[str], /) -> tuple[Mapping[str, Mapping[str, object]], str]:
    """Writes a chain of stages by the grammar of preset documents.

    Each of `on` and `with` can refer to an earlier result or contain its own chain.
    Without `on`, a stage starts from the preceding result in the same chain. A `chain` stands for the stages of a
    finished material, whose names stay its own. Steps that name what nothing holds, or state what a processor does
    not form, raise a `ValueError` or `KeyError`.

    Args:
        stages: Steps from the first one laid.
        finished: Materials a step can name.
        losses: Stages that take matter off before they change what is left.

    Returns:
        Values of each record by its name, and the function that forms a surface through them.
    """
    lines, records = list[str](), dict[str, dict[str, Mapping[str, object]]]()

    def laid(steps: Sequence[Mapping[str, object]], prefix: str, start: str, names: ChainMap[str, str], within: tuple[str, ...], /) -> str:
        """Lays steps one on the other and returns the surface they end in."""
        for nth, step in enumerate(steps):
            start = surface(f"{prefix}{nth}", step, start, names, within)
            names.update({str(step["name"]): start} if "name" in step else {})
        return start

    def surface(own: str, step: Mapping[str, object], before: str, names: ChainMap[str, str], within: tuple[str, ...], /) -> str:
        def given(key: str, default: str, /) -> str:
            match step.get(key):
                case None:
                    return default
                case str(name):
                    return names[name]
                case nested:
                    held = msgspec.convert([nested] if isinstance(nested, Mapping) else nested, tuple[dict[str, object], ...])
                    return laid(held, f"{own}_{key}_", "held", names, within)

        start, stated = given("on", before), {key: value for key, value in step.items() if key not in {"stage", "chain", "name", "on", "with"}}
        match step:
            case {"chain": str(name)} if name in within or name not in finished:
                raise ValueError(f"{name} holds itself" if name in within else f"no finished material is {name}. Nearest: {', '.join(get_close_matches(name, finished, n=5, cutoff=0.0))}")
            case {"chain": str(name)} if stated:
                raise ValueError(f"{name} is laid as it is on a processor, without {', '.join(stated)}")
            case {"chain": str(name)}:
                return laid(finished[name].stages, f"{own}_chain_", start, names.new_child(), (*within, name))
            case {"stage": str(stage)}:
                records.setdefault(stage, {})[f"drawn{own}"] = stated
                record, other = f"{stage}_drawn{own}", given("with", "")
                joined = f"{record}({start}, {other}, Dual<2>({record}.share))" if other else f"worn_by({start}, {record})" if stage in losses else f"{start} >> {record}"
                lines.append(f"    const Surface_state at{own} = {joined};\n")
                return f"at{own}"
            case _:
                raise ValueError(f"a step names neither a stage nor a chain: {', '.join(step)}")

    result = laid(stages, "", "held", ChainMap[str, str](), ())
    return records, f"static auto formed(const Surface_state held) -> Surface_state {{\n{''.join(lines)}    return {result};\n}}\n"
