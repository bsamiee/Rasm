"""Output name grammar parsing, compose/parse bijection, path containment, versioning, and token stepping."""

from pathlib import Path

from expression import Error, NOTHING, Some
from hypothesis import given, strategies
import pytest

from rasm_records import Fault, Reason
from rasm_rendering import Field, Fields, NumberField, NumberKey, Output, OutputName, stepped, TextField, TextKey
from rasm_testing import settled

# --- [CONSTANTS] ------------------------------------------------------------------------

_SAFE_CHARS = strategies.characters(
    min_codepoint=33,
    max_codepoint=126,
    blacklist_characters='"*:<>?|/\\_-.{}',
)

# --- [OPERATIONS] -----------------------------------------------------------------------


# --- [GRAMMAR_AND_REFUSALS]


@pytest.mark.parametrize(
    "template, expected_reason",
    [
        ("{scene", Reason.INVALID),
        ("scene}", Reason.INVALID),
        ("{{scene}}", Reason.OUTSIDE),
        ("render}}frame", Reason.OUTSIDE),
        ("render\x00_{frame:4}", Reason.OUTSIDE),
        ("{unknown}", Reason.OUTSIDE),
        ("{unknown:4}", Reason.OUTSIDE),
        ("{scene:4}", Reason.OUTSIDE),
        ("{scene!r}", Reason.OUTSIDE),
        ("{frame!s:4}", Reason.OUTSIDE),
        ("{frame}", Reason.OUTSIDE),
        ("{frame:0}", Reason.OUTSIDE),
        ("{frame:10}", Reason.OUTSIDE),
        ("{frame:-1}", Reason.OUTSIDE),
        ("{frame:04}", Reason.OUTSIDE),
        ("{frame:+4}", Reason.OUTSIDE),
        ("{frame:²}", Reason.OUTSIDE),
        ("{frame:٢}", Reason.OUTSIDE),
        ("{scene}{layer}", Reason.OUTSIDE),
        ("{scene}x{layer}", Reason.OUTSIDE),
        ("{frame:4}a{version:3}", Reason.OUTSIDE),
        ("{frame:4}_{frame:3}", Reason.OUTSIDE),
        ("{version:2}/{version:3}", Reason.OUTSIDE),
    ],
)
def test_output_name_refuses_malformed_or_ambiguous_templates(template: str, expected_reason: Reason) -> None:
    """Templates with syntax errors, literal braces/NUL, unknown fields, conversions, bad widths, unseparated fields, or conflicting widths are refused."""
    match OutputName.of(template):
        case Error((Fault(reason=reason), *_)):
            assert reason is expected_reason
        case unexpected:
            pytest.fail(f"expected {expected_reason} refusal for {template!r}, got {unexpected}")


def test_output_name_exposes_parsed_fields_and_keys() -> None:
    """A valid template deduplicates repeated fields in `.fields` and `.keys`."""
    name = settled(OutputName.of("{project}/{scene}_{scene}_{output}_{date}_v{version:3}_{frame:4}"))
    assert name.keys == frozenset({TextKey.PROJECT, TextKey.SCENE, TextKey.OUTPUT, TextKey.DATE, NumberKey.VERSION, NumberKey.FRAME})
    assert NumberField(key=NumberKey.VERSION, width=3) in name.fields
    assert NumberField(key=NumberKey.FRAME, width=4) in name.fields
    assert TextField(key=TextKey.SCENE) in name.fields


# --- [BIJECTION_AND_COMPOSITION]


@given(
    project=strategies.text(_SAFE_CHARS, min_size=1, max_size=12),
    scene=strategies.text(_SAFE_CHARS, min_size=1, max_size=12),
    output=strategies.sampled_from(tuple(Output)),
    year=strategies.integers(min_value=1970, max_value=2999),
    month=strategies.integers(min_value=1, max_value=12),
    day=strategies.integers(min_value=1, max_value=28),
    version=strategies.integers(min_value=0, max_value=9999),
    frame=strategies.integers(min_value=-99999, max_value=99999),
    order=strategies.integers(min_value=0, max_value=999),
)
def test_compose_and_parse_form_an_exact_bijection(
    project: str,
    scene: str,
    output: Output,
    year: int,
    month: int,
    day: int,
    version: int,
    frame: int,
    order: int,
) -> None:
    """For every valid field assignment, `parse(compose(fields)) == Ok(fields)` including repeated fields and negative frames."""
    name = settled(OutputName.of("{project}/{scene}/{scene}_{output}_{date}_v{version:3}_{order:2}_{frame:4}"))
    fields = Fields(
        texts={TextKey.PROJECT: project, TextKey.SCENE: scene, TextKey.OUTPUT: str(output), TextKey.DATE: f"{year:04d}-{month:02d}-{day:02d}"},
        numbers={NumberKey.VERSION: version, NumberKey.ORDER: order, NumberKey.FRAME: frame},
    )
    rendered = settled(name.compose(fields))
    assert settled(name.parse(rendered)) == fields


