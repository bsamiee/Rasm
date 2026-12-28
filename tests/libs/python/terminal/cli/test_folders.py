"""Folders of a program: the platform's per-user ones, and the ones an option chooses instead."""

from pathlib import Path

from platformdirs import PlatformDirs
import pytest

from rasm.cli.folders import Folders

# --- [TESTS] ----------------------------------------------------------------------------


def test_folders_are_the_platforms_own_until_chosen(monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> None:
    """Each kind is the per-user folder of the program, media lie under its cache, and a machine without a login session, which has no runtime folder, gives the others without a warning."""
    monkeypatch.delenv("XDG_RUNTIME_DIR", raising=False)
    platform, folders = PlatformDirs("probe-tool", appauthor=False), Folders.of("probe-tool")
    assert (folders.config, folders.data, folders.cache, folders.state, folders.log) == (
        platform.user_config_path,
        platform.user_data_path,
        platform.user_cache_path,
        platform.user_state_path,
        platform.user_log_path,
    )
    assert (folders.image, folders.video, folders.audio) == tuple(platform.user_cache_path / kind for kind in ("image", "video", "audio"))
    monkeypatch.setattr(PlatformDirs, "user_runtime_dir", property(lambda session: str(tmp_path / session.appname)))
    assert folders.runtime == tmp_path / "probe-tool"


def test_the_output_folder_holds_what_a_run_makes_and_nothing_it_keeps() -> None:
    """Logs, images, video, and audio move into the output folder, and each other folder stays until it is chosen itself, `~` expanded in all of them."""
    home, usual, moved = Path.home(), Folders.of("probe"), Folders.of("probe", output=Path("~/out"))
    assert (moved.log, moved.image, moved.video, moved.audio) == tuple(home / "out" / kind for kind in ("log", "image", "video", "audio"))
    assert (moved.config, moved.data, moved.cache, moved.state) == (usual.config, usual.data, usual.cache, usual.state)
    chosen = Folders.of("probe", output=Path("~/out"), cache=Path("~/made"), state=Path("~/kept"), runtime=Path("~/live"))
    assert (chosen.cache, chosen.state, chosen.runtime) == (home / "made", home / "kept", home / "live")
