"""Fontspector's report read back for each file and its family's folder, from a scripted program and from the installed one."""

from collections.abc import Callable
from pathlib import Path

import pytest

from rasm.records.faults import Reason
from rasm.testing.fonts import draw_ttf
from rasm.testing.outcomes import refused, settled
from rasm.typography.faces import Face, OrnamentFace
from rasm.typography.fontspector import inspected, version

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def program(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Callable[[str], None]:
    """Installs a case's script as the only `fontspector` on `PATH`."""
    path = tmp_path / "fontspector"
    monkeypatch.setenv("PATH", str(tmp_path))

    def install(body: str, /) -> None:
        path.write_text(f"#!/bin/sh\n{body}\n", encoding="utf-8")
        path.chmod(0o755)

    return install


# --- [TESTS] ----------------------------------------------------------------------------


def test_a_file_answers_for_its_own_failures_and_its_folders(tmp_path: Path, program: Callable[[str], None]) -> None:
    """Failures on a file and on the folder of its family reach that file, warnings and another path's do not, and an ornament set may draw every tile at one advance."""
    regular, tiles = tmp_path / "fonts" / "Probe-Regular.ttf", tmp_path / "tiles" / "Tiles-Regular.ttf"
    program(
        'failed=\'"subresults":[{"severity":"FAIL","code":"bad"}]\'; printf \'{"results":{'
        '"%s":{"Universal":[{"check_id":"own",%s},{"check_id":"mild","subresults":[{"severity":"WARN"}]}]},'
        '"%s":{"Universal":[{"check_id":"family",%s}]},'
        '"%s":{"OpenType":[{"check_id":"opentype/monospace",%s},{"check_id":"art",%s}]},'
        '"/elsewhere":{"Universal":[{"check_id":"stranger",%s}]}}}\' "$5" "$failed" "${5%/*}" "$failed" "$6" "$failed" "$failed" "$failed"'
    )
    found = settled(inspected({regular: Face(family="Probe", style="Regular"), tiles: OrnamentFace(family="Tiles", style="Regular")}))
    assert {path: [(finding.check, finding.measured) for finding in findings] for path, findings in found.items()} == {
        regular: [("own", "FAIL bad"), ("family", "FAIL bad")],
        tiles: [("art", "FAIL bad")],
    }


def test_a_truncated_report_is_refused(tmp_path: Path, program: Callable[[str], None]) -> None:
    """A report cut off mid-record is `INVALID`, and a program that is not installed is `FAILED`."""
    faces = {tmp_path / "Probe-Regular.ttf": Face(family="Probe", style="Regular")}
    refused(inspected(faces), Reason.FAILED, subject="fontspector")
    program('printf \'{"results": {"/x": {"Universal": [{"check_id": "a", "subres\'')
    refused(inspected(faces), Reason.INVALID, subject="fontspector")


def test_the_installed_program_reports_on_each_face_of_a_family(tmp_path: Path) -> None:
    """The installed program states its version, and its report on a Regular and a Bold without a single name record finds each of them lacking."""
    faces = {tmp_path / f"Probe-{style}.ttf": Face(family="Probe", style=style) for style in ("Regular", "Bold")}
    for path, face in faces.items():
        path.write_bytes(draw_ttf({"A": (600, (((100, 0), (300, 700), (500, 0)),))}, style=face.style, descent=-200))
    found = settled(inspected(faces))
    assert settled(version())
    assert set(found) == set(faces)
    assert all(finding.subject == path.name for path, findings in found.items() for finding in findings)
