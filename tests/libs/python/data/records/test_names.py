"""Words and labels of identifiers."""

import pytest

from rasm.records.names import label, words

# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.parametrize(
    "name,expected",
    [
        ("", ()),
        ("___---   ///", ()),
        ("simple", ("simple",)),
        ("ALLCAPS", ("ALLCAPS",)),
        ("camelCase", ("camel", "Case")),
        ("HDRTone", ("HDR", "Tone")),
        ("XMLHTTPRequest", ("XMLHTTP", "Request")),
        ("RGB2HSV", ("RGB", "2", "HSV")),
        ("v001_render-pass 2.exr", ("v", "001", "render", "pass", "2", "exr")),
        ("12345", ("12345",)),
    ],
)
def test_words_splits_case_changes_acronyms_digits_and_separators(name: str, expected: tuple[str, ...]) -> None:
    """`words` splits identifiers at case transitions, digit runs, and separators while keeping acronym runs intact."""
    assert words(name) == expected


def test_label_capitalizes_each_word_and_keeps_acronyms() -> None:
    """Labels read as titles from snake case and class names alike."""
    assert tuple(map(label, ("rim_light", "HDRTone", "FALL_OFF", ""))) == ("Rim Light", "HDR Tone", "FALL OFF", "")
