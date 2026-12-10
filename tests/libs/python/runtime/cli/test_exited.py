"""Results a command returns, written by `rasm_cli.exited` as JSON lines or fault messages with an exit status."""

from datetime import timedelta

from expression import Error, Ok
import msgspec
import pytest
import sysexits

from rasm_cli import exited, EXITS
from rasm_records import Fault, Reason

# --- [MODELS] ---------------------------------------------------------------------------


class _Report(msgspec.Struct, frozen=True, kw_only=True):
    face: str
    duration: timedelta


# --- [OPERATIONS] -----------------------------------------------------------------------


def test_none_exits_zero_without_writing_streams(capsys: pytest.CaptureFixture[str]) -> None:
    """Help, version, and empty command outcomes return zero and leave stdout and stderr empty."""
    assert exited(None) == 0
    captured = capsys.readouterr()
    assert (captured.out, captured.err) == ("", "")


@pytest.mark.parametrize("status", [0, 1, 42, sysexits.EX_TEMPFAIL])
def test_an_integer_result_returns_its_status_without_writing_stdout(capsys: pytest.CaptureFixture[str], status: int) -> None:
    """An `Ok(int)` result passes its status code through directly and writes nothing to stdout or stderr."""
    assert exited(Ok(status)) == status
    captured = capsys.readouterr()
    assert (captured.out, captured.err) == ("", "")


def test_a_scalar_result_writes_one_json_line(capsys: pytest.CaptureFixture[str]) -> None:
    """A single structured `Ok` value writes one JSON line on stdout, nothing on stderr, and exits zero."""
    report = _Report(face="Solo", duration=timedelta(milliseconds=17))
    assert exited(Ok(report)) == 0
    captured = capsys.readouterr()
    assert not captured.err
    assert msgspec.json.Decoder(_Report).decode_lines(captured.out) == [report]


def test_an_empty_tuple_result_writes_no_lines_and_exits_zero(capsys: pytest.CaptureFixture[str]) -> None:
    """An empty tuple writes zero JSON lines to stdout and exits zero."""
    assert exited(Ok(())) == 0
    captured = capsys.readouterr()
    assert (captured.out, captured.err) == ("", "")


def test_a_tuple_result_writes_one_json_line_per_item(capsys: pytest.CaptureFixture[str]) -> None:
    """Each item of a tuple result is one independently decodable line on stdout, and the status is zero."""
    reports = (_Report(face="First", duration=timedelta(microseconds=1)), _Report(face="Second", duration=timedelta(milliseconds=2)))
    assert exited(Ok(reports)) == 0
    captured = capsys.readouterr()
    assert not captured.err
    assert msgspec.json.Decoder(_Report).decode_lines(captured.out) == list(reports)


@pytest.mark.parametrize(
    "reason, expected",
    [
        (Reason.OUTSIDE, sysexits.EX_DATAERR),
        (Reason.INVALID, sysexits.EX_DATAERR),
        (Reason.ABSENT, sysexits.EX_DATAERR),
        (Reason.UNMET, sysexits.EX_DATAERR),
        (Reason.UNREADABLE, sysexits.EX_NOINPUT),
        (Reason.UNWRITABLE, sysexits.EX_CANTCREAT),
        (Reason.FAILED, sysexits.EX_SOFTWARE),
    ],
)
def test_every_fault_reason_maps_to_its_sysexits_status(capsys: pytest.CaptureFixture[str], reason: Reason, expected: int) -> None:
    """Every `Reason` member writes its fault message to stderr and exits with its documented `sysexits` code."""
    fault = Fault(reason=reason, subject="target", member="field", cause="detail")
    assert set(EXITS) == set(Reason)
    assert exited(Error((fault,))) == expected
    captured = capsys.readouterr()
    assert not captured.out
    assert captured.err.splitlines() == [fault.message]


def test_repeated_faults_print_once_and_the_first_reason_decides_the_status(capsys: pytest.CaptureFixture[str]) -> None:
    """A fault repeated later prints once, in first-seen order, and the first fault's reason maps to its `sysexits` status."""
    first = Fault(reason=Reason.UNREADABLE, subject="font", cause="missing")
    second = Fault(reason=Reason.FAILED, subject="compile", cause="rejected")
    assert exited(Error((first, second, first))) == sysexits.EX_NOINPUT
    captured = capsys.readouterr()
    assert not captured.out
    assert captured.err.splitlines() == [first.message, second.message]
