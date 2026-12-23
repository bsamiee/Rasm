"""Fontspector runs over built files under its universal profile, and the program runner every check of another program goes through."""

from pathlib import Path
import subprocess
from typing import Literal
lazy from functools import partial
lazy import shlex

from expression import Error, Ok
from expression.extra.result import catch
import msgspec
lazy import ots

lazy from rasm.records.faults import Fault, Outcome, Reason
lazy from rasm.typography.requirements import Finding

# --- [TYPES] ----------------------------------------------------------------------------


class _Result(msgspec.Struct, frozen=True, kw_only=True):
    severity: Literal["SKIP", "INFO", "PASS", "WARN", "FAIL", "ERROR", "FATAL"]
    code: str | None = None


class Check(msgspec.Struct, frozen=True, kw_only=True):
    """Fontspector check result on one font file or on the folder collection holding it."""

    check_id: str
    subresults: tuple[_Result, ...] = ()


class _Report(msgspec.Struct, frozen=True, kw_only=True):
    results: frozendict[str, frozendict[str, tuple[Check, ...]]]


# --- [OPERATIONS] -----------------------------------------------------------------------


def ran(*command: str, check: bool = True) -> Outcome[bytes]:
    """Runs a program to its exit and returns its stdout, `FAILED` for a failed launch or, under `check`, a nonzero exit with its stderr as cause."""
    try:
        return Ok(subprocess.run(command, capture_output=True, check=check).stdout)
    except subprocess.CalledProcessError as error:
        return Error(Fault.of(Reason.FAILED, shlex.join(command), error.stderr.decode(errors="replace").strip() or error))
    except OSError as error:
        return Error(Fault.of(Reason.FAILED, shlex.join(command), error))


def inspected(paths: tuple[Path, ...], /) -> Outcome[frozendict[Path, tuple[Check, ...]]]:
    """Runs fontspector once over built faces under its universal profile.

    Args:
        paths: Built font files.

    Returns:
        Ok(checks) per path holding the results on the file and on its folder's collection, `FAILED` for a failed launch, `INVALID` for an undecodable report.
    """
    absolute = {path: path.absolute() for path in paths}

    def routed(report: _Report, /) -> frozendict[Path, tuple[Check, ...]]:
        indexed = {Path(key): tuple(*checks for checks in sections.values()) for key, sections in report.results.items()}
        return frozendict({path: indexed.get(full, ()) + indexed.get(full.parent, ()) for path, full in absolute.items()})

    return (
        ran("fontspector", "--quiet", "--skip-network", "--json", "-", *(str(path) for path in absolute.values()), check=False)
        .bind(lambda raw: catch(msgspec.json.Decoder(_Report).decode, exception=msgspec.DecodeError)(raw).map_error(partial(Fault.of, Reason.INVALID, "fontspector")))
        .map(routed)
    )


def findings(path: Path, checks: Outcome[tuple[Check, ...]], /, *, exempt: frozenset[str] = frozenset()) -> tuple[Finding, ...]:
    """Returns sanitizer refusals and Fontspector failures outside the named exemptions."""
    profile = checks.map(
        lambda held: tuple(
            Finding(requirement="profile", subject=f"{check.check_id} {result.code}" if result.code is not None else check.check_id, measured=result.severity, bound="WARN")
            for check in held
            if check.check_id not in exempt
            for result in check.subresults
            if result.severity in {"FAIL", "ERROR", "FATAL"}
        )
    ).default_with(lambda faults: tuple(Finding(requirement="profile", subject=fault.subject, measured=fault.message, bound="measured") for fault in faults))
    sanitized = ots.sanitize(str(path), capture_output=True)
    match sanitized.returncode:
        case 0:
            return profile
        case code:
            refused = Finding(requirement="sanitized", subject=path.name, measured=sanitized.stderr.decode(errors="replace").strip() or f"exit {code}", bound="accepted")
            return (refused, *profile)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Check", "findings", "inspected", "ran"]
