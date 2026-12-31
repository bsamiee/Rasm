"""Grades candidates against map sets, renders, scans and photographs in blind side-by-side comparisons."""

from rasm.cli.application import application
from rasm.mahak.studies import compare

# --- [VALUES] ---------------------------------------------------------------------------

_PACKAGE = __name__.rpartition(".")[0]

# --- [COMPOSITION] ----------------------------------------------------------------------

app = application(__name__)
app.default(compare)
app.command(f"{_PACKAGE}.rendering.pictures:draw", help="Draw subjects at any width and light, or as a study shows them.")
app.command(f"{_PACKAGE}.filming.capture:capture", help="Solve and draw stated events and film looks on this Mac, a clip over each ground.")
app.command(f"{_PACKAGE}.subjects.captures:shots", help="List the standard views of a medium as capture entries.")

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["app"]
