"""Cyclopts app of a program, with the options, variables, folders, log, results, and exit statuses every program needs."""

__lazy_modules__ = (
    "expression",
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

from collections.abc import Mapping
from contextlib import ExitStack
from enum import StrEnum
from importlib.metadata import entry_points
import inspect
from pathlib import Path
import sys
from types import MappingProxyType
from typing import Annotated

from cyclopts import App, config, CycloptsError, Parameter
from expression import Error
from opentelemetry import trace
from opentelemetry.configuration import ConfigurationError
from rich.text import Text
from structlog.stdlib import get_logger
import sysexits

from rasm.cli.folders import Folders
from rasm.cli.results import exit_status, write_results
from rasm.cli.settings import LogTarget, Settings
from rasm.records.faults import Fault, Reason
from rasm.telemetry.process import instrument_process
from rasm.telemetry.spans import record_result

# --- [OPERATIONS] -----------------------------------------------------------------------


def application(module: str, /, *, statuses: Mapping[StrEnum, int] = MappingProxyType({})) -> App:
    """Returns the cyclopts app of the program a module holds, for that module to register commands on.

    Name, summary, and version come from the distribution whose console script loads the module. A module no distribution installs gives its own name, docstring, and `__version__`, and a file run directly the name of the file.
    The script names `<module>:app.meta`, where cyclopts keeps the options every command shares. Each option, a command's own included, also reads the variable `<PROGRAM>_<OPTION>`.
    A command parameter of type `Folders` receives the program's folders.

    A command returns a value, a tuple, or an iterator of either kind, bare or as an `Outcome`. Each value is one line, `str` of it on a terminal and JSON elsewhere or as `--format` states, written when it arrives.
    Each fault is one line on standard error, and the first decides the exit status. An integer is the status itself.

    Args:
        module: `__name__` of the module holding the app.
        statuses: Exit status of each reason of the program's own, or another one for a reason every program shares.

    Returns:
        App whose every attribute can still be set.
    """
    script = next((point for point in entry_points(group="console_scripts") if point.module == module), None)
    distribution, loaded = None if script is None else script.dist, sys.modules.get(module)
    name = script.name if script is not None else Path(sys.argv[0]).stem if module == "__main__" else module.rpartition(".")[2]
    app = App(
        name=name,
        help=getattr(loaded, "__doc__", None) if distribution is None else distribution.metadata.get("Summary"),
        version=getattr(loaded, "__version__", "0.0.0") if distribution is None else distribution.version,
        version_format="plaintext",
        default_parameter=Parameter(negative=()),
        error_formatter=_refusal,
        config=config.Env(f"{name.replace('-', '_').upper()}_", command=False),
    )

    @app.meta.default
    async def run(*tokens: Annotated[str, Parameter(show=False, allow_leading_hyphen=True)], settings: Settings | None = None) -> int:
        return await _run(app, module.rpartition(".")[0] or module, tokens, Settings() if settings is None else settings, statuses)

    return app


def _refusal(error: CycloptsError, /) -> Text:
    """Returns the message of a refused command line as one line, whatever the width of the console and the brackets it quotes."""
    if error.console is not None:
        error.console.soft_wrap = True
    return Text(str(error))


async def _run(app: App, package: str, tokens: tuple[str, ...], settings: Settings, statuses: Mapping[StrEnum, int], /) -> int:
    """Runs one command line inside the program's log and span, and returns its exit status."""
    command, bound, ignored = app.parse_args(tokens)
    (name, *_), (commands, _, _) = app.name, app.parse_commands(tokens)
    folders = Folders.of(name, output=settings.output_dir, config=settings.config_dir, data=settings.data_dir, cache=settings.cache_dir, state=settings.state_dir, runtime=settings.runtime_dir)
    bound.arguments |= {parameter: folders for parameter, kind in ignored.items() if kind is Folders}
    bound.apply_defaults()

    try:
        with ExitStack() as stack:
            try:
                stack.enter_context(
                    instrument_process(
                        sys.stderr if settings.log_target is LogTarget.STDERR else folders.log,
                        service=name,
                        version=app.version if isinstance(app.version, str) else "",
                        settings=settings.log,
                        packages=(package,),
                    )
                )
            except (ConfigurationError, OSError, RuntimeError, ValueError) as error:
                refused = Fault.of(Reason.UNWRITABLE, folders.log, error) if isinstance(error, OSError) else Fault.of(Reason.INVALID, "telemetry configuration", error)
                await write_results(Error(refused), settings.format, lambda _: None)
                return exit_status(refused[0].reason, statuses)

            log = get_logger(name)
            span = stack.enter_context(trace.get_tracer(name).start_as_current_span(" ".join((name, *commands))))
            log.debug("Command started")
            returned = command(*bound.args, **bound.kwargs)
            outcome = record_result(
                span,
                await write_results(
                    await returned if inspect.iscoroutine(returned) else returned,
                    settings.format,
                    lambda fault: log.error("Command refused", reason=fault.reason.name, subject=fault.subject, member=fault.member, cause=fault.cause),
                ),
            )
            status = outcome.map_error(lambda faults: exit_status(faults[0].reason, statuses)).merge()
            log.info("Command ended", status=status)
            return status
    except Exception as error:
        sys.excepthook(type(error), error, error.__traceback__)
        raise SystemExit(sysexits.EX_SOFTWARE) from error


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["application"]
