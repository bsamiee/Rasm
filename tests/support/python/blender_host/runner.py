"""Outer CLI launcher (`rasm-blender-pytest`): creates one isolated Blender profile, installs the archive once, and runs native pytest inside Blender."""

import argparse
from collections.abc import Mapping, Sequence
from contextlib import ExitStack
from enum import StrEnum
from functools import partial
import os
from pathlib import Path
import re
import shutil
import site
import subprocess
import sys
import sysconfig
from tempfile import mkdtemp, TemporaryDirectory
from types import MappingProxyType, TracebackType

from expression import Error, Ok
from expression.collections import seq
from expression.extra.result import catch
import msgspec
from opentelemetry.logs import SeverityNumber
import psutil

from rasm.blender_host.archive import InstalledOrigins

# --- [TYPES] ----------------------------------------------------------------------------


class RunMode(StrEnum):
    """Execution mode selecting Blender windowing, measurement, collected cases, and the session deadline."""

    HEADLESS = "headless"
    UI = "ui"
    BENCH = "bench"
    VIEWPORT = "viewport"

    @property
    def windowed(self) -> bool:
        """Whether Blender opens a window, which selects the `blender_ui` cases."""
        return self in {RunMode.UI, RunMode.VIEWPORT}

    @property
    def measured(self) -> bool:
        """Whether the session measures, pinning its environment and loading the benchmark plugins."""
        return self in {RunMode.BENCH, RunMode.VIEWPORT}

    @property
    def window(self) -> tuple[str, ...]:
        """Blender windowing arguments of this mode."""
        match self:
            case RunMode.HEADLESS | RunMode.BENCH:
                return ("--background",)
            case RunMode.UI:
                return ("--enable-event-simulate", "--no-window-focus")
            case RunMode.VIEWPORT:
                return ("--no-window-focus",)

    @property
    def deadline(self) -> int:
        """Seconds a session of this mode runs before its process tree is stopped, doubled for measured modes."""
        return 600 if self.measured else 300


class GpuBackend(StrEnum):
    """Explicit Blender GPU backend override."""

    METAL = "metal"
    VULKAN = "vulkan"
    OPENGL = "opengl"


# --- [CONSTANTS] ------------------------------------------------------------------------

_BOOTSTRAP = Path(__file__).with_name("bootstrap.py")
_INSTALL_FAILURE = re.compile(r"^(?:(?:[0-9:.]+ +[\w.-]+ +\| +)?(?:ERROR|FATAL)\b|\w*Error:|Traceback \(most recent call last\):|Exception in )", re.MULTILINE)
_STRIPPED_ENV_KEYS = frozenset({"VIRTUAL_ENV", "__PYVENV_LAUNCHER__"})
_BENCH_PINNED_ENV: Mapping[str, str] = MappingProxyType({
    "PYTHONHASHSEED": "0",
    "PYTHONNOUSERSITE": "1",
    "VECLIB_MAXIMUM_THREADS": "1",
    "OMP_NUM_THREADS": "1",
    "OPENBLAS_NUM_THREADS": "1",
    "OIIO_THREADS": "1",
})

# --- [MODELS] ---------------------------------------------------------------------------


class _LogRecord(msgspec.Struct, frozen=True):
    """OpenTelemetry JSON log line, which a profile fault holds at `SeverityNumber.ERROR` or above."""

    severity_number: SeverityNumber = SeverityNumber.UNSPECIFIED


_LOG_RECORD = catch(msgspec.json.Decoder(_LogRecord).decode, exception=msgspec.DecodeError)


class SessionVerdict(msgspec.Struct, frozen=True, kw_only=True):
    """Verdict written by `bootstrap.py` after `pytest` finishes inside Blender."""

    exit_code: int
    duration_seconds: float
    ru_maxrss_bytes: int
    blender_version: str
    blender_build_hash: str
    origins: InstalledOrigins | None = None
    undo_memory_bytes: int = 0
    datablock_counts: Mapping[str, int] = MappingProxyType({})
    phys_footprint_bytes: int | None = None
    instructions: int | None = None
    pcore_ratio: float | None = None
    energy_nj: int | None = None


