"""Background Blender commands of a queue, and programs run under its log."""

import base64
from collections.abc import Callable, Iterable, Mapping
from contextlib import closing
from enum import auto, StrEnum
from functools import partial
import logging
from pathlib import Path
import socket
import subprocess
from typing import Final

from expression import Ok
from expression.extra.result import catch
import msgspec
from opentelemetry import trace

from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.structs import Case
from rasm.render_jobs.queues.files import QueueFiles
from rasm.render_jobs.workers.processes import attended, reap, spawn
from rasm.telemetry.logs import relay_output
from rasm.telemetry.spans import record_result

# --- [VALUES] ---------------------------------------------------------------------------

TRACER: Final = trace.get_tracer(__name__)

# --- [TYPES] ----------------------------------------------------------------------------


class RunCommand(StrEnum):
    """Command a queue run starts, valued by its command key."""

    PREPARE = auto()
    SUPERVISE = auto()
    WORK = auto()
    RENDER = auto()


class Program(Case, frozen=True, kw_only=True):
    """Command line of another program and the log its output goes to, decoded by the `supervise` command."""

    log: str
    argv: tuple[str, ...]


class HostCommands(msgspec.Struct, frozen=True, kw_only=True):
    """How this machine starts Blender for a queue.

    Attributes:
        binary: Blender program.
        files: Folder of the queues this machine keeps to itself.
        commands: Arguments that start each command, `("--command", "<name>")` for one an extension registers and `("--python-expr", "<code>")` for a script's own.
        logs: Opens a handler writing to a log file.
        machine: Name this machine goes by in a run, its network name unless given.
        directory: Folder programs start in, this process's own when absent.
        environment: Variables laid over this process's own.
        arguments: Blender arguments ahead of the file and command.
    """

    binary: str
    files: QueueFiles
    commands: Mapping[RunCommand, tuple[str, ...]]
    logs: Callable[[Path], logging.Handler]
    machine: str = msgspec.field(default_factory=socket.gethostname)
    directory: Path | None = None
    environment: Mapping[str, str] | None = None
    arguments: tuple[str, ...] = ()

    def argv(self, command: RunCommand, /, *records: msgspec.Struct, file: str | None = None) -> tuple[str, ...]:
        """Returns the command line opening `file` and passing each record to the command as base64 JSON."""
        documents = (base64.b64encode(msgspec.json.encode(record)).decode("ascii") for record in records)
        return (self.binary, *self.arguments, *(() if file is None else (file,)), *self.commands[command], *documents)

    def launch(self, argv: tuple[str, ...], /, *, detached: bool = False, owned: bool = False, output: Path | None = None) -> Outcome[subprocess.Popen[bytes]]:
        """Starts an invocation with this host's directory and environment overrides."""
        return spawn(argv, detached=detached, owned=owned, directory=self.directory, environment=self.environment, output=output)

    def supervise(self, command: msgspec.Struct, /, *, output: Path | None = None) -> Outcome[None]:
        """Starts the `supervise` command for a record, detached from this process, its output added to a file."""
        return self.launch(self.argv(RunCommand.SUPERVISE, command), detached=True, output=output).map(partial(reap, None))

    def run(
        self,
        log: Path,
        argv: tuple[str, ...],
        /,
        work: Callable[[subprocess.Popen[bytes]], Outcome[None]] = lambda _: Ok(None),
        *,
        owned: bool = False,
        lines: Callable[[Iterable[bytes]], Iterable[bytes]] = lambda lines: lines,
    ) -> Outcome[None]:
        """Runs a program in the current trace, retaining its last twenty lines on failure.

        Args:
            log: File in an existing folder its output is written to.
            argv: Command line.
            work: Work done beside the running program.
            owned: Whether the program ends with this process.
            lines: Selects the output lines the log takes.

        Returns:
            What `work` answers, or the fault of a log, launch or exit status that failed.
        """

        def logged(handler: logging.Handler) -> Outcome[None]:
            with closing(handler):
                return self.launch(argv, owned=owned).bind(lambda child: attended(argv, child, work, lambda output: relay_output(lines(output), handler, Path(argv[0]).stem), owned=owned))

        with TRACER.start_as_current_span(type(self).run.__qualname__) as span:
            return record_result(span, catch(self.logs, exception=OSError)(log).map_error(partial(Fault.of, Reason.UNWRITABLE, log)).bind(logged))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["HostCommands", "Program", "RunCommand"]
