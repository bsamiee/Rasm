"""Cyclopts app of a program, with the options, variables, settings file, folders, log, results, and exit statuses every program needs."""

__lazy_modules__ = (
    "cyclopts.completion",
    "expression",
    "msgspec",
    "opentelemetry",
    "opentelemetry.configuration",
    "rich.text",
    "structlog.stdlib",
    "sysexits",
    "rasm.cli.results",
    "rasm.records.faults",
    "rasm.telemetry.process",
    "rasm.telemetry.spans",
)

from collections.abc import Generator, Mapping
from contextlib import contextmanager, ExitStack
from enum import StrEnum
from importlib.metadata import entry_points
import logging
import os
from pathlib import Path
import signal
import sys
import threading
from types import FrameType, MappingProxyType
from typing import Annotated, Final, Literal

from cyclopts import App, config, CycloptsError, Parameter
from cyclopts.completion import ShellDetectionError
from expression import Error, Ok
import msgspec
from opentelemetry import trace
from opentelemetry.configuration import ConfigurationError
from rich.text import Text
from structlog.stdlib import get_logger
import sysexits

from rasm.cli.folders import Folders
from rasm.cli.results import Output
from rasm.cli.settings import LogTarget, Settings, SettingsFile
from rasm.records.faults import Fault, Outcome, Reason
from rasm.telemetry.process import instrument_process
from rasm.telemetry.spans import record_faults

# --- [VALUES] ---------------------------------------------------------------------------

_REQUESTS: Final = (signal.SIGTERM, signal.SIGBREAK if sys.platform == "win32" else signal.SIGHUP)

# --- [OPERATIONS] -----------------------------------------------------------------------


def application(module: str, /, *, statuses: Mapping[StrEnum, int] = MappingProxyType({})) -> App:
    """Returns the cyclopts app of the program a module holds, for that module to register commands on.

    Name, summary, and version come from the distribution whose console script loads the module. Without one, the name is that of the module, or of its package for a `cli` or `__main__` module, and the rest its docstring and `__version__`.
    The script names `<module>:app.meta`, where cyclopts keeps the options every command shares. An option nobody states on the command line, a command's own included, takes the variable `<PROGRAM>_<OPTION>`, then `config.toml` in the folder of settings.
    A command parameter of type `Folders` receives the program's folders. `--install-completion` completes the program in the shell that runs it.

    A command returns a value, a tuple, or an iterator of either kind, bare or as an `Outcome`. Each value is one line, `str` of it on a terminal and JSON elsewhere or as `--format` states, written when it arrives.
    Each fault is one line on standard error, and the first decides the exit status. An integer is the status itself.

    The log opens with what the command was asked and closes with its status and how many results and faults it wrote. A signal asking the program to stop, or a reader that leaves, ends the command and has a status of its own.

    `app.meta(<tokens>)` runs an event loop where a command needs one. Code already in a loop calls it on a thread.

    Args:
        module: `__name__` of the module holding the app.
        statuses: Exit status of each reason of the program's own, or another one for a reason every program shares.

    Returns:
        App whose every attribute can still be set.
    """
    loaded = sys.modules.get(module)
    spec = getattr(loaded, "__spec__", None) if module == "__main__" else None
    path = module if module != "__main__" else Path(sys.argv[0]).stem if spec is None else spec.name
    script = next((point for point in entry_points(group="console_scripts") if point.module == path), None)
    distribution = None if script is None else script.dist
    name = next((part for part in reversed(path.split(".")) if part not in {"cli", "__main__"}), path) if script is None else script.name
    app = App(
        name=name,
        help=getattr(loaded, "__doc__", None) if distribution is None else distribution.metadata.get("Summary"),
        version=getattr(loaded, "__version__", "0.0.0") if distribution is None else distribution.version,
        version_format="plaintext",
        default_parameter=Parameter(negative=()),
        error_formatter=_refusal,
    )
    app.config = (config.Env(f"{name.replace('-', '_').upper()}_", command=False), SettingsFile(name, app.meta))

    @app.command(name="--install-completion")
    def complete(*, shell: Literal["zsh", "bash", "fish", "powershell"] | None = None, output: Path | None = None) -> Outcome[Path]:
        """Complete this program in the shell in use, or write the script of another.

        Args:
            shell: Shell completing the program, the one in use when omitted.
            output: File the script is written to, for the shell to load by itself. The shell's own folder and startup file when omitted.

        Returns:
            The script, `ABSENT` fault where no shell is stated or found, or `UNWRITABLE` fault.
        """
        try:
            return Ok(app.install_completion(shell=shell, output=output, add_to_startup=output is None))
        except ShellDetectionError:
            return Error(Fault.of(Reason.ABSENT, "environment", member="shell. State one with --shell"))
        except OSError as error:
            return Error(Fault.of(Reason.UNWRITABLE, error.filename or "completion script", error))

    @app.meta.default
    def run(*tokens: Annotated[str, Parameter(show=False, allow_leading_hyphen=True, allow_config=False)], settings: Settings | None = None) -> int:
        return _run(app, (path.rpartition(".")[0] or path, module), tokens, Settings() if settings is None else settings, statuses)

    return app