class SessionOptions(msgspec.Struct, frozen=True, kw_only=True):
    """Configuration for a single-session in-Blender pytest invocation."""

    pytest_args: tuple[str, ...]
    archive: Path | None = None
    test_dependencies: bool = False
    artifacts: Path | None = None
    mode: RunMode = RunMode.HEADLESS
    gpu_backend: GpuBackend | None = None
    blender_bin: str | None = None
    expected_build: str | None = None
    timeout: int | None = None
    debug_cycles: bool = False


class SessionResult(msgspec.Struct, frozen=True, kw_only=True):
    """Completed in-Blender pytest session result, verdict, and collected fault diagnostics."""

    exit_code: int
    artifacts: Path | None
    verdict: SessionVerdict | None
    profile_faults: tuple[str, ...]


# --- [OPERATIONS] -----------------------------------------------------------------------


def isolated_profile(root: Path, /) -> tuple[Path, Mapping[str, str]]:
    """Creates Blender's isolated user resources and system extensions and returns the user path and child environment, whose home holds the thumbnails Blender writes under it."""
    root = root.resolve()
    resources, system = root / "user", root / "system-extensions"
    seq.iter(partial(Path.mkdir, parents=True, exist_ok=True))((resources / "config", resources / "extensions" / "user_default", system))
    return resources, {
        **{key: value for key, value in os.environ.items() if not key.startswith(("BLENDER_", "PYTHON")) and key not in _STRIPPED_ENV_KEYS},
        "BLENDER_USER_RESOURCES": str(resources),
        "BLENDER_SYSTEM_EXTENSIONS": str(system),
        **dict.fromkeys(("HOME", "TMPDIR", "TMP", "TEMP"), str(root)),
    }


def _run_process(arguments: Sequence[str], cwd: Path, environment: Mapping[str, str], log: Path, timeout: int, *, echo: bool = False) -> int:
    def stopped(held: psutil.Process, /) -> tuple[psutil.Process, ...]:
        """Suspends `held`, stops its descendants, then kills it, returning each process killed, none where `held` exited first."""
        return (
            catch(held.suspend, exception=psutil.NoSuchProcess)()
            .map(
                lambda _: (
                    *(killed for child in catch(held.children, exception=psutil.NoSuchProcess)().default_value([]) for killed in stopped(child)),
                    *catch(held.kill, exception=psutil.NoSuchProcess)().map(lambda _: (held,)).default_value(()),
                )
            )
            .default_value(())
        )

    with log.open("wb") as stream, subprocess.Popen(arguments, cwd=cwd, env=environment, stdin=subprocess.DEVNULL, stdout=stream, stderr=subprocess.STDOUT) as command:

        def terminate(_kind: type[BaseException] | None, failure: BaseException | None, _traceback: TracebackType | None) -> None:
            match failure:
                case None:
                    return
                case _:
                    failure.add_note(f"Blender process log: {log}")
            terminated = catch(psutil.Process, exception=psutil.NoSuchProcess)(command.pid).map(stopped)
            match terminated:
                case Ok():
                    pass
                case Error(exited):
                    failure.add_note(f"Blender exited before its process tree could be inspected: {exited}")
            command.kill()
            command.wait()
            _, pending = psutil.wait_procs(terminated.default_value(()), timeout=5)
            match pending:
                case []:
                    pass
                case _:
                    failure.add_note(f"Blender descendants still visible after termination: {pending}")

        with ExitStack() as cleanup:
            cleanup.push(terminate)
            status = command.wait(timeout=timeout)
    match echo:
        case True:
            sys.stdout.write(log.read_text(encoding="utf-8", errors="replace"))
            sys.stdout.flush()
        case False:
            pass
    return status