@pytest.mark.parametrize(
    "width, value, expected",
    [
        (4, 0, "0000"),
        (4, 7, "0007"),
        (4, 12345, "12345"),
        (4, -5, "-0005"),
        (4, -12345, "-12345"),
        (1, 0, "0"),
        (1, -1, "-1"),
    ],
)
def test_frame_formatting_preserves_sign_and_minimum_digit_width(width: int, value: int, expected: str) -> None:
    """Negative frames zero-pad the digit count past the minus sign and round-trip through parse."""
    name = settled(OutputName.of(f"{{frame:{width}}}"))
    fields = Fields(numbers={NumberKey.FRAME: value})
    rendered = settled(name.compose(fields))
    assert rendered == expected
    assert settled(name.parse(rendered)) == fields


def test_parse_requires_repeated_fields_to_agree() -> None:
    """Templates naming a field twice accept matching occurrences and refuse mismatched ones."""
    name = settled(OutputName.of("{scene}/{scene}_{frame:4}_{frame:4}"))
    assert settled(name.parse("Hall/Hall_0012_0012")) == Fields(texts={TextKey.SCENE: "Hall"}, numbers={NumberKey.FRAME: 12})
    for mismatched in ("Hall/Lobby_0012_0012", "Hall/Hall_0012_0013"):
        match name.parse(mismatched):
            case Error((Fault(reason=Reason.OUTSIDE),)):
                pass
            case unexpected:
                pytest.fail(f"expected OUTSIDE refusal for {mismatched!r}, got {unexpected}")


@pytest.mark.parametrize(
    "template, fields",
    [
        ("{version:3}", Fields(numbers={NumberKey.VERSION: -1})),
        ("{order:2}", Fields(numbers={NumberKey.ORDER: -1})),
        ("{output}", Fields(texts={TextKey.OUTPUT: "unknown"})),
        ("{date}", Fields(texts={TextKey.DATE: "2026/01/02"})),
        ("{scene}_{layer}", Fields(texts={TextKey.SCENE: "a_b", TextKey.LAYER: "L"})),
        ("{scene}/{layer}", Fields(texts={TextKey.SCENE: "a/b", TextKey.LAYER: "L"})),
        ("{scene}", Fields(texts={TextKey.SCENE: "a\\b"})),
        ("{scene}", Fields(texts={TextKey.SCENE: "bad:name"})),
        ("{scene}", Fields(texts={TextKey.SCENE: "bad*name"})),
        ("{scene}", Fields(texts={TextKey.SCENE: "bad\x01name"})),
        ("{scene}", Fields(texts={TextKey.SCENE: ""})),
    ],
)
def test_compose_refuses_invalid_field_values(template: str, fields: Fields) -> None:
    """Negative version/order, invalid enum/date spellings, template separators, slashes, and illegal filename characters are refused."""
    name = settled(OutputName.of(template))
    match name.compose(fields):
        case Error((Fault(reason=Reason.OUTSIDE), *_)):
            pass
        case unexpected:
            pytest.fail(f"expected OUTSIDE refusal for {fields}, got {unexpected}")


def test_compose_accumulates_every_missing_field_and_supports_written_override() -> None:
    """Missing fields report all refusals in order, while `written` overrides individual fields."""
    name = settled(OutputName.of("{scene}_{layer}_{frame:4}"))
    match name.compose(Fields()):
        case Error(faults):
            assert tuple(fault.subject for fault in faults) == ("{scene}", "{layer}", "{frame}")
            assert all(fault.reason is Reason.OUTSIDE for fault in faults)
        case unexpected:
            pytest.fail(f"expected accumulated faults, got {unexpected}")

    def placeholder(part: Field) -> Some[str] | type(NOTHING):
        return Some("####") if isinstance(part, NumberField) else NOTHING

    fields = Fields(texts={TextKey.SCENE: "Main", TextKey.LAYER: "Hero"})
    assert settled(name.compose(fields, written=placeholder)) == "Main_Hero_####"


# --- [PATH_CONTAINMENT]


