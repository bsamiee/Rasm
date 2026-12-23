"""Invocations of a command-line tool: one command line run inside the process telemetry scope, its command supplied the tool's folders, and its result ending the process."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack
from dataclasses import dataclass
import inspect
from pathlib import Path
import sys
from typing import Never

lazy from cyclopts import App
lazy from expression import Error, Ok
lazy from opentelemetry import trace
lazy from opentelemetry.configuration import ConfigurationError
lazy from opentelemetry.semconv.attributes.error_attributes import ERROR_TYPE
lazy from opentelemetry.trace import Span, StatusCode
lazy from structlog.stdlib import BoundLogger, get_logger

lazy from rasm.cli.results import exited
lazy from rasm.cli.settings import Folder, LogTarget, Settings
lazy from rasm.records.faults import Fault, Outcome, Reason
lazy from rasm.telemetry.process import instrumented
lazy from rasm.telemetry.settings import LogSettings

# --- [TYPES] ----------------------------------------------------------------------------


@dataclass(frozen=True, slots=True, kw_only=True)
class Invocation:
    """A command line and its active telemetry scope. `reload` applies new logger levels during the invocation."""

    app: App
    tokens: tuple[str, ...]
    settings: Settings
    log: BoundLogger
    reload: Callable[[LogSettings], None]
    span: Span

    def folder(self, kind: Folder, /) -> Path:
        """Resolve a tool folder without creating it."""
        return self.settings.folder(kind, self.app.name[0])

    def ended(self, result: Outcome[object] | None, /) -> Never:
        """Write the result, record the exit status and any faults, and exit the process."""
        status = exited(result)
        match result:
            case Error((first, *_) as faults):
                for fault in faults:
                    self.log.error("Command refused", reason=fault.reason.name, subject=fault.subject, member=fault.member, cause=fault.cause)
                self.span.set_status(StatusCode.ERROR, first.message)
                self.span.set_attribute(ERROR_TYPE, first.reason.name)
            case _:
                pass
        self.log.info("Command ended", status=status)
        sys.exit(status)

    async def run(self, **dependencies: object) -> Never:
        """Run the selected command and exit with its result.

        Supply `Parameter(parse=False)` dependencies by keyword. Any remaining `Path` parameter named for a `Folder` receives that tool folder.
        """
        self.log.debug("Command started")
        command, bound, ignored = self.app.parse_args(self.tokens)
        folders = {kind.value: self.folder(kind) for kind in Folder if ignored.get(kind) is Path and kind not in dependencies}
        bound.arguments |= folders | {name: dependencies[name] for name in ignored.keys() & dependencies.keys()}
        if any(parameter.kind is inspect.Parameter.POSITIONAL_ONLY for name, parameter in bound.signature.parameters.items() if name in ignored):
            bound.apply_defaults()
        result = command(*bound.args, **bound.kwargs)
        self.ended(await result if not isinstance(result, Ok | Error) and inspect.isawaitable(result) else result)


# --- [OPERATIONS] -----------------------------------------------------------------------


@contextmanager
def invoked(app: App, tokens: tuple[str, ...], settings: Settings | None = None, /) -> Generator[Invocation]:
    """Instrument one command line under the app name and its selected command chain.

    Use `Invocation.run` to dispatch the command, or pass a result directly to `Invocation.ended`. Log output defaults to the tool's rotated log file.
    `LogSettings` controls logger levels, and the telemetry SDK reads configuration and trace context from the environment.
    If opening the log or telemetry fails, exit with the associated fault status.

    Yields:
        An invocation with active logging and tracing.
    """
    tool, module = app.name[0], inspect.getmodule(app.meta.default_command or app.default_command)
    spec = module.__spec__ if module is not None else None
    parent = spec.parent if spec is not None else None
    scopes = (tool, parent) if parent is not None and parent not in {"", tool} else (tool,)
    with ExitStack() as stack:
        try:
            held = settings if settings is not None else Settings()
            version = app.version
            sink = sys.stderr if held.log_target == LogTarget.STDERR else held.folder(Folder.LOG, tool)
            reload = stack.enter_context(instrumented(sink, service=tool, version=version if isinstance(version, str) else "", settings=held.log, scopes=scopes))
        except (ConfigurationError, OSError, RuntimeError, ValueError) as error:
            reason = Reason.UNWRITABLE if isinstance(error, OSError) else Reason.INVALID
            sys.exit(exited(Error(Fault.of(reason, tool, error))))
        warning = get_logger(__name__).warning
        prefix = f"{tool.replace('-', '_').upper()}_LOG_"

        unrecognized = (("target", held.log_target, " ".join(LogTarget)),) if held.log_target not in LogTarget else ()
        for name, value, accepted in (*unrecognized, *held.log.unrecognized):
            warning("Setting unrecognized", variable=f"{prefix}{name.upper()}", value=value, accepted=accepted)

        commands, _, _ = app.parse_commands(tokens)
        span = stack.enter_context(trace.get_tracer(tool).start_as_current_span(" ".join((tool, *commands))))
        yield Invocation(app=app, tokens=tokens, settings=held, log=get_logger(tool), reload=reload, span=span)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Invocation", "invoked"]
