"""Results a command returns, written by `rasm.cli.results.exited` as JSON lines or fault messages with an exit status."""

from datetime import timedelta

from expression import Error, Ok
import msgspec
import pytest
import sysexits

from rasm.cli.results import exited
from rasm.records.faults import Fault, Outcome, Reason

# --- [MODELS] ---------------------------------------------------------------------------


class _Report(msgspec.Struct, frozen=True, kw_only=True):
    face: str
    duration: timedelta


# --- [OPERATIONS] -----------------------------------------------------------------------


@pytest.mark.parametrize(
    "result,status,reports,faults",
    [
        (None, 0, (), ()),
        (Ok(0), 0, (), ()),
        (Ok(42), 42, (), ()),
        (Ok(()), 0, (), ()),
        (Ok(_Report(face="Solo", duration=timedelta(milliseconds=17))), 0, (_Report(face="Solo", duration=timedelta(milliseconds=17)),), ()),
        (
            Ok((_Report(face="First", duration=timedelta(microseconds=1)), _Report(face="Second", duration=timedelta(milliseconds=2)))),
            0,
            (_Report(face="First", duration=timedelta(microseconds=1)), _Report(face="Second", duration=timedelta(milliseconds=2))),
            (),
        ),
        *(
            (Error((fault,)), status, (), (fault.message,))
            for reason, status in (
                (Reason.OUTSIDE, sysexits.EX_DATAERR),
                (Reason.INVALID, sysexits.EX_DATAERR),
                (Reason.ABSENT, sysexits.EX_DATAERR),
                (Reason.UNMET, sysexits.EX_DATAERR),
                (Reason.UNREADABLE, sysexits.EX_NOINPUT),
                (Reason.UNWRITABLE, sysexits.EX_CANTCREAT),
                (Reason.FAILED, sysexits.EX_SOFTWARE),
            )
            for fault in (Fault(reason=reason, subject="target", member="field", cause="detail"),)
        ),
        (
            Error((
                Fault(reason=Reason.UNREADABLE, subject="font", cause="missing"),
                Fault(reason=Reason.FAILED, subject="compile", cause="rejected"),
                Fault(reason=Reason.UNREADABLE, subject="font", cause="missing"),
            )),
            sysexits.EX_NOINPUT,
            (),
            ("font is unreadable. missing", "compile failed. rejected"),
        ),
    ],
)
def test_exited_routes_results_faults_and_exit_status(capsys: pytest.CaptureFixture[str], result: Outcome[object] | None, status: int, reports: tuple[_Report, ...], faults: tuple[str, ...]) -> None:
    """Success prints one JSON line per result; refusal prints distinct faults in first-seen order and exits with the first reason's status."""
    assert exited(result) == status
    captured = capsys.readouterr()
    assert len(captured.out.splitlines()) == len(reports)
    assert msgspec.json.Decoder(_Report).decode_lines(captured.out) == list(reports)
    assert tuple(captured.err.splitlines()) == faults
