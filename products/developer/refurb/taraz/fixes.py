"""Command applying the edits findings carry, taking the arguments of `refurb`."""

from collections.abc import Iterable, Sequence
from itertools import starmap
from pathlib import Path
import sys

from expression import fst, snd
from more_itertools import map_reduce, repeatfunc
from refurb.error import Error
from refurb.main import format_errors, get_source_lines, run_refurb
from refurb.settings import load_settings, Settings

from refurb_taraz.edits import Edit, Source
from refurb_taraz.rules import Rule

# --- [OPERATIONS] -----------------------------------------------------------------------


def _repair(settings: Settings, /) -> Sequence[Error | str] | None:
    """Returns the remaining findings once a pass makes no edits."""
    get_source_lines.cache_clear()
    found = run_refurb(settings)
    fixable = ((Path(finding.filename), finding.edits) for finding in found if isinstance(finding, Rule) and finding.filename is not None and finding.edits)
    return None if sum(starmap(_written, map_reduce(fixable, fst, snd).items())) else found


def _written(path: Path, changes: Iterable[tuple[Edit, ...]], /) -> bool:
    """Whether the edits of a file's findings change it."""
    source = Source(path.read_text(encoding="utf-8", newline=""))
    edited = source.applied(changes)
    if edited == source.text:
        return False
    path.write_text(edited, encoding="utf-8", newline="")
    return True


# --- [ENTRY_POINTS] ---------------------------------------------------------------------


def main() -> int:
    """Applies edits and prints the findings that stay."""
    settings = load_settings(sys.argv[1:])
    found = next(result for result in repeatfunc(_repair, None, settings) if result is not None)
    sys.stdout.write(f"{format_errors(found, settings)}\n" if found else "")
    return int(bool(found))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("main",)
