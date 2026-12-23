"""Reconcile a declared font set from its originals: source, build, check, approve, run and publish each face."""

from importlib import metadata
from typing import Annotated, Never

from cyclopts import App, config, Parameter

from rasm.cli.settings import Settings
lazy from rasm.cli.invocations import invoked

# --- [COMPOSITION] ----------------------------------------------------------------------

_PACKAGE = __name__.rpartition(".")[0]
_DISTRIBUTION = metadata.distribution(_PACKAGE)
(_CONSOLE,) = _DISTRIBUTION.entry_points.select(group="console_scripts", module=__name__)
app = App(name=_CONSOLE.name, help=_DISTRIBUTION.metadata["Summary"], version=_DISTRIBUTION.version, version_format="plaintext", default_parameter=Parameter(negative=()), error_formatter=str)
app.meta.config = config.Env(f"{_CONSOLE.name.upper()}_", command=False)
app.command(f"{_PACKAGE}.commands:source", help="Write UFO sources from the selected originals.")
app.command(f"{_PACKAGE}.commands:build", help="Compile the selected faces whose inputs changed.")
app.command(f"{_PACKAGE}.commands:check", help="Verify the selected current builds.")
app.command(f"{_PACKAGE}.commands:approve", help="Approve shaping for the selected current builds.")
app.command(f"{_PACKAGE}.commands:run", help="Build and verify the selected faces.")
app.command(f"{_PACKAGE}.commands:publish", help="Publish verified TrueType and WOFF2 files.")


@app.meta.default
async def main(*tokens: Annotated[str, Parameter(show=False, allow_leading_hyphen=True)], settings: Settings | None = None) -> Never:
    """Runs one command line inside the process telemetry scope, every module logger writing to its log."""
    with invoked(app, tokens, settings) as invocation:
        await invocation.run()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["app"]
