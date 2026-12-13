"""Reconcile a declared font set from its originals: source, build, check, approve, run and publish each face."""

from collections import deque
from importlib import metadata
from typing import Annotated, NoReturn

from cyclopts import App, config, Parameter

from rasm.cli import DEFAULTS, Settings
lazy from rasm.cli import invoked

# --- [COMPOSITION] ----------------------------------------------------------------------

_PACKAGE = __name__.rpartition(".")[0]
DISTRIBUTION = metadata.distribution(_PACKAGE)
(_CONSOLE,) = DISTRIBUTION.entry_points.select(group="console_scripts", module=__name__)
_METADATA = DISTRIBUTION.metadata

app = App(name=_CONSOLE.name, help=_METADATA["Summary"], version=_METADATA["Version"], version_format="plaintext", default_parameter=Parameter(negative=()), error_formatter=str)
app.meta.config = config.Env(f"{_CONSOLE.name.upper()}_", command=False)
deque(
    (
        app.command(f"{_PACKAGE}._builds:{command}", help=help_text)
        for command, help_text in (
            ("source", "Write each selected face's UFO source from its originals."),
            ("build", "Compile each selected face whose inputs changed since its last build."),
            ("check", "Verify each selected face's current build."),
            ("approve", "Approve each selected face's shaping."),
            ("run", "Build and verify each selected face."),
            ("publish", "Publish each selected face's verified build into a destination folder."),
        )
    ),
    maxlen=0,
)


@app.meta.default
async def main(*tokens: Annotated[str, Parameter(show=False, allow_leading_hyphen=True)], settings: Settings = DEFAULTS) -> NoReturn:
    """Runs one command line inside the process telemetry scope, every module logger writing to its log."""
    with invoked(app, tokens, settings) as invocation:
        await invocation.run()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["DISTRIBUTION", "app"]
