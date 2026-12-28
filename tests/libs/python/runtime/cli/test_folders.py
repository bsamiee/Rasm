"""Folders of a program: the platform's per-user ones, and the ones an option chooses instead."""

from dataclasses import asdict
from pathlib import Path

from platformdirs import PlatformDirs

from rasm.cli.folders import Folders

# --- [TESTS] ----------------------------------------------------------------------------


def test_folders_are_the_platforms_own_until_chosen() -> None:
    """Each kind is the per-user folder of the program, and media lie under its cache."""
    platform, folders = PlatformDirs("probe-tool", appauthor=False), Folders.of("probe-tool")
    assert (folders.config, folders.data, folders.cache, folders.state, folders.log) == (
        platform.user_config_path,
        platform.user_data_path,
        platform.user_cache_path,
        platform.user_state_path,
        platform.user_log_path,
    )
    assert folders.image == platform.user_cache_path / "image"


def test_the_output_folder_holds_what_a_run_makes_and_nothing_it_keeps() -> None:
    """Logs, images, video, and audio move into the output folder, and a chosen folder moves alone, `~` expanded in both."""
    home, usual = Path.home(), asdict(Folders.of("probe"))
    moved = asdict(Folders.of("probe", output=Path("~/out"), state=Path("~/kept")))
    assert {kind: path for kind, path in moved.items() if path != usual[kind]} == {**{kind: home / "out" / kind for kind in ("log", "image", "video", "audio")}, "state": home / "kept"}
