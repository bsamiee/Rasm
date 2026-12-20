"""Background command construction and execution."""

import base64
from collections import deque
from collections.abc import Callable, Mapping
from contextlib import closing, ExitStack
import contextvars
from enum import auto, StrEnum
from functools import partial
import logging
from pathlib import Path
import shlex
import subprocess
import threading
from typing import Final, Self

from expression import Error, NOTHING, Ok, Option
from expression.extra.result import catch
import msgspec
from opentelemetry import trace
from opentelemetry.semconv.attributes.error_attributes import ERROR_TYPE
from opentelemetry.trace import Status, StatusCode

from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Case
from rasm.render_jobs.queues.files import QueueFiles, RunFile
from rasm.render_jobs.workers.processes import output_lines, reaped, spawned, terminate_child
from rasm.telemetry.entries import relayed

# --- [TYPES] ----------------------------------------------------------------------------


class RunCommand(StrEnum):
    """Extension command a queue run starts, valued by its command key."""

    PREPARE = auto()
    SUPERVISE = auto()
    RENDER = auto()


# --- [CONSTANTS] ------------------------------------------------------------------------

TRACER: Final = trace.get_tracer(__name__)

# --- [MODELS] ---------------------------------------------------------------------------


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

    @staticmethod
    def encoded(record: msgspec.Struct, /) -> str:
        """Encodes a command argument as base64 JSON."""
        return base64.b64encode(msgspec.json.encode(record)).decode("ascii")

    def argv(self, command: RunCommand, record: msgspec.Struct, file: Option[str] = NOTHING, /) -> tuple[str, ...]:
        """Returns background command line opening `file` and passing `record` as its command argument."""
        return (self.binary, *self.arguments, *file.to_list(), "--command", self.commands[command], self.encoded(record))

    def launch(self, argv: tuple[str, ...], /, *, detached: bool = False, owned: bool = False) -> Outcome[subprocess.Popen[bytes]]:
        """Starts an invocation with this host's directory and environment overrides."""
        return spawned(argv, detached=detached, owned=owned, directory=self.directory, environment=self.environment)

    def supervised(self, command: msgspec.Struct, receipt: str, /) -> Outcome[str]:
        """Starts and reaps a detached supervisor, returning its receipt location."""
        return self.launch(self.argv(RunCommand.SUPERVISE, command), detached=True).map(partial(reaped, receipt))

    def beside(self, file: str, /) -> Self:
        """Binds run files to the directory holding a submitted inventory."""
        return msgspec.structs.replace(self, files=QueueFiles(folder=Path(file).absolute().parent))

    def run(self, key: str, argv: tuple[str, ...], /, waited: Callable[[subprocess.Popen[bytes]], Outcome[int]] = lambda child: Ok(child.wait()), *, owned: bool = False) -> Outcome[None]:
        """Runs a program under the queue trace and retains the last twenty log lines on failure."""
        tail = deque[str](maxlen=20)

        def attended(log: logging.Handler, child: subprocess.Popen[bytes]) -> Outcome[None]:
            finished = threading.Event()
            lines = output_lines(child.stdout, finished) if child.stdout is not None else ()
            relay = threading.Thread(target=contextvars.copy_context().run, args=(tail.extend, relayed(lines, log, Path(argv[0]).stem)), daemon=True)

            def released() -> None:
                try:
                    terminate_child(child, owned=owned)
                finally:
                    finished.set()
                    if relay.ident is not None:
                        relay.join()

            with child, ExitStack() as scope:
                scope.callback(released)
                relay.start()
                answer = waited(child)
            return answer.bind(
                lambda code: catch(subprocess.CompletedProcess(argv, code, "\n".join(tail)).check_returncode, exception=subprocess.CalledProcessError)().map_error(
                    partial(Fault.of, Reason.FAILED, shlex.join(argv))
                )
            )

        def logged(log: logging.Handler) -> Outcome[None]:
            with closing(log):
                return self.launch(argv, owned=owned).bind(partial(attended, log))

        with TRACER.start_as_current_span(type(self).run.__qualname__) as span:
            answer = catch(self.logs, exception=OSError)(self.files.path(key, RunFile.LOG)).map_error(partial(Fault.of, Reason.UNWRITABLE, key)).bind(logged)
            match answer:
                case Error(error=(fault, *_)):
                    span.set_status(Status(StatusCode.ERROR, fault.message))
                    span.set_attribute(ERROR_TYPE, fault.reason.name)
                case _:
                    pass
            return answer


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["HostCommands", "Program", "RunCommand"]
