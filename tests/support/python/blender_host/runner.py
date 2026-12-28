"""Run pytest inside a Blender with a user profile of its own, from a terminal as `rasm-blender-pytest` or from Python."""

import argparse
from collections.abc import Mapping, Sequence
from contextlib import ExitStack
from dataclasses import asdict
from enum import auto, StrEnum
import os
from pathlib import Path
import shutil
import signal
import site
import subprocess
import sys
from tempfile import TemporaryDirectory
from typing import Annotated

from expression.extra.result import catch
import msgspec
from opentelemetry.logs import SeverityNumber

from rasm.blender_host.bootstrap import Launch

# --- [VALUES] ---------------------------------------------------------------------------

_REPOSITORY = "user_default"
_INHERITED_LOCATIONS = frozenset({"VIRTUAL_ENV", "__PYVENV_LAUNCHER__", "XDG_CACHE_HOME", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME"})

# --- [TYPES] ----------------------------------------------------------------------------


class RunMode(StrEnum):
    """What a session runs: cases or benchmarks, those that take a window or those that take none."""

    HEADLESS = auto()
    UI = auto()
    BENCH = auto()
    VIEWPORT = auto()

    @property
    def windowed(self) -> bool:
        """Whether Blender opens a window."""
        return self in {RunMode.UI, RunMode.VIEWPORT}

    @property
    def measured(self) -> bool:
        """Whether the session times benchmarks."""
        return self in {RunMode.BENCH, RunMode.VIEWPORT}


class GpuBackend(StrEnum):
    """Graphics API Blender draws and composites with."""

    METAL = auto()
    OPENGL = auto()
    VULKAN = auto()


class Session(msgspec.Struct, frozen=True, kw_only=True):
    """How a session ended: a process status, 0 where every case passed and nothing else failed, and each failure pytest did not see."""

    exit_code: int
    faults: tuple[str, ...] = ()


class _Ending(msgspec.Struct, frozen=True):
    """Status pytest ended on, which the exit status of a windowed Blender leaves out."""

    exit_code: int


class _ErrorRecord(msgspec.Struct, frozen=True):
    """Line of a log file in OpenTelemetry's JSON that states an error."""

    severity_number: Annotated[int, msgspec.Meta(ge=SeverityNumber.ERROR.value)]


_error_record = catch(msgspec.json.Decoder(_ErrorRecord).decode, exception=msgspec.DecodeError)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SESSION]


def run_pytest(
    arguments: Sequence[str] = (),
    /,
    *,
    archive: Path | None = None,
    test_dependencies: bool = False,
    artifacts: Path | None = None,
    mode: RunMode = RunMode.HEADLESS,
    gpu_backend: GpuBackend | None = None,
    blender_bin: str | None = None,
    timeout: int | None = None,
    debug_cycles: bool = False,
) -> Session:
    """Run pytest once inside a new Blender, whose profile ends with it.

    Args:
        arguments: Arguments of pytest.
        archive: Extension to install and enable, packed or as the folder holding its manifest. `RuntimeError` states what Blender printed on refusing it.
        test_dependencies: Lends the extension this environment's packages, for one that bundles none.
        artifacts: Folder keeping logs, crash reports and the folders of failed cases.
        mode: Cases to run.
        gpu_backend: Graphics API to start, its cases included.
        blender_bin: Blender to run, `BLENDER_BIN` or `blender` when absent.
        timeout: Seconds until the session is ended.
        debug_cycles: Logs the timings Cycles measures.

    Returns:
        How the session ended.

    Raises:
        FileNotFoundError: Where no Blender is found.
    """
    name = blender_bin or os.environ.get("BLENDER_BIN") or "blender"
    if (found := shutil.which(name)) is None:
        raise FileNotFoundError(f"No Blender at {name!r}. Name one with --blender-bin or BLENDER_BIN")
    blender = (str(Path(found).resolve()), "--offline-mode", "--factory-startup")

    with TemporaryDirectory(prefix="blender-pytest-", ignore_cleanup_errors=True) as temporary:
        root = Path(temporary).resolve()
        evidence = root / "artifacts" if artifacts is None else artifacts.resolve()
        evidence.mkdir(parents=True, exist_ok=True)
        installed, log, ending = (evidence / file for file in ("install.log", "blender.log", "session-exit.json"))
        for stale in (installed, log, ending):
            stale.unlink(missing_ok=True)
        environment = _environment(root, mode)
        package = None if archive is None else _install(blender, archive.resolve(), root, environment, installed)
        launch = Launch(site_paths=tuple(site.getsitepackages()), extension=package, test_dependencies=test_dependencies)
        command = (
            *blender,
            "--console-crash-handler",
            *(("--no-window-focus", "-noaudio") if mode.windowed else ("--background",)),
            *(("--enable-event-simulate",) if mode is RunMode.UI else ()),
            *(("--python-use-system-env",) if mode.measured else ()),
            *(() if gpu_backend is None else ("--gpu-backend", gpu_backend, "--debug-gpu-backend-no-fallback")),
            *(("--log", "cycles,render") if debug_cycles else ()),
            "--python-exit-code",
            "1",
            "--python",
            str(Path(__file__).with_name("bootstrap.py")),
            "--",
            repr(asdict(launch)),
            *_pytest_options(root, evidence, mode, gpu=gpu_backend is not None),
            *arguments,
        )
        attached = artifacts is None and sys.stdout.isatty()
        limit = 600 if timeout is None and mode.measured else timeout
        try:
            session = _ended(_run(command, environment, None if attached else log, limit), ending)
        except subprocess.TimeoutExpired:
            session = Session(exit_code=1, faults=(f"Blender was ended after {limit} s",))
        if not attached:
            sys.stdout.write(log.read_text(encoding="utf-8", errors="replace"))
        faults = (*session.faults, *_faults(root, evidence))
        return Session(exit_code=session.exit_code or int(bool(faults)), faults=faults)


def _ended(status: int, ending: Path, /) -> Session:
    """Read how pytest ended where Blender itself ended well."""
    match status:
        case 0 if ending.exists():
            return Session(exit_code=msgspec.json.decode(ending.read_bytes(), type=_Ending).exit_code)
        case 0:
            return Session(exit_code=1, faults=("Blender ended before pytest did",))
        case _:
            return Session(exit_code=status if status > 0 else 128 - status)


def _environment(root: Path, mode: RunMode, /) -> Mapping[str, str]:
    """Lay out a profile below `root` and point Blender, its home and its temporary files there."""
    user, system, scratch = root / "user", root / "system-extensions", root / "tmp"
    for folder in (user / "config", user / "extensions" / _REPOSITORY, system, scratch):
        folder.mkdir(parents=True)
    return {
        **{key: value for key, value in os.environ.items() if not key.startswith(("BLENDER_", "PYTHON", "PYTEST_")) and key not in _INHERITED_LOCATIONS},
        "BLENDER_USER_RESOURCES": str(user),
        "BLENDER_SYSTEM_EXTENSIONS": str(system),
        **dict.fromkeys(("HOME", "USERPROFILE", "APPDATA", "LOCALAPPDATA"), str(root)),
        **dict.fromkeys(("TMPDIR", "TMP", "TEMP"), str(scratch)),
        **dict.fromkeys(("OMP_NUM_THREADS", "OPENBLAS_NUM_THREADS", "VECLIB_MAXIMUM_THREADS"), "1"),
        **({"PYTHONHASHSEED": "0", "PYTHONNOUSERSITE": "1", "OIIO_THREADS": "1"} if mode.measured else {}),
    }


def _install(blender: Sequence[str], source: Path, root: Path, environment: Mapping[str, str], log: Path, /) -> str:
    """Install an extension, packed first where `source` is its folder, and return the package Blender loads it as."""
    archive = root / "extension.zip" if source.is_dir() else source
    if source.is_dir():
        _run((*blender, "--command", "extension", "build", "--source-dir", str(source), "--output-filepath", str(archive)), environment, log, 120)
    _run((*blender, "--command", "extension", "install-file", "--repo", _REPOSITORY, str(archive)), environment, log, 120)
    match tuple((root / "user" / "extensions" / _REPOSITORY).glob("*/blender_manifest.toml")):
        case (manifest,):
            return f"bl_ext.{_REPOSITORY}.{manifest.parent.name}"
        case _:
            raise RuntimeError(f"Blender installed no extension from {source}\n{log.read_text(encoding='utf-8', errors='replace')}")


def _pytest_options(root: Path, evidence: Path, mode: RunMode, /, *, gpu: bool) -> tuple[str, ...]:
    """Load the plugins of a mode, keep the folders of failed cases with the evidence, and write everything else in the profile."""
    return (
        "-p",
        f"{__package__}.plugin",
        f"--blender-artifacts={evidence}",
        *(("--blender-gpu",) if gpu else ()),
        f"--basetemp={evidence / 'cases'}",
        "-o",
        "tmp_path_retention_policy=failed",
        "-o",
        f"cache_dir={root / 'tmp' / 'pytest-cache'}",
        *(("-p", f"{__package__}.windows") if mode.windowed else ()),
        *(
            ("-p", f"{__package__}.benchmarks", "-p", "benchmark", "-p", "rasm.testing.bench", "-p", "no:randomly", "-p", "no:memray", "-o", "timeout=0", f"--benchmark-storage={evidence}")
            if mode.measured
            else ()
        ),
    )


# --- [PROCESS]


def _run(command: Sequence[str], environment: Mapping[str, str], log: Path | None, timeout: int | None, /) -> int:
    """Wait for Blender to end, writing to `log` or this terminal, and end every process it leaves behind."""
    with ExitStack() as scope:
        output = None if log is None else scope.enter_context(log.open("ab"))
        blender = scope.enter_context(subprocess.Popen(command, env=environment, stdin=subprocess.DEVNULL, stdout=output, stderr=subprocess.STDOUT, start_new_session=True))
        scope.callback(_end, blender)
        return blender.wait(timeout)


def _end(blender: subprocess.Popen[bytes], /) -> None:
    """End Blender and the processes it started."""
    if sys.platform == "win32":
        subprocess.run(("taskkill", "/F", "/T", "/PID", str(blender.pid)), capture_output=True)
    else:
        catch(os.killpg, exception=OSError)(blender.pid, signal.SIGKILL)


# --- [EVIDENCE]


def _faults(root: Path, evidence: Path, /) -> tuple[str, ...]:
    """Copy crash reports and extension logs to the evidence, and return the reports and each error an extension logged."""
    reports = sorted((root / "tmp").glob("*.crash.txt"))
    logs = sorted((root / "user" / "extensions" / ".user").rglob("*.log"))
    for source in (*reports, *logs):
        shutil.copy(source, evidence)
    return (
        *(report.read_text(encoding="utf-8", errors="replace") for report in reports),
        *(f"{log.name}:{number}: {line}" for log in logs for number, line in enumerate(log.read_text(encoding="utf-8", errors="replace").splitlines(), start=1) if _error_record(line).is_ok()),
    )


# --- [ENTRY_POINTS] ---------------------------------------------------------------------


def main(argv: Sequence[str] | None = None) -> int:
    """Run the command, giving pytest every argument it does not know itself."""
    parser = argparse.ArgumentParser(prog="rasm-blender-pytest", description="Run a pytest suite inside Blender, in a user profile of its own. Other arguments go to pytest.", allow_abbrev=False)
    parser.add_argument("--archive", type=Path, help="extension to install and enable, a .zip or the folder holding blender_manifest.toml")
    parser.add_argument("--mode", type=RunMode, choices=tuple(RunMode), default=RunMode.HEADLESS, help="cases to run: ui and viewport those that take a window, bench and viewport as benchmarks")
    parser.add_argument("--gpu-backend", type=GpuBackend, choices=tuple(GpuBackend), help="graphics API to start, running the cases that take the GPU")
    parser.add_argument("--blender-bin", help="Blender to run (default: BLENDER_BIN, else blender on PATH)")
    parser.add_argument("--artifacts", type=Path, help="folder keeping logs, crash reports and the folders of failed cases")
    parser.add_argument("--timeout", type=int, help="seconds until the session is ended (default: 600 for benchmarks, none for cases, which have limits of their own)")
    parser.add_argument("--test-dependencies", action="store_true", help="make this environment importable before the extension loads, for one that bundles nothing")
    parser.add_argument("--debug-cycles", action="store_true", help="log the timings Cycles measures")
    options, forwarded = parser.parse_known_args(argv)
    signal.signal(signal.SIGTERM, lambda number, _frame: sys.exit(128 + number))
    try:
        session = run_pytest(forwarded[1:] if forwarded[:1] == ["--"] else forwarded, **vars(options))
    except (FileNotFoundError, RuntimeError) as refusal:
        parser.exit(1, f"{refusal}\n")
    sys.stderr.writelines(f"{fault}\n" for fault in session.faults)
    return session.exit_code


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["GpuBackend", "RunMode", "Session", "main", "run_pytest"]
