"""Outer CLI launcher (`rasm-blender-pytest`): creates one isolated Blender profile, installs the archive once, and runs native pytest inside Blender."""

import argparse
from collections.abc import Mapping, Sequence
from enum import StrEnum
import os
from pathlib import Path
import re
import shutil
import site
import subprocess
import sys
import sysconfig
from tempfile import TemporaryDirectory
import tomllib
from types import MappingProxyType
from typing import Self

from expression.extra.result import catch
import msgspec
import psutil

from rasm.blender_host.archive import InstalledOrigins
from rasm.blender_host.bench.cycles_log import merge_metrics, parse_cycles_log

# --- [TYPES] ----------------------------------------------------------------------------


class RunMode(StrEnum):
    """Execution mode selecting Blender windowing and default marker filters."""

    HEADLESS = "headless"
    UI = "ui"
    BENCH = "bench"
    VIEWPORT = "viewport"


class GpuBackend(StrEnum):
    """Explicit Blender GPU backend override."""

    METAL = "metal"
    VULKAN = "vulkan"
    OPENGL = "opengl"


# --- [CONSTANTS] ------------------------------------------------------------------------

_BOOTSTRAP = Path(__file__).with_name("bootstrap.py")
_INSTALL_FAILURE = re.compile(r"^(?:(?:[0-9:.]+ +[\w.-]+ +\| +)?(?:ERROR|FATAL)\b|\w*Error:|Traceback \(most recent call last\):|Exception in )", re.MULTILINE)
_SEVERITY_FAULT = re.compile(r'"severity_number"\s*:\s*(?:1[7-9]|2[0-4])\b')
_BASE_FLAGS = ("--offline-mode", "--factory-startup", "-noaudio", "--python-exit-code", "1")
_STRIPPED_ENV_KEYS = frozenset({"VIRTUAL_ENV", "__PYVENV_LAUNCHER__"})
_STRIPPED_ENV_PREFIXES = ("BLENDER_", "PYTHON")
_BENCH_PINNED_ENV: Mapping[str, str] = MappingProxyType({"PYTHONHASHSEED": "0", "VECLIB_MAXIMUM_THREADS": "1", "OMP_NUM_THREADS": "1", "OPENBLAS_NUM_THREADS": "1", "OIIO_THREADS": "1"})

# --- [MODELS] ---------------------------------------------------------------------------


class BlenderProfile(msgspec.Struct, frozen=True, kw_only=True):
    """Isolated temporary Blender resource profile and sanitized environment."""

    root: Path
    resources: Path
    system_extensions: Path
    environment: Mapping[str, str]

    @classmethod
    def create(cls, directory: Path, /, *, extra_env: Mapping[str, str] = MappingProxyType({})) -> Self:
        """Initializes an isolated Blender profile directory tree and clean child environment."""
        root = directory.resolve()
        resources = root / "user"
        system = root / "system-extensions"
        (resources / "config").mkdir(parents=True, exist_ok=True)
        (resources / "extensions" / "user_default").mkdir(parents=True, exist_ok=True)
        system.mkdir(parents=True, exist_ok=True)
        environment = {
            **{key: value for key, value in os.environ.items() if not key.startswith(_STRIPPED_ENV_PREFIXES) and key not in _STRIPPED_ENV_KEYS},
            "BLENDER_USER_RESOURCES": str(resources),
            "BLENDER_SYSTEM_EXTENSIONS": str(system),
            "TMPDIR": str(root),
            "TMP": str(root),
            "TEMP": str(root),
            **extra_env,
        }
        return cls(root=root, resources=resources, system_extensions=system, environment=environment)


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
    interval_max_phys_footprint_bytes: int | None = None
    instructions: int | None = None
    pcore_ratio: float | None = None
    energy_nj: int | None = None


class SessionOptions(msgspec.Struct, frozen=True, kw_only=True):
    """Configuration for a single-session in-Blender pytest invocation."""

    pytest_args: tuple[str, ...]
    archive: Path | None = None
    artifacts: Path | None = None
    mode: RunMode = RunMode.HEADLESS
    gpu_backend: GpuBackend | None = None
    blender_bin: str | None = None
    expected_build: str | None = None
    timeout: int = 300
    debug_cycles: bool = False
    config_file: Path | None = None


