"""Process entry of a command-line tool: settings, output, and per-user folders from flags and the tool's variables, each command line run inside the process telemetry scope, results as JSON lines, and fault exit statuses."""

lazy from ._invocations import Invocation, invoked
lazy from ._results import exited, EXITS
lazy from ._settings import DEFAULTS, Folder, Settings

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["DEFAULTS", "EXITS", "Folder", "Invocation", "Settings", "exited", "invoked"]
