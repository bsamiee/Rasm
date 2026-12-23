"""Isolated process lifetimes, exit status and profile evidence."""

from collections.abc import Callable
from functools import partial
from pathlib import Path
from shlex import quote
from subprocess import run, TimeoutExpired
import sys

from expression.collections import seq
import pytest

from rasm.blender_host.runner import collect_profile_faults, run_blender_pytest

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def child_program(tmp_path: Path) -> Callable[[str], str]:
    """Supplies an executable that exercises the runner's child process contract without Blender."""
    if sys.platform == "win32":
        pytest.skip("The process launcher needs a POSIX executable shim")

    def program(source: str, /) -> str:
        script = tmp_path / "launcher.py"
        script.write_text(source, encoding="utf-8")
        launcher = tmp_path / "launcher"
        launcher.write_text(f'#!/bin/sh\nexec {quote(sys.executable)} {quote(str(script))} "$@"\n', encoding="utf-8")
        launcher.chmod(0o700)
        return str(launcher)

    return program


# --- [TESTS] ----------------------------------------------------------------------------


def test_collect_profile_faults_catches_crashes_and_severe_logs_only(tmp_path: Path) -> None:
    """`collect_profile_faults` reports `.crash.txt` files and `severity_number` 17..24 records while ignoring INFO/WARN."""
    profile = tmp_path / "profile"
    artifacts = profile / "artifacts"
    profile.mkdir()
    artifacts.mkdir()
    (profile / "info.log").write_text('{"severity_number": 9, "body": "ok"}\n{"severity_number": 13, "body": "warn"}\n', encoding="utf-8")
    assert not collect_profile_faults(profile, artifacts)

    nested = profile / "nested.log"
    nested.mkdir()
    error_log = nested / "err.log"
    error_log.write_bytes(b'broken\xff\n{"severity_number": 17, "body": "boom"}\n{"severity_number": 24, "body": "fatal"}\n{"severity_number": 25}\n')
    crash = nested / "blender.crash.txt"
    crash.write_text("SIGSEGV\n", encoding="utf-8")
    faults = collect_profile_faults(profile, artifacts)
    copied = artifacts / "profile-logs" / nested.name
    assert len(faults) == 3
    assert f"{copied / crash.name}:\nSIGSEGV\n" in faults
    assert any('"severity_number": 17' in entry and f"{copied / error_log.name}:2:" in entry for entry in faults)
    assert any('"severity_number": 24' in entry and f"{copied / error_log.name}:3:" in entry for entry in faults)
    assert (copied / error_log.name).read_bytes() == error_log.read_bytes()

    error_log.unlink()
    crash.unlink()
    assert not collect_profile_faults(profile, artifacts)
    assert not (copied / error_log.name).exists()
    assert not (copied / crash.name).exists()
    assert (artifacts / "profile-logs" / "info.log").read_bytes() == (profile / "info.log").read_bytes()


@pytest.mark.skipif(sys.platform == "win32", reason="Windows can require permission to create symbolic links")
def test_collect_profile_faults_leaves_symbolic_link_targets_alone(tmp_path: Path) -> None:
    """Refresh evidence without reading or removing files outside the profile."""
    profile = tmp_path / "profile"
    artifacts = tmp_path / "artifacts"
    unrelated = tmp_path / "unrelated"
    seq.iter(Path.mkdir)((profile, artifacts, unrelated))
    external_log = unrelated / "outside.log"
    external_log.write_text('{"severity_number": 17}\n', encoding="utf-8")
    (profile / external_log.name).symlink_to(external_log)
    (profile / "real.log").write_text('{"severity_number": 9}\n', encoding="utf-8")
    (artifacts / "profile-logs").symlink_to(unrelated, target_is_directory=True)

    assert not collect_profile_faults(profile, artifacts)
    assert (artifacts / "profile-logs" / "real.log").is_file()
    assert tuple(unrelated.iterdir()) == (external_log,)


def test_runner_preserves_process_status_and_diagnoses_invalid_verdict(tmp_path: Path, child_program: Callable[[str], str]) -> None:
    """Retains a torn verdict and the crashing host's exit status."""
    binary = child_program("""
from ast import literal_eval
import sys
from pathlib import Path

verdict = Path(literal_eval(sys.argv[sys.argv.index('--') + 1])['artifacts']) / 'session-exit.json'
verdict.write_text('{"exit_code":', encoding='utf-8')
print('host aborted during verdict write', flush=True)
sys.exit(23)
""")
    artifacts = tmp_path / "evidence"
    result = run_blender_pytest(artifacts=artifacts, blender_bin=binary, echo=False)

    assert result.exit_code == 23
    assert result.verdict is None
    assert result.verdict_fault is not None
    assert "session-exit.json" in result.verdict_fault
    assert result.artifacts == artifacts
    assert (artifacts / "session-exit.json").read_text(encoding="utf-8") == '{"exit_code":'


