"""Stage a print processor once per catalog, with one private header per edition."""

from collections.abc import Callable, Iterator, Mapping
from contextlib import ExitStack
from functools import partial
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

from rasm.mahak.rendering.workers import run_command
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.records.iterables import grouped, reachable

# --- [VALUES] ---------------------------------------------------------------------------

_HOSTS: Final = tuple(map(Path(__file__).with_name, ("print.cpp", "print.metal")))
_EMULATION: Final = Path("graphics/emulation")
_LIMITS: Final = "limits.cpp"

# --- [TYPES] ----------------------------------------------------------------------------


class PressSource(msgspec.Struct, frozen=True, kw_only=True):
    """The worker files are shared by all editions drawn from this revision."""

    revision: str
    folder: Path
    files: Mapping[str, bytes]
    listing: Callable[[Path, str | Path], Outcome[bytes]]

    @classmethod
    def open(cls, scope: ExitStack, source: Path | None, revision: str, /) -> "Outcome[PressSource]":
        """A named revision uses its archive. Otherwise the print includes local edits."""
        if source is None or not source.is_dir():
            return Error(Fault.of(Reason.UNMET, "a print", member="--source, the include root of its press"))
        folder, git = Path(scope.enter_context(tempfile.TemporaryDirectory())).resolve(), partial(run_command, "git", folder=source)

        def extract_tar(content: bytes, /) -> None:
            with tarfile.open(fileobj=io.BytesIO(content)) as archive:
                archive.extractall(folder, filter="data")

        def listing(out: Path, *headers: Path | str) -> Outcome[bytes]:
            command = ("bash", folder / "data/parameters/listing/listing.sh", out, ".", *headers)
            return run_command(*enter, *command, folder=place).map(lambda _: out.read_bytes()).map_error(lambda faults: Fault.of(Reason.INVALID, "design", faults[0].cause))

        def stage(_: object, /) -> "Outcome[PressSource]":
            files = _dependencies(folder)
            headers = (name for name in files if name.endswith(".h") and not Path(name).is_relative_to(_EMULATION))
            channels = listing(folder / "listing.json", folder / "graphics/materials/texel.h", folder / "graphics/shading")
            limits = listing(folder / _LIMITS, ";".join(headers))

            def package(properties: bytes, ranges: bytes, /) -> "PressSource":
                units = (*(host.name for host in _HOSTS), *files, _LIMITS)
                library = {
                    **files,
                    _LIMITS: ranges,
                    **{host.name: host.read_bytes() for host in _HOSTS},
                    "build.sh": Path(__file__).with_name("print.sh").read_bytes(),
                    "units.txt": "".join(f"{name}\n" for name in units if Path(name).suffix in {".cpp", ".metal"}).encode(),
                    "listing.json": properties,
                }
                return cls(revision=described.decode().strip(), folder=folder, files=library, listing=listing)

            return combined(channels, limits).map(package)

        enter, place = ((), folder) if shutil.which("flakenv") is None else (("flakenv", "exec", "--dev-shell", "default", "--", "env", f"--chdir={folder}"), source)
        described = git("describe", "--always", "--abbrev=12", "--exclude=*", revision or "--dirty").default_value(b"")
        if revision:
            return git("archive", revision).map(extract_tar).bind(stage)
        return catch(shutil.copytree, exception=OSError)(source, folder, dirs_exist_ok=True).map_error(partial(Fault.of, Reason.UNREADABLE, source)).bind(stage)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _dependencies(root: Path, /) -> Mapping[str, bytes]:
    named_kernel = re.compile(r'(?:INSTANTIATE|host_name)\("(\w+)"|\bkernel(?:[^]]*\]\]\s*(?:\[\[[^]]*\]\]\s*)*|\s+)(?:void|auto)\s+(\w+)')
    kernels = {hit[1] or hit[2]: file for file in sorted(root.rglob("*.metal")) for hit in named_kernel.finditer(file.read_text(encoding="utf-8"))}
    platforms = grouped((file.parent, file) for file in root.rglob("*.cpp") if file.stem.rsplit("_", 1)[-1] in {"darwin", "linux", "windows"})

    def reached(file: Path, /) -> Iterator[Path]:
        text, planned = file.read_text(encoding="utf-8"), file.suffix not in {".h", ".metal"}
        included = (folder / hit[1] for hit in re.finditer(r'^\s*#\s*(?:include|import)\s+["<]([^">]+)[">]', text, re.MULTILINE) for folder in (file.parent, root, root / _EMULATION))
        shaded = (kernels[hit[1]] for hit in re.finditer(r'"(\w+)"', text) if planned and hit[1] in kernels)
        return map(Path.resolve, filter(Path.is_file, chain(included, shaded, (file.with_suffix(".cpp"),), platforms.get(file.parent, ()))))

    tools = (file for file in (root / _EMULATION).iterdir() if file.suffix in {".sh", ".awk", ".sed", ".rsp"})
    files = reachable(map(Path.resolve, _HOSTS), reached)
    return {str(file.relative_to(root)): file.read_bytes() for file in sorted(chain(tools, files)) if file.is_relative_to(root)}
