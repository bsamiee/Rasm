"""Outer CLI launcher (`rasm-blender-pytest`): creates one isolated Blender profile, installs the archive once, and runs native pytest inside Blender."""

import argparse
from collections.abc import Generator, Mapping, Sequence
from contextlib import closing, contextmanager, ExitStack
import ctypes
from dataclasses import asdict
from enum import auto, StrEnum
from functools import partial
from itertools import chain, pairwise
import os
from pathlib import Path
import re
import select
from selectors import DefaultSelector, EVENT_READ
import shutil
import signal
import site
import subprocess
import sys
import sysconfig
from tempfile import mkdtemp, TemporaryDirectory
from threading import current_thread, main_thread
from time import perf_counter_ns
from types import FrameType, MappingProxyType
from typing import Annotated

from expression import Error, Ok
from expression.collections import seq
from expression.extra.result import catch
import msgspec
from opentelemetry.logs import SeverityNumber
import psutil

from rasm.blender_host.archive import InstalledOrigins, read_manifest
from rasm.blender_host.bootstrap import Bootstrap

# --- [TYPES] ----------------------------------------------------------------------------


class RunMode(StrEnum):
    """Execution mode selecting Blender windowing, measurement, and the session deadline."""

    HEADLESS = auto()
    UI = auto()
    BENCH = auto()
    VIEWPORT = auto()

    @property
    def windowed(self) -> bool:
        """Whether to launch Blender with a window."""
        return self in {RunMode.UI, RunMode.VIEWPORT}

    @property
    def measured(self) -> bool:
        """Whether the session measures, pinning its environment and loading the benchmark plugins."""
        return self in {RunMode.BENCH, RunMode.VIEWPORT}

    @property
    def window(self) -> tuple[str, ...]:
        """Blender startup arguments for this mode's window and audio."""
        if not self.windowed:
            return ("--background",)
        simulation = ("--enable-event-simulate",) if self is RunMode.UI else ()
        return (*simulation, "--no-window-focus", "-noaudio")

    @property
    def deadline(self) -> int:
        """Seconds a session of this mode runs before its process tree is stopped, doubled for measured modes."""
        return 600 if self.measured else 300


class GpuBackend(StrEnum):
    """Explicit Blender GPU backend override."""

    METAL = auto()
    VULKAN = auto()
    OPENGL = auto()


# --- [CONSTANTS] ------------------------------------------------------------------------

