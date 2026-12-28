"""Refused font sets on the `foundry` command line: the lines on standard error and the exit status."""

from pathlib import Path

import pytest
import sysexits

from rasm.foundry.cli import app

# --- [VALUES] ---------------------------------------------------------------------------

pytestmark = pytest.mark.usefixtures("quiet_telemetry")

# --- [OPERATIONS] -----------------------------------------------------------------------


def _built(declaration: Path, /, *selection: str) -> object:
    root = declaration.parent
    folders = ("--output", str(root / "build"), "--output-dir", str(root / "logs"), "--cache-dir", str(root / "cache"))
    return app.meta(("build", str(declaration), *selection, *folders), result_action="return_value")


# --- [TESTS] ----------------------------------------------------------------------------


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
        'name="Set"\ncorpus="missing.toml"\n[[families]]\nname="Test"\noriginal="original"\ngenre={kind="kufi"}\n[[families.faces]]\nstyle="Regular"\noriginal="Test.ttf"\n', encoding="utf-8"
    )
    assert _built(declaration, "Missing") == sysexits.EX_NOINPUT
    corpus, family = capsys.readouterr().err.splitlines()
    assert corpus.startswith(str(tmp_path / "missing.toml"))
    assert (family.startswith("Set "), "Missing" in family) == (True, True)
