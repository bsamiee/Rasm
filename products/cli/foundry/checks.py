"""Fontspector runs over built files under its universal profile, and the program runner every check of another program goes through."""

from enum import auto, StrEnum
from pathlib import Path
import subprocess
from typing import Final, override
lazy from functools import partial
lazy import shlex

from expression.extra.result import catch
import msgspec
lazy import ots

lazy from rasm.records.faults import Fault, Outcome, Reason
lazy from rasm.typography.requirements import Finding

# --- [TYPES] ----------------------------------------------------------------------------


class Severity(StrEnum):
    """Fontspector status of one subresult, in its own spelling."""

    @override
    @staticmethod
    def _generate_next_value_(name: str, start: int, count: int, last_values: list[str]) -> str:
        return name

    SKIP = auto()
    INFO = auto()
    PASS = auto()
    WARN = auto()
    FAIL = auto()
    ERROR = auto()
    FATAL = auto()


# --- [MODELS] ---------------------------------------------------------------------------


class _Result(msgspec.Struct, frozen=True, kw_only=True):
    severity: Severity
    code: str | None = None


class Check(msgspec.Struct, frozen=True, kw_only=True):
    """Fontspector check result on one font file or on the folder collection holding it."""

    check_id: str
    subresults: tuple[_Result, ...] = ()


class _Report(msgspec.Struct, frozen=True, kw_only=True):
    results: frozendict[str, frozendict[str, tuple[Check, ...]]]


_DECODER: Final = msgspec.json.Decoder(_Report)

# --- [OPERATIONS] -----------------------------------------------------------------------


@catch(exception=OSError)
def _completed(command: tuple[str, ...], /) -> subprocess.CompletedProcess[bytes]:
    return subprocess.run(command, capture_output=True)


def ran(*command: str, check: bool = True) -> Outcome[bytes]:
    """Runs a program to its exit and returns its stdout, `FAILED` for a failed launch or, under `check`, a nonzero exit with its stderr as cause."""
    failed = partial(Fault.of, Reason.FAILED, shlex.join(command))
    return (
        _completed(command)
        .map_error(failed)
        .filter_with(lambda done: not check or done.returncode == 0, lambda done: failed(done.stderr.decode(errors="replace").strip()))
        .map(lambda done: done.stdout)
    )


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
        .bind(lambda raw: catch(_DECODER.decode, exception=msgspec.DecodeError)(raw).map_error(partial(Fault.of, Reason.INVALID, "fontspector")))
        .map(routed)
    )


def findings(path: Path, checks: Outcome[tuple[Check, ...]], /, *, exempt: frozenset[str] = frozenset()) -> tuple[Finding, ...]:
    """Returns sanitizer refusals and Fontspector failures outside the named exemptions."""
    profile = checks.map(
        lambda held: tuple(
            Finding(requirement="profile", subject=f"{check.check_id} {result.code}" if result.code is not None else check.check_id, measured=result.severity, bound=Severity.WARN)
            for check in held
            if check.check_id not in exempt
            for result in check.subresults
            if result.severity in {Severity.FAIL, Severity.ERROR, Severity.FATAL}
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
