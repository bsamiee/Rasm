"""Output names: the templates they take, the text they write and read back, and the folders and versions they lead to."""

import datetime
from pathlib import Path

from expression import NOTHING, Option, Some
from hypothesis import given, strategies
import pytest

from rasm.records.faults import Reason
from rasm.render_jobs.outputs import Fields, NumberKey, Output, OutputName, stepped, TextKey
from rasm.testing.outcomes import refused, settled

# --- [VALUES] ---------------------------------------------------------------------------

_WORDS = strategies.text(strategies.characters(min_codepoint=33, max_codepoint=126, exclude_characters='"*:<>?|/\\_-.{}'), min_size=1, max_size=12)
_EVERY_FIELD = "{project}/{scene}/{scene}_{output}_{date}_v{version:3}_{order:2}_{frame:4}"

# --- [TESTS] ----------------------------------------------------------------------------

# --- [TEMPLATES]


@pytest.mark.parametrize(
    "template", ["{scene", "{{scene}}", "render\x00_{frame:4}", "{unknown}", "{scene:4}", "{scene!r}", "{frame}", "{frame:0}", "{frame:10}", "{frame:²}", "{scene}x{layer}", "{frame:4}_{frame:3}"]
)
def test_a_template_nobody_could_read_back_is_refused(template: str) -> None:
    """Broken braces, a NUL, unknown fields, conversions, widths outside 1 to 9, fields without a separator and one count at two widths."""
    assert OutputName.of(template).is_error()


# --- [NAMES]


@given(
    project=_WORDS,
    scene=_WORDS,
    output=strategies.sampled_from(Output),
    date=strategies.dates(),
    version=strategies.integers(0, 9999),
    frame=strategies.integers(-99999, 99999),
    order=strategies.integers(0, 999),
)
def test_a_name_reads_back_as_the_fields_it_was_written_from(project: str, scene: str, output: Output, date: datetime.date, version: int, frame: int, order: int) -> None:
    """Every field keeps its value, one written twice and a negative frame too."""
    name = settled(OutputName.of(_EVERY_FIELD))
    fields = Fields(
        texts={TextKey.PROJECT: project, TextKey.SCENE: scene, TextKey.OUTPUT: output, TextKey.DATE: str(date)}, numbers={NumberKey.VERSION: version, NumberKey.ORDER: order, NumberKey.FRAME: frame}
    )
    assert settled(name.parse(settled(name.compose(fields)))) == fields


@pytest.mark.parametrize("number, expected", [(7, "0007"), (12345, "12345"), (-5, "-0005")])
def test_a_frame_is_padded_past_its_sign_as_blender_writes_it(number: int, expected: str) -> None:
    """Blender finds the files of a sequence by these names."""
    assert settled(settled(OutputName.of("{frame:4}")).compose(Fields(numbers={NumberKey.FRAME: number}))) == expected


def test_a_name_whose_repeated_field_disagrees_is_refused() -> None:
    """A file moved to another scene's folder belongs to neither."""
    refused(settled(OutputName.of("{scene}/{scene}_{frame:4}")).parse("Hall/Lobby_0012"), Reason.OUTSIDE)


@pytest.mark.parametrize(
    "fields",
    [
        *(Fields(texts={TextKey.SCENE: scene}) for scene in ("", "a_b", "a/b", "a\\b", "a:b", "a\x01b")),
        Fields(texts={TextKey.OUTPUT: "plate"}),
        Fields(texts={TextKey.DATE: "2026/01/02"}),
        Fields(numbers={NumberKey.VERSION: -1}),
    ],
)
def test_a_value_no_file_system_or_reader_takes_is_refused(fields: Fields) -> None:
    """Empty text, the template's own separator, folders, characters Windows forbids, an unknown output, another date form and a negative version."""
    ((key, _),) = (*fields.texts.items(), *fields.numbers.items())
    faults = refused(settled(OutputName.of("{scene}_{output}_{date}_{version:3}")).compose(fields), Reason.OUTSIDE)
    assert {fault.subject: fault.cause is None for fault in faults} == {f"{{{held}}}": held != key for held in (TextKey.SCENE, TextKey.OUTPUT, TextKey.DATE, NumberKey.VERSION)}


# --- [PATHS]


def test_a_path_never_leaves_its_folder(tmp_path: Path) -> None:
    """Neither two dots nor a link beneath the folder leads out of it."""
    root = tmp_path / "renders"
    root.mkdir()
    (root / "linked").symlink_to(tmp_path, target_is_directory=True)
    name = settled(OutputName.of("{scene}/{layer}"))
    held, *escaping = (name.path(root, Fields(texts={TextKey.SCENE: scene, TextKey.LAYER: "Hero"}), suffix=".exr") for scene in ("Main", "..", "linked"))
    assert settled(held) == root / "Main/Hero.exr"
    for path in escaping:
        refused(path, Reason.OUTSIDE)


# --- [VERSIONS]


def test_the_next_version_follows_the_files_of_the_same_take(tmp_path: Path) -> None:
    """Other scenes and orders count for themselves, and the suffix of a view is no part of the name."""
    name = settled(OutputName.of("{scene}_o{order:2}_v{version:3}_{frame:4}"))
    target = Fields(texts={TextKey.SCENE: "ShotA"}, numbers={NumberKey.ORDER: 1})
    assert name.next_version(tmp_path, target) == 1
    for file in ("ShotB_o01_v099_0001.exr", "ShotA_o02_v050_0001.exr", "ShotA_o01_v003_0001.exr", "ShotA_o01_v005_0001_L.exr", "ShotA_o01_v007_0001_R"):
        (tmp_path / file).touch()
    assert name.next_version(tmp_path, target) == 4
    assert name.next_version(tmp_path, target, stem_suffixes=("_L", "_R")) == 8


def test_the_next_version_reads_a_name_that_ends_in_its_version(tmp_path: Path) -> None:
    """A trailing version number is part of the name, never its extension."""
    for file in ("shot.v007", "shot.v005.exr"):
        (tmp_path / file).touch()
    assert settled(OutputName.of("{scene}.v{version:3}")).next_version(tmp_path, Fields(texts={TextKey.SCENE: "shot"})) == 8


@pytest.mark.parametrize(
    "text, offset, expected",
    [
        ("v01/shot_v003/render_v3.exr", 1, Some("v01/shot_v004/render_v4.exr")),
        ("VERSION_09.exr", 1, Some("VERSION_10.exr")),
        ("100v02.exr", 1, Some("100v03.exr")),
        ("shot_v001.exr", -1, Some("shot_v000.exr")),
        ("shot_v000.exr", -1, NOTHING),
        ("env2_render.exr", 1, NOTHING),
    ],
)
def test_stepping_a_path_moves_every_mention_of_its_last_version(text: str, offset: int, expected: Option[str]) -> None:
    """Each keeps its digits, an earlier version stays, and none goes below zero."""
    assert stepped(text, offset) == expected
