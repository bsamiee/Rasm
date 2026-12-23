"""Fontspector reports over built faces, including per-face and family checks."""

from collections.abc import Callable
from pathlib import Path

import pytest

from rasm.foundry.checks import inspected
from rasm.records.faults import Reason
from rasm.testing.fonts import draw_ttf
from rasm.testing.outcomes import refused, settled

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def report_script(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Callable[[str], None]:
    """Installs a case's report script as the only `fontspector` on `PATH`."""
    program = tmp_path / "fontspector"
    monkeypatch.setenv("PATH", str(tmp_path))

    def install(body: str, /) -> None:
        program.write_text(f"#!/bin/sh\n{body}\n", encoding="utf-8")
        program.chmod(0o755)

    return install


# --- [TESTS] ----------------------------------------------------------------------------


def test_each_face_holds_its_file_checks_then_its_folder_checks(tmp_path: Path, report_script: Callable[[str], None]) -> None:
    """A report keyed by each face, by their folder in two sections, and by an unrelated path gives each face its own checks followed by its folder's, and nothing of the unrelated path."""
    regular, bold = (tmp_path / "fonts" / f"Probe-{style}.ttf" for style in ("Regular", "Bold"))
    report_script(
        'printf \'{"results":{"%s":{"Universal":[{"check_id":"regular"}]},"%s":{"Universal":[{"check_id":"bold"}]},'
        '"%s":{"Universal":[{"check_id":"family"}],"OpenType":[{"check_id":"names"}]},"/elsewhere":{"Universal":[{"check_id":"stranger"}]}}}\' '
        '"$5" "$6" "${5%/*}"'
    )
    routed = settled(inspected((regular, bold)))
    assert {face: tuple(check.check_id for check in checks) for face, checks in routed.items()} == {regular: ("regular", "family", "names"), bold: ("bold", "family", "names")}


def test_a_truncated_report_is_refused_as_invalid(tmp_path: Path, report_script: Callable[[str], None]) -> None:
    """A fontspector printing a report cut off mid-record refuses the run as `INVALID` of `fontspector`."""
    report_script('printf \'{"results": {"/x": {"Universal": [{"check_id": "a", "subres\'')
    faults = refused(inspected((tmp_path / "Probe-Regular.ttf",)), Reason.INVALID, subject="fontspector")
    assert len(faults) == 1


def test_the_installed_fontspector_report_decodes_for_every_face(tmp_path: Path) -> None:
    """The installed fontspector's report over a Regular and a Bold of one family decodes, each face holding checks of its own file and the `opentype/family/` checks of the folder they share."""
    glyphs = {"A": (600, (((100, 0), (300, 700), (500, 0)),))}
    faces = {tmp_path / f"Probe-{style}.ttf": style for style in ("Regular", "Bold")}
    for face, style in faces.items():
        face.write_bytes(draw_ttf(glyphs, style=style, descent=-200))
    routed = settled(inspected(tuple(faces)))
    assert {face: frozenset(check.check_id.startswith("opentype/family/") for check in checks) for face, checks in routed.items()} == dict.fromkeys(faces, frozenset({True, False}))
