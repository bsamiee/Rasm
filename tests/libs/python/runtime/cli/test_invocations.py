"""CLI settings, folder resolution, invocation execution, span status, and process telemetry wiring in `rasm.cli`."""

from collections.abc import Callable
from pathlib import Path
from typing import Annotated, TypedDict

import anyio
from cyclopts import App, Parameter
from expression import Error, Ok
from expression.collections import seq
import msgspec
from opentelemetry.sdk.trace import ReadableSpan
from opentelemetry.semconv.attributes.error_attributes import ERROR_TYPE
from opentelemetry.trace import StatusCode
from platformdirs import PlatformDirs, PlatformDirsABC
import pytest
import sysexits

from rasm.cli.invocations import invoked
from rasm.cli.settings import Folder, Settings
from rasm.records.faults import Fault, Outcome, Reason
from rasm.telemetry.settings import LogSettings

# --- [VALUES] ---------------------------------------------------------------------------

pytestmark = pytest.mark.usefixtures("quiet_telemetry")

# --- [TYPES] ----------------------------------------------------------------------------


class _LogEntry(TypedDict):
    scope: str
    body: str
    attributes: dict[str, object]


_LOGS = msgspec.json.Decoder(_LogEntry)

# --- [FIXTURES] -------------------------------------------------------------------------


class _Payload(msgspec.Struct, frozen=True, kw_only=True):
    label: str
    folder: str


@pytest.fixture
def probe_app() -> App:
    """Returns a cyclopts probe app."""
    app = App(name="probe", version="2.4.0")

    @app.command
    def emit(label: str, suffix: str = "", cache: Annotated[Path, Parameter(parse=False)] = Path(), /) -> Outcome[_Payload]:
        return Ok(_Payload(label=label + suffix, folder=str(cache)))

    @app.command
    async def fetch(label: str, *, image: Annotated[Path, Parameter(parse=False)]) -> Outcome[tuple[_Payload, ...]]:
        await anyio.lowlevel.checkpoint()
        return Ok((_Payload(label=label, folder=str(image)),))

    @app.command
    def refuse() -> Outcome[int]:
        return Error((Fault(reason=Reason.UNREADABLE, subject="input", cause="missing"), Fault(reason=Reason.FAILED, subject="stage", cause="halted")))

    return app


# --- [TESTS] ----------------------------------------------------------------------------

# --- [FOLDERS]