def _refusal(error: CycloptsError, /) -> Text:
    """Returns the message of a refused command line as one line, whatever the width of the console and the brackets it quotes."""
    if error.console is not None:
        error.console.soft_wrap = True
    return Text(str(error))


def _run(app: App, packages: tuple[str, ...], tokens: tuple[str, ...], settings: Settings, statuses: Mapping[StrEnum, int], /) -> int:
    """Runs one command line inside the program's log and span, and returns its exit status."""
    command, bound, ignored = app.parse_args(tokens)
    (name, *_), (commands, _, _) = app.name, app.parse_commands(tokens)
    asked, folders = {parameter: _recorded(value) for parameter, value in bound.arguments.items()}, settings.folders(name)
    bound.arguments |= {parameter: folders for parameter, kind in ignored.items() if kind is Folders}
    bound.apply_defaults()

    with _interrupted_by_signals() as received, ExitStack() as stack:
        try:
            stack.enter_context(
                instrument_process(
                    sys.stderr if settings.log_target is LogTarget.STDERR else folders.log,
                    service=name,
                    version=app.version if isinstance(app.version, str) else "",
                    settings=settings.log,
                    packages=packages,
                )
            )
        except (ConfigurationError, OSError, RuntimeError, ValueError) as error:
            refused = Output()
            refused.report(Fault.of(Reason.UNWRITABLE, folders.log, error) if isinstance(error, OSError) else Fault.of(Reason.INVALID, "telemetry configuration", error))
            return refused.status(0, statuses)

        log = get_logger(name)
        span = stack.enter_context(trace.get_tracer(name).start_as_current_span(" ".join((name, *commands))))
        output = Output(form=settings.format, reported=lambda fault: log.error("Fault reported", reason=fault.reason.name, subject=fault.subject, member=fault.member, cause=fault.cause))
        log.info("Command started", arguments=asked)
        stated: int = 0
        ended: BaseException | None = None
        try:
            with trace.use_span(span):
                stated = output.deliver(command(*bound.args, **bound.kwargs), backend=app.meta.app_stack.resolve("backend", fallback="asyncio"))
        except BaseException as error:  # ruff: ignore[catch-exception-or-base-exception]
            ended = error

        interrupt = received[0] if received else signal.SIGINT if _interrupted(ended) else None
        if isinstance(ended, Exception):
            sys.excepthook(type(ended), ended, ended.__traceback__)
        cut: str | None
        match ended:
            case _ if interrupt is not None:
                status, cut = 128 + interrupt, interrupt.name
            case None:
                status, cut = output.status(stated, statuses), None if output.refusal is None else type(output.refusal).__name__
            case SystemExit(code=code):
                status, cut = code if isinstance(code, int) else int(code is not None), None
            case _:
                status, cut = sysexits.EX_SOFTWARE, type(ended).__name__

        match output.faults:
            case [first, *rest] if cut is None:
                record_faults(span, (first, *rest))
            case _ if cut is not None and not isinstance(ended, Exception):
                span.set_status(trace.StatusCode.ERROR, cut)
            case _:
                pass
        log.log(logging.INFO if cut is None else logging.WARNING, "Command ended", status=status, results=output.written, faults=len(output.faults), **({} if cut is None else {"stopped_by": cut}))
        if ended is not None and interrupt is None and not isinstance(ended, Exception):
            raise ended
        return status


def _recorded(argument: object, /) -> object:
    """Returns an argument as the log holds it: its fields where it is a record, else its text."""
    try:
        return msgspec.to_builtins(argument, enc_hook=str)
    except (TypeError, ValueError):
        return repr(argument)


# --- [SIGNALS]


def _interrupted(error: BaseException | None, /) -> bool:
    return isinstance(error, KeyboardInterrupt) or (isinstance(error, BaseExceptionGroup) and error.subgroup(KeyboardInterrupt) is not None)


@contextmanager
def _interrupted_by_signals() -> Generator[list[signal.Signals]]:
    """Ends the work inside at the first signal asking the program to stop.

    The signal arrives as an interrupt from the keyboard does: a `KeyboardInterrupt` in plain code and a cancellation in an event loop, so whatever the work holds is released.
    Later ones are ignored, as schedulers repeat theirs while the work cleans up. A signal the host handles or ignores stays so, and only the main thread receives any.

    Yields:
        The signal that ended the work, once one did.
    """
    received: list[signal.Signals] = []
    owner = os.getpid()

    def stop(number: int, frame: FrameType | None, /) -> None:
        if os.getpid() != owner:
            signal.signal(number, signal.SIG_DFL)
            signal.raise_signal(number)
        elif not received:
            received.append(signal.Signals(number))
            interrupt = signal.getsignal(signal.SIGINT)
            (signal.default_int_handler if isinstance(interrupt, int | None) else interrupt)(signal.SIGINT, frame)

    with ExitStack() as stack:
        for number in _REQUESTS if threading.current_thread() is threading.main_thread() else ():
            if signal.getsignal(number) is signal.SIG_DFL:
                stack.callback(signal.signal, number, signal.SIG_DFL)
                signal.signal(number, stop)
        yield received


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["application"]
