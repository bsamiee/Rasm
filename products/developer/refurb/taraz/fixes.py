"""Command applying the edits findings carry, taking the arguments of `refurb`."""

from collections.abc import Iterable, Sequence
from itertools import groupby
from pathlib import Path
import sys

from expression import NOTHING, Some
from expression.collections import Seq
from refurb.error import Error
from refurb.main import format_errors, get_source_lines, run_refurb
from refurb.settings import load_settings, Settings

from .edits import applied
from .rules import Rule

# --- [OPERATIONS] -----------------------------------------------------------------------


def _written(path: Path, findings: Iterable[Rule], /) -> bool:
    """Whether the edits of a file's findings change it."""
    text = path.read_text(encoding="utf-8", newline="")
    edited = applied(text, (finding.edits for finding in findings))
    return edited != text and path.write_text(edited, encoding="utf-8", newline="") > 0


def _passed(settings: Settings, /) -> tuple[Sequence[Error | str], bool]:
    """Findings of one run, and whether their edits changed a file."""
    get_source_lines.cache_clear()
    found = run_refurb(settings)
    fixable = sorted((finding for finding in found if isinstance(finding, Rule) and finding.edits), key=lambda finding: str(finding.filename))
    return found, any([_written(Path(name), group) for name, group in groupby(fixable, key=lambda finding: str(finding.filename))])


# --- [COMPOSITION] ----------------------------------------------------------------------


def main() -> int:
    """Applies edits until a run leaves none to apply, and prints the findings that stay."""
    settings = load_settings(sys.argv[1:])
    *_, found = Seq.unfold(lambda pending: Some(((run := _passed(settings))[0], run[1])) if pending else NOTHING, True)
    sys.stdout.writelines(f"{line}\n" for line in (format_errors(found, settings),) if line)
    return int(bool(found))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("main",)
