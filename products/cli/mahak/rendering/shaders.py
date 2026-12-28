"""Shader source of one revision, resolved into the files a worker compiles to form a design."""

from collections import ChainMap
from collections.abc import Container, Iterator, Mapping, Sequence
from contextlib import ExitStack
from difflib import get_close_matches
from functools import cached_property, partial
import io
from itertools import chain
from pathlib import Path
import re
import shutil
import tarfile
import tempfile
from typing import Final

from expression import Error
from expression.extra.result import catch
import msgspec

from rasm.mahak.rendering.drawings import Drawing
from rasm.mahak.rendering.workers import ran
from rasm.mahak.subjects.designs import Design
from rasm.mahak.subjects.sources import Provenance, Route
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.hashes import content_hash
from rasm.records.iterables import reachable

# --- [VALUES] ---------------------------------------------------------------------------

EMULATION: Final = Path("graphics/emulation")

# --- [TYPES] ----------------------------------------------------------------------------


class Finished(msgspec.Struct, frozen=True):
    """A finished material: its stages from the first one laid, and the words people have for it."""

    stages: tuple[Mapping[str, object], ...]
    synonyms: tuple[str, ...] = ()

    @classmethod
    def named(cls, chains: object, /) -> "Mapping[str, Finished]":
        """Reads the chains of a document by name, each stated in full or as its stages alone."""
        held = msgspec.convert(chains, dict[str, Finished | tuple[dict[str, object], ...]])
        return {name: stated if isinstance(stated, Finished) else cls(stated) for name, stated in held.items()}


