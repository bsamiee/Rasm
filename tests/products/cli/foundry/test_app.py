"""Font sets on the `foundry` command line: what a run builds and leaves alone, the line a family shares, and refused sets with their exit status."""

from pathlib import Path

import pytest
import sysexits

from rasm.foundry.cli import app
from rasm.testing.fonts import draw_ttf
from rasm.testing.outcomes import settled
from rasm.typography.compiled import CompiledFont

# --- [VALUES] ---------------------------------------------------------------------------

pytestmark = pytest.mark.usefixtures("quiet_telemetry")

# --- [OPERATIONS] -----------------------------------------------------------------------


def _built(declaration: Path, /, *selection: str) -> object:
    root = declaration.parent
    folders = ("--output", str(root / "build"), "--output-dir", str(root / "logs"), "--cache-dir", str(root / "cache"))
    return app.meta(("build", str(declaration), *selection, *folders), result_action="return_value")


# --- [TESTS] ----------------------------------------------------------------------------


def test_a_family_builds_once_to_one_line_and_again_where_its_original_changes(tmp_path: Path, capsys: pytest.CaptureFixture[str]) -> None:
    """Two ornament faces 400 and 900 units tall take the taller one's line. A second run keeps both, one named face brings its family along, and a changed original builds its own face alone."""
    declaration = tmp_path / "set.toml"
    declaration.write_text('name="Set"\n[[ornaments]]\nname="Flora"\noriginal="originals"\nfaces=[{style="Regular",original="Regular.ttf"},{style="Bold",original="Bold.ttf"}]\n', encoding="utf-8")
    (tmp_path / "originals").mkdir()
    for style, height in (("Regular", 400), ("Bold", 900)):
        (tmp_path / "originals" / f"{style}.ttf").write_bytes(draw_ttf({"uniE000": (500, ((50, 0, 450, height),))}, ascent=height, descent=-100))

    def states(*names: str) -> set[tuple[str, str]]:
        assert _built(declaration, *names, "--format", "text") == 0
        face, state, *_ = zip(*(line.split()[:2] for line in capsys.readouterr().out.splitlines()), strict=True)
        return set(zip(face, state, strict=True))

    assert states() == {("Flora-Regular", "built"), ("Flora-Bold", "built")}
    lines = {settled(CompiledFont.read(tmp_path / "build" / "Flora" / f"Flora-{style}.ttf")).metrics.ascender for style in ("Regular", "Bold")}
    assert lines == {900}
    assert states("Flora-Bold") == {("Flora-Regular", "current"), ("Flora-Bold", "current")}
    (tmp_path / "originals" / "Regular.ttf").write_bytes(draw_ttf({"uniE000": (500, ((50, 0, 450, 450),))}, ascent=450, descent=-100))
    assert states() == {("Flora-Regular", "built"), ("Flora-Bold", "current")}


@pytest.mark.parametrize("name,status", [pytest.param("set.toml", sysexits.EX_DATAERR, id="empty-set-name"), pytest.param("absent.toml", sysexits.EX_NOINPUT, id="missing-file")])
def test_a_refused_declaration_is_one_line_and_its_status(name: str, status: int, tmp_path: Path, capsys: pytest.CaptureFixture[str]) -> None:
    """A declaration with an empty name exits `EX_DATAERR` and a missing one `EX_NOINPUT`, each with one error line naming its path."""
    (tmp_path / "set.toml").write_text('name=""\ncorpus="x"\nfamilies=[]\n', encoding="utf-8")
    declaration = tmp_path / name
    assert _built(declaration) == status
    captured = capsys.readouterr()
    assert not captured.out
    assert captured.err.startswith(str(declaration))
    assert captured.err.count("\n") == 1


def test_a_missing_corpus_and_an_unknown_family_are_both_reported(tmp_path: Path, capsys: pytest.CaptureFixture[str]) -> None:
    """A missing corpus does not hide an unknown family, each fault a line naming its own subject: the corpus path beside the declaration, and the set."""
    declaration = tmp_path / "set.toml"
    declaration.write_text(
        'name="Set"\ncorpus="missing.toml"\n[[families]]\nname="Test"\noriginal="original"\ngenre="kufi"\n[[families.faces]]\nstyle="Regular"\noriginal="Test.ttf"\n', encoding="utf-8"
    )
    assert _built(declaration, "Missing") == sysexits.EX_NOINPUT
    corpus, family = capsys.readouterr().err.splitlines()
    assert corpus.startswith(str(tmp_path / "missing.toml"))
    assert (family.startswith("Set "), "Missing" in family) == (True, True)
