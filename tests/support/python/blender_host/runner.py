"""Run pytest inside Blenders with user profiles of their own, from a terminal or from Python."""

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
from tempfile import mkdtemp, TemporaryDirectory
from time import monotonic
from types import MappingProxyType
from typing import Annotated

from expression.extra.result import catch
import msgspec
from opentelemetry.logs import SeverityNumber

from rasm.blender_host.bootstrap import Launch

# --- [VALUES] ---------------------------------------------------------------------------

_REPOSITORY = "user_default"
_INHERITED_LOCATIONS = frozenset({"VIRTUAL_ENV", "__PYVENV_LAUNCHER__", "XDG_CACHE_HOME", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME"})
_SHARE = "--blender-share"

# --- [TYPES] ----------------------------------------------------------------------------


class RunMode(StrEnum):
    """What a run is limited to: cases or benchmarks, those that take a window or those that take none."""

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
        """Whether the run times benchmarks."""
        return self in {RunMode.BENCH, RunMode.VIEWPORT}


class GpuBackend(StrEnum):
    """Graphics API Blender draws and composites with."""

    METAL = auto()
    OPENGL = auto()
    VULKAN = auto()


class Session(msgspec.Struct, frozen=True, kw_only=True):
    """How a run ended: a process status, 0 where every case passed and nothing else failed, each failure no case holds, and the folder of its evidence."""

    exit_code: int
    faults: tuple[str, ...] = ()
    artifacts: Path | None = None


class Ending(msgspec.Struct, frozen=True, kw_only=True):
    """How pytest ended in one Blender, which the exit status of a windowed one leaves out."""

    exit_code: int
    faults: tuple[str, ...] = ()


class Host(msgspec.Struct, frozen=True, kw_only=True):
    """What every Blender of one run starts from."""

    blender: str
    extensions: str | None
    launch: Launch
    arguments: tuple[str, ...]
    sessions: int
    gpu_backend: GpuBackend | None
    debug_cycles: bool
    timeout: int | None

    def start(
        self,
        scope: ExitStack,
        root: Path,
        folder: Path,
        arguments: Sequence[str],
        /,
        *,
        log: Path | None,
        windowed: bool,
        measured: bool = False,
        leads: bool = True,
        display: Mapping[str, str] = MappingProxyType({}),
    ) -> subprocess.Popen[bytes]:
        """Start pytest inside a new Blender, which ends with `scope`.

        Args:
            scope: Owner of the process.
            root: Folder to lay the profile out in.
            folder: Folder the session writes its evidence to.
            arguments: Arguments of pytest.
            log: File to write to, this process's own output when absent.
            windowed: Opens a window, whose input comes from the cases unless benchmarks are measured in it.
            measured: Fixes the hash seed and thread counts of a benchmark.
            leads: Ends every process Blender started with it, which a Blender started by another leaves to that one.
            display: Variables naming the display to open the window on.

        Returns:
            The process, whose output is the log's.
        """
        environment = _environment(root, measured=measured)
        if self.extensions is not None:
            shutil.copytree(self.extensions, root / "user" / "extensions", dirs_exist_ok=True)
        command = (
            self.blender,
            "--quiet",
            "--offline-mode",
            "--factory-startup",
            *(("--no-window-focus", "-noaudio") if windowed else ("--background",)),
            *(("--enable-event-simulate",) if windowed and not measured else ()),
            *(("--console-crash-handler",) if sys.platform == "win32" else ()),
            *(("--python-use-system-env",) if measured else ()),
            *(("--threads", str(max(1, (os.process_cpu_count() or 1) // self.sessions))) if self.sessions > 1 else ()),
            *(() if self.gpu_backend is None else ("--gpu-backend", self.gpu_backend, "--debug-gpu-backend-no-fallback")),
            *(("--log", "cycles,render") if self.debug_cycles else ()),
            "--python-exit-code",
            "1",
            "--python",
            str(Path(__file__).with_name("bootstrap.py")),
            "--",
            repr(asdict(self.launch)),
            "-p",
            f"{__package__}.plugin",
            f"--blender-artifacts={folder}",
            *(() if self.gpu_backend is None else ("--blender-gpu",)),
            *arguments,
        )
        return _start(scope, command, {**environment, **display}, log, leads=leads)


class _ErrorRecord(msgspec.Struct, frozen=True):
    """Line of a log file in OpenTelemetry's JSON that states an error."""

    severity_number: Annotated[int, msgspec.Meta(ge=SeverityNumber.ERROR.value)]


_error_record = catch(msgspec.json.Decoder(_ErrorRecord).decode, exception=msgspec.DecodeError)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [RUN]


def run_pytest(
    arguments: Sequence[str] = (),
    /,
    *,
    archive: Path | None = None,
    test_dependencies: bool = False,
    artifacts: Path | None = None,
    mode: RunMode | None = None,
    sessions: int = 1,
    gpu_backend: GpuBackend | None = None,
    blender_bin: str | None = None,
    timeout: int | None = None,
    debug_cycles: bool = False,
) -> Session:
    """Run pytest once inside new Blenders, whose profiles end with it.

    Cases run in Blenders apart from the one that collects and reports them, so a case that ends its Blender fails alone and the rest run in the next.
    Benchmarks run in the one Blender that reports them.

    Args:
        arguments: Arguments of pytest.
        archive: Extension to install and enable, packed or as the folder holding its manifest. `RuntimeError` states what Blender printed on refusing it.
        test_dependencies: Lends the extension this environment's packages, for one that bundles none.
        artifacts: Folder keeping logs, native stacks and the folders and scenes of failed cases, one that stays only after a failure when absent.
        mode: Cases or benchmarks to run, every case in the Blender it needs when absent.
        sessions: Blenders running cases at once.
        gpu_backend: Graphics API to start, its cases included.
        blender_bin: Blender to run, `BLENDER_BIN` or `blender` when absent.
        timeout: Seconds until the run is ended.
        debug_cycles: Logs the timings Cycles measures.

    Returns:
        How the run ended.

    Raises:
        FileNotFoundError: Where no Blender is found.
    """
    name = blender_bin or os.environ.get("BLENDER_BIN") or "blender"
    if (found := shutil.which(name)) is None:
        raise FileNotFoundError(f"No Blender at {name!r}. Name one with --blender-bin or BLENDER_BIN")

    with ExitStack() as scope:
        root = Path(scope.enter_context(TemporaryDirectory(prefix="blender-pytest-", ignore_cleanup_errors=True))).resolve()
        evidence = Path(mkdtemp(prefix="blender-evidence-")) if artifacts is None else artifacts.resolve()
        evidence.mkdir(parents=True, exist_ok=True)
        passing = scope.enter_context(ExitStack())
        if artifacts is None:
            passing.callback(shutil.rmtree, evidence, ignore_errors=True)
        shutil.rmtree(evidence / "workers", ignore_errors=True)
        installed, log, ending = (evidence / file for file in ("install.log", "blender.log", "session-exit.json"))
        for stale in (installed, log, ending):
            stale.unlink(missing_ok=True)

        blender, template = str(Path(found).resolve()), root / "installed"
        host = Host(
            blender=blender,
            extensions=None if archive is None else str(template / "user" / "extensions"),
            launch=Launch(
                site_paths=tuple(site.getsitepackages()), extension=None if archive is None else _install(blender, archive.resolve(), template, installed), test_dependencies=test_dependencies
            ),
            arguments=tuple(arguments),
            sessions=sessions,
            gpu_backend=gpu_backend,
            debug_cycles=debug_cycles,
            timeout=timeout,
        )
        measured, windowed = (mode is not None and mode.measured), mode is RunMode.VIEWPORT
        shared, profile = _SHARE in arguments, root / "main"
        main = host.start(
            scope,
            profile,
            evidence,
            (*(_measuring(profile, evidence, windowed=windowed) if measured else _dividing(host, mode)), *arguments),
            log=log if shared else None,
            windowed=windowed,
            measured=measured,
            display=open_display(scope) if windowed else {},
        )
        limit = 600 if measured and timeout is None else timeout
        try:
            session = _ended(main.wait(limit if limit is None or measured else limit + 30), ending)
        except subprocess.TimeoutExpired:
            session = Session(exit_code=1, faults=(f"Blender was ended after {limit} s",))
        if shared:
            sys.stdout.write(log.read_text(encoding="utf-8", errors="replace"))
        stack, errors = collect(profile, evidence)
        faults = (*session.faults, *filter(None, (stack,)), *errors)
        code = session.exit_code or int(bool(faults))
        if code:
            passing.pop_all()
        return Session(exit_code=code, faults=faults, artifacts=evidence if code or artifacts is not None else None)


def _ended(status: int, ending: Path, /) -> Session:
    """Read how pytest ended where Blender itself ended well."""
    match status, msgspec.json.decode(ending.read_bytes(), type=Ending) if ending.exists() else None:
        case 0, None:
            return Session(exit_code=1, faults=("Blender ended before pytest did",))
        case 0, Ending(exit_code=code, faults=faults):
            return Session(exit_code=code, faults=faults)
        case _, read:
            return Session(exit_code=status if status > 0 else 128 - status, faults=() if read is None else read.faults)


def _measuring(profile: Path, evidence: Path, /, *, windowed: bool) -> tuple[str, ...]:
    """Load the plugins that time benchmarks and leave out those that disturb a measurement."""
    return (
        *(("-p", f"{__package__}.windows") if windowed else ()),
        *("-p", f"{__package__}.benchmarks", "-p", "benchmark", "-p", "rasm.testing.bench", "-p", "no:randomly", "-p", "no:memray", "-o", "timeout=0"),
        f"--benchmark-storage={evidence}",
        f"--blender-mode={RunMode.VIEWPORT if windowed else RunMode.BENCH}",
        *case_folders(profile, evidence),
    )


def _dividing(host: Host, mode: RunMode | None, /) -> tuple[str, ...]:
    """Load the plugin that runs cases in other Blenders."""
    return ("-p", f"{__package__}.controller", f"--blender-host={msgspec.json.encode(host).decode()}", *(() if mode is None else (f"--blender-mode={mode}",)))


def case_folders(profile: Path, evidence: Path, /) -> tuple[str, ...]:
    """Keep the folders of failed cases with the evidence, and write everything else in the profile."""
    return (f"--basetemp={evidence / 'cases'}", "-o", "tmp_path_retention_policy=failed", "-o", f"cache_dir={profile / 'tmp' / 'pytest-cache'}")


# --- [PROFILE]


def _environment(root: Path, /, *, measured: bool = False) -> Mapping[str, str]:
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
        **({"PYTHONHASHSEED": "0", "PYTHONNOUSERSITE": "1", "OIIO_THREADS": "1"} if measured else {}),
    }


def _install(blender: str, source: Path, root: Path, log: Path, /) -> str:
    """Install an extension in a profile at `root`, packed first where `source` is its folder, and return the package Blender loads it as."""
    environment = _environment(root)

    def extension(*arguments: str) -> None:
        with ExitStack() as scope:
            _start(scope, (blender, "--offline-mode", "--factory-startup", "--command", "extension", *arguments), environment, log).wait(120)

    archive = root / "extension.zip" if source.is_dir() else source
    if source.is_dir():
        extension("build", "--source-dir", str(source), "--output-filepath", str(archive))
    extension("install-file", "--repo", _REPOSITORY, str(archive))
    match tuple((root / "user" / "extensions" / _REPOSITORY).glob("*/blender_manifest.toml")):
        case (manifest,):
            return f"bl_ext.{_REPOSITORY}.{manifest.parent.name}"
        case _:
            raise RuntimeError(f"Blender installed no extension from {source}\n{log.read_text(encoding='utf-8', errors='replace')}")


# --- [PROCESS]


def _start(scope: ExitStack, command: Sequence[str], environment: Mapping[str, str], log: Path | None, /, *, leads: bool = True) -> subprocess.Popen[bytes]:
    """Start a program that writes to `log` or this process's output, and end it and what it started with `scope`."""
    output = None if log is None else scope.enter_context(log.open("ab"))
    process = scope.enter_context(subprocess.Popen(command, env=environment, stdin=subprocess.DEVNULL, stdout=output, stderr=subprocess.STDOUT, start_new_session=leads))
    scope.callback(_end, process, leads=leads)
    return process


def ended_within(process: subprocess.Popen[bytes], seconds: float, /) -> int | None:
    """Wait for a program to end, and return its status where it did in time."""
    return catch(process.wait, exception=subprocess.TimeoutExpired)(seconds).to_option().to_optional()


def _end(process: subprocess.Popen[bytes], /, *, leads: bool) -> None:
    """End a program, and the processes it started where it leads them."""
    if sys.platform == "win32":
        subprocess.run(("taskkill", "/F", "/T", "/PID", str(process.pid)), capture_output=True)
    elif leads:
        catch(os.killpg, exception=OSError)(process.pid, signal.SIGKILL)
    else:
        process.kill()


def open_display(scope: ExitStack, /) -> Mapping[str, str]:
    """Return the variables of a display to open windows on, one Weston keeps in memory on a Linux machine that shows none.

    Raises:
        FileNotFoundError: Where the machine shows none and has no Weston.
        TimeoutError: Where Weston opens none.
    """
    if sys.platform != "linux" or os.environ.get("WAYLAND_DISPLAY") or os.environ.get("DISPLAY"):
        return {}
    if (weston := shutil.which("weston")) is None:
        raise FileNotFoundError("This machine shows no display for cases that take `window`. Install weston, which gives them one in memory, or leave them out with --mode headless")
    folder = Path(scope.enter_context(TemporaryDirectory(prefix="display-", ignore_cleanup_errors=True)))
    socket, settings, log = folder / "wayland", folder / "weston.ini", folder / "weston.log"
    settings.write_text("[shell]\npanel-position=none\nbackground-image=\nbackground-color=0x00000000\n", encoding="utf-8")
    variables = {"XDG_RUNTIME_DIR": str(folder), "WAYLAND_DISPLAY": socket.name}
    command = (weston, "--backend=headless", f"--socket={socket.name}", f"--config={settings}", "--width=1920", "--height=1080", "--idle-time=0")
    server = _start(scope, command, {**os.environ, "XDG_RUNTIME_DIR": str(folder)}, log, leads=False)
    deadline = monotonic() + 10
    while not socket.exists():
        if ended_within(server, 0.02) is not None or monotonic() > deadline:
            raise TimeoutError(f"Weston opened no display\n{log.read_text(encoding='utf-8', errors='replace')}")
        sleep(0.02)
    return variables


# --- [EVIDENCE]


def collect(profile: Path, folder: Path, /) -> tuple[str, tuple[str, ...]]:
    """Copy native stacks and extension logs of a profile to `folder`, and return the stacks and each error an extension logged."""
    reports, extensions = sorted((profile / "tmp").glob("*.crash.txt")), profile / "user" / "extensions"
    for source in (*reports, *extension_logs(extensions)):
        shutil.copy(source, folder)
    return "\n".join(report.read_text(encoding="utf-8", errors="replace") for report in reports), logged_errors(extensions)


def extension_logs(extensions: Path, /) -> Mapping[Path, int]:
    """Return the size of each log file extensions write below their user folder."""
    return {log: log.stat().st_size for log in sorted((extensions / ".user").rglob("*.log"))}


def logged_errors(extensions: Path, /, *, since: Mapping[Path, int] = MappingProxyType({})) -> tuple[str, ...]:
    """Return each error extensions logged past the sizes their files had."""
    return tuple(
        f"{log.name}: {line}" for log in extension_logs(extensions) for line in log.read_bytes()[since.get(log, 0) :].decode("utf-8", errors="replace").splitlines() if _error_record(line).is_ok()
    )


# --- [ENTRY_POINTS] ---------------------------------------------------------------------


def main(argv: Sequence[str] | None = None) -> int:
    """Run the command, giving pytest every argument it does not know itself."""
    parser = argparse.ArgumentParser(description="Run a pytest suite inside Blenders with user profiles of their own. Other arguments go to pytest.", allow_abbrev=False)
    parser.add_argument("--archive", type=Path, help="extension to install and enable, a .zip or the folder holding blender_manifest.toml")
    parser.add_argument("--sessions", type=int, default=1, help="Blenders running cases at once (default: 1)")
    parser.add_argument(
        "--mode", type=RunMode, choices=tuple(RunMode), help="cases without a window (headless), cases that take one (ui), or the benchmarks of each (bench, viewport) (default: every case)"
    )
    parser.add_argument("--gpu-backend", type=GpuBackend, choices=tuple(GpuBackend), help="graphics API to start, running the cases that take the GPU")
    parser.add_argument("--blender-bin", help="Blender to run (default: BLENDER_BIN, else blender on PATH)")
    parser.add_argument("--artifacts", type=Path, help="folder keeping logs, native stacks and the folders of failed cases (default: a temporary one, kept after a failure)")
    parser.add_argument("--timeout", type=int, help="seconds until the run is ended (default: 600 for benchmarks, none for cases, which have limits of their own)")
    parser.add_argument("--test-dependencies", action="store_true", help="make this environment importable before the extension loads, for one that bundles nothing")
    parser.add_argument("--debug-cycles", action="store_true", help="log the timings Cycles measures")
    options, forwarded = parser.parse_known_args(argv)
    signal.signal(signal.SIGTERM, lambda number, _frame: sys.exit(128 + number))
    try:
        session = run_pytest(forwarded[1:] if forwarded[:1] == ["--"] else forwarded, **vars(options))
    except (OSError, RuntimeError) as refusal:
        parser.exit(1, f"{refusal}\n")
    sys.stderr.writelines(f"{line}\n" for line in (*session.faults, *(() if session.artifacts is None or not session.exit_code else (f"Logs, scenes and native stacks: {session.artifacts}",))))
    return session.exit_code


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["GpuBackend", "RunMode", "Session", "main", "run_pytest"]
