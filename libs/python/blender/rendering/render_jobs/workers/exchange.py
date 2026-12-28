"""Programs run over files sent to a temporary folder, on this machine or another, each result brought back once it is finished."""

from collections.abc import Callable, Iterator, Mapping
from functools import partial
from io import BytesIO
from pathlib import Path, PurePosixPath
import shlex
import subprocess
import tarfile
from tempfile import TemporaryDirectory
import threading
from typing import Final, IO

from expression import Error
from expression.collections import seq
from expression.extra.result import catch

from rasm.records.faults import completed, Fault, Outcome, Reason
from rasm.render_jobs.workers.processes import attended, shell_line, spawn, text_lines

# --- [VALUES] ---------------------------------------------------------------------------

DONE: Final = ".done"
SCRIPT: Final = f"""set -e; job=$(mktemp -d); trap 'rm -rf "$job"' EXIT; trap 'exit 1' HUP INT TERM; cd "$job"; tar -xzf -; : >{DONE}; tar -cf - {DONE}
{{{{ set +e; {{program}} </dev/null; echo $? >.status; }}}} | while IFS= read -r line; do
if [ -e "$line" ]; then tar -cf - -- "$line" {DONE}; else printf '%s\\n' "$line" >&2; fi
done; exit "$(cat .status)\""""

# --- [OPERATIONS] -----------------------------------------------------------------------


def run_with_files(
    program: tuple[str, ...],
    files: Mapping[str, bytes | Path],
    received: Callable[[str, Path], Outcome[object]],
    /,
    *,
    command: tuple[str, ...] = (),
    scratch: Path | None = None,
    stopped: threading.Event | None = None,
) -> Outcome[None]:
    """Runs a program in a temporary folder holding `files`, and hands over each result it names as soon as that result has arrived whole.

    The program prints the path of a finished file or folder on a line of its own, relative to the folder it starts in. Every other line it prints is log text.

    Args:
        program: Command line.
        files: Contents, or files and folders of this machine, by their path in the temporary folder.
        received: Takes a result by the name printed and its path here, and moves it to where it stays, as that path is gone once the program ends.
        command: Program that runs a shell line given as its last argument, its standard streams joined to that line (`ssh host`, `docker exec -i box sh -c`), a shell of this machine when empty.
        scratch: Folder of this machine results arrive in, the system's temporary one when absent.
        stopped: Ends the call once set, from any thread. A program on another machine ends as it names its next result.

    Returns:
        Ok once the program has succeeded, the first fault of `received`, a `CANCELLED` fault once `stopped` is set, or a `FAILED` fault holding the exit status and last lines of what the command or the program printed. Results received before a fault stay with the caller.
    """
    argv = (*(command or ("sh", "-c")), SCRIPT.format(program=shell_line(program, {})))

    def exchanged(folder: Path, child: subprocess.Popen[bytes]) -> Outcome[None]:
        try:
            if child.stdin is not None:
                _send(child.stdin, files)
            return completed(_results(child.stdout, folder, received) if child.stdout is not None else ()).map(lambda _: None)
        except (OSError, tarfile.TarError) as error:
            if catch(child.wait, exception=subprocess.TimeoutExpired)(timeout=1.0).is_error():
                child.kill()
            return Error(Fault.of(Reason.FAILED, shlex.join(program), error))

    with TemporaryDirectory(dir=scratch) as folder:
        return spawn(argv, owned=True, stderr=subprocess.PIPE).bind(lambda child: attended(argv, child, partial(exchanged, Path(folder)), text_lines, owned=True, stopped=stopped))


def _send(stream: IO[bytes], files: Mapping[str, bytes | Path], /) -> None:
    """Writes the files as one archive and closes the stream."""

    def add(archive: tarfile.TarFile, name: str, content: bytes | Path) -> None:
        match content:
            case bytes():
                entry = tarfile.TarInfo(name)
                entry.size = len(content)
                archive.addfile(entry, BytesIO(content))
            case Path():
                archive.add(content, arcname=name)

    with stream, tarfile.open(fileobj=stream, mode="w|gz", compresslevel=1) as archive:
        seq.iter(lambda item: add(archive, *item))(files.items())


def _results(stream: IO[bytes], folder: Path, received: Callable[[str, Path], Outcome[object]], /) -> Iterator[Outcome[object]]:
    """Unpacks consecutive archives, handing over what each held once its closing marker has arrived."""
    with tarfile.open(fileobj=stream, mode="r|", ignore_zeros=True) as archive:  # ruff: ignore[tarfile-ignore-zeros-true]
        name: str | None = None
        for member in archive:
            match member.name, name:
                case str(held), None if held == DONE:
                    continue
                case str(held), str(finished) if held == DONE:
                    yield received(finished, folder / finished)
                    name = None
                case held, _:
                    archive.extract(member, folder, filter="data")
                    name = name or str(PurePosixPath(held))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["run_with_files"]