def collect_profile_faults(profile: Path, artifacts: Path) -> tuple[str, ...]:
    """Copies profile `.log` and `.crash.txt` files into `artifacts/profile-logs` and returns every crash and every log record at `SeverityNumber.ERROR` or above."""
    logs, crashes = (tuple(sorted(profile.rglob(kind))) for kind in ("*.log", "*.crash.txt"))
    copies = {source: artifacts / "profile-logs" / source.relative_to(profile) for source in (*logs, *crashes)}

    def copy_log(pair: tuple[Path, Path], /) -> None:
        source, destination = pair
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(source, destination)

    seq.iter(copy_log)(copies.items())
    return (
        *(str(copies[source]) for source in crashes),
        *(
            f"{copies[source]}: {line}"
            for source in logs
            for line in source.read_text(encoding="utf-8", errors="replace").splitlines()
            if _LOG_RECORD(line).to_option().filter(lambda record: record.severity_number >= SeverityNumber.ERROR).is_some()
        ),
    )


def run_blender_pytest(options: SessionOptions, /, *, echo: bool = True) -> SessionResult:
    """Creates one isolated Blender profile, installs the optional extension archive once, and runs native pytest inside Blender."""
    requested = options.blender_bin or os.environ.get("BLENDER_BIN") or "blender"
    match shutil.which(requested):
        case None:
            raise FileNotFoundError(f"Blender executable not found: {requested!r} (set --blender-bin or BLENDER_BIN)")
        case found:
            binary = Path(found).resolve()
    expected_build = options.expected_build if options.expected_build is not None else (os.environ.get("BLENDER_BUILD_HASH") or None)
    startup = ("--offline-mode", "--factory-startup", "-noaudio")
    gpu = ("--gpu-backend", options.gpu_backend.value, "--debug-gpu-backend-no-fallback") if options.gpu_backend is not None else ()
    cycles = ("--debug-cycles", "--verbose", "2") if options.debug_cycles else ()
    site_candidates = (*(location for name in ("purelib", "platlib") if (location := sysconfig.get_path(name))), *site.getsitepackages())
    site_paths = tuple(dict.fromkeys(str(resolved) for raw in site_candidates if (resolved := Path(raw).resolve()).is_dir()))

    with TemporaryDirectory(prefix="rasm-blender-pytest-") as temporary:
        resources, isolated = isolated_profile(Path(temporary))
        profile = resources.parent
        environment = {**isolated, **_BENCH_PINNED_ENV} if options.mode.measured else isolated
        artifacts = options.artifacts.resolve() if options.artifacts is not None else Path(mkdtemp(prefix="rasm-blender-evidence-"))
        artifacts.mkdir(parents=True, exist_ok=True)
        seq.iter(partial(Path.unlink, missing_ok=True))(map(artifacts.joinpath, ("session-exit.json", "metrics.json")))
        profile_faults: list[str] = []

        def installed(source_archive: Path, /) -> Path:
            source_archive = source_archive.resolve()
            copied = Path(shutil.copyfile(source_archive, profile / source_archive.name))
            install_log = artifacts / "install.log"
            install_status = _run_process((str(binary), *startup, "--command", "extension", "install-file", "--repo", "user_default", str(copied)), profile, environment, install_log, timeout=120)
            install_output = install_log.read_text(encoding="utf-8", errors="replace")
            match install_status, _INSTALL_FAILURE.search(install_output):
                case 0, None:
                    return copied
                case _:
                    raise RuntimeError(f"Blender extension install failed (exit {install_status}): {install_log}\n{install_output[-8000:]}")

        def note_artifacts(_kind: type[BaseException] | None, failure: BaseException | None, _traceback: TracebackType | None) -> None:
            match failure:
                case OSError() | subprocess.TimeoutExpired() | msgspec.DecodeError():
                    failure.add_note(f"Blender test artifacts: {artifacts}")
                case _:
                    pass

        with ExitStack() as cleanup:
            cleanup.callback(lambda: profile_faults.extend(collect_profile_faults(profile, artifacts)))
            cleanup.push(note_artifacts)
            copied_archive = None if options.archive is None else installed(options.archive)
            verdict_path = artifacts / "session-exit.json"
            bootstrap_args = (
                "--artifacts",
                str(artifacts),
                "--verdict",
                str(verdict_path),
                "--mode",
                options.mode.value,
                *(("--measured",) if options.mode.measured else ()),
                *(token for entry in site_paths for token in ("--site-path", entry)),
                *(("--expected-build", expected_build) if expected_build is not None else ()),
                *(("--archive", str(copied_archive)) if copied_archive is not None else ()),
                *(("--test-dependencies",) if options.test_dependencies else ()),
                *(("--gpu-backend", options.gpu_backend.value) if options.gpu_backend is not None else ()),
                "--",
                *options.pytest_args,
            )
            command = (
                str(binary),
                *startup,
                "--console-crash-handler",
                "--python-exit-code",
                "1",
                *options.mode.window,
                *(("--python-use-system-env",) if options.mode.measured else ()),
                *gpu,
                *cycles,
                "--python",
                str(_BOOTSTRAP),
                "--",
                *bootstrap_args,
            )
            blender_log = artifacts / "blender.log"
            process_status = _run_process(command, Path.cwd(), environment, blender_log, timeout=options.timeout or options.mode.deadline, echo=echo)
            verdict = catch(verdict_path.read_bytes, exception=FileNotFoundError)().map(lambda raw: msgspec.json.decode(raw, type=SessionVerdict)).to_option().to_optional()

        exit_code = process_status or (verdict.exit_code if verdict is not None else 1) or int(bool(profile_faults))
        match options.artifacts, exit_code:
            case None, 0:
                shutil.rmtree(artifacts)
                evidence = None
            case _:
                evidence = artifacts
        return SessionResult(exit_code=exit_code, artifacts=evidence, verdict=verdict, profile_faults=tuple(profile_faults))