@pytest.mark.parametrize(
    "kind,default,output",
    [
        (Folder.LOG, lambda platform: platform.user_log_path, "log"),
        (Folder.IMAGE, lambda platform: platform.user_cache_path / "image", "image"),
        (Folder.VIDEO, lambda platform: platform.user_cache_path / "video", "video"),
        (Folder.AUDIO, lambda platform: platform.user_cache_path / "audio", "audio"),
        (Folder.CACHE, lambda platform: platform.user_cache_path, None),
        (Folder.STATE, lambda platform: platform.user_state_path, None),
        (Folder.RUNTIME, lambda platform: platform.user_runtime_path, None),
    ],
)
def test_output_dir_routes_media_and_log_but_leaves_per_user_defaults(
    kind: Folder, default: Callable[[PlatformDirsABC], Path], output: str | None, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """Per-user folders default to platformdirs and only output folders reroute under an expanded output path."""
    monkeypatch.setattr(PlatformDirs, "user_runtime_dir", property(lambda platform: str(tmp_path / platform.appname)))
    tool, root = "probe-tool", Path("~/probe-out")
    expected = default(PlatformDirs(tool, appauthor=False))
    assert Settings().folder(kind, tool) == expected
    assert Settings(output_dir=root).folder(kind, tool) == (expected if output is None else root.expanduser() / output)


@pytest.mark.parametrize(
    "kind, settings",
    [
        (Folder.CACHE, Settings(output_dir=Path("/ignored"), cache_dir=Path("~/custom"))),
        (Folder.STATE, Settings(output_dir=Path("/ignored"), state_dir=Path("~/custom"))),
        (Folder.RUNTIME, Settings(output_dir=Path("/ignored"), runtime_dir=Path("~/custom"))),
    ],
)
def test_per_user_folder_overrides_expand_tilde_and_ignore_output_dir(kind: Folder, settings: Settings) -> None:
    """`cache_dir`, `state_dir`, and `runtime_dir` expand `~` and take precedence even when `output_dir` is set."""
    assert settings.folder(kind, "probe-tool") == Path("~/custom").expanduser()


# --- [INVOCATIONS]


@pytest.mark.parametrize("command,label,relative", [("emit", "alpha", "cache"), ("fetch", "beta", "out/image")])
def test_invocation_runs_sync_and_async_commands_with_injected_folders(probe_app: App, tmp_path: Path, capfd: pytest.CaptureFixture[str], command: str, label: str, relative: str) -> None:
    """Both sync and async commands receive their folder, write JSON results, and record their lifecycle span."""
    cache, output = tmp_path / "cache", tmp_path / "out"
    expected = tmp_path / relative
    settings = Settings(output_dir=output, cache_dir=cache, log=LogSettings(level="debug"))
    with invoked(probe_app, (command, label), settings) as invocation:
        with pytest.raises(SystemExit) as exited_with:
            anyio.run(invocation.run)
        span = invocation.span
    assert exited_with.value.code == 0
    captured = capfd.readouterr()
    assert not captured.err
    assert msgspec.json.Decoder(dict[str, str]).decode_lines(captured.out) == [{"label": label, "folder": str(expected)}]
    assert isinstance(span, ReadableSpan)
    assert (span.name, span.status.status_code) == (f"probe {command}", StatusCode.UNSET)
    records = _LOGS.decode_lines((output / "log" / "probe.log").read_bytes())
    assert [(record["body"], record["attributes"].get("status")) for record in records if record["scope"] == "probe"] == [("Command started", None), ("Command ended", 0)]


def test_refused_invocation_records_span_error_logs_faults_and_exits_with_sysexit(probe_app: App, tmp_path: Path, capfd: pytest.CaptureFixture[str]) -> None:
    """A refused command writes faults to stderr, logs structured refusal entries, marks the span `ERROR` with `error.type`, and exits with the first fault's code."""
    settings = Settings(output_dir=tmp_path / "out")
    with invoked(probe_app, ("refuse",), settings) as invocation:
        with pytest.raises(SystemExit) as exited_with:
            anyio.run(invocation.run)
        span = invocation.span
    assert exited_with.value.code == sysexits.EX_NOINPUT
    captured = capfd.readouterr()
    assert not captured.out
    assert captured.err.splitlines() == ["input is unreadable. missing", "stage failed. halted"]
    assert isinstance(span, ReadableSpan)
    assert span.status.status_code is StatusCode.ERROR
    assert span.status.description == "input is unreadable. missing"
    assert dict(span.attributes or {})[ERROR_TYPE] == Reason.UNREADABLE.name
    records = [record for record in _LOGS.decode_lines((tmp_path / "out" / "log" / "probe.log").read_bytes()) if record["scope"] == "probe"]
    assert [(record["body"], record["attributes"].get("reason"), record["attributes"].get("subject"), record["attributes"].get("status")) for record in records] == [
        ("Command refused", Reason.UNREADABLE.name, "input", None),
        ("Command refused", Reason.FAILED.name, "stage", None),
        ("Command ended", None, None, sysexits.EX_NOINPUT),
    ]


def test_stderr_log_target_writes_json_entries_to_stderr_without_creating_log_file(probe_app: App, tmp_path: Path, capfd: pytest.CaptureFixture[str]) -> None:
    """`log_target='stderr'` streams structured JSON entries to stderr and creates no log file on disk."""
    output = tmp_path / "out"
    output.touch()
    settings = Settings(output_dir=output, log_target="stderr")
    with invoked(probe_app, ("--unknown-token",), settings) as invocation:
        span = invocation.span
        with pytest.raises(SystemExit) as exited_with:
            invocation.ended(Ok(0))
    assert exited_with.value.code == 0
    assert isinstance(span, ReadableSpan)
    assert span.name == "probe"
    assert output.is_file()
    captured = capfd.readouterr()
    assert not captured.out
    lines = _LOGS.decode_lines(captured.err)
    assert any(line["scope"] == "probe" and line["body"] == "Command ended" and line["attributes"]["status"] == 0 for line in lines)


def test_unrecognized_log_target_and_level_warn_and_fall_back_to_file(probe_app: App, tmp_path: Path) -> None:
    """An unknown `log_target` and unknown `log.level` each emit a `'Setting unrecognized'` warning and fall back to the file target."""
    settings = Settings(output_dir=tmp_path / "out", log_target="syslog", log=LogSettings(level="bogus"))
    with invoked(probe_app, (), settings):
        pass
    records = _LOGS.decode_lines((tmp_path / "out" / "log" / "probe.log").read_bytes())
    warnings = [(record["attributes"]["variable"], record["attributes"]["value"], record["attributes"]["accepted"]) for record in records if record["body"] == "Setting unrecognized"]
    assert warnings == [("PROBE_LOG_TARGET", "syslog", "file stderr"), ("PROBE_LOG_LEVEL", "bogus", "critical exception error warn warning info debug notset")]


@pytest.mark.parametrize(
    "output,env,status,prefix",
    [
        ("not-a-dir", {}, sysexits.EX_CANTCREAT, "probe is unwritable."),
        ("out", {"OTEL_TRACES_EXPORTER": "nonexistent_exporter_xyz"}, sysexits.EX_DATAERR, "probe is invalid."),
        ("out", {"OTEL_CONFIG_FILE": "bad-otel.yaml"}, sysexits.EX_DATAERR, "probe is invalid."),
    ],
)
def test_configuration_faults_exit_with_sysexit_and_stderr(
    probe_app: App, tmp_path: Path, monkeypatch: pytest.MonkeyPatch, capfd: pytest.CaptureFixture[str], output: str, env: dict[str, str], status: int, prefix: str
) -> None:
    """An unwritable output folder and either refused OTel setting exit before command execution."""
    (tmp_path / "not-a-dir").write_text("occupied", encoding="utf-8")
    (tmp_path / "bad-otel.yaml").write_text("file_format: '0.0'\n", encoding="utf-8")
    monkeypatch.chdir(tmp_path)
    seq.iter(lambda variable: monkeypatch.setenv(variable[0], variable[1]))(env.items())
    with pytest.raises(SystemExit) as exited_with, invoked(probe_app, ("emit",), Settings(output_dir=tmp_path / output)):
        pass
    assert exited_with.value.code == status
    captured = capfd.readouterr()
    assert not captured.out
    assert captured.err.startswith(prefix)