_BOOTSTRAP = Path(__file__).with_name("bootstrap.py")
_ARCHIVE_REPOSITORY = "user_default"
_INSTALL_FAILURE = re.compile(r"^(?:(?:[0-9:.]+ +[\w.-]+ +\| +)?(?:ERROR|FATAL)\b|\w*Error:|Traceback \(most recent call last\):|Exception in )", re.MULTILINE)
_INSTALL_DIAGNOSTIC_LIMIT = 8192
_TERMINATION_TIMEOUT = 5
_STRIPPED_ENV_KEYS = frozenset({"VIRTUAL_ENV", "__PYVENV_LAUNCHER__", "XDG_CACHE_HOME", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME"})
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

    exit_code: Annotated[int, msgspec.Meta(ge=0, le=255)]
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
    python_version: str | None = None
    python_abi: str | None = None
    blender_cache_directory: str | None = None
    install_seconds: float | None = None
    startup_seconds: float | None = None
    setup_seconds: float | None = None
    pytest_seconds: float | None = None


class SessionResult(msgspec.Struct, frozen=True, kw_only=True):
    """Completed in-Blender pytest session result, verdict, and collected fault diagnostics."""

    exit_code: int
    artifacts: Path | None
    verdict: SessionVerdict | None
    profile_faults: tuple[str, ...]
    verdict_fault: str | None = None


_SESSION_VERDICT = msgspec.json.Decoder(SessionVerdict)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _profile_environment(root: Path, /) -> Mapping[str, str]:
    """Creates a Blender profile and its separate home, config and scratch environment."""
    resources, system, scratch = root / "user", root / "system-extensions", root / "tmp"
    windows_profile = {"APPDATA": root / "AppData" / "Roaming", "LOCALAPPDATA": root / "AppData" / "Local"} if os.name == "nt" else {}
    seq.iter(partial(Path.mkdir, parents=True, exist_ok=True))((resources / "config", resources / "extensions" / _ARCHIVE_REPOSITORY, system, scratch, *windows_profile.values()))
    return {
        **{key: value for key, value in os.environ.items() if not key.startswith(("BLENDER_", "PYTHON", "PYTEST_")) and key not in _STRIPPED_ENV_KEYS},
        "BLENDER_USER_RESOURCES": str(resources),
        "BLENDER_SYSTEM_EXTENSIONS": str(system),
        "HOME": str(root),
        **dict.fromkeys(("TMPDIR", "TMP", "TEMP"), str(scratch)),
        **({"USERPROFILE": str(root), "HOMEDRIVE": root.drive, "HOMEPATH": root.root + str(root.relative_to(root.anchor))} if windows_profile else {}),
        **{key: str(path) for key, path in windows_profile.items()},
    }


def _stop_group(command: subprocess.Popen[bytes], /) -> None:
    if sys.platform != "win32" and command.returncode is None:
        catch(os.killpg, exception=ProcessLookupError)(command.pid, signal.SIGKILL)


def _wait_process(command: subprocess.Popen[bytes], timeout: int, /) -> int:
    match sys.platform:
        case "linux":
            with ExitStack() as waiting:
                descriptor = os.pidfd_open(command.pid)
                waiting.callback(os.close, descriptor)
                selector = waiting.enter_context(DefaultSelector())
                selector.register(descriptor, EVENT_READ)
                ready = bool(selector.select(timeout))
        case "darwin":
            with closing(select.kqueue()) as queue:
                exit_event = select.kevent(command.pid, filter=select.KQ_FILTER_PROC, flags=select.KQ_EV_ADD | select.KQ_EV_ONESHOT, fflags=select.KQ_NOTE_EXIT)
                try:
                    ready = bool(queue.control([exit_event], 1, timeout))
                except ProcessLookupError:
                    ready = True
        case "win32":
            kernel = ctypes.WinDLL("kernel32", use_last_error=True)
            kernel.CreateJobObjectW.restype = ctypes.c_void_p
            kernel.OpenProcess.restype = ctypes.c_void_p
            with ExitStack() as handles:
                process_set_quota, process_terminate = 0x0100, 0x0001
                child_handle = kernel.OpenProcess(process_set_quota | process_terminate, 0, command.pid)
                if child_handle is None:
                    raise ctypes.WinError(ctypes.get_last_error())
                child = ctypes.c_void_p(child_handle)
                handles.callback(kernel.CloseHandle, child)
                job_handle = kernel.CreateJobObjectW(None, None)
                if job_handle is None:
                    raise ctypes.WinError(ctypes.get_last_error())
                job = ctypes.c_void_p(job_handle)
                handles.callback(kernel.CloseHandle, job)
                if not kernel.AssignProcessToJobObject(job, child):
                    raise ctypes.WinError(ctypes.get_last_error())
                failure: BaseException | None = None
                try:
                    psutil.Process(command.pid).resume()
                    return command.wait(timeout=timeout)
                except BaseException as interrupted:
                    failure = interrupted
                    raise
                finally:
                    if not kernel.TerminateJobObject(job, 1):
                        cleanup = ctypes.WinError(ctypes.get_last_error())
                        if failure is None:
                            raise cleanup
                        failure.add_note(f"Could not stop Blender job: {cleanup}")
        case _:
            return command.wait(timeout=timeout)
    match ready:
        case False:
            raise subprocess.TimeoutExpired(command.args, timeout)
        case True:
            try:
                _stop_group(command)
            except PermissionError:
                if (status := command.poll()) is not None:
                    return status
                raise
            return command.wait(timeout=_TERMINATION_TIMEOUT)


def _echo_log(log: Path, /) -> None:
    try:
        with log.open(encoding="utf-8", errors="replace") as source:
            shutil.copyfileobj(source, sys.stdout)
            sys.stdout.flush()
    except BrokenPipeError:
        return


def _run_process(arguments: Sequence[str], cwd: Path, environment: Mapping[str, str], log: Path, timeout: int, *, echo: bool = False) -> int:
    create_suspended = 0x00000004 if sys.platform == "win32" else 0
    with log.open("wb") as stream:
        command = subprocess.Popen(
            arguments, cwd=cwd, env=environment, stdin=subprocess.DEVNULL, stdout=stream, stderr=subprocess.STDOUT, start_new_session=os.name == "posix", creationflags=create_suspended
        )
    try:
        status = _wait_process(command, timeout)
    except BaseException as failure:
        failure.add_note(f"Blender process log: {log}")
        try:
            if os.name == "posix" and not isinstance(failure, ChildProcessError):
                _stop_group(command)
        except OSError as cleanup_failure:
            failure.add_note(f"Could not stop Blender process tree: {cleanup_failure}")
        try:
            command.kill()
            command.wait(timeout=_TERMINATION_TIMEOUT)
        except (OSError, subprocess.TimeoutExpired) as cleanup_failure:
            failure.add_note(f"Could not stop Blender process {command.pid}: {cleanup_failure}")
        if echo:
            try:
                _echo_log(log)
            except (OSError, UnicodeError) as echo_failure:
                failure.add_note(f"Could not display Blender process log: {echo_failure}")
        raise
    if echo:
        _echo_log(log)
    return status


def collect_profile_faults(profile: Path, artifacts: Path) -> tuple[str, ...]:
    """Replaces collected profile logs and crash reports, returning crash paths and numbered error and fatal records."""
    profile = profile.resolve()
    artifacts = artifacts.resolve()
    evidence = artifacts / "profile-logs"
    excluded = {artifacts, evidence}
    if profile.is_relative_to(evidence):
        raise ValueError(f"Blender profile {profile} overlaps its evidence directory {evidence}")

    try:
        match evidence.is_symlink():
            case True:
                evidence.unlink()
            case False:
                catch(shutil.rmtree, exception=FileNotFoundError)(evidence)
    except OSError as failure:
        return (f"Could not replace Blender profile evidence at {evidence}: {failure}",)

    def collected(entry: os.DirEntry[str], /) -> tuple[str, ...]:
        source = Path(entry.path)
        if source in excluded:
            return ()
        try:
            if entry.is_dir(follow_symlinks=False):
                return () if source.is_junction() else scanned(source)
            if not source.name.endswith((".log", ".crash.txt")) or not entry.is_file(follow_symlinks=False):
                return ()
            destination = evidence / source.relative_to(profile)
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(source, destination)
            if source.name.endswith(".crash.txt"):
                return (str(destination),)
            with destination.open(encoding="utf-8", errors="replace") as copied:
                return tuple(
                    f"{destination}:{number}: {line.rstrip()}"
                    for number, line in enumerate(copied, start=1)
                    if _LOG_RECORD(line).to_option().filter(lambda record: record.severity_number >= SeverityNumber.ERROR).is_some()
                )
        except OSError as failure:
            return (f"Could not collect Blender profile evidence from {source}: {failure}",)

    def scanned(directory: Path, /) -> tuple[str, ...]:
        try:
            with os.scandir(directory) as entries:
                ordered = sorted(entries, key=lambda entry: entry.name)
            return tuple(fault for entry in ordered for fault in collected(entry))
        except OSError as failure:
            return (f"Could not scan Blender profile directory {directory}: {failure}",)

    return scanned(profile)


def _read_verdict(path: Path, /) -> tuple[SessionVerdict | None, str | None]:
    try:
        return _SESSION_VERDICT.decode(path.read_bytes()), None
    except FileNotFoundError:
        return None, f"Blender exited without writing {path.name}"
    except (OSError, msgspec.DecodeError) as failure:
        return None, f"Could not read Blender verdict {path}: {failure}"


def _install_archive(source: Path, profile: Path, log: Path, environment: Mapping[str, str], startup: tuple[str, ...], /) -> tuple[str, str, str]:
    copied = Path(shutil.copyfile(source, profile / source.name))
    status = _run_process((*startup, "--command", "extension", "install-file", "--repo", _ARCHIVE_REPOSITORY, str(copied)), profile, environment, log, timeout=120)
    with log.open(encoding="utf-8", errors="replace") as output:
        chunks = iter(partial(output.readline, _INSTALL_DIAGNOSTIC_LIMIT), "")
        failure = next((line.rstrip() for previous, line in pairwise(chain(("\n",), chunks)) if previous.endswith("\n") and _INSTALL_FAILURE.match(line)), None)
    if status != 0 or failure is not None:
        with log.open("rb") as output:
            output.seek(max(output.seek(0, os.SEEK_END) - _INSTALL_DIAGNOSTIC_LIMIT, 0))
            tail = output.read(_INSTALL_DIAGNOSTIC_LIMIT).decode("utf-8", errors="replace").rstrip()
        detail = "\n".join(filter(None, (failure if failure is not None and failure not in tail else None, tail)))
        raise RuntimeError(f"Blender extension install failed (exit {status}): {log}\n{detail}")
    match read_manifest(copied):
        case Ok(manifest):
            return str(copied), _ARCHIVE_REPOSITORY, manifest.id
        case Error(faults):
            raise RuntimeError("\n".join(fault.message for fault in faults))


def extension_environment(profile: Path, archive: Path, blender_bin: str, /) -> Mapping[str, str]:
    """Install an extension in a separate profile for processes that modify add-on preferences."""
    environment = _profile_environment(profile)
    _install_archive(archive, profile, profile / "install.log", environment, (blender_bin, "--offline-mode", "--factory-startup"))
    return environment


def run_blender_pytest(
    pytest_args: Sequence[str] = (),
    /,
    *,
    archive: Path | None = None,
    test_dependencies: bool = False,
    artifacts: Path | None = None,
    mode: RunMode = RunMode.HEADLESS,
    gpu_backend: GpuBackend | None = None,
    blender_bin: str | None = None,
    expected_build: str | None = None,
    timeout: int | None = None,
    debug_cycles: bool = False,
    echo: bool = True,
) -> SessionResult:
    """Creates one isolated Blender profile, installs the optional extension archive once, and runs native pytest inside Blender."""
    deadline = mode.deadline if timeout is None else timeout
    if deadline <= 0:
        raise ValueError(f"Blender session timeout must be positive, got {deadline}")
    requested = blender_bin or os.environ.get("BLENDER_BIN") or "blender"
    match shutil.which(requested):
        case None:
            raise FileNotFoundError(f"Blender executable not found: {requested!r} (set --blender-bin or BLENDER_BIN)")
        case found:
            binary = Path(found).resolve()
    expected = expected_build if expected_build is not None else (os.environ.get("BLENDER_BUILD_HASH") or None)
    startup = (str(binary), "--offline-mode", "--factory-startup")
    gpu = ("--gpu-backend", gpu_backend.value) if gpu_backend is not None else ()
    cycles = ("--log", "cycles,render") if debug_cycles else ()
    site_candidates = (*(location for name in ("purelib", "platlib") if (location := sysconfig.get_path(name))), *site.getsitepackages())
    site_paths = tuple(dict.fromkeys(str(resolved) for raw in site_candidates if (resolved := Path(raw).resolve()).is_dir()))

    with TemporaryDirectory(prefix="blender-pytest-") as temporary:
        profile = Path(temporary).resolve()
        isolated = _profile_environment(profile)
        environment = {**isolated, **_BENCH_PINNED_ENV} if mode.measured else isolated
        artifact_dir = artifacts.resolve() if artifacts is not None else Path(mkdtemp(prefix="rasm-blender-evidence-"))
        artifact_dir.mkdir(parents=True, exist_ok=True)
        try:
            verdict_path = artifact_dir / "session-exit.json"
            seq.iter(partial(Path.unlink, missing_ok=True))((verdict_path, artifact_dir / "metrics.json", artifact_dir / "install.log", artifact_dir / "blender.log"))
            install_started = perf_counter_ns()
            installation = _install_archive(archive.resolve(), profile, artifact_dir / "install.log", environment, startup) if archive is not None else None
            launched = perf_counter_ns()
            bootstrap = Bootstrap(
                artifacts=str(artifact_dir),
                mode=mode.value,
                launch_ns=launched,
                site_paths=site_paths,
                installation=installation,
                install_ns=launched - install_started if installation is not None else None,
                expected_build=expected,
                test_dependencies=test_dependencies,
                gpu_backend=gpu_backend.value if gpu_backend is not None else None,
            )
            command = (
                *startup,
                "--console-crash-handler",
                "--python-exit-code",
                "1",
                *mode.window,
                *(("--python-use-system-env",) if mode.measured else ()),
                *gpu,
                *(("--debug-gpu-backend-no-fallback",) if gpu else ()),
                *cycles,
                "--python",
                str(_BOOTSTRAP),
                "--",
                repr(asdict(bootstrap)),
                *pytest_args,
            )
            process_status = _run_process(command, Path.cwd(), environment, artifact_dir / "blender.log", timeout=deadline, echo=echo)
            verdict, verdict_fault = _read_verdict(verdict_path)
        except BaseException as failure:
            failure.add_note(f"Blender test artifacts: {artifact_dir}")
            try:
                seq.iter(failure.add_note)(collect_profile_faults(profile, artifact_dir))
            except OSError as evidence_failure:
                failure.add_note(f"Could not scan Blender profile {profile}: {evidence_failure}")
            raise

        profile_faults = collect_profile_faults(profile, artifact_dir)
        exit_code = process_status or (verdict.exit_code if verdict is not None else 1) or int(bool(profile_faults))
        remove_artifacts = artifacts is None and exit_code == 0
        if remove_artifacts:
            shutil.rmtree(artifact_dir)
        return SessionResult(exit_code=exit_code, artifacts=None if remove_artifacts else artifact_dir, verdict=verdict, profile_faults=profile_faults, verdict_fault=verdict_fault)


# --- [COMPOSITION] ----------------------------------------------------------------------


@contextmanager
def _cli_sigterm() -> Generator[None]:
    def terminated(signum: int, _frame: FrameType | None) -> None:
        raise SystemExit(128 + signum)

    if current_thread() is not main_thread():
        yield
        return
    previous = signal.signal(signal.SIGTERM, terminated)
    try:
        yield
    finally:
        signal.signal(signal.SIGTERM, previous)


def main(argv: Sequence[str] | None = None) -> int:
    """CLI entry point for `rasm-blender-pytest`; unknown arguments forward directly to pytest inside Blender."""
    parser = argparse.ArgumentParser(prog="rasm-blender-pytest", description="Run native pytest suites inside one isolated Blender session.", allow_abbrev=False)
    parser.add_argument("--archive", type=Path, default=None, help="Packed Blender extension .zip archive installed once for the session.")
    parser.add_argument("--test-dependencies", action="store_true", help="Expose the test environment before enabling a probe extension.")
    parser.add_argument("--artifacts", type=Path, default=None, help="Directory for session logs, verdict JSON, and failure evidence.")
    parser.add_argument("--mode", type=RunMode, choices=tuple(RunMode), default=RunMode.HEADLESS, help="Host execution mode (default: headless).")
    parser.add_argument("--gpu-backend", type=GpuBackend, choices=tuple(GpuBackend), default=None, help="GPU backend override passed to Blender.")
    parser.add_argument("--blender-bin", default=None, help="Blender executable path or name (default: BLENDER_BIN or blender on PATH).")
    parser.add_argument("--expected-build", default=None, help="Expected Blender build hash (default: BLENDER_BUILD_HASH when set).")
    parser.add_argument("--timeout", type=int, default=None, help=f"Session timeout in seconds (default: {', '.join(f'{mode} {mode.deadline}' for mode in RunMode)}).")
    parser.add_argument("--debug-cycles", action="store_true", help="Capture Blender's Cycles timing and render progress logs.")
    parsed, remainder = parser.parse_known_args(argv)
    if parsed.timeout is not None and parsed.timeout <= 0:
        parser.error("--timeout must be positive")
    pytest_args = tuple(remainder[1:] if remainder and remainder[0] == "--" else remainder)
    with _cli_sigterm():
        result = run_blender_pytest(pytest_args, **vars(parsed))
    sys.stderr.writelines((
        *((f"{result.verdict_fault}\n",) if result.verdict_fault is not None else ()),
        *((f"Blender test artifacts: {result.artifacts}\n",) if result.exit_code else ()),
        *(("Blender profile faults detected:\n", *(f"{fault}\n" for fault in result.profile_faults)) if result.profile_faults else ()),
    ))
    return 128 - result.exit_code if result.exit_code < 0 else result.exit_code


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["GpuBackend", "RunMode", "SessionResult", "SessionVerdict", "collect_profile_faults", "extension_environment", "main", "run_blender_pytest"]