# --- [COMPOSITION] ----------------------------------------------------------------------


def main(argv: Sequence[str] | None = None) -> int:
    """CLI entry point for `rasm-blender-pytest`; unknown arguments forward directly to pytest inside Blender."""
    parser = argparse.ArgumentParser(prog="rasm-blender-pytest", description="Run native pytest suites inside one isolated Blender session.")
    parser.add_argument("--archive", type=Path, default=None, help="Packed Blender extension .zip archive installed once for the session.")
    parser.add_argument("--test-dependencies", action="store_true", help="Expose the test environment before enabling a probe extension.")
    parser.add_argument("--artifacts", type=Path, default=None, help="Directory for session logs, verdict JSON, and failure evidence.")
    parser.add_argument("--mode", type=RunMode, choices=tuple(RunMode), default=RunMode.HEADLESS, help="Host execution mode (default: headless).")
    parser.add_argument("--gpu-backend", type=GpuBackend, choices=tuple(GpuBackend), default=None, help="GPU backend override passed to Blender.")
    parser.add_argument("--blender-bin", default=None, help="Blender executable path or name (default: BLENDER_BIN or blender on PATH).")
    parser.add_argument("--expected-build", default=None, help="Expected Blender build hash (default: BLENDER_BUILD_HASH when set).")
    parser.add_argument("--timeout", type=int, default=None, help=f"Session timeout in seconds (default: {', '.join(f'{mode} {mode.deadline}' for mode in RunMode)}).")
    parser.add_argument("--debug-cycles", action="store_true", help="Pass --debug-cycles --verbose 2 to Blender.")
    parsed, remainder = parser.parse_known_args(argv)
    pytest_args = tuple(remainder[1:] if remainder and remainder[0] == "--" else remainder)
    options = SessionOptions(
        pytest_args=pytest_args,
        archive=parsed.archive,
        test_dependencies=parsed.test_dependencies,
        artifacts=parsed.artifacts,
        mode=parsed.mode,
        gpu_backend=parsed.gpu_backend,
        blender_bin=parsed.blender_bin,
        expected_build=parsed.expected_build,
        timeout=parsed.timeout,
        debug_cycles=parsed.debug_cycles,
    )
    result = run_blender_pytest(options)
    sys.stderr.writelines((
        *(("Blender exited without writing session-exit.json\n",) if result.verdict is None else ()),
        *((f"Blender test artifacts: {result.artifacts}\n",) if result.exit_code else ()),
        *(("Blender profile faults detected:\n", *(f"{fault}\n" for fault in result.profile_faults)) if result.profile_faults else ()),
    ))
    return result.exit_code


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["GpuBackend", "RunMode", "SessionOptions", "SessionResult", "SessionVerdict", "collect_profile_faults", "isolated_profile", "main", "run_blender_pytest"]
