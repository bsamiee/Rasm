"""Invocations of a command-line tool: one command line run inside the process telemetry scope, its command supplied the tool's folders, and its result ending the process."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack
from dataclasses import dataclass
import inspect
from pathlib import Path
import sys
from typing import NoReturn

from cyclopts import App
from expression import Error, Ok
from expression.collections import seq
from expression.extra.result import catch
from opentelemetry import trace
from opentelemetry.configuration import ConfigurationError
from opentelemetry.semconv.attributes.error_attributes import ERROR_TYPE
from opentelemetry.trace import Span, Status, StatusCode
import structlog
from structlog.stdlib import BoundLogger

from rasm.records.faults import Fault, Outcome, Reason
from rasm.telemetry.process import instrumented
from rasm.telemetry.settings import LogSettings

from .results import exited
from .settings import DEFAULTS, Folder, Settings

# --- [SERVICES] -------------------------------------------------------------------------


@dataclass(frozen=True, slots=True, kw_only=True)
class Invocation:
    """One command line of a tool inside its telemetry scope: the logger of the tool, bound at its first entry, the call applying another settings record's levels to the running process, and the span holding the run."""

    app: App
    tokens: tuple[str, ...]
    settings: Settings
    log: BoundLogger
    reload: Callable[[LogSettings], None]
    span: Span

    def folder(self, kind: Folder, /) -> Path:
        """Returns the tool's folder of a kind, not created."""
        return self.settings.folder(kind, self.app.name[0])

    def ended(self, result: Outcome[object] | None, /) -> NoReturn:
        """Writes a command's result through `exited`, logs each fault with its fields, marks the span failed by the first, logs the one `INFO` entry of the run with its status, and exits with that status."""
        status = exited(result)
        faults = result.error if isinstance(result, Error) else ()
        seq.iter(lambda fault: self.log.error("Command refused", reason=fault.reason.name, subject=fault.subject, member=fault.member, cause=fault.cause))(faults)
        match faults:
            case (fault, *_):
                self.span.set_status(Status(StatusCode.ERROR, fault.message))
                self.span.set_attribute(ERROR_TYPE, fault.reason.name)
            case ():
                pass
        self.log.info("Command ended", status=status)
        sys.exit(status)

    async def run(self) -> NoReturn:
        """Parses the command line, supplies each unparsed parameter named for a `Folder` its folder, runs the command, and ends with its result, the start a `DEBUG` entry."""
        self.log.debug("Command started")
        command, bound, unparsed = self.app.parse_args(self.tokens)
        result = command(*bound.args, **bound.kwargs, **{name: self.folder(Folder(name)) for name in unparsed})
        self.ended(await result if inspect.isawaitable(result) and not isinstance(result, Ok | Error) else result)


# --- [OPERATIONS] -----------------------------------------------------------------------


@contextmanager
def invoked(app: App, tokens: tuple[str, ...], settings: Settings, /) -> Generator[Invocation]:
    """Holds the telemetry scope of one command line: the process instrumented under the app's name, and one span named by the tool and its command.

    The log is the file `<log folder>/<tool>.log` or the process's standard error, as the log target names, and the service version is the app's `version` string, empty where the app states none.
    The log level applies to the loggers named for the tool and for the package of its meta command, the log filter to the loggers it names, every other logger passing warnings and above.
    A log target or level name outside its accepted values logs one warning naming its variable, its value, and the accepted values, the target leaving its default in effect and the level name reading as `NOTSET`.
    The tool's meta command awaits `Invocation.run` or hands a result to `Invocation.ended`.
    The SDK reads the `OTEL_*` variables of the process environment, and the span continues the trace context a parent wrote there.
    A log folder refusing creation exits with its `UNWRITABLE` fault, and an exporter, protocol, or configuration file the SDK refuses with its `INVALID` fault, before the scope opens.

    Yields:
        Invocation of the command line.
    """
    tool, module = app.name[0], inspect.getmodule(app.meta.default_command)
    spec = module.__spec__ if module is not None else None
    sinks = {"file": settings.folder(Folder.LOG, tool), "stderr": sys.stderr}
    unrecognized = (*((("target", settings.log_target, " ".join(sinks)),) if settings.log_target not in sinks else ()), *settings.log.unrecognized)
    with ExitStack() as stack:
        opened = catch(stack.enter_context, exception=Exception)(
            instrumented(
                sinks.get(settings.log_target, sinks[DEFAULTS.log_target]),
                service=tool,
                version=app.version if isinstance(app.version, str) else "",
                settings=settings.log,
                scopes=(tool, spec.parent) if spec is not None and spec.parent is not None else (tool,),
            )
        )
        match opened:
            case Ok(reload):
                pass
            case Error(OSError() as error):
                sys.exit(exited(Error(Fault.of(Reason.UNWRITABLE, tool, error))))
            case Error((RuntimeError() | ConfigurationError()) as error):
                sys.exit(exited(Error(Fault.of(Reason.INVALID, tool, error))))
            case Error(error):
                raise error
        warning = structlog.stdlib.get_logger(__name__).warning

        def rejected(setting: tuple[str, str, str], /) -> None:
            name, value, accepted = setting
            warning("Setting unrecognized", variable=f"{tool.upper()}_LOG_{name.upper()}", value=value, accepted=accepted)

        seq.iter(rejected)(unrecognized)
        span = stack.enter_context(trace.get_tracer(tool).start_as_current_span(" ".join((tool, *(token for token in tokens[:1] if token in app)))))
        yield Invocation(app=app, tokens=tokens, settings=settings, log=structlog.stdlib.get_logger(tool), reload=reload, span=span)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Invocation", "invoked"]
