"""Findings of Fontspector's Universal profile over built font files, run through the `fontspector` program on `PATH`."""

from pathlib import Path
from typing import Literal
lazy from collections.abc import Mapping
lazy from functools import partial
lazy import subprocess

from expression.extra.result import catch
import msgspec

lazy from rasm.records.faults import Fault, Outcome, Reason
lazy from rasm.typography.checks import Finding
lazy from rasm.typography.faces import Face, OrnamentFace

# --- [TYPES] ----------------------------------------------------------------------------


class _Result(msgspec.Struct, frozen=True, kw_only=True):
    severity: Literal["SKIP", "INFO", "PASS", "WARN", "FAIL", "ERROR", "FATAL"]
    code: str | None = None


class _Check(msgspec.Struct, frozen=True, kw_only=True):
    check_id: str
    subresults: tuple[_Result, ...] = ()


class _Report(msgspec.Struct, frozen=True, kw_only=True):
    """Checks by the file or folder they ran on, then by profile section."""

    results: frozendict[str, frozendict[str, tuple[_Check, ...]]]

    def findings(self, path: Path, face: Face | OrnamentFace, /) -> tuple[Finding, ...]:
        """Returns what failed on a file and on the folder holding its family, an ornament set free to draw every tile at one advance without being monospaced."""
        full = path.absolute()
        exempt = {"opentype/monospace"} if isinstance(face, OrnamentFace) else set[str]()
        return tuple(
            Finding(check=check.check_id, subject=path.name, measured=f"{result.severity} {result.code}" if result.code is not None else result.severity, bound="WARN")
            for held in (full, full.parent)
            for section in self.results.get(str(held), {}).values()
            for check in section
            if check.check_id not in exempt
            for result in check.subresults
            if result.severity in {"FAIL", "ERROR", "FATAL"}
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


@catch(exception=OSError)
def _launched(*arguments: str) -> subprocess.CompletedProcess[bytes]:
    return subprocess.run(("fontspector", *arguments), capture_output=True)


def inspected(faces: Mapping[Path, Face | OrnamentFace], /) -> Outcome[frozendict[Path, tuple[Finding, ...]]]:
    """Runs Fontspector once over the files of built faces.

    Args:
        faces: Face each file was built to. Files of one family in one folder are also checked together.

    Returns:
        Ok(findings by file), `FAILED` where the program does not start, `INVALID` for a report that does not decode.
    """
    return (
        _launched("--quiet", "--skip-network", "--json", "-", *(str(path.absolute()) for path in faces))
        .map_error(partial(Fault.of, Reason.FAILED, "fontspector"))
        .bind(lambda done: catch(msgspec.json.Decoder(_Report).decode, exception=msgspec.DecodeError)(done.stdout).map_error(partial(Fault.of, Reason.INVALID, "fontspector")))
        .map(lambda report: frozendict({path: report.findings(path, face) for path, face in faces.items()}))
    )


def version() -> Outcome[str]:
    """Returns the version line of the installed program, `FAILED` where it does not start."""
    return _launched("--version").map(lambda done: done.stdout.decode().strip()).map_error(partial(Fault.of, Reason.FAILED, "fontspector"))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["inspected", "version"]
