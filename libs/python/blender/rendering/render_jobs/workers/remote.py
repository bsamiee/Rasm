"""Programs run on another machine over files sent with them, their results brought back whole."""

from collections.abc import Iterable, Iterator, Mapping
from functools import partial
from io import BytesIO
from pathlib import Path
import shlex
import subprocess
import tarfile
from typing import Final

from expression import Error, Ok
from expression.collections import seq
from expression.extra.result import catch

from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.files import atomic_write
from rasm.render_jobs.workers.processes import attended, shell_line, spawned

# --- [VALUES] ---------------------------------------------------------------------------

SCRIPT: Final = """set -e; job=$(mktemp -d); trap 'rm -rf "$job"' EXIT; cd "$job"; mkdir -p -- {output}; tar -xz; {program} </dev/null >&2; tar -cC {output} ."""

# --- [OPERATIONS] -----------------------------------------------------------------------


def run_remote(command: tuple[str, ...], program: tuple[str, ...], files: Mapping[str, bytes | Path], target: Path, /, *, output: str = "out") -> Outcome[Path]:
    """Runs a program in a temporary folder of another machine and replaces `target` with everything it wrote.

    Args:
        command: Program that runs a shell line given as its last argument, its standard streams joined to that line (`ssh host`, `docker exec -i box sh -c`).
        program: Command line started in the temporary folder.
        files: Contents, or files and folders of this machine, by their path in the temporary folder.
        target: Folder of this machine the results arrive in, untouched until all of them have.
        output: Folder the program writes its results to, relative to the temporary folder, which holds it from the start.

    Returns:
        Ok(target), or a `FAILED` fault holding the exit status and last lines of what the command or the program printed.
    """

    def exchanged(folder: Path, child: subprocess.Popen[bytes]) -> Outcome[None]:
        try:
            folder.mkdir()
            _send(child, files)
            with tarfile.open(fileobj=child.stdout, mode="r|") as archive:
                archive.extractall(folder, filter="data")
        except (OSError, tarfile.TarError) as error:
            catch(child.wait, exception=subprocess.TimeoutExpired)(timeout=1.0)
            return Error(Fault.of(Reason.FAILED, shlex.join(program), error))
        return Ok(None)

    def received(folder: Path) -> Outcome[None]:
        argv = (*command, SCRIPT.format(output=shlex.quote(output), program=shell_line(program, {})))
        return spawned(argv, owned=True, stderr=subprocess.PIPE).bind(lambda child: attended(argv, child, partial(exchanged, folder), _printed, owned=True))

    return atomic_write(target, received)


def _send(child: subprocess.Popen[bytes], files: Mapping[str, bytes | Path], /) -> None:
    """Streams the files into the child's standard input and closes it."""

    def add(archive: tarfile.TarFile, name: str, content: bytes | Path) -> None:
        match content:
            case bytes():
                entry = tarfile.TarInfo(name)
                entry.size = len(content)
                archive.addfile(entry, BytesIO(content))
            case Path():
                archive.add(content, arcname=name)

    if child.stdin is not None:
        with child.stdin as stream, tarfile.open(fileobj=stream, mode="w|gz", compresslevel=1) as archive:
            seq.iter(lambda item: add(archive, *item))(files.items())


def _printed(lines: Iterable[bytes], /) -> Iterator[str]:
    return (line.decode(errors="replace").rstrip() for line in lines)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["run_remote"]
