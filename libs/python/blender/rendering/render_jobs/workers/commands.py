"""Background Blender commands of an extension, and programs run under a queue's log."""

import base64
from collections.abc import Callable, Iterable, Mapping
from contextlib import closing
from enum import auto, StrEnum
from functools import partial
import logging
from pathlib import Path
import subprocess
from typing import Final, Self

from expression import Error, Ok
from expression.extra.result import catch
import msgspec
from opentelemetry import trace
from opentelemetry.semconv.attributes.error_attributes import ERROR_TYPE
from opentelemetry.trace import Status, StatusCode
from rasm.telemetry.entries import relayed

from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.files import make_folder
from rasm.records.structs import Case
from rasm.render_jobs.queues.files import QueueFiles, RunFile
from rasm.render_jobs.workers.processes import attended, reaped, spawned

# --- [VALUES] ---------------------------------------------------------------------------

TRACER: Final = trace.get_tracer(__name__)

# --- [TYPES] ----------------------------------------------------------------------------


class RunCommand(StrEnum):
    """Extension command a queue run starts, valued by its command key."""

    PREPARE = auto()
    SUPERVISE = auto()
    WORK = auto()
    RENDER = auto()


class Program(Case, frozen=True, kw_only=True):
    """Command line of another program a supervisor runs under a run key, decoded by the `supervise` command."""

    key: str
    argv: tuple[str, ...]


class HostCommands(msgspec.Struct, frozen=True, kw_only=True):
    """Background executable, command names, queue files and log handler."""

    binary: str
    files: QueueFiles
    commands: Mapping[RunCommand, str]
    logs: Callable[[Path], logging.Handler]
    directory: Path | None = None
    environment: Mapping[str, str] | None = None
    arguments: tuple[str, ...] = ()

    def argv(self, command: RunCommand, /, *records: msgspec.Struct, file: str | None = None) -> tuple[str, ...]:
        """Returns the command line opening `file` and passing each record to the command as base64 JSON."""
        documents = (base64.b64encode(msgspec.json.encode(record)).decode("ascii") for record in records)
        return (self.binary, *self.arguments, *(() if file is None else (file,)), "--command", self.commands[command], *documents)

    def launch(self, argv: tuple[str, ...], /, *, detached: bool = False, owned: bool = False) -> Outcome[subprocess.Popen[bytes]]:
        """Starts an invocation with this host's directory and environment overrides."""
        return spawned(argv, detached=detached, owned=owned, directory=self.directory, environment=self.environment)

    def supervised(self, command: msgspec.Struct, receipt: str, /) -> Outcome[str]:
        """Starts and reaps a detached supervisor, returning its receipt location."""
        return self.launch(self.argv(RunCommand.SUPERVISE, command), detached=True).map(partial(reaped, receipt))

    def beside(self, file: str, /) -> Self:
        """Binds run files to the directory holding a submitted inventory."""
        return msgspec.structs.replace(self, files=QueueFiles(folder=Path(file).absolute().parent))

    def run(
        self,
        key: str,
        argv: tuple[str, ...],
        /,
        work: Callable[[subprocess.Popen[bytes]], Outcome[None]] = lambda _: Ok(None),
        *,
        owned: bool = False,
        lines: Callable[[Iterable[bytes]], Iterable[bytes]] = lambda lines: lines,
    ) -> Outcome[None]:
        """Runs a program in the queue's trace and log, retaining its last twenty lines on failure.

        Args:
            key: Queue whose log takes the output.
            argv: Command line.
            work: Work done beside the running program.
            owned: Whether the program ends with this process.
            lines: Selects the output lines the log takes.

        Returns:
            What `work` answers, or the fault of a log, launch or exit status that failed.
        """
        path = self.files.path(key, RunFile.LOG)

        def logged(log: logging.Handler) -> Outcome[None]:
            with closing(log):
                return self.launch(argv, owned=owned).bind(lambda child: attended(argv, child, work, lambda output: relayed(lines(output), log, Path(argv[0]).stem), owned=owned))

        with TRACER.start_as_current_span(type(self).run.__qualname__) as span:
            answer = make_folder(path.parent).bind(lambda _: catch(self.logs, exception=OSError)(path).map_error(partial(Fault.of, Reason.UNWRITABLE, path))).bind(logged)
            match answer:
                case Error(error=(fault, *_)):
                    span.set_status(Status(StatusCode.ERROR, fault.message))
                    span.set_attribute(ERROR_TYPE, fault.reason.name)
                case _:
                    pass
            return answer


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["HostCommands", "Program", "RunCommand"]