class SessionResult(msgspec.Struct, frozen=True, kw_only=True):
    """Completed in-Blender pytest session result, verdict, and collected fault diagnostics."""

    exit_code: int
    artifacts: Path
    verdict: SessionVerdict | None
    profile_faults: tuple[str, ...]


# --- [OPERATIONS] -----------------------------------------------------------------------


def _discover_site_paths() -> tuple[str, ...]:
    candidates = (str(Path(__file__).resolve().parents[2]), *(location for name in ("purelib", "platlib") if (location := sysconfig.get_path(name))), *site.getsitepackages())
    return tuple(dict.fromkeys(str(resolved) for raw in candidates if (resolved := Path(raw).resolve()).is_dir()))


def _pytest_config_path(explicit: Path | None, /) -> Path | None:
    if explicit is not None:
        return explicit.resolve()
    origins = (Path.cwd(), Path(__file__).resolve().parent)
    candidates = (folder / "pyproject.toml" for origin in origins for folder in (origin, *origin.parents))
    return next((candidate for candidate in candidates if candidate.is_file() and "pytest" in tomllib.loads(candidate.read_text(encoding="utf-8")).get("tool", {})), None)


def _configured_pytest_args(options: SessionOptions, /) -> tuple[str, ...]:
    args = default_pytest_args(options.mode, options.pytest_args)
    if any(arg == "-c" or (arg.startswith("-c") and not arg.startswith("--")) or arg == "--config-file" or arg.startswith("--config-file=") for arg in options.pytest_args):
        return args
    config = _pytest_config_path(options.config_file)
    return args if config is None else ("-c", str(config), *args)


def mode_flags(mode: RunMode, gpu_backend: GpuBackend | None, *, debug_cycles: bool) -> tuple[str, ...]:
    """Returns the Blender CLI windowing, GPU backend, and Cycles debug flags for `mode`."""
    match mode:
        case RunMode.HEADLESS | RunMode.BENCH:
            window = ("--background",)
        case RunMode.UI:
            window = ("--enable-event-simulate", "--no-window-focus")
        case RunMode.VIEWPORT:
            window = ("--no-window-focus",)
    gpu = ("--gpu-backend", gpu_backend.value) if gpu_backend is not None else ()
    cycles = ("--debug-cycles", "--verbose", "2") if debug_cycles else ()
    return (*window, *gpu, *cycles)


def default_pytest_args(mode: RunMode, pytest_args: tuple[str, ...], /) -> tuple[str, ...]:
    """Prepends default marker or discovery filters for `mode` unless caller supplied `-m`."""
    if any(arg == "-m" or arg.startswith("-m") for arg in pytest_args):
        return pytest_args
    match mode:
        case RunMode.HEADLESS:
            return ("-m", "not blender_ui", *pytest_args)
        case RunMode.UI:
            return ("-m", "blender_ui", *pytest_args)
        case RunMode.BENCH | RunMode.VIEWPORT:
            return ("-o", "python_files=bench_*.py", *pytest_args)


def _terminate_tree(pid: int, /) -> tuple[list[psutil.Process], str | None]:
    terminated: list[psutil.Process] = []

    def _stop(held: psutil.Process) -> None:
        try:
            held.suspend()
            try:
                for child in held.children():
                    _stop(child)
            finally:
                held.kill()
                terminated.append(held)
        except psutil.NoSuchProcess:
            return

    try:
        _stop(psutil.Process(pid))
    except psutil.NoSuchProcess as exited:
        return terminated, f"Blender exited before its process tree could be inspected: {exited}"
    return terminated, None


def _run_process(arguments: Sequence[str], cwd: Path, environment: Mapping[str, str], log: Path, timeout: int, *, echo: bool = False) -> int:
    with log.open("wb") as stream, subprocess.Popen(arguments, cwd=cwd, env=environment, stdin=subprocess.DEVNULL, stdout=stream, stderr=subprocess.STDOUT) as command:
        try:
            status = command.wait(timeout=timeout)
        except BaseException as failure:
            failure.add_note(f"Blender process log: {log}")
            terminated, note = _terminate_tree(command.pid)
            if note is not None:
                failure.add_note(note)
            command.kill()
            command.wait()
            _, still_running = psutil.wait_procs(terminated, timeout=5)
            if still_running:
                failure.add_note(f"Blender descendants still visible after termination: {still_running}")
            raise
    if echo:
        sys.stdout.write(log.read_text(encoding="utf-8", errors="replace"))
        sys.stdout.flush()
    return status