def test_path_stays_under_root_and_appends_optional_suffix(tmp_path: Path) -> None:
    """Valid compositions resolve beneath root with or without a file suffix."""
    name = settled(OutputName.of("{scene}/{layer}_{frame:4}"))
    fields = Fields(texts={TextKey.SCENE: "Main", TextKey.LAYER: "Hero"}, numbers={NumberKey.FRAME: 5})
    assert settled(name.path(tmp_path, fields)) == tmp_path / "Main" / "Hero_0005"
    assert settled(name.path(tmp_path, fields, suffix=".exr")) == tmp_path / "Main" / "Hero_0005.exr"


@pytest.mark.parametrize(
    "template, fields, suffix",
    [
        ("{scene}/{layer}", Fields(texts={TextKey.SCENE: "..", TextKey.LAYER: "escape"}), ".exr"),
        ("../{scene}", Fields(texts={TextKey.SCENE: "escape"}), ".exr"),
        ("{scene}", Fields(texts={TextKey.SCENE: "sub"}), "/../../escape.exr"),
    ],
)
def test_path_refuses_traversal_outside_root(tmp_path: Path, template: str, fields: Fields, suffix: str) -> None:
    """Any composed path resolving outside root is refused with OUTSIDE."""
    root = tmp_path / "renders"
    root.mkdir()
    name = settled(OutputName.of(template))
    match name.path(root, fields, suffix=suffix):
        case Error((Fault(reason=Reason.OUTSIDE),)):
            pass
        case unexpected:
            pytest.fail(f"expected OUTSIDE traversal refusal, got {unexpected}")


def test_path_refuses_symlink_escaping_root(tmp_path: Path) -> None:
    """A symlink inside root targeting a directory outside root is refused by resolution containment."""
    root = tmp_path / "renders"
    outside = tmp_path / "outside"
    root.mkdir()
    outside.mkdir()
    (root / "escape").symlink_to(outside, target_is_directory=True)
    name = settled(OutputName.of("{scene}/{layer}"))
    fields = Fields(texts={TextKey.SCENE: "escape", TextKey.LAYER: "frame"})
    match name.path(root, fields, suffix=".exr"):
        case Error((Fault(reason=Reason.OUTSIDE),)):
            pass
        case unexpected:
            pytest.fail(f"expected OUTSIDE symlink escape refusal, got {unexpected}")


# --- [VERSIONING_AND_STEPPING]


def test_next_version_scans_matching_files_and_strips_stem_suffixes(tmp_path: Path) -> None:
    """`next_version` starts at 1, ignores other scenes/orders, and strips multiview suffixes with or without extensions."""
    name = settled(OutputName.of("{scene}_o{order:2}_v{version:3}_{frame:4}"))
    target = Fields(texts={TextKey.SCENE: "ShotA"}, numbers={NumberKey.ORDER: 1})
    assert name.next_version(tmp_path, target) == 1
    (tmp_path / "ShotB_o01_v099_0001.exr").touch()
    (tmp_path / "ShotA_o02_v050_0001.exr").touch()
    (tmp_path / "ShotA_o01_v003_0001.exr").touch()
    assert name.next_version(tmp_path, target) == 4
    (tmp_path / "ShotA_o01_v005_0001_L.exr").touch()
    (tmp_path / "ShotA_o01_v007_0001_R").touch()
    assert name.next_version(tmp_path, target) == 4
    assert name.next_version(tmp_path, target, stem_suffixes=("_L", "_R")) == 8


@pytest.mark.parametrize(
    "text, offset, expected",
    [
        ("shot_v003/render_v003.exr", 1, Some("shot_v004/render_v004.exr")),
        ("v01_shot_v003.exr", 1, Some("v01_shot_v004.exr")),
        ("v003_shot_v3.exr", 1, Some("v004_shot_v4.exr")),
        ("VERSION_09.exr", 1, Some("VERSION_10.exr")),
        ("100v02.exr", 1, Some("100v03.exr")),
        ("shot_v001.exr", -1, Some("shot_v000.exr")),
        ("shot_v000.exr", -1, NOTHING),
        ("env2_render.exr", 1, NOTHING),
        ("plain_render.exr", 1, NOTHING),
    ],
)
def test_stepped_updates_matching_last_version_tokens_and_guards_floor(text: str, offset: int, expected: Some[str] | type(NOTHING)) -> None:
    """`stepped` increments or decrements every token equal to the last version while preserving per-token padding and refusing negatives."""
    assert stepped(text, offset) == expected
