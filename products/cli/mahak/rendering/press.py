"""Stage a print processor once per catalog and compile each edition separately."""

from collections.abc import Callable, Iterator, Mapping
from contextlib import ExitStack
from functools import cache, partial
import io
from itertools import chain, filterfalse
from pathlib import Path
import re
import shutil
import tarfile
import tempfile

from expression import Error
import msgspec

from rasm.mahak.rendering.workers import run_command
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.records.files import read_with
from rasm.records.iterables import grouped, reachable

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

        def extract_tar(content: bytes, /) -> Path:
            with tarfile.open(fileobj=io.BytesIO(content)) as archive:
                archive.extractall(folder, filter="data")
            return folder

        def listing(out: Path, *headers: Path | str) -> Outcome[bytes]:
            command = ("bash", folder / "data/parameters/listing/listing.sh", out, ".", *headers)
            return run_command(*enter, *command, folder=place).map_error(lambda faults: Fault.of(Reason.INVALID, "design", faults[0].cause)).bind(lambda _: read_with(Path.read_bytes, out))

        def stage(root: Path, /) -> "Outcome[PressSource]":
            channels = listing(folder / "listing.json", folder / "graphics/materials/texel.h", folder / "graphics/shading")
            return combined(channels, _dependencies(root, listing)).map(
                lambda properties, files: cls(revision=described.decode().strip(), folder=root, files={**files, "listing.json": properties}, listing=listing)
            )

        enter, place = ((), folder) if shutil.which("flakenv") is None else (("flakenv", "exec", "--dev-shell", "default", "--", "env", f"--chdir={folder}"), source)
        described = git("describe", "--always", "--abbrev=12", "--exclude=*", revision or "--dirty").default_value(b"")
        try:
            return git("archive", revision).map(extract_tar).bind(stage) if revision else stage(shutil.copytree(source, folder, dirs_exist_ok=True))
        except (OSError, tarfile.TarError, UnicodeError) as error:
            return Error(Fault.of(Reason.UNREADABLE, source, error))


# --- [OPERATIONS] -----------------------------------------------------------------------


def _dependencies(root: Path, listing: Callable[[Path, str], Outcome[bytes]], /) -> Outcome[Mapping[str, bytes]]:
    host, emulation = Path(__file__).resolve().with_name("print.cpp"), root / "graphics/emulation"
    content = cache(Path.read_bytes)
    named_kernel = re.compile(r'(?:INSTANTIATE|host_name)\("(\w+)"|\bkernel(?:[^]]*\]\]\s*(?:\[\[[^]]*\]\]\s*)*|\s+)(?:void|auto)\s+(\w+)')
    kernels = {hit[1] or hit[2]: file for file in sorted(root.rglob("*.metal")) for hit in named_kernel.finditer(file.read_text(encoding="utf-8"))}
    platforms = grouped((file.parent, file) for file in root.rglob("*.cpp") if file.stem.rsplit("_", 1)[-1] in {"darwin", "linux", "windows"})

    def reached(file: Path, /) -> Iterator[Path]:
        text = content(file).decode()
        included = (folder / hit[1] for hit in re.finditer(r'^\s*#\s*(?:include|import)\s+["<]([^">]+)[">]', text, re.MULTILINE) for folder in (file.parent, root, emulation))
        shaded = (kernels[name] for name in re.findall(r'"(\w+)"', text) if name in kernels) if file.suffix in {".cpp", ".hxx"} else ()
        return map(Path.resolve, filter(Path.is_file, chain(included, shaded, (file.with_suffix(".cpp"),), platforms.get(file.parent, ()))))

    sources = frozenset(reachable((host, host.with_suffix(".metal")), reached))
    headers = sorted(file.relative_to(root).as_posix() for file in sources if file.suffix == ".h" and file.is_relative_to(root) and not file.is_relative_to(emulation))
    limits = root / "limits.cpp"

    def package(ranges: bytes, /) -> Mapping[str, bytes]:
        tools = (file for file in emulation.iterdir() if file.suffix in {".sh", ".awk", ".sed", ".rsp"})
        extra = reachable((limits,), lambda file: filterfalse(sources.__contains__, reached(file)))
        return {
            **{file.relative_to(root).as_posix() if file.is_relative_to(root) else file.name: content(file) for file in sorted(chain(tools, sources, extra)) if file != limits},
            limits.name: ranges,
            "build.sh": host.with_suffix(".sh").read_bytes(),
        }

    return listing(limits, ";".join(headers)).map(package)