def collect_profile_faults(profile: Path, artifacts: Path) -> tuple[str, ...]:
    """Copies profile `.log` and `.crash.txt` files into `artifacts/profile-logs` and returns every crash or severity >= 17 log record."""
    logs = artifacts / "profile-logs"
    for log_file in (*profile.rglob("*.log"), *profile.rglob("*.crash.txt")):
        destination = logs / log_file.relative_to(profile)
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(log_file, destination)
    if not logs.is_dir():
        return ()
    crashes = tuple(str(crash) for crash in sorted(logs.rglob("*.crash.txt")))
    severe = tuple(f"{log_file}: {line}" for log_file in sorted(logs.rglob("*.log")) for line in log_file.read_text(encoding="utf-8", errors="replace").splitlines() if _SEVERITY_FAULT.search(line))
    return (*crashes, *severe)


def _resolve_blender(explicit: str | None, /) -> Path:
    requested = explicit or os.environ.get("BLENDER_BIN") or "blender"
    found = shutil.which(requested)
    if found is None:
        raise FileNotFoundError(f"Blender executable not found: {requested!r} (set --blender-bin or BLENDER_BIN)")
    return Path(found).resolve()


def _read_verdict(verdict_path: Path, /) -> SessionVerdict | None:
    return catch(verdict_path.read_bytes, exception=OSError)().map(lambda raw: msgspec.json.decode(raw, type=SessionVerdict)).to_option().to_optional()


def _bootstrap_argv(
    *, site_paths: tuple[str, ...], expected_build: str | None, archive: Path | None, artifacts: Path, verdict_path: Path, mode: RunMode, gpu_backend: GpuBackend | None, pytest_args: tuple[str, ...]
) -> tuple[str, ...]:
    return (
        "--artifacts",
        str(artifacts),
        "--verdict",
        str(verdict_path),
        "--mode",
        mode.value,
        *(token for entry in site_paths for token in ("--site-path", entry)),
        *(("--expected-build", expected_build) if expected_build is not None else ()),
        *(("--archive", str(archive)) if archive is not None else ()),
        *(("--gpu-backend", gpu_backend.value) if gpu_backend is not None else ()),
        "--",
        *pytest_args,
    )


def _record_cycles_metrics(blender_log: Path, artifacts: Path) -> None:
    merge_metrics(artifacts, "cycles_log", parse_cycles_log(blender_log.read_text(encoding="utf-8", errors="replace")))


def run_blender_pytest(options: SessionOptions, /, *, echo: bool = True) -> SessionResult:
    """Creates one isolated Blender profile, installs the optional extension archive once, and runs native pytest inside Blender."""
    binary = _resolve_blender(options.blender_bin)
    expected_build = options.expected_build if options.expected_build is not None else (os.environ.get("BLENDER_BUILD_HASH") or None)
    extra_env = _BENCH_PINNED_ENV if options.mode in {RunMode.BENCH, RunMode.VIEWPORT} else MappingProxyType({})

    with TemporaryDirectory(prefix="rasm-blender-pytest-") as temporary:
        profile = BlenderProfile.create(Path(temporary), extra_env=extra_env)
        artifacts = options.artifacts.resolve() if options.artifacts is not None else (profile.root / "artifacts")
        artifacts.mkdir(parents=True, exist_ok=True)
        copied_archive: Path | None = None

        try:
            if options.archive is not None:
                source_archive = options.archive.resolve()
                copied_archive = Path(shutil.copyfile(source_archive, profile.root / source_archive.name))
                install_log = artifacts / "install.log"
                install_status = _run_process(
                    (str(binary), "--offline-mode", "--factory-startup", "-noaudio", "--command", "extension", "install-file", "--repo", "user_default", str(copied_archive)),
                    profile.root,
                    profile.environment,
                    install_log,
                    timeout=120,
                )
                install_output = install_log.read_text(encoding="utf-8", errors="replace")
                if install_status != 0 or _INSTALL_FAILURE.search(install_output):
                    raise RuntimeError(f"Blender extension install failed (exit {install_status}): {install_log}\n{install_output[-8000:]}")

            verdict_path = artifacts / "session-exit.json"
            bootstrap_args = _bootstrap_argv(
                site_paths=_discover_site_paths(),
                expected_build=expected_build,
                archive=copied_archive,
                artifacts=artifacts,
                verdict_path=verdict_path,
                mode=options.mode,
                gpu_backend=options.gpu_backend,
                pytest_args=_configured_pytest_args(options),
            )
            command = (str(binary), *_BASE_FLAGS, *mode_flags(options.mode, options.gpu_backend, debug_cycles=options.debug_cycles), "--python", str(_BOOTSTRAP), "--", *bootstrap_args)
            blender_log = artifacts / "blender.log"
            process_status = _run_process(command, profile.root, profile.environment, blender_log, timeout=options.timeout, echo=echo)
            verdict = _read_verdict(verdict_path)
            _record_cycles_metrics(blender_log, artifacts)
        finally:
            profile_faults = collect_profile_faults(profile.root, artifacts)

        match verdict, process_status, bool(profile_faults):
            case _, status, _ if status != 0:
                exit_code = status
            case None, _, _:
                exit_code = 1
            case SessionVerdict(exit_code=code), _, True:
                exit_code = code if code != 0 else 1
            case SessionVerdict(exit_code=code), _, False:
                exit_code = code
        return SessionResult(exit_code=exit_code, artifacts=artifacts, verdict=verdict, profile_faults=profile_faults)


