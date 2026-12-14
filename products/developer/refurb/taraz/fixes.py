"""Command applying the edits findings carry, taking the arguments of `refurb`."""

from collections.abc import Iterable, Sequence
from itertools import groupby, starmap
from pathlib import Path
import sys

from refurb.error import Error
from refurb.main import format_errors, get_source_lines, run_refurb
from refurb.settings import load_settings, Settings

from .edits import applied
from .rules import Rule

# --- [OPERATIONS] -----------------------------------------------------------------------


def _written(path: str, findings: Iterable[Rule], /) -> bool:
    """Whether the edits of a file's findings change it."""
    text = Path(path).read_text(encoding="utf-8", newline="")
    edited = applied(text, tuple(finding.edits for finding in findings))
    return edited != text and Path(path).write_text(edited, encoding="utf-8", newline="") > 0


def _settled(settings: Settings, /) -> Sequence[Error | str]:
    """Findings left once no edit changes a file, each run seeing the edits of the one before it."""
    get_source_lines.cache_clear()
    found = run_refurb(settings)
    fixable = sorted((finding for finding in found if isinstance(finding, Rule) and finding.edits), key=lambda finding: str(finding.filename))
    return _settled(settings) if sum(starmap(_written, groupby(fixable, key=lambda finding: str(finding.filename)))) else found


# --- [COMPOSITION] ----------------------------------------------------------------------


def main() -> int:
    """Applies edits and prints the findings that stay."""
    settings = load_settings(sys.argv[1:])
    found = _settled(settings)
    sys.stdout.write(f"{format_errors(found, settings)}\n" if found else "")
    return int(bool(found))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("main",)