class Shaders(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """The shader source of one revision, or as it stood when the run began, in a `folder` of its own that includes start from. `source` is the one it was taken from."""

    revision: str
    folder: Path
    source: Path

    @property
    def materials(self) -> Path:
        """Folder of the material library."""
        return self.folder / "graphics/materials"

    @cached_property
    def units(self) -> Mapping[Path, frozenset[str]]:
        """Source files with the pointwise stages each holds."""
        return {file: frozenset(re.findall(r"MATERIAL_\w*(?:STAGE|JOIN|LOSS)\((\w+)", file.read_text())) for file in sorted(self.materials.rglob("*.metal"))}

    @cached_property
    def losses(self) -> frozenset[str]:
        """Stages that take matter off before they change what is left."""
        return frozenset(stage for file in self.units for stage in re.findall(r"MATERIAL_LOSS\((\w+)", file.read_text()))

    @cached_property
    def finished(self) -> Mapping[str, Finished]:
        """Finished materials the library ships by name."""
        documents = (msgspec.json.decode(file.read_bytes(), type=dict[str, object]) for file in sorted(self.materials.rglob("*.json")))
        return dict(chain.from_iterable(Finished.named(document.get("chains", {})).items() for document in documents))

    @cached_property
    def channels(self) -> Outcome[bytes]:
        """Listing of the properties a texel holds."""
        return self.listed(Path("/dev/stdout"), self.materials / "texel.h", self.folder / "graphics/shading/surfaces")

    @cached_property
    def kernels(self) -> Mapping[str, Path]:
        """Shader source of every kernel by the name a host finds it by."""
        named = re.compile(r'(?:INSTANTIATE|host_name)\("(\w+)"|kernel[^\]]*\]\]\s*(?:void|auto)\s+(\w+)')
        return {hit[1] or hit[2]: file for file in sorted(self.folder.rglob("*.metal")) for hit in named.finditer(file.read_text())}

    def sources(self, host: Path, /) -> Mapping[str, bytes]:
        """Reads all a host unit compiles with, by path from the folder: what it includes, the unit behind each header, the shader of each kernel a plan names and the tools that lower those."""

        def reached(file: Path, /) -> Iterator[Path]:
            text, planned = file.read_text(encoding="utf-8"), file.suffix not in {".h", ".metal"}
            included = (folder / hit[1] for hit in re.finditer(r'^\s*#\s*(?:include|import)\s+["<]([^">]+)[">]', text, re.MULTILINE) for folder in (file.parent, self.folder, self.folder / EMULATION))
            shaded = (self.kernels[hit[1]] for hit in re.finditer(r'"(\w+)"', text) if planned and hit[1] in self.kernels)
            behind = (file.with_name(f"{unit}.cpp") for unit in (file.stem, "darwin", "linux", "windows"))
            return map(Path.resolve, filter(Path.is_file, chain(included, shaded, behind)))

        tools = (file for file in (self.folder / EMULATION).iterdir() if file.suffix in {".sh", ".awk", ".sed", ".rsp"})
        files = (file for file in chain(tools, reachable((host.resolve(),), reached)) if file.is_relative_to(self.folder))
        return {str(file.relative_to(self.folder)): file.read_bytes() for file in sorted(files)}

    def run(self, *command: str | Path) -> Outcome[bytes]:
        """Runs one tool on the source, with the toolchain of its checkout where a development shell supplies one."""
        enter, place = ((), self.folder) if shutil.which("flakenv") is None else (("flakenv", "exec", "--dev-shell", "default", "--", "env", f"--chdir={self.folder}"), self.source)
        return ran(*enter, *command, folder=place).map_error(lambda faults: Fault.of(Reason.INVALID, "design", faults[0].cause))

    def listed(self, out: Path, *headers: Path) -> Outcome[bytes]:
        """Lists the records some headers state, or the presets beside them as constants."""
        return self.run("bash", self.folder / "graphics/shading/listing/listing.sh", out, ".", *headers)


# --- [OPERATIONS] -----------------------------------------------------------------------


def shaders(scope: ExitStack, source: Path, revision: str = "", /) -> Outcome[Shaders]:
    """Takes the shader source as a revision holds it, or as it stands, until a scope closes."""
    folder, git = Path(scope.enter_context(tempfile.TemporaryDirectory())).resolve(), partial(ran, "git", folder=source)

    def unpacked(content: bytes, /) -> None:
        with tarfile.open(fileobj=io.BytesIO(content)) as archive:
            archive.extractall(folder, filter="data")

    def copied(_: bytes, /) -> Outcome[object]:
        return catch(shutil.copytree, exception=OSError)(source, folder, dirs_exist_ok=True).map_error(partial(Fault.of, Reason.UNREADABLE, source))

    described = git("describe", "--always", "--abbrev=12", "--exclude=*", revision or "--dirty").default_value(b"")
    held = git("archive", revision).map(unpacked) if revision else copied(described)
    return held.map(lambda _: Shaders(revision=described.decode().strip(), folder=folder, source=source))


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
            folders = sorted({source.materials / "fields", *(unit.parent for unit, held in listed.items() if held & records.keys())})
    with tempfile.TemporaryDirectory(dir=source.folder) as scratch:
        own = Path(scratch)
        shutil.copy(Path(__file__).with_name("plate.cpp"), own)
        own.joinpath("chain.h").write_text(text)
        own.joinpath("design").mkdir()
        own.joinpath("design/design.h").write_text("".join(f'#include "{header.relative_to(source.folder)}"\n' for folder in folders for header in sorted(folder.glob("*.h"))))
        own.joinpath("design/design.json").write_bytes(msgspec.json.encode(records))

        def lowered(_: bytes, /) -> Outcome[bytes]:
            presets = own / "presets.h"
            constants = presets.read_text()
            unstated = tuple(f"{record} {name}" for record, held in records.items() for name in held if not re.search(rf"\b{record}_{name}\b", constants))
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
                "build.sh": Path(__file__).with_name("draw.sh").read_bytes(),
            }
            name = content_hash(Drawing, files).hex()
            provenance = Provenance(route=Route.CPU, producer="plate.cpp", revision=source.revision or name, specimen=subject, input=msgspec.json.encode(design.document).decode())
            return Drawing(name=name, provenance=provenance, files=files)

        return source.listed(own / "presets.h", own / "design/design.h", *folders, source.folder / "graphics/shading").bind(lowered).bind(lambda held: source.channels.map(partial(drawing, held)))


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
