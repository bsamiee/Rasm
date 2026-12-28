"""Compares made things with real ones: pictures side by side at one scale, light and exposure, judged without their names, each grade kept."""

from rasm.cli.application import application
from rasm.mahak.studies import compare

# --- [COMPOSITION] ----------------------------------------------------------------------

_PACKAGE = __name__.rpartition(".")[0]
app = application(__name__)
app.default(compare)
app.command(f"{_PACKAGE}.rendering.pictures:draw", help="Draw subjects square on at any width and light.")
app.command(f"{_PACKAGE}.filming.capture:capture", help="Solve and draw stated events and film looks on this Mac, a clip over each ground.")
app.command(f"{_PACKAGE}.subjects.captures:shots", help="Print every picture a complete grade of a medium needs.")


# --- [EXPORTS] --------------------------------------------------------------------------


__all__ = ["app"]
