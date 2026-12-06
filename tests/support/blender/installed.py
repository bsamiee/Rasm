"""Runs each case against the enabled archive in a separate Blender profile."""

from collections.abc import Mapping
from dataclasses import dataclass
from enum import StrEnum
import os
from pathlib import Path
import re
import shutil
import subprocess
from tempfile import TemporaryDirectory
import tomllib

import msgspec
import psutil
import pytest

# --- [TYPES] ---------------------------------------------------------------------------


class Mode(StrEnum):
    """Case filename prefixes accepted by the runner."""

    CASE = "case"
    UI = "ui"
    BENCH = "bench"


# --- [CONSTANTS] ------------------------------------------------------------------------

_HOST = Path(__file__).with_name("host.py")
_FAILURE = re.compile(r"^(?:(?:[0-9:.]+ +[\w.-]+ +\| +)?(?:ERROR|FATAL)\b|\w*Error:|Traceback \(most recent call last\):|Exception in )", re.MULTILINE)

# --- [MODELS] ---------------------------------------------------------------------------


@dataclass(frozen=True, slots=True)
class Suite:
    """Inputs assigned by Nx from the build outputs of the suite's extension."""

    cases: Path
    archive: Path
    artifacts: Path
    consumer: bool
    mode: Mode


class CaseResult(msgspec.Struct, frozen=True):
    """Case verdict Blender wrote before quitting."""

    status: str
    failure: str = ""


# --- [OPERATIONS] -----------------------------------------------------------------------


def _suite() -> Suite:
    return Suite(
        cases=Path(os.environ["RASM_BLENDER_CASES"]),
        archive=Path(os.environ["RASM_BLENDER_ARCHIVE"]),
        artifacts=Path(os.environ["RASM_BLENDER_ARTIFACTS"]),
        consumer=os.environ["RASM_BLENDER_CONSUMER"] == "1",
        mode=Mode(os.environ["RASM_BLENDER_MODE"]),
    )


def _run(arguments: list[str], profile: Path, environment: Mapping[str, str], log: Path, timeout: int) -> None:
    def stopped(held: psutil.Process, terminated: list[psutil.Process]) -> None:
        """Suspends each live process before discovering its children, then kills descendants first."""
        try:
            held.suspend()
            try:
                for child in held.children():
                    stopped(child, terminated)
            finally:
                held.kill()
                terminated.append(held)
        except psutil.NoSuchProcess:
            return

    with log.open("wb") as stream, subprocess.Popen(arguments, cwd=profile, env=environment, stdin=subprocess.DEVNULL, stdout=stream, stderr=subprocess.STDOUT) as command:
        try:
            status = command.wait(timeout=timeout)
        except (subprocess.TimeoutExpired, KeyboardInterrupt) as failure:
            failure.add_note(f"Blender process log: {log}")
            terminated: list[psutil.Process] = []
            try:
                stopped(psutil.Process(command.pid), terminated)
            except psutil.NoSuchProcess as exited:
                failure.add_note(f"Blender exited before its process tree could be inspected: {exited}")
            finally:
                command.kill()
                command.wait()
            _, still_running = psutil.wait_procs(terminated, timeout=5)
            if still_running:
                failure.add_note(f"Blender descendants still visible after termination: {still_running}")
            raise
    output = log.read_text(encoding="utf-8", errors="replace")
    assert status == 0, f"Blender exited {status}: {log}\n{output[-12000:]}"
    assert not _FAILURE.search(output), f"Blender reported an error: {log}\n{output[-12000:]}"


# --- [COMPOSITION] ----------------------------------------------------------------------


_inputs = _suite()
_case_pattern = f"{_inputs.mode}_*.py"
_cases = sorted(path for path in _inputs.cases.glob(_case_pattern) if path.is_file())
if not _cases:
    raise pytest.UsageError(f"{_inputs.cases} holds no {_case_pattern} cases")


@pytest.mark.timeout(0)
@pytest.mark.parametrize("case", _cases, ids=[case.stem for case in _cases])
def test_installed_extension(case: Path) -> None:
    """Requires a verified report and a clean exit from the installed host."""
    suite = _suite()
    artifacts = suite.artifacts / case.stem
    artifacts.mkdir()
    with TemporaryDirectory(prefix="rasm-blender-") as temporary:
        profile = Path(temporary).resolve()
        binary = shutil.which(os.environ.get("BLENDER_BIN", "blender"))
        assert binary is not None, "Set BLENDER_BIN to the Blender executable"
        archive = Path(shutil.copyfile(suite.archive, profile / suite.archive.name))
        resources, system = profile / "user", profile / "system-extensions"
        (resources / "config").mkdir(parents=True)
        (resources / "extensions" / "user_default").mkdir(parents=True)
        system.mkdir()
        environment = {
            **{key: value for key, value in os.environ.items() if not key.startswith(("BLENDER_", "PYTHON")) and key not in {"VIRTUAL_ENV", "__PYVENV_LAUNCHER__"}},
            "BLENDER_USER_RESOURCES": str(resources),
            "BLENDER_SYSTEM_EXTENSIONS": str(system),
            "TMPDIR": str(profile),
            "TMP": str(profile),
            "TEMP": str(profile),
        }
        mode = ["--enable-event-simulate", "--no-window-focus"] if suite.mode is Mode.UI else ["--background"]
        report = artifacts / "result.json"
        with Path(os.environ["RASM_BLENDER_BUILD"]).open("rb") as pin:
            expected_build = tomllib.load(pin)["build_hash"]
        assert isinstance(expected_build, str)
        assert expected_build
        offline = [str(Path(binary).resolve()), "--offline-mode"]
        python = ["--python-exit-code", "1", "--python", str(_HOST), "--"]
        try:
            _run([*offline, "--background", *python, expected_build], profile, environment, artifacts / "preflight.log", 30)
            _run([*offline, "--command", "extension", "install-file", "--repo", "user_default", "--enable", str(archive)], profile, environment, artifacts / "install.log", 120)
            _run([*offline, *mode, *python, expected_build, str(archive), case.stem if suite.consumer else str(case), str(report)], profile, environment, artifacts / "blender.log", 240)
            assert report.is_file(), f"Blender quit without a case result: {artifacts}"
            payload = msgspec.json.decode(report.read_bytes(), type=CaseResult)
            assert payload.status == "passed", f"Blender case failed: {report}\n{payload.failure}"
        finally:
            logs = artifacts / "profile-logs"
            for log in (*profile.rglob("*.log"), *profile.rglob("*.crash.txt")):
                destination = logs / log.relative_to(profile)
                destination.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(log, destination)
        faults = [str(crash) for crash in logs.rglob("*.crash.txt")] + [
            f"{log}: {line}"
            for log in logs.rglob("*.log")
            for line in log.read_text(encoding="utf-8", errors="replace").splitlines()
            if re.search(r'"severity_number"\s*:\s*(?:1[7-9]|2[0-4])\b', line)
        ]
        assert not faults, "\n".join(faults)
