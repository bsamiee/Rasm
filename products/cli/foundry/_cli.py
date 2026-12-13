"""Reconcile a declared font set from its originals: source, build, check, approve, run and publish each face."""

from importlib import metadata
from typing import Annotated, NoReturn

from cyclopts import App, config, Parameter

from rasm.cli import DEFAULTS, exited, Settings
lazy from rasm.cli import invoked

# --- [COMPOSITION] ----------------------------------------------------------------------

DISTRIBUTION, _CONSOLE = next(
    (distribution, point) for distribution in metadata.distributions() for point in distribution.entry_points.select(group="console_scripts", module=__name__)
)
_METADATA = DISTRIBUTION.metadata

app = App(
    name=_CONSOLE.name,
    help=_METADATA["Summary"],
    version=_METADATA["Version"],
    result_action=(exited, "sys_exit"),
    default_parameter=Parameter(negative=()),
    error_formatter=str,
)
app.meta.config = config.Env(f"{_CONSOLE.name.upper()}_", command=False)
_COMMAND_MODULE = f"{__name__.rpartition('.')[0]}._builds"
for _command, _help in (
    ("source", "Write each selected face's UFO source from its originals."),
    ("build", "Compile each selected face whose inputs changed since its last build."),
    ("check", "Verify each selected face's current build."),
    ("approve", "Approve each selected face's shaping."),
    ("run", "Build and verify each selected face."),
    ("publish", "Publish each selected face's verified build into a destination folder."),
):
    app.command(f"{_COMMAND_MODULE}:{_command}", help=_help)


@app.meta.default
async def main(*tokens: Annotated[str, Parameter(show=False, allow_leading_hyphen=True)], settings: Settings = DEFAULTS) -> NoReturn:
    """Runs one command line inside the process telemetry scope, every module logger writing to its log."""
    with invoked(app, tokens, settings) as invocation:
        await invocation.run()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["DISTRIBUTION", "app"]
