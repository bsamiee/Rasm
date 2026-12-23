"""Version selection for output paths without an extension."""

from pathlib import Path

from rasm.render_jobs.outputs import Fields, NumberKey, OutputName, TextKey
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_version_scan_includes_extensionless_names_ending_in_a_dotted_version(tmp_path: Path) -> None:
    """A trailing version number must participate in version selection."""
    name = settled(OutputName.of("{scene}.v{version:3}"))
    selection = Fields(texts={TextKey.SCENE: "shot"})
    settled(name.path(tmp_path, Fields(texts=selection.texts, numbers={NumberKey.VERSION: 7}))).touch()
    settled(name.path(tmp_path, Fields(texts=selection.texts, numbers={NumberKey.VERSION: 5}), suffix=".exr")).touch()

    assert name.next_version(tmp_path, selection) == 8
