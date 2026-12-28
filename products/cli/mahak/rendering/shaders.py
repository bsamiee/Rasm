"""Shader source of one revision, with the files a worker compiles for a press."""

from collections.abc import Iterable, Iterator, Mapping
from contextlib import ExitStack
from functools import cached_property, partial
import io
from itertools import chain
from pathlib import Path
import re
import shutil
import tarfile
import tempfile
from typing import Final

from expression.extra.result import catch
import msgspec

from rasm.mahak.rendering.workers import ran
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.iterables import reachable

# --- [VALUES] ---------------------------------------------------------------------------

EMULATION: Final = Path("graphics/emulation")
LIMITS: Final = "limits.cpp"

# --- [TYPES] ----------------------------------------------------------------------------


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
    def channels(self) -> Outcome[bytes]:
        """Listing of the properties a texel holds."""
        return self.listed(Path("/dev/stdout"), self.materials / "texel.h", self.folder / "graphics/shading")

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

    def limits(self, files: Iterable[str], /) -> Outcome[bytes]:
        """Writes the unit that states the limits of every record the headers among some files declare, which the hosts hold a request against."""
        unit, headers = self.folder / LIMITS, (name for name in files if name.endswith(".h") and not Path(name).is_relative_to(EMULATION))
        return self.listed(unit, ";".join(headers)).map(lambda _: unit.read_bytes())

    def listed(self, out: Path, *headers: Path | str) -> Outcome[bytes]:
        """Lists the records some headers state, or as code the presets beside them or their limits, by the ending of `out`."""
        return self.run("bash", self.folder / "data/parameters/listing/listing.sh", out, ".", *headers)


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
