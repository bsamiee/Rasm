"""Reconcile a declared font set from its originals: source, build, check, approve, run and publish each face."""

from importlib import metadata
from typing import Annotated, NoReturn

from cyclopts import App, config, Parameter

from rasm.cli.settings import DEFAULTS, Settings
lazy from rasm.cli.invocations import invoked

# --- [COMPOSITION] ----------------------------------------------------------------------

_PACKAGE = __name__.rpartition(".")[0]
_DISTRIBUTION = metadata.distribution(_PACKAGE)
(_CONSOLE,) = _DISTRIBUTION.entry_points.select(group="console_scripts", module=__name__)
_METADATA = _DISTRIBUTION.metadata

app = App(name=_CONSOLE.name, help=_METADATA["Summary"], version=_METADATA["Version"], version_format="plaintext", default_parameter=Parameter(negative=()), error_formatter=str)
app.meta.config = config.Env(f"{_CONSOLE.name.upper()}_", command=False)
app.command(f"{_PACKAGE}.commands:source", help="Write each selected face's UFO source from its originals.")
app.command(f"{_PACKAGE}.commands:build", help="Compile each selected face whose inputs changed since its last build.")
app.command(f"{_PACKAGE}.commands:check", help="Verify each selected face's current build.")
app.command(f"{_PACKAGE}.commands:approve", help="Approve each selected face's shaping.")
app.command(f"{_PACKAGE}.commands:run", help="Build and verify each selected face.")
app.command(f"{_PACKAGE}.commands:publish", help="Publish each selected face's verified build into a destination folder.")


@app.meta.default
async def main(*tokens: Annotated[str, Parameter(show=False, allow_leading_hyphen=True)], settings: Settings = DEFAULTS) -> NoReturn:
    """Runs one command line inside the process telemetry scope, every module logger writing to its log."""
    with invoked(app, tokens, settings) as invocation:
        await invocation.run()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["app"]
