"""Folders of a program: the platform's per-user ones, and the ones an option chooses instead."""

from pathlib import Path

from platformdirs import PlatformDirs
import pytest

from rasm.cli.folders import Folders

# --- [TESTS] ----------------------------------------------------------------------------


def test_folders_are_the_platforms_own_until_chosen(monkeypatch: pytest.MonkeyPatch) -> None:
    """Each kind is the per-user folder of the program, media lie under its cache, and a machine without a login session gives them without a warning."""
    monkeypatch.delenv("XDG_RUNTIME_DIR", raising=False)
    platform, folders = PlatformDirs("probe-tool", appauthor=False), Folders.of("probe-tool")
    assert (folders.config, folders.data, folders.cache, folders.state, folders.log, folders.image) == (
        platform.user_config_path,
        platform.user_data_path,
        platform.user_cache_path,
        platform.user_state_path,
        platform.user_log_path,
        platform.user_cache_path / "image",
    )


def test_the_output_folder_holds_what_a_run_makes_and_nothing_it_keeps() -> None:
    """Logs, images, video, and audio move into the output folder, and a chosen folder moves alone, `~` expanded in both."""
    home, usual = Path.home(), Folders.of("probe")
    moved = Folders.of("probe", output=Path("~/out"), state=Path("~/kept"))
    assert (moved.log, moved.image, moved.video, moved.audio) == tuple(home / "out" / kind for kind in ("log", "image", "video", "audio"))
    assert (moved.state, moved.cache, moved.config, moved.data) == (home / "kept", usual.cache, usual.config, usual.data)
