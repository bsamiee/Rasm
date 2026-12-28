"""Memory of a child process, which Linux mixes with that of the process starting it."""

import sys

import pytest

from rasm.testing.bench import waited

# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.skipif(sys.platform == "win32", reason="Windows counts no resource usage of a child")
def test_child_pass_reports_the_peak_of_the_program_and_not_of_pytest() -> None:
    """A program that fills 64 MiB peaks between that and twice it while the test holds three times as much."""
    filled = 64 * 1024 * 1024
    held = bytearray(b"x") * (3 * filled)
    peak = waited((sys.executable, "-c", f"bytearray(b'x') * {filled}"))["resident_peak_bytes"]
    assert filled < peak < 2 * filled < len(held)
