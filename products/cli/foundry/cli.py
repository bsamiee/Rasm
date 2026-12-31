"""Keep a declared set of fonts built, checked, approved and published."""

from rasm.cli.application import application

# --- [VALUES] ---------------------------------------------------------------------------

_COMMANDS = f"{__name__.rpartition('.')[0]}.commands"

# --- [COMPOSITION] ----------------------------------------------------------------------

app = application(__name__)

app.command(f"{_COMMANDS}:build", help="Build every font whose drawings or proportions changed.")
app.command(f"{_COMMANDS}:check", help="Build what changed and check it.")
app.command(f"{_COMMANDS}:approve", help="Build what changed and record its shaping as approved.")
app.command(f"{_COMMANDS}:publish", help="Build and check, then write TrueType and WOFF2 files into a folder.")

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["app"]