def test_runner_requests_both_native_log_categories_for_cycles_metrics(tmp_path: Path, child_program: Callable[[str], str]) -> None:
    """Blender gets the render boundary and timing categories before bootstrap arguments."""
    binary = child_program("""
from ast import literal_eval
import sys
from pathlib import Path

native_args = sys.argv[1:sys.argv.index('--')]
categories = native_args[native_args.index('--log') + 1]
print(categories)
verdict = Path(literal_eval(sys.argv[sys.argv.index('--') + 1])['artifacts']) / 'session-exit.json'
verdict.write_text('{"exit_code":0,"duration_seconds":0.0,"ru_maxrss_bytes":0,"blender_version":"child","blender_build_hash":"child"}', encoding='utf-8')
""")
    artifacts = tmp_path / "evidence"
    result = run_blender_pytest(artifacts=artifacts, blender_bin=binary, debug_cycles=True, echo=False)

    log = (artifacts / "blender.log").read_text(encoding="utf-8")
    assert result.exit_code == 0, log
    assert set(log.strip().split(",")) == {"cycles", "render"}


def test_runner_keeps_full_install_log_and_bounds_the_error(tmp_path: Path, child_program: Callable[[str], str]) -> None:
    """Report the rejection and tail in the exception while retaining the complete installer log."""
    binary = child_program("""
print('ERROR: extension rejected ' + 'x' * 65536)
print('y' * 65536)
print('installation ended')
""")
    artifacts = tmp_path / "evidence"
    archive = tmp_path / "extension.zip"
    archive.touch()

    with pytest.raises(RuntimeError, match=r"Blender extension install failed \(exit 0\)") as raised:
        run_blender_pytest(artifacts=artifacts, archive=archive, blender_bin=binary, echo=False)

    message = str(raised.value)
    assert "ERROR: extension rejected" in message
    assert message.endswith("installation ended")
    assert len(message) < 32_768
    assert (artifacts / "install.log").stat().st_size > 131_072
    assert not (artifacts / "blender.log").exists()


@pytest.mark.parametrize("leader_exits", [False, True], ids=("deadline", "exit"))
def test_runner_releases_orphans_and_preserves_host_evidence(tmp_path: Path, child_program: Callable[[str], str], capsys: pytest.CaptureFixture[str], *, leader_exits: bool) -> None:
    """Releases an orphaned child's handle after timeout or host exit and preserves diagnostics."""
    binary = child_program(
        """
from ast import literal_eval
from fcntl import flock, LOCK_EX
import os
from pathlib import Path
import sys
from time import sleep

profile = Path(os.environ['BLENDER_USER_RESOURCES'])
(profile / 'host.log').write_text('{"severity_number": 17, "body": "stuck"}\\n', encoding='utf-8')
lease = Path(literal_eval(sys.argv[sys.argv.index('--') + 1])['artifacts']) / 'worker.lease'
ready_read, ready_write = os.pipe()
intermediate = os.fork()
if intermediate == 0:
    if os.fork() == 0:
        os.close(ready_read)
        with lease.open('wb') as handle:
            flock(handle, LOCK_EX)
            print('orphan started', flush=True)
            os.write(ready_write, b'1')
            os.close(ready_write)
            sleep(15)
    os._exit(0)
os.close(ready_write)
assert os.read(ready_read, 1) == b'1'
os.close(ready_read)
os.waitpid(intermediate, 0)
"""
        + ("sys.exit(23)\n" if leader_exits else "sleep(30)\n")
    )
    artifacts = tmp_path / "evidence"
    run_session = partial(run_blender_pytest, artifacts=artifacts, blender_bin=binary, timeout=3)
    if leader_exits:
        assert run_session().exit_code == 23
    else:
        with pytest.raises(TimeoutExpired, match="timed out"):
            run_session()

    assert "orphan started" in capsys.readouterr().out
    assert "orphan started" in (artifacts / "blender.log").read_text(encoding="utf-8")
    assert '"body": "stuck"' in (artifacts / "profile-logs" / "user" / "host.log").read_text(encoding="utf-8")
    locker = """
from fcntl import flock, LOCK_EX
from sys import argv

with open(argv[1], 'r+b') as handle:
    flock(handle, LOCK_EX)
"""
    run((sys.executable, "-c", locker, str(artifacts / "worker.lease")), check=True, timeout=3)
