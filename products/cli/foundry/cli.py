"""Reconcile a declared font set from its originals: source, build, check, approve, run and publish each face."""

from rasm.cli.application import application

# --- [COMPOSITION] ----------------------------------------------------------------------

_COMMANDS = f"{__name__.rpartition('.')[0]}.commands"
app = application(__name__)
app.command(f"{_COMMANDS}:source", help="Write UFO sources from the selected originals.")
app.command(f"{_COMMANDS}:build", help="Compile the selected faces whose inputs changed.")
app.command(f"{_COMMANDS}:check", help="Verify the selected current builds.")
app.command(f"{_COMMANDS}:approve", help="Approve shaping for the selected current builds.")
app.command(f"{_COMMANDS}:run", help="Build and verify the selected faces.")
app.command(f"{_COMMANDS}:publish", help="Publish verified TrueType and WOFF2 files.")

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["app"]