# --- [COMPOSITION] ----------------------------------------------------------------------


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="rasm-blender-pytest", description="Run native pytest suites inside one isolated Blender session.")
    parser.add_argument("--archive", type=Path, default=None, help="Packed Blender extension .zip archive installed once for the session.")
    parser.add_argument("--artifacts", type=Path, default=None, help="Directory for session logs, verdict JSON, and failure evidence.")
    parser.add_argument("--mode", type=RunMode, choices=tuple(RunMode), default=RunMode.HEADLESS, help="Host execution mode (default: headless).")
    parser.add_argument("--gpu-backend", type=GpuBackend, choices=tuple(GpuBackend), default=None, help="GPU backend override passed to Blender.")
    parser.add_argument("--blender-bin", default=None, help="Blender executable path or name (default: BLENDER_BIN or blender on PATH).")
    parser.add_argument("--expected-build", default=None, help="Expected Blender build hash (default: BLENDER_BUILD_HASH when set).")
    parser.add_argument("--timeout", type=int, default=None, help="Session timeout in seconds (default: 300 for tests, 600 for bench/viewport).")
    parser.add_argument("--config-file", type=Path, default=None, help="Pytest configuration file (defaults to the enclosing project configuration).")
    parser.add_argument("--debug-cycles", action="store_true", help="Pass --debug-cycles --verbose 2 to Blender.")
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    """CLI entry point for `rasm-blender-pytest`; unknown arguments forward directly to pytest inside Blender."""
    parser = _build_parser()
    parsed, remainder = parser.parse_known_args(argv)
    pytest_args = tuple(remainder[1:] if remainder and remainder[0] == "--" else remainder)
    timeout = parsed.timeout if parsed.timeout is not None else (600 if parsed.mode in {RunMode.BENCH, RunMode.VIEWPORT} else 300)
    options = SessionOptions(
        pytest_args=pytest_args,
        archive=parsed.archive,
        artifacts=parsed.artifacts,
        mode=parsed.mode,
        gpu_backend=parsed.gpu_backend,
        blender_bin=parsed.blender_bin,
        expected_build=parsed.expected_build,
        timeout=timeout,
        debug_cycles=parsed.debug_cycles,
        config_file=parsed.config_file,
    )
    result = run_blender_pytest(options, echo=True)
    if result.verdict is None:
        sys.stderr.write(f"Blender exited without writing session-exit.json (artifacts: {result.artifacts})\n")
    if result.profile_faults:
        sys.stderr.write("Blender profile faults detected:\n" + "\n".join(result.profile_faults) + "\n")
    return result.exit_code


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["BlenderProfile", "GpuBackend", "RunMode", "SessionOptions", "SessionResult", "SessionVerdict", "collect_profile_faults", "default_pytest_args", "main", "mode_flags", "run_blender_pytest"]
