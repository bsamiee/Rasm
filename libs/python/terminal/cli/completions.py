"""Completion of a program's command line in a shell."""

from pathlib import Path
from typing import Literal

from cyclopts import App
from cyclopts.completion import detect_shell, ShellDetectionError
from expression import Error, Ok

from rasm.records.faults import Fault, Outcome, Reason

# --- [OPERATIONS] -----------------------------------------------------------------------


def install_completion(app: App, shell: Literal["zsh", "bash", "fish", "powershell"] | None, output: Path | None, /) -> Outcome[Path]:
    """Writes the completion script of a shell, and has the shell's startup file load a script written to its own folder.

    Returns:
        The script, `ABSENT` fault where no shell is stated or found, or `UNWRITABLE` fault.
    """
    try:
        return Ok(app.install_completion(shell=shell or detect_shell(), output=output, add_to_startup=output is None))
    except ShellDetectionError:
        return Error(Fault.of(Reason.ABSENT, "environment", member="shell. State one with --shell"))
    except OSError as error:
        return Error(Fault.of(Reason.UNWRITABLE, error.filename or "completion script", error))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
