"""Command applying the edits findings carry, taking the arguments of `refurb`."""

from collections.abc import Iterable, Sequence
from itertools import groupby, repeat, starmap
from pathlib import Path
import sys

from refurb.error import Error
from refurb.main import format_errors, get_source_lines, run_refurb
from refurb.settings import load_settings, Settings

from refurb_taraz.edits import applied
from refurb_taraz.rules import Rule

# --- [OPERATIONS] -----------------------------------------------------------------------


def _settled(settings: Settings, /) -> Sequence[Error | str]:
    """Findings left once no edit changes a file, each run seeing the edits of the one before it."""

    def filename(finding: Rule) -> str:
        return str(finding.filename)

    def pass_() -> Sequence[Error | str] | None:
        get_source_lines.cache_clear()
        found = run_refurb(settings)
        fixable = sorted((finding for finding in found if isinstance(finding, Rule) and finding.edits), key=filename)
        return None if sum(starmap(_written, groupby(fixable, key=filename))) else found

    return next(found for _ in repeat(None) if (found := pass_()) is not None)


def _written(path: str, findings: Iterable[Rule], /) -> bool:
    """Whether the edits of a file's findings change it."""
    text = Path(path).read_text(encoding="utf-8", newline="")
    edited = applied(text, tuple(finding.edits for finding in findings))
    match edited:
        case _ if edited == text:
            return False
        case _:
            Path(path).write_text(edited, encoding="utf-8", newline="")
            return True


# --- [ENTRY_POINTS] ---------------------------------------------------------------------


def main() -> int:
    """Applies edits and prints the findings that stay."""
    settings = load_settings(sys.argv[1:])
    found = _settled(settings)
    sys.stdout.write(f"{format_errors(found, settings)}\n" if found else "")
    return int(bool(found))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("main",)
